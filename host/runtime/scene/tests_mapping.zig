//! Components read and written through `Maps` on the game's objects.

const std = @import("std");
const testing = std.testing;
const wraith = @import("wraith");
const Locating = @import("../Locating.zig");
const Mapping = @import("Mapping.zig");
const Test = @import("tests.zig").Test;
const W = wraith.Wraith;
const skry = wraith.skry;

const Lens = extern struct { fov: f32 = 60, near: f32 = 0.1, open: bool = false, at: Spot = .{}, gone: f32 = 7 };
const Spot = extern struct { x: f32 = 0, y: f32 = 0 };
const Body = extern struct { at: Spot = .{} };

/// The game's, which wants radians and doubles.
const View = extern struct { angle: f64 = 1, near: f32 = 3, near_counts: bool = false, flags: u8 = 0b101, at: [2]f64 = .{ 1.5, 2.5 } };
const Actor = extern struct { x: f32, y: f32, moves: i32 = 0 };

const example_skry =
    \\namespace Example;
    \\use Wraith;
    \\struct Spot { x: f32, y: f32 }
    \\[Component(live)] struct Lens { fov: f32 = 60, near: f32 = 0.1, open: bool, at: Spot, gone: f32 = 7 }
    \\[Component(live)] struct Body { at: Spot }
    \\struct Wide { X: f64, Y: f64 }
    \\[Maps(Body, read: placeOf, write: move)] opaque Actor {}
    \\fn placeOf(of: *Actor) ?Body;
    \\fn move(of: *Actor, entity: EntityId, to: Body) SceneError!void;
    \\struct View {
    \\    [Maps(Lens.fov, read: degrees, write: radians)] angle: f64,
    \\    [Maps(Lens.near, when: View.nearCounts)] near: f32,
    \\    nearCounts: bool,
    \\    flags: u8,
    \\    [Maps(Lens.at)] at: Wide,
    \\    [Maps(Lens.open)] fn isOpen() bool;
    \\    [Maps(Lens.open)] fn setOpen(on: bool) void;
    \\}
    \\fn degrees(angle: f64) f64;
    \\fn radians(angle: f32) f64;
;

const given = struct {
    fn placeOf(of: *Actor) callconv(.c) skry.Opt(Body) {
        return if (of.moves < 0) .none else .from(Body{ .at = .{ .x = of.x, .y = of.y } });
    }

    fn move(of: *Actor, entity: W.EntityId, to: Body) callconv(.c) W.SceneError {
        if (entity == W.game_entity or to.at.x > 100) return .Invalid;
        of.x = to.at.x;
        of.y = to.at.y;
        of.moves += 1;
        return @fromBackingInt(0);
    }

    fn isOpen(v: *View) callconv(.c) bool {
        return v.flags & 4 != 0;
    }

    fn setOpen(v: *View, on: bool) callconv(.c) void {
        v.flags = if (on) v.flags | 4 else v.flags & ~@as(u8, 4);
    }

    fn degrees(angle: f64) callconv(.c) f64 {
        return std.math.radiansToDegrees(angle);
    }

    fn radians(angle: f32) callconv(.c) f64 {
        return std.math.degreesToRadians(@as(f64, angle));
    }
};

const Found = struct {
    view: View = .{},
    actor: Actor = .{ .x = 8, .y = 9 },
    there: bool = true,

    fn viewOf(f: *Found, entity: W.EntityId) ?*View {
        return if (f.there and entity != W.game_entity) &f.view else null;
    }

    fn actorOf(f: *Found, entity: W.EntityId) ?*Actor {
        return if (entity != W.game_entity) &f.actor else null;
    }
};

test "a component is read from the game's objects by their Maps, and only what differs is written" {
    var t: Test = undefined;
    try t.initWith(.{ example_skry, example_skry });
    defer t.deinit();
    const p = &t.plugins[0].scene;
    const u = p.checked.?.unit;
    var locating: Locating = .{ .lifetime = null };
    defer locating.deinit();
    inline for (.{ "placeOf", "move", "degrees", "radians" }) |name| try locating.give(u.find("Example." ++ name).?, @intFromPtr(&@field(given, name)));
    inline for (.{ "isOpen", "setOpen" }) |name| try locating.give(u.find("Example.View." ++ name).?, @intFromPtr(&@field(given, name)));
    p.locating = &locating;

    var f: Found = .{};
    const lenses = t.components(Lens, 0, "Example.Lens");
    const bodies = t.components(Body, 0, "Example.Body");
    const entity = t.all(0).addEntity(.of(.{ .number = 1 }));
    const views = skry.cast(W.Objects(View), p.objects(t.idOf(0, "Example.View")));
    const actors = skry.cast(W.Objects(Actor), p.objects(t.idOf(0, "Example.Actor")));
    // Nothing finds them yet
    try testing.expectError(error.Failed, lenses.add(entity, .{}));
    const held = views.find(.init(&f, Found.viewOf));
    _ = actors.find(.init(&f, Found.actorOf));
    try lenses.add(entity, .{});
    try bodies.add(entity, .{});

    // What nothing gives is its default
    var lens = lenses.raw(entity).?;
    try testing.expectApproxEqAbs(57.29578, lens.fov, 0.001);
    try testing.expectEqual(0.1, lens.near);
    try testing.expectEqual(true, lens.open);
    try testing.expectEqual(Spot{ .x = 1.5, .y = 2.5 }, lens.at);
    try testing.expectEqual(7, lens.gone);
    f.view.near_counts = true;
    try testing.expectEqual(3, lenses.raw(entity).?.near);
    f.view.near_counts = false;

    // And lacking, once it's been read
    _ = t.now(Lens, lenses, entity);
    t.tick();
    try testing.expectEqual(2.5, t.now(Lens, lenses, entity).?.at.y);
    const infos = try t.view().components(entity);
    for (infos) |x| if (std.mem.eql(u8, x.name.slice(), "Example.Lens")) {
        for (x.values.slice()) |v| try testing.expect(!std.mem.eql(u8, v.name.slice(), "gone") and !std.mem.eql(u8, v.name.slice(), "near"));
        try testing.expect(x.canSet and x.values.len == 4);
    };

    // The rest stays as the game has it, exactly
    f.view.at[1] = 0.1;
    lens = lenses.raw(entity).?;
    lens.at.x = 4;
    lens.open = false;
    lens.near = 5;
    try put(&t, lenses, entity, lens);
    try testing.expectEqual([2]f64{ 4, 0.1 }, f.view.at);
    try testing.expectEqual(1, f.view.angle);
    try testing.expectEqual(0b001, f.view.flags);
    try testing.expectEqual(5, f.view.near);
    try testing.expect(f.view.near_counts);
    lens.fov = 90;
    try put(&t, lenses, entity, lens);
    try testing.expectApproxEqAbs(std.math.pi / 2.0, f.view.angle, 0.0001);

    // Whole ones through their functions
    try testing.expectEqual(Body{ .at = .{ .x = 8, .y = 9 } }, bodies.raw(entity).?);
    try put(&t, bodies, entity, Body{ .at = .{ .x = 1, .y = 9 } });
    try testing.expectEqual(Actor{ .x = 1, .y = 9, .moves = 1 }, f.actor);
    {
        // Said as it's written
        const saved = testing.log_level;
        testing.log_level = .err;
        defer testing.log_level = saved;
        try put(&t, bodies, entity, Body{ .at = .{ .x = 101, .y = 9 } });
        try testing.expect(std.mem.startsWith(u8, t.h.log.at(t.h.log.entries.len - 1).?.message, "can't set Example.Body"));
    }
    try testing.expectEqual(1, f.actor.moves);

    // Gone with its object, and with what finds it
    f.there = false;
    try testing.expectEqual(null, lenses.raw(entity));
    f.there = true;
    try testing.expect(lenses.raw(entity) != null);
    held.drop();
    try testing.expectEqual(null, lenses.raw(entity));
}

/// Sets it, and has the game's written.
fn put(t: *Test, of: anytype, entity: W.EntityId, value: anytype) !void {
    try of.set(entity, value);
    t.tick();
}

test "what's mapped by its fields goes in and out where its plugin says" {
    var t: Test = undefined;
    try t.initWith(.{
        \\namespace Example;
        \\use Wraith;
        \\[Component(live)] struct Lens { fov: f32 = 60, near: f32 = 0.1, open: bool, at: Spot, gone: f32 = 7 }
        \\struct Spot { x: f32, y: f32 }
        \\struct View { [Maps(Lens.near)] near: f32 }
        \\struct Wide: View { extra: f32 }
        ,
        example_skry,
    });
    defer t.deinit();
    const p = &t.plugins[0].scene;
    var locating: Locating = .{ .lifetime = null };
    defer locating.deinit();
    p.locating = &locating;
    var near: f32 = 3;
    const lenses = t.components(Lens, 0, "Example.Lens");
    const entity = t.all(0).addEntity(.of(.{ .number = 1 }));
    _ = skry.cast(W.Objects(f32), p.objects(t.idOf(0, "Example.Wide"))).find(.init(&near, nearOf));
    const drawn = lenses.map(.none);
    try drawn.apply(W.DrawUi, .before, .none);
    try drawn.rollback(W.DrawUi, .after, .none);
    try drawn.add(entity, .{ .held = .onTop });
    try testing.expect(lenses.canSet(entity));
    _ = t.now(Lens, lenses, entity);
    t.tick();

    var lens = lenses.raw(entity).?;
    lens.near = 5;
    try put(&t, lenses, entity, lens);
    try testing.expectEqual(3, near);
    t.begin(W.DrawUi);
    try testing.expectEqual(5, near);
    t.end(W.DrawUi);
    try testing.expectEqual(3, near);
    try testing.expectEqual(5, lenses.raw(entity).?.near);

    // Once, it stays
    try lenses.hold(entity, .once);
    lens.near = 6;
    try lenses.set(entity, lens);
    t.begin(W.DrawUi);
    t.end(W.DrawUi);
    try testing.expectEqual(6, near);
}

fn nearOf(near: *f32, entity: W.EntityId) ?*f32 {
    return if (entity != W.game_entity) near else null;
}

test "a Maps that can't work says why" {
    var t: Test = undefined;
    const wrong =
        \\namespace Example;
        \\use Wraith;
        \\[Component(live)] struct Lens { fov: f32, open: bool }
        \\struct Plain { n: i32 }
        \\struct View { [Maps(Lens.open)] angle: f64, [Maps(Plain.n)] n: i32, [Maps(Lens.fov, read: turned)] on: f32 }
        \\[Maps(Lens)] opaque Whole {}
        \\fn turned(on: bool) f32;
    ;
    // Loading it logs them too
    const saved = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved;
    try t.initWith(.{ wrong, example_skry });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problems: std.ArrayList([]const u8) = .empty;
    try testing.expectEqual(0, (try Mapping.all(arena.allocator(), t.plugins[0].scene.checked.?, &problems)).len);
    const text = try std.mem.join(arena.allocator(), "\n", problems.items);
    inline for (.{ "Example.View.angle can't be mapped: it isn't like what it maps to", "names Example.Plain, which isn't a component", "has a `read` for other types", "Example.Whole can't be mapped: it is a whole object" }) |why| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expect(std.mem.find(u8, text, why) != null);
    }
}
