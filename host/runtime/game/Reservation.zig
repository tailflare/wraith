//! `Wraith.Reservation`: the places a plugin's about to write, with its buffers and jumps, till it's dropped.

const std = @import("std");
const asm_ = @import("host_asm");
const os = @import("lib_os");
const mem = @import("host_mem");
const wraith = @import("wraith");
const Answers = @import("Answers.zig");
const Game = @import("Game.zig");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const claims = mem.claims;

const Reservation = @This();
const Error = error{ OutOfReach, Failed };

game: *Game,

/// Guards `relays`.
lock: os.sync.Mutex = .{},

places: std.ArrayList(*claims.Claim) = .empty,
memory: std.ArrayList(Game.Held) = .empty,
relays: std.ArrayList(Relay) = .empty,

/// In the game's `reservations`.
node: std.DoublyLinkedList.Node = .{},

const Relay = struct { to: usize, place: mem.Placement };

pub const Failure = struct {
    /// The place or buffer that failed.
    index: usize = 0,
};

/// Claims `places`, then finds room for `wanted`, which goes nowhere that's claimed.
pub fn create(g: *Game, places: []const W.ReservedPlace, wanted: []const W.ReservedBuffer, failure: *Failure) !*Reservation {
    const r = try g.a.create(Reservation);
    r.* = .{ .game = g };
    errdefer r.free();
    try r.places.ensureTotalCapacity(g.a, places.len);
    try r.memory.ensureTotalCapacity(g.a, wanted.len);
    for (places, 0..) |p, i| {
        failure.index = i;
        r.places.appendAssumeCapacity(try claims.add(.reserved, p.address, p.size, g.by().who()));
    }
    for (wanted, 0..) |b, i| {
        failure.index = i;
        r.memory.appendAssumeCapacity(try Game.Held.make(g.by().who().plugin, b.size, b.near));
    }
    g.lock.lock();
    defer g.lock.unlock();
    g.reservations.append(&r.node);
    return r;
}

pub fn of(n: *std.DoublyLinkedList.Node) *Reservation {
    return @fieldParentPtr("node", n);
}

pub fn buffers(r: *Reservation) skry.ConstSlice(usize) {
    const a = Answers.fresh() catch return .empty;
    const out = a.alloc(usize, r.memory.items.len) catch return .empty;
    for (out, r.memory.items) |*at, m| at.* = m.start();
    return .from(out);
}

pub fn relay(r: *Reservation, from: usize, to: usize) skry.Result(W.CodeError, usize) {
    return .from(r.relayed(from, to) catch |err| switch (err) {
        error.OutOfReach => rt.explain(r.game.runtime, @as(Error, error.OutOfReach), "no room near 0x{x} for a jump to 0x{x}", .{ from, to }),
        else => rt.explain(r.game.runtime, @as(Error, error.Failed), "can't write a jump near 0x{x}: {t}", .{ from, err }),
    });
}

fn relayed(r: *Reservation, from: usize, to: usize) !usize {
    if (isNear(from, to)) return to;
    r.lock.lock();
    defer r.lock.unlock();
    for (r.relays.items) |x| if (x.to == to and isNear(from, x.place.relay)) return x.place.relay;
    try r.relays.ensureUnusedCapacity(r.game.a, 1);
    const place = try mem.Placement.placeRelay(from, to, r.game.owner.id);
    r.relays.appendAssumeCapacity(.{ .to = to, .place = place });
    return place.relay;
}

fn isNear(a: usize, b: usize) bool {
    return @max(a, b) - @min(a, b) < asm_.near_range;
}

pub fn drop(r: *Reservation) void {
    {
        r.game.lock.lock();
        defer r.game.lock.unlock();
        r.game.reservations.remove(&r.node);
    }
    r.free();
}

/// Off the list.
pub fn free(r: *Reservation) void {
    const a = r.game.a;
    for (r.relays.items) |*x| x.place.free();
    for (r.memory.items) |m| m.free();
    for (r.places.items) |c| claims.drop(c);
    r.relays.deinit(a);
    r.memory.deinit(a);
    r.places.deinit(a);
    a.destroy(r);
}

const tests = struct {
    const testing = std.testing;

    test "places are claimed before buffers and jumps are found room, and all go together" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const c = h.game.code();
        const page = try os.memory.allocAny(64);
        defer os.memory.free(page);
        const at = @intFromPtr(page.ptr);
        const r = try h.get(c.reserve(&.{.{ .address = at, .size = 5 }}, &.{ .{ .size = 100 }, .{ .size = 100, .near = @intFromPtr(&Game.Harness.init) } }));
        const claimed = h.game.claims().at(at + 4, 1);
        try testing.expectEqual(1, claimed.len);
        try testing.expectEqual(.reserved, claimed[0].kind);
        try testing.expectEqualStrings(h.game.owner.id, claimed[0].plugin.slice());

        var starts: [2]usize = undefined;
        @memcpy(&starts, r.buffers());
        for (starts) |start| {
            try testing.expect(std.mem.allEqual(u8, @as([*]const u8, @ptrFromInt(start))[0..100], 0));
            var found = false;
            for (h.game.claims().at(start, 1)) |x| found = found or x.kind == .memory;
            try testing.expect(found);
        }

        // Its own plugin writes there, and nobody else
        (try h.get(c.patchBytes(@ptrFromInt(at), &.{ 1, 2, 3, 4, 5 }, .{}))).drop();
        try testing.expect(claims.refuses(.patch, at, 5, .of("example.other")));
        const other = try claims.add(.reserved, at + 32, 4, .of("example.other"));
        try testing.expectError(error.AlreadyPatched, c.reserve(&.{ .{ .address = at + 16, .size = 4 }, .{ .address = at + 32, .size = 4 } }, &.{}));
        claims.drop(other);
        try testing.expect(claims.isFree(at + 16, 20));

        r.drop();
        try testing.expect(claims.isFree(at, 64));
        try testing.expectEqual(0, h.game.claims().at(starts[0], 1).len);
    }

    test "a jump to somewhere far is claimed, shared, and goes with its reservation" {
        if (@sizeOf(usize) != 8) return error.SkipZigTest;
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const from = @intFromPtr(&Game.Harness.init);
        // Apart from the exe on every run
        const to = try os.memory.allocAny(64);
        defer os.memory.free(to);
        // mov eax, 43 then ret
        @memcpy(to[0..6], &[_]u8{ 0xB8, 43, 0, 0, 0, 0xC3 });
        if (isNear(from, @intFromPtr(to.ptr))) return error.SkipZigTest;
        const r = try h.get(h.game.code().reserve(&.{}, &.{}));
        try testing.expectEqual(from + 64, try h.get(r.relay(from, from + 64)));
        const through = try h.get(r.relay(from, @intFromPtr(to.ptr)));
        try testing.expect(isNear(from, through));
        try testing.expectEqual(43, @as(*const fn () callconv(.c) u32, @ptrFromInt(through))());
        try testing.expectEqual(through, try h.get(r.relay(from + 8, @intFromPtr(to.ptr))));
        try testing.expectEqual(.relay, h.game.claims().at(through, 1)[0].kind);
        r.drop();
        try testing.expectEqual(0, h.game.claims().at(through, 1).len);
    }
};

test {
    _ = tests;
}
