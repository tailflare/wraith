//! Finds where new things go, like a free spot by the player.

const std = @import("std");
const wraith = @import("wraith");
const parks = @import("../parks.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Space = @import("Space.zig");
const Things = @import("../Things.zig");
const Vec3d = @import("lib_math").Vec3d;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Spots = @This();

thing: Things.Thing,
scene: *Scene,
given: Things.Callback(Given),

pub const Find = @typeInfo(@TypeOf(W.Scene.findsSpots)).@"fn".param_types[1].?;

const Given = struct {
    find: Find,

    pub fn ask(g: Given, search: W.SpotSearch) ?Vec3d {
        return skry.idiom(g.find.table.?.call(g.find.self, search));
    }

    pub fn drop(g: Given) void {
        g.find.drop();
    }
};

/// Takes ownership of `find` on success.
pub fn create(things: *Things, s: *Scene, find: Find) error{ OutOfMemory, Closing }!Skry.Owned {
    const x = try s.a.create(Spots);
    errdefer s.a.destroy(x);
    x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .scene = s, .given = .init(things, .{ .find = find }) };
    errdefer x.given.forget();
    s.lock.lock();
    defer s.lock.unlock();
    try s.spots.ensureUnusedCapacity(s.a, 1);
    try things.add(&x.thing);
    s.spots.insertAssumeCapacity(things.placeIn(s.spots.items), x);
    return .from(x);
}

pub fn drop(x: *Spots) void {
    x.thing.drop();
}

fn end(t: *Things.Thing) void {
    const x = t.as(Spots);
    {
        x.scene.lock.lock();
        defer x.scene.lock.unlock();
        _ = x.scene.spots.orderedRemove(std.mem.findScalar(*Spots, x.scene.spots.items, x).?);
    }
    x.given.end();
}

fn destroy(t: *Things.Thing) void {
    const x = t.as(Spots);
    x.scene.a.destroy(x);
}

/// Like `W.Scene.freeSpot`.
pub fn free(s: *Scene, search: W.SpotSearch) ?Vec3d {
    const by = newest(s) orelse return null;
    defer by.given.leave();
    return by.given.invokeMethod("ask", .{search});
}

/// Level, in the game's axes. Waits for the next update, so it's where the player is now.
pub fn place(p: *PluginScene) W.Transform {
    var asked: Asked = .{ .of = p };
    p.things.tasks.within(W.Update.skry_type, .after, .init(&asked, Asked.run)).check() catch return .{};
    return .{ .position = asked.at };
}

pub fn placeLater(p: *PluginScene) Skry.Promise(W.Transform) {
    return parks.later(p.things.tasks, place, .{p});
}

const Asked = struct {
    of: *PluginScene,
    at: Vec3d = .zero,

    fn run(x: *Asked) void {
        x.at = x.playerNow() orelse return;
        x.at = free(x.of.scene, .{ .near = x.at }) orelse return;
    }

    fn playerNow(x: *Asked) ?Vec3d {
        const s = x.of.scene;
        var arena: std.heap.ArenaAllocator = .init(s.a);
        defer arena.deinit();
        const a = arena.allocator();
        const places = W.Scene.from(x.of).components(W.Transform);
        for (s.having(a, "Wraith.PlayerCharacter") catch return null) |one| {
            const at = places.raw(one) orelse continue;
            return Space.fromWraith(s.worldOf(a, Scene.game), Space.toWraith(s.worldOf(a, one), at)).position;
        }
        return null;
    }
};

/// Call `leave` on its `given` after.
fn newest(s: *Scene) ?*Spots {
    s.lock.lock();
    defer s.lock.unlock();
    var i = s.spots.items.len;
    while (i > 0) {
        i -= 1;
        if (s.spots.items[i].given.enter()) return s.spots.items[i];
    }
    return null;
}

const tests = struct {
    const Test = @import("tests.zig").Test;
    const testing = std.testing;

    const Finder = struct {
        asked: ?Vec3d = null,
        from: ?Vec3d = null,
        to: ?Vec3d = .init(4, 5, 6),

        fn ask(x: *Finder, search: W.SpotSearch) ?Vec3d {
            x.asked = search.near;
            x.from = search.from.get();
            return x.to;
        }
    };

    fn readPlace(at: *const W.Transform, _: W.EntityId, into: *W.Transform) bool {
        into.* = at.*;
        return true;
    }

    fn ask(scene: W.Scene, into: *W.Transform, is_done: *std.atomic.Value(bool)) void {
        into.* = scene.newPlace();
        is_done.store(true, .release);
    }

    /// Ticks until it's answered.
    fn newPlace(t: *Test) !Vec3d {
        var at: W.Transform = .{};
        var is_done: std.atomic.Value(bool) = .init(false);
        const asking = try std.Thread.spawn(.{}, ask, .{ t.all(0), &at, &is_done });
        while (!is_done.load(.acquire)) t.tick();
        asking.join();
        return at.position;
    }

    test "something new goes to a free spot by the player, else where they are, else 0" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        t.tick();
        var finder: Finder = .{};
        const finds = t.all(0).findsSpots(.init(&finder, Finder.ask));
        try testing.expectEqual(Vec3d.zero, try newPlace(&t));
        try testing.expectEqual(null, finder.asked);

        const there: W.Transform = .{ .position = .init(1, 2, 3) };
        const places = t.all(0).components(W.Transform).map(.init(&there, readPlace));
        var body: u8 = 0;
        const player = t.all(0).addEntity(.of(.{ .pointer = &body }));
        try places.add(player, .{});
        try t.all(0).components(W.PlayerCharacter).give(player, .{});
        try testing.expectEqual(Vec3d.init(4, 5, 6), try newPlace(&t));
        try testing.expectEqual(there.position, finder.asked.?);

        try testing.expectEqual(finder.to, t.all(0).freeSpot(.{ .near = .init(7, 8, 9), .from = .from(Vec3d.init(1, 1, 1)) }));
        try testing.expectEqual(Vec3d.init(7, 8, 9), finder.asked.?);
        try testing.expectEqual(Vec3d.init(1, 1, 1), finder.from.?);

        finder.to = null;
        try testing.expectEqual(there.position, try newPlace(&t));
        finds.drop();
        finder.to = .zero;
        try testing.expectEqual(there.position, try newPlace(&t));
    }
};

test {
    _ = tests;
}
