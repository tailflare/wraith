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
    \\    [Maps(Lens.fov, read: toDegrees, write: toRadians)] angle: f64,
    \\    [Maps(Lens.near, when: View.nearCounts)] near: f32,
    \\    nearCounts: bool,
    \\    flags: u8,
    \\    [Maps(Lens.at)] at: Wide,
    \\    [Maps(Lens.open)] fn isOpen() bool;
    \\    [Maps(Lens.open)] fn setOpen(on: bool) void;
    \\}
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
    inline for (.{ "placeOf", "move" }) |name| try locating.give(u.find("Example." ++ name).?, @intFromPtr(&@field(given, name)));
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

const Rain = extern struct { amount: f64 = 0, wetness: skry.Opt(f64) = .none, tilt: f64 = 0 };

/// The game's, whose wetness goes along with its amount.
const Air = extern struct {
    wetness: f32,
    amount: f32,
    tilt: f32,

    fn of(air: *Air, entity: W.EntityId) ?*Air {
        return if (entity != W.game_entity) air else null;
    }

    fn apart(air: *Air, wetness: f32) callconv(.c) skry.Opt(f64) {
        return if (wetness == air.amount) .none else .from(wetness);
    }

    fn with(air: *Air, amount: f32) callconv(.c) f32 {
        if (air.wetness == air.amount) air.wetness = amount;
        return amount;
    }

    fn setWetness(air: *Air, to: skry.Opt(f64)) callconv(.c) void {
        air.wetness = @floatCast(to.get() orelse air.amount);
    }
};

test "an edit stays on till the game takes its own again, and a field can go along with another" {
    var t: Test = undefined;
    try t.initWith(.{
        \\namespace Example;
        \\use Wraith;
        \\[Component(live)] struct Rain { amount: f64, wetness: ?f64, tilt: f64 }
        \\[Maps(Rain)] struct Air {
        \\    [Maps(Rain.wetness, read: apart)] wetness: f32,
        \\    [Maps(Rain.amount, write: with)] amount: f32,
        \\    tilt: f32,
        \\    [Maps(Rain.wetness)] fn setWetness(to: ?f64) void;
        \\}
        \\fn apart(air: *Air, wetness: f32) ?f64;
        \\fn with(air: *Air, amount: f32) f32;
        ,
        example_skry,
    });
    defer t.deinit();
    const p = &t.plugins[0].scene;
    const u = p.checked.?.unit;
    var locating: Locating = .{ .lifetime = null };
    defer locating.deinit();
    inline for (.{ "apart", "with" }) |name| try locating.give(u.find("Example." ++ name).?, @intFromPtr(&@field(Air, name)));
    try locating.give(u.find("Example.Air.setWetness").?, @intFromPtr(&Air.setWetness));
    p.locating = &locating;

    const game: Air = .{ .wetness = 0.25, .amount = 0.25, .tilt = 3 };
    var air = game;
    const rains = t.components(Rain, 0, "Example.Rain");
    const entity = t.all(0).addEntity(.of(.{ .number = 1 }));
    _ = skry.cast(W.Objects(Air), p.objects(t.idOf(0, "Example.Air"))).find(.init(&air, Air.of));
    const map = rains.map(.none);
    try map.apply(W.DrawUi, .after, .none);
    try map.rollback(W.DrawUi, .before, .none);
    try map.add(entity, .{ .held = .pinned });
    _ = t.now(Rain, rains, entity);
    t.tick();
    try testing.expectEqual(Rain{ .amount = 0.25, .tilt = 3 }, rains.raw(entity).?);

    for ([_]struct { Rain, Air }{
        .{ .{ .amount = 0.5, .tilt = 3 }, .{ .wetness = 0.5, .amount = 0.5, .tilt = 3 } },
        .{ .{ .amount = 0.5, .wetness = .from(0.25), .tilt = 4 }, .{ .wetness = 0.25, .amount = 0.5, .tilt = 4 } },
        .{ .{ .amount = 0.25, .wetness = .from(1), .tilt = 3 }, .{ .wetness = 1, .amount = 0.25, .tilt = 3 } },
    }) |x| {
        try put(&t, rains, entity, x[0]);
        for (0..2) |_| {
            t.begin(W.DrawUi);
            try testing.expectEqual(game, air);
            t.end(W.DrawUi);
            try testing.expectEqual(x[1], air);
            t.tick();
            try testing.expectEqual(x[0], rains.raw(entity).?);
        }
    }
    // Off again before what it's written through goes
    t.begin(W.DrawUi);
    try testing.expectEqual(game, air);
}

const Cone = extern struct { angle: f64 = 0, edge: f64 = 0 };

/// The game's, which has to be told as it's changed.
const Lamp = extern struct {
    angle: f32 = 30,
    soft: f32 = 5,

    /// As it was last told.
    told: [2]f32 = .{ 0, 0 },
    times: u32 = 0,

    fn of(lamp: *Lamp, entity: W.EntityId) ?*Lamp {
        return if (entity != W.game_entity) lamp else null;
    }

    fn tell(lamp: *Lamp, _: W.EntityId) callconv(.c) void {
        lamp.told = .{ lamp.angle, lamp.soft };
        lamp.times += 1;
    }
};

test "a type's after is called once all that's changed is written" {
    var t: Test = undefined;
    try t.initWith(.{
        \\namespace Example;
        \\use Wraith;
        \\[Component(live)] struct Cone { angle: f64, edge: f64 }
        \\[Maps(Cone, after: tell)] struct Lit { angle: f32, [Maps(Cone.edge)] soft: f32 }
        \\struct Lamp: Lit { told: [2]f32, times: u32 }
        \\fn tell(lamp: *Lit, entity: EntityId) void;
        ,
        example_skry,
    });
    defer t.deinit();
    const p = &t.plugins[0].scene;
    var locating: Locating = .{ .lifetime = null };
    defer locating.deinit();
    try locating.give(p.checked.?.unit.find("Example.tell").?, @intFromPtr(&Lamp.tell));
    p.locating = &locating;

    var lamp: Lamp = .{};
    const cones = t.components(Cone, 0, "Example.Cone");
    const entity = t.all(0).addEntity(.of(.{ .number = 1 }));
    _ = skry.cast(W.Objects(Lamp), p.objects(t.idOf(0, "Example.Lamp"))).find(.init(&lamp, Lamp.of));
    const map = cones.map(.none);
    try map.apply(W.DrawUi, .before, .none);
    try map.rollback(W.DrawUi, .after, .none);
    try map.add(entity, .{ .held = .pinned });
    _ = t.now(Cone, cones, entity);
    t.tick();
    t.begin(W.DrawUi);
    t.end(W.DrawUi);
    // Nothing's changed
    try testing.expectEqual(0, lamp.times);

    try put(&t, cones, entity, Cone{ .angle = 60, .edge = 10 });
    t.begin(W.DrawUi);
    try testing.expectEqual([2]f32{ 60, 10 }, lamp.told);
    try testing.expectEqual(1, lamp.times);
    t.end(W.DrawUi);
    // As it's put back too
    try testing.expectEqual([2]f32{ 30, 5 }, lamp.told);
    try testing.expectEqual(2, lamp.times);
}

test "an after is only a type's, which has to map something" {
    var t: Test = undefined;
    try t.initWith(.{
        \\namespace Example;
        \\use Wraith;
        \\[Component(live)] struct Cone { angle: f64, edge: f64 }
        \\struct Field { [Maps(Cone.angle, after: told)] angle: f32 }
        \\fn told(of: *Field) void;
        \\[Maps(Cone, after: opened)] opaque Empty {}
        \\fn opened(of: *Empty) void;
        ,
        example_skry,
    });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problems: std.ArrayList([]const u8) = .empty;
    _ = try Mapping.all(arena.allocator(), t.plugins[0].scene.checked.?, &problems);
    try testing.expectEqual(2, problems.items.len);
}

test "a struct's Maps goes by its fields' names, but for those that say" {
    var t: Test = undefined;
    try t.initWith(.{
        \\namespace Example;
        \\use Wraith;
        \\[Component(live)] struct Filter { hue: f64, tintStrength: f64, tint: f64, other: f64, at: Spot }
        \\struct Spot { x: f32, y: f32 }
        \\struct Game { hue: f32, more: f32, tint_strength: f32, tint: f32, tint_color: f32 }
        \\[Maps(Filter)] extend struct Game { [Maps(Filter.tint)] tint_color }
        \\[Maps(Filter.at)] struct Place { y: f32, x: f32, z: f32 }
        ,
        example_skry,
    });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problems: std.ArrayList([]const u8) = .empty;
    const all = try Mapping.all(arena.allocator(), t.plugins[0].scene.checked.?, &problems);
    try testing.expectEqual(0, problems.items.len);
    const wanted = [_]struct { []const u8, []const u32 }{
        .{ "Example.Game.hue", &.{0} },
        .{ "Example.Game.tint_strength", &.{1} },
        .{ "Example.Game.tint_color", &.{2} },
        .{ "Example.Place.y", &.{ 4, 1 } },
        .{ "Example.Place.x", &.{ 4, 0 } },
    };
    try testing.expectEqual(wanted.len, all.len);
    for (wanted) |w| {
        const m = for (all) |x| {
            if (std.mem.eql(u8, x.name, w[0])) break x;
        } else return error.NotMapped;
        try testing.expectEqualSlices(u32, w[1], m.path);
    }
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
        \\[Maps(Lens)] struct Unlike { n: f32 }
        \\[Maps(Lens)] struct Other { open: Plain }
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
    inline for (.{ "Example.View.angle can't be mapped: it isn't like what it maps to", "names Example.Plain, which isn't a component", "has a `read` for other types", "Example.Whole can't be mapped: it is a whole object", "Example.Unlike can't be mapped: it has no field named like one of Example.Lens's", "Example.Other.open can't be mapped: it isn't like" }) |why| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expect(std.mem.find(u8, text, why) != null);
    }
}
