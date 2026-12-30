//! `Wraith.Claims`: who changed what in the game's memory. From the claim table, with what the hooks and breakpoints add.

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const hook = @import("host_hook");
const debugger = @import("host_debug").debugger;
const wraith = @import("wraith");
const Answers = @import("Answers.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const Found = std.ArrayList(W.Claim);

/// A plugin's `Game`, as its claims.
pub const Claims = opaque {
    pub fn at(_: *Claims, address: usize, size: usize) skry.ConstSlice(W.Claim) {
        const a = Answers.fresh() catch return .empty;
        return .from(find(a, address, size) catch return .empty);
    }

    pub fn all(_: *Claims) skry.ConstSlice(W.Claim) {
        const a = Answers.fresh() catch return .empty;
        var out: Found = .empty;
        ours(a, 0, std.math.maxInt(usize), &out) catch return .empty;
        std.mem.sort(W.Claim, out.items, {}, before);
        return .from(out.items);
    }
};

fn find(a: std.mem.Allocator, start: usize, size: usize) error{OutOfMemory}![]W.Claim {
    if (size == 0) return &.{};
    var out: Found = .empty;
    try ours(a, start, size, &out);
    try changes(a, start, start +| size, out.items.len, &out);
    std.mem.sort(W.Claim, out.items, {}, before);
    return out.items;
}

fn before(_: void, x: W.Claim, y: W.Claim) bool {
    return if (x.start != y.start) x.start < y.start else x.depth < y.depth;
}

/// Wraith's and its plugins'.
fn ours(a: std.mem.Allocator, start: usize, size: usize, out: *Found) error{OutOfMemory}!void {
    for (try debugger.breakpoints(a)) |b| if (b.options.on and b.address >= start and b.address - start < size) {
        try out.append(a, .{ .start = b.address, .size = 1, .kind = .breakpoint, .plugin = b.plugin, .hook = .from(null), .hooked = .from(null), .depth = 0, .calls = 0, .total = 0, .running = 0, .left = false });
    };
    for (try hook.registry.found(a, start, size)) |f| if (!debugger.isSite(f.start)) try out.append(a, .{
        .start = f.start,
        .size = f.len,
        .kind = if (f.placed) .code else if (f.hook != null) .hook else .patch,
        .plugin = .from(f.owner),
        .hook = .from(if (f.hook) |k| @as(W.HookKind, switch (k) {
            .function => .function,
            .slot => .pointer,
            .mid => .mid,
            .inject => .inject,
        }) else null),
        .hooked = .from(if (f.of != 0) f.of else null),
        .depth = f.depth,
        .calls = f.time.calls,
        .total = f.time.total,
        .running = f.running,
        .left = f.left,
    });
    // Hooks and patches are above, with their calls
    for (try mem.claims.found(a, start, size)) |c| try out.append(a, .{
        .start = c.start,
        .size = c.len,
        .kind = switch (c.kind) {
            .hook, .patch, .code => continue,
            .memory => .memory,
            .relay => .relay,
            .cave => .cave,
            .reserved => .reserved,
        },
        .plugin = .from(c.owner),
        .hook = .from(null),
        .hooked = .from(null),
        .depth = 0,
        .calls = 0,
        .total = 0,
        .running = 0,
        .left = false,
    });
}

/// Changes to the exe's code, except for the first `known` of `out`, which are Wraith's.
fn changes(a: std.mem.Allocator, start: usize, end: usize, known: usize, out: *Found) error{OutOfMemory}!void {
    var sections = mem.Module.main().sections() catch return;
    while (sections.next()) |s| {
        const from = @max(start, s.start);
        const to = @min(end, s.start + s.len);
        if (!s.executable or from >= to) continue;
        const snapshot = mem.originals.find(.snapshot, from, to - from);
        const disk = mem.originals.find(.disk, from, to - from);
        if (snapshot != null and disk != null) {
            var run: Run = .{ .kind = .changedBefore };
            try run.compare(a, from, snapshot.?, disk.?, 0, out);
            try run.end(a, out);
        }
        const was = snapshot orelse disk orelse continue;
        var run: Run = .{ .kind = .changed };
        var at = from;
        while (at < to) {
            var live: [os.memory.page_size]u8 = undefined;
            const n = @min(to - at, live.len - at % live.len);
            if (mem.probe.read(at, live[0..n])) {
                debugger.hide(at, live[0..n]);
                try run.compare(a, at, live[0..n], was[at - from ..][0..n], known, out);
            } else try run.end(a, out);
            at += n;
        }
        try run.end(a, out);
    }
}

/// A run of changed bytes, reported as one claim.
const Run = struct {
    kind: W.ClaimKind,
    start: usize = 0,
    size: usize = 0,

    /// Continues after the part it compared last.
    fn compare(r: *Run, a: std.mem.Allocator, address: usize, now: []const u8, was: []const u8, known: usize, out: *Found) error{OutOfMemory}!void {
        var i: usize = 0;
        while (i < now.len) : (i += 1) {
            const same = std.mem.findDiff(u8, now[i..], was[i..]) orelse return r.end(a, out);
            if (same > 0) try r.end(a, out);
            i += same;
            const at = address + i;
            if (r.kind == .changed and covered(out.items[0..known], at)) {
                try r.end(a, out);
                continue;
            }
            if (r.size == 0) r.start = at;
            r.size += 1;
        }
    }

    fn end(r: *Run, a: std.mem.Allocator, out: *Found) error{OutOfMemory}!void {
        if (r.size == 0) return;
        try out.append(a, .{ .start = r.start, .size = r.size, .kind = r.kind, .plugin = .empty, .hook = .from(null), .hooked = .from(null), .depth = 0, .calls = 0, .total = 0, .running = 0, .left = false });
        r.size = 0;
    }
};

/// Under one of Wraith's own.
fn covered(known: []const W.Claim, address: usize) bool {
    for (known) |c| if (address >= c.start and address - c.start < c.size) return true;
    return false;
}

const tests = struct {
    const usage = @import("lib_usage");
    const Game = @import("Game.zig");

    const testing = std.testing;

    // `noinline`, or optimized builds skip what's hooked
    noinline fn sum(a: u32, b: u32) callconv(.c) u32 {
        return @as(*const volatile u32, &a).* +% @as(*const volatile u32, &b).*;
    }

    const Sum = fn (u32, u32) callconv(.c) u32;

    var called: *const volatile Sum = &sum;

    noinline fn other(a: u32, b: u32) callconv(.c) u32 {
        return @as(*const volatile u32, &a).* -% @as(*const volatile u32, &b).*;
    }

    fn detour(a: u32, b: u32) callconv(.c) u32 {
        return @as(*const volatile u32, &a).* *% @as(*const volatile u32, &b).*;
    }

    test "hooks, patches and memory are claimed by whose they are, till they go" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const claims = h.game.claims();
        const at = @intFromPtr(&sum);
        var first: W.Detour(Sum) = undefined;
        var second: W.Detour(Sum) = undefined;
        try h.check(h.game.hooks().add(Sum, &sum, .from(detour), &first, .{}));
        try h.check(h.game.hooks().add(Sum, &sum, .from(detour), &second, .{}));
        const hooked = claims.at(at, 1);
        try testing.expectEqual(2, hooked.len);
        for (hooked, 0..) |c, i| {
            try testing.expectEqual(.hook, c.kind);
            try testing.expectEqual(.function, c.hook.get().?);
            try testing.expectEqual(at, c.start);
            try testing.expectEqual(at, c.hooked.get().?);
            try testing.expectEqual(i, c.depth);
            try testing.expectEqualStrings(h.game.owner.id, c.plugin.slice());
            try testing.expectEqual(0, c.calls);
        }
        usage.timing.timeCalls(true);
        defer usage.timing.timeCalls(false);
        _ = called(3, 4);
        try testing.expectEqual(1, claims.at(at, 1)[0].calls);
        first.hook.drop();
        try testing.expectEqual(1, claims.at(at, 1).len);

        var slot: ?*const Sum = &sum;
        try h.check(h.game.hooks().addSlot(Sum, &slot, .from(detour), &first, .{}));
        try testing.expectEqual(.pointer, claims.at(@intFromPtr(&slot), 1)[0].hook.get().?);
        first.hook.drop();

        const patch = try h.get(h.game.code().patchBytes(@ptrCast(@constCast(&other)), &[_]u8{0xCC}, .{}));
        try testing.expectEqual(.patch, claims.at(@intFromPtr(&other), 1)[0].kind);
        patch.drop();
        try testing.expectEqual(0, claims.at(@intFromPtr(&other), 1).len);

        defer debugger.deinit();
        for ([_]W.BreakpointKind{ .software, .hardware }) |kind| {
            try debugger.set(@intFromPtr(&other), .{ .kind = kind, .stop = .none }, .{ .owner = "a", .plugin = "a" });
            const broken = claims.at(@intFromPtr(&other), 1);
            try testing.expectEqual(1, broken.len);
            try testing.expectEqual(.breakpoint, broken[0].kind);
            try testing.expectEqualStrings("a", broken[0].plugin.slice());
        }
        debugger.remove(@intFromPtr(&other));

        const room = try h.get(h.game.code().alloc(64, 0));
        const memory = claims.at(room + 8, 1);
        try testing.expectEqual(1, memory.len);
        try testing.expectEqual(.memory, memory[0].kind);
        try testing.expectEqual(room, memory[0].start);
        try testing.expectEqualStrings(h.game.owner.id, memory[0].plugin.slice());

        const every = claims.all();
        var kinds: std.EnumSet(enum { hook, code, memory }) = .empty;
        for (every, 0..) |c, i| {
            if (i > 0) try testing.expect(every[i - 1].start <= c.start);
            switch (c.kind) {
                .hook => kinds.insert(.hook),
                .code => kinds.insert(.code),
                .memory => kinds.insert(.memory),
                else => return error.Unexpected,
            }
        }
        try testing.expectEqual(3, kinds.count());
        h.game.code().free(room);
        try testing.expectEqual(0, claims.at(room, 64).len);
    }

    test "what changed outside Wraith is claimed, in all the exe's code, and what Wraith did isn't" {
        const early = @intFromPtr(&other);
        const late = @intFromPtr(&detour);
        const was = [2]u8{ @as(*const u8, @ptrFromInt(early)).*, @as(*const u8, @ptrFromInt(late)).* };
        try os.memory.writeCode(early, &.{~was[0]});
        defer os.memory.writeCode(early, was[0..1]) catch {};
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        try os.memory.writeCode(late, &.{~was[1]});
        defer os.memory.writeCode(late, was[1..]) catch {};
        var hooked: W.Detour(Sum) = undefined;
        try h.check(h.game.hooks().add(Sum, &sum, .from(detour), &hooked, .{}));

        const text = try mem.Module.main().code();
        var seen: usize = 0;
        for (h.game.claims().at(text.start, text.len)) |c| switch (c.kind) {
            .changed, .changedBefore => {
                try testing.expectEqual(@as(usize, if (c.kind == .changed) late else early), c.start);
                try testing.expectEqual(1, c.size);
                try testing.expectEqual(null, c.plugin.optional());
                seen += 1;
            },
            else => {},
        };
        try testing.expectEqual(2, seen);
    }
};

test {
    _ = tests;
}
