//! Where the chosen heaps allocate from. Walking stacks is slow, so only those are traced.

const std = @import("std");
const atomic = @import("lib_atomic");
const os = @import("lib_os");
const heap = @import("heap.zig");
const pages = @import("pages.zig");
const Record = heap.Record;
const Allocator = std.mem.Allocator;

/// A call stack that allocates from a heap, since tracing started.
pub const Trace = struct {
    pub const depth = 24;

    heap: *const Record,
    frames: [depth]usize,
    len: usize,
    allocs: u64 = 0,
    live_allocs: u64 = 0,
    live_bytes: u64 = 0,

    /// Return addresses, innermost first.
    pub fn callers(t: *const Trace) []const usize {
        return t.frames[0..t.len];
    }
};

const Live = struct { trace: usize, size: usize };

/// Straight from pages, as it grows inside heaps' calls.
const a = pages.allocator;

/// Held briefly, for all that follows.
var lock: atomic.SpinLock = .{};
var all: std.ArrayList(Trace) = .empty;

/// Where each is in `all`, by a hash of its heap and stack.
var places: std.hash_map.Auto(u64, usize) = .empty;

/// The traced allocations that are still live, by address.
var live: std.hash_map.Auto(usize, Live) = .empty;

/// Traces only the heaps `picked` returns true for, starting over.
pub fn follow(ctx: anytype, comptime picked: fn (@TypeOf(ctx), *const Record) bool) void {
    stop();
    var at = heap.first();
    while (at) |r| : (at = r.next) r.followed.store(picked(ctx, r), .monotonic);
}

/// Stops tracing, and forgets the results.
pub fn stop() void {
    var at = heap.first();
    while (at) |r| : (at = r.next) r.followed.store(false, .monotonic);
    lock.lock();
    defer lock.unlock();
    all.clearAndFree(a);
    places.clearAndFree(a);
    live.clearAndFree(a);
}

/// `walked` from just below `caller`, a frame higher once the allocator's call is inlined. If the walk didn't reach it, it's last.
fn startAt(walked: []const usize, caller: usize, out: *[Trace.depth]usize) usize {
    const from = if (caller == 0) walked else if (std.mem.findScalar(usize, walked, caller)) |i| walked[i -| 1..] else {
        const n = @min(walked.len, Trace.depth - 1);
        @memcpy(out[0..n], walked[0..n]);
        out[n] = caller;
        return n + 1;
    };
    const n = @min(from.len, Trace.depth);
    @memcpy(out[0..n], from[0..n]);
    return n;
}

/// Copies the current ones to `out`, with `to`, most allocations first.
pub fn copy(to: Allocator, out: *std.ArrayList(Trace)) error{OutOfMemory}!void {
    // Made outside the lock, as `to` may be followed
    out.clearRetainingCapacity();
    while (true) {
        lock.lock();
        const n = all.items.len;
        const fits = n <= out.capacity;
        if (fits) out.appendSliceAssumeCapacity(all.items);
        lock.unlock();
        if (fits) break;
        try out.ensureTotalCapacity(to, n + 16);
    }
    std.mem.sort(Trace, out.items, {}, struct {
        fn more(_: void, x: Trace, y: Trace) bool {
            return x.allocs > y.allocs;
        }
    }.more);
}

/// `size` bytes at `address` were allocated from `r` for `caller`, a return address or 0. Out of memory, it's missed.
pub noinline fn allocated(r: *const Record, address: usize, size: usize, caller: usize) void {
    var t: Trace = .{ .heap = r, .frames = undefined, .len = undefined };
    var walked: [Trace.depth * 2]usize = undefined;
    t.len = startAt(os.symbols.callers(&walked, 1), caller, &t.frames);
    var h: std.hash.Wyhash = .init(@intFromPtr(r));
    h.update(std.mem.sliceAsBytes(t.callers()));
    lock.lock();
    defer lock.unlock();
    // Stopped since
    if (!r.followed.load(.monotonic)) return;
    all.ensureUnusedCapacity(a, 1) catch return;
    live.ensureUnusedCapacity(a, 1) catch return;
    const place = places.getOrPut(a, h.final()) catch return;
    if (!place.found_existing) {
        place.value_ptr.* = all.items.len;
        all.appendAssumeCapacity(t);
    }
    const one = &all.items[place.value_ptr.*];
    one.allocs += 1;
    put(address, .{ .trace = place.value_ptr.*, .size = size });
}

/// Under the lock, with room for it.
fn put(address: usize, of: Live) void {
    const t = &all.items[of.trace];
    t.live_allocs += 1;
    t.live_bytes += of.size;
    live.putAssumeCapacity(address, of);
}

/// `address` is about to be freed, or may move. Returns its entry, for `moved`.
pub fn lift(address: usize) ?Live {
    lock.lock();
    defer lock.unlock();
    const was = (live.fetchRemove(address) orelse return null).value;
    const t = &all.items[was.trace];
    t.live_allocs -= 1;
    t.live_bytes -= was.size;
    return was;
}

/// What was lifted is at `address`, `size` bytes of it.
pub fn moved(r: *const Record, was: Live, address: usize, size: usize) void {
    lock.lock();
    defer lock.unlock();
    // It may have all started over since
    if (!r.followed.load(.monotonic) or was.trace >= all.items.len or all.items[was.trace].heap != r) return;
    live.ensureUnusedCapacity(a, 1) catch return;
    put(address, .{ .trace = was.trace, .size = size });
}

const tests = struct {
    test startAt {
        var out: [Trace.depth]usize = undefined;
        try std.testing.expectEqualSlices(usize, &.{ 2, 3, 4 }, out[0..startAt(&.{ 1, 2, 3, 4 }, 3, &out)]);
        try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, out[0..startAt(&.{ 1, 2 }, 1, &out)]);
        try std.testing.expectEqualSlices(usize, &.{ 1, 2, 9 }, out[0..startAt(&.{ 1, 2 }, 9, &out)]);
        try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, out[0..startAt(&.{ 1, 2 }, 0, &out)]);
    }

    const testing = std.testing;

    fn only(wanted: *const Record, r: *const Record) bool {
        return r == wanted;
    }

    noinline fn here(from: Allocator) ![]u8 {
        return from.alloc(u8, 10);
    }

    test "a heap that's followed says where it's allocated from, and what's left of it" {
        const r = try heap.find("example.traced", "");
        const other = try heap.find("example.traced", "other");
        const from = r.allocator();
        const early = try here(from);
        follow(@as(*const Record, r), only);
        defer stop();
        from.free(early);
        const unseen = try other.allocator().create(u64);
        defer other.allocator().destroy(unseen);
        var held: [3][]u8 = undefined;
        for (&held) |*one| one.* = try here(from);
        from.free(held[0]);
        held[1] = try from.realloc(held[1], 500);

        var copied: std.ArrayList(Trace) = .empty;
        defer copied.deinit(testing.allocator);
        try copy(testing.allocator, &copied);
        const found = copied.items;
        var sum: Trace = .{ .heap = r, .frames = undefined, .len = 0 };
        for (found) |t| {
            try testing.expectEqual(@as(*const Record, r), t.heap);
            try testing.expect(t.len > 2);
            sum.allocs += t.allocs;
            sum.live_allocs += t.live_allocs;
            sum.live_bytes += t.live_bytes;
        }
        try testing.expect(sum.allocs >= 3);
        try testing.expectEqual(2, sum.live_allocs);
        try testing.expectEqual(510, sum.live_bytes);

        defer os.symbols.release();
        var says = false;
        for (found[0].callers()) |address| {
            const name = try os.symbols.describe(testing.allocator, address) orelse continue;
            defer testing.allocator.free(name);
            if (std.mem.find(u8, name, "here+0x") != null) says = true;
        }
        try testing.expect(says);
        from.free(held[1]);
        from.free(held[2]);
        stop();
        try copy(testing.allocator, &copied);
        try testing.expectEqual(0, copied.items.len);
    }
};

test {
    _ = tests;
}
