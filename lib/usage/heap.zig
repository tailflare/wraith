//! Counts memory as it's allocated. `find` gets an owner's heap by name, `named` one of our own.

const std = @import("std");
const builtin = @import("builtin");
const atomic = @import("lib_atomic");
const Records = @import("records.zig").Records;
const pages = @import("pages.zig");
const timing = @import("timing.zig");
const traces = @import("traces.zig");

const Alignment = std.mem.Alignment;

/// What every heap takes from. Tests check it for leaks.
const child = if (builtin.is_test) std.testing.allocator else pages.small;

/// One owner's heap under one name.
pub const Record = struct {
    owner: []const u8,
    name: []const u8,
    next: ?*Record = null,

    live_bytes: atomic.Value(usize) = .init(0),
    peak_bytes: atomic.Value(usize) = .init(0),
    live_allocs: atomic.Value(usize) = .init(0),

    /// Every allocation made, including freed ones.
    allocs: atomic.Value(usize) = .init(0),

    /// `traces` is told of each.
    followed: atomic.Value(bool) = .init(false),

    /// How long its calls take, while `timing.timeCalls`.
    calls: std.EnumArray(Call, timing.Tally) = .initFill(.{}),

    pub const Call = enum { alloc, resize, free };

    pub fn allocator(r: *Record) std.mem.Allocator {
        return .{ .ptr = r, .vtable = &.{ .alloc = allocOf, .resize = resizeOf, .remap = remapOf, .free = freeOf } };
    }

    pub fn same(_: *const Record, _: *const Record) bool {
        return true;
    }

    fn of(ctx: *anyopaque) *Record {
        return @ptrCast(@alignCast(ctx));
    }

    fn allocOf(ctx: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        const r = of(ctx);
        const time = r.calls.getPtr(.alloc);
        const started = time.begin();
        const p = child.rawAlloc(len, alignment, ret) orelse return null;
        time.end(started);
        _ = r.allocs.fetchAdd(1, .monotonic);
        _ = r.live_allocs.fetchAdd(1, .monotonic);
        r.grew(len);
        if (r.followed.load(.monotonic)) traces.allocated(r, @intFromPtr(p), len, ret);
        return p;
    }

    fn resizeOf(ctx: *anyopaque, memory: []u8, alignment: Alignment, to: usize, ret: usize) bool {
        const r = of(ctx);
        const time = r.calls.getPtr(.resize);
        const started = time.begin();
        const done = child.rawResize(memory, alignment, to, ret);
        time.end(started);
        if (!done) return false;
        r.changed(memory.len, to);
        if (r.followed.load(.monotonic)) if (traces.lift(@intFromPtr(memory.ptr))) |was| traces.moved(r, was, @intFromPtr(memory.ptr), to);
        return true;
    }

    fn remapOf(ctx: *anyopaque, memory: []u8, alignment: Alignment, to: usize, ret: usize) ?[*]u8 {
        const r = of(ctx);
        // Remove it first, as someone else can get its address as soon as it's moved
        const was = if (r.followed.load(.monotonic)) traces.lift(@intFromPtr(memory.ptr)) else null;
        const time = r.calls.getPtr(.resize);
        const started = time.begin();
        const p = child.rawRemap(memory, alignment, to, ret);
        time.end(started);
        if (was) |w| traces.moved(r, w, @intFromPtr(p orelse memory.ptr), if (p != null) to else memory.len);
        if (p != null) r.changed(memory.len, to);
        return p;
    }

    fn freeOf(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret: usize) void {
        const r = of(ctx);
        if (r.followed.load(.monotonic)) _ = traces.lift(@intFromPtr(memory.ptr));
        const time = r.calls.getPtr(.free);
        const started = time.begin();
        child.rawFree(memory, alignment, ret);
        time.end(started);
        _ = r.live_allocs.fetchSub(1, .monotonic);
        _ = r.live_bytes.fetchSub(memory.len, .monotonic);
    }

    fn changed(r: *Record, from: usize, to: usize) void {
        if (to > from) r.grew(to - from) else _ = r.live_bytes.fetchSub(from - to, .monotonic);
    }

    fn grew(r: *Record, n: usize) void {
        const now = r.live_bytes.fetchAdd(n, .monotonic) + n;
        _ = r.peak_bytes.fetchMax(now, .monotonic);
    }
};

pub var records: Records(Record) = .{};

/// `owner`'s heap called `name`.
pub fn find(owner: []const u8, name: []const u8) error{OutOfMemory}!*Record {
    return records.find(.{ .owner = owner, .name = name });
}

/// Every heap, newest first.
pub fn first() ?*Record {
    return records.first();
}

/// The total still allocated, for everyone.
pub fn liveBytes() usize {
    var n: usize = 0;
    var at = first();
    while (at) |r| : (at = r.next) n += r.live_bytes.load(.monotonic);
    return n;
}

/// Our own heap called `name`, found on first use, so it can be a constant.
pub fn named(comptime name: []const u8) std.mem.Allocator {
    return .{ .ptr = &struct {
        var slot: Slot = .{ .name = name };
    }.slot, .vtable = &Slot.vtable };
}

const Slot = struct {
    name: []const u8,
    record: atomic.Value(?*Record) = .init(null),

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn get(ctx: *anyopaque) ?*Record {
        const s: *Slot = @ptrCast(@alignCast(ctx));
        if (s.record.load(.acquire)) |r| return r;
        const r = find("", s.name) catch return null;
        s.record.store(r, .release);
        return r;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        return Record.allocOf(get(ctx) orelse return null, len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, to: usize, ret: usize) bool {
        return Record.resizeOf(get(ctx).?, memory, alignment, to, ret);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, to: usize, ret: usize) ?[*]u8 {
        return Record.remapOf(get(ctx).?, memory, alignment, to, ret);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret: usize) void {
        Record.freeOf(get(ctx).?, memory, alignment, ret);
    }
};

const tests = struct {
    const testing = std.testing;

    test "a heap counts what it holds, found again by owner and name" {
        const r = try find("example.counted", "things");
        try testing.expectEqual(r, try find("example.counted", "things"));
        try testing.expect(r != try find("example.counted", ""));
        try testing.expect(r != try find("example.other", "things"));
        const a = r.allocator();
        const xs = try a.alloc(u8, 100);
        const more = try a.realloc(xs, 300);
        try testing.expectEqual(300, r.live_bytes.load(.monotonic));
        try testing.expect(r.live_allocs.load(.monotonic) == 1);
        a.free(more);
        try testing.expectEqual(0, r.live_bytes.load(.monotonic));
        try testing.expectEqual(0, r.live_allocs.load(.monotonic));
        try testing.expect(r.peak_bytes.load(.monotonic) >= 300);
    }

    test "our own, found as it's first used" {
        const a = named("example");
        const p = try a.create(u64);
        const r = try find("", "example");
        try testing.expectEqual(8, r.live_bytes.load(.monotonic));
        a.destroy(p);
        try testing.expectEqual(0, r.live_bytes.load(.monotonic));
    }
};

test {
    _ = tests;
}
