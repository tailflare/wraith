//! Entities made with `Scene.create`: made by a plugin, undone, copied and cleared.

const std = @import("std");
const testing = std.testing;
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Test = @import("tests.zig").Test;
const Vec3d = @import("lib_math").Vec3d;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const source =
    \\namespace Example;
    \\use Wraith;
    \\[Component(state), MadeFrom, Label("Thing")] struct NewThing { file: string = "barrel", size: i32 = 1 }
    \\[Component(state)] struct Note { n: i32 }
    \\[Component(state)] struct Marks { part: ?PartId }
;

const NewThing = extern struct { file: skry.String = .from("barrel"), size: i32 = 1 };
const Note = extern struct { n: i32 = 0 };

const Thing = struct { is_there: bool = false, place: W.Transform = .{}, size: i32 = 0 };

/// A plugin that makes things.
const Shop = struct {
    t: *Test,
    scene: W.Scene,
    places: W.Components(W.Transform),
    from: W.Components(NewThing),
    notes: W.Components(Note),
    maker: Skry.Owned = .none,
    things: [8]Thing = @splat(.{}),

    asked: usize = 0,

    is_loading: bool = false,
    is_away: bool = false,

    /// Adds the entity before `make` returns.
    is_early: bool = false,

    held: W.Held = .once,

    /// Changes size in place.
    changes: bool = false,

    changed: usize = 0,

    fn start(x: *Shop, t: *Test) void {
        x.* = .{ .t = t, .scene = t.all(0), .places = t.components(W.Transform, 0, "Wraith.Transform"), .from = t.components(NewThing, 0, "Example.NewThing"), .notes = t.components(Note, 0, "Example.Note") };
        const map = x.places.map(.init(x, read));
        map.apply(W.Update, .after, .init(x, write)) catch unreachable;
        map.rollback(W.Update, .before, .init(x, write)) catch unreachable;
        x.open();
    }

    fn open(x: *Shop) void {
        x.maker = x.from.maker(W.Update, .before, .init(x, make), .init(x, free), .init(x, describe), if (x.changes) .init(x, change) else .none);
    }

    /// On the phase's thread, as nothing else runs it here.
    fn close(x: *Shop) void {
        x.t.ticking();
        x.maker.drop();
        x.maker = .none;
        x.t.tick();
    }

    fn make(x: *Shop, entity: W.EntityId, from: NewThing, at: W.Transform) W.SceneError.Error!?W.GameHandle {
        x.asked += 1;
        if (x.is_loading) return null;
        if (x.is_away) return error.NotFound;
        if (from.size < 0) return rt.explain(x.t.h.plugins[0].things.tasks.runtime, error.Failed, "{s} is too small", .{from.file.slice()});
        const one = for (&x.things) |*one| {
            if (!one.is_there) break one;
        } else return error.Failed;
        one.* = .{ .is_there = true, .place = at, .size = from.size };
        if (x.is_early) _ = x.scene.addEntity(handleOf(one));
        try x.places.add(entity, .{ .held = x.held });
        return handleOf(one);
    }

    fn free(x: *Shop, handle: W.GameHandle) void {
        const one: *Thing = @ptrCast(@alignCast(handle.get().?.pointer));
        one.is_there = false;
        // Like a hook on it would
        x.scene.removeEntity(handle);
    }

    fn change(x: *Shop, entity: W.EntityId, from: NewThing) bool {
        x.changed += 1;
        if (!std.mem.eql(u8, from.file.slice(), "barrel")) return false;
        x.of(entity).?.size = from.size;
        return true;
    }

    fn describe(x: *Shop, entity: W.EntityId) ?NewThing {
        return .{ .file = .from("found"), .size = (x.of(entity) orelse return null).size };
    }

    fn of(x: *Shop, entity: W.EntityId) ?*Thing {
        return @ptrCast(@alignCast((x.scene.fromId(entity) orelse return null).get().?.pointer));
    }

    fn read(x: *Shop, entity: W.EntityId, into: *W.Transform) bool {
        into.* = (x.of(entity) orelse return false).place;
        return true;
    }

    fn write(x: *Shop, entity: W.EntityId, to: W.Transform) !void {
        (x.of(entity) orelse return error.NotFound).place = to;
    }

    fn count(x: *const Shop) usize {
        var n: usize = 0;
        for (x.things) |one| n += @intFromBool(one.is_there);
        return n;
    }

    fn move(x: *Shop, entity: W.EntityId, by: f64) !void {
        _ = x.places.read(x.t.view(), entity);
        x.t.tick();
        var to = x.places.read(x.t.view(), entity).?.*;
        to.position.x += by;
        try x.places.set(entity, to);
        x.t.tick();
    }

    fn step(x: *Shop, title: []const u8) void {
        x.t.plugins[0].history.step(title);
    }

    fn isDetached(x: *Shop, entity: W.EntityId) bool {
        return std.mem.findScalar(W.EntityId, x.t.view().having(W.Detached), entity) != null;
    }

    fn whyNot(x: *Shop, entity: W.EntityId) ?[]const u8 {
        const c = x.t.components(W.NotMade, 0, "Wraith.NotMade");
        return (c.read(x.t.view(), entity) orelse return null).why.slice();
    }
};

fn handleOf(x: *Thing) W.GameHandle {
    return .of(.{ .pointer = @ptrCast(x) });
}

fn place(x: f64) W.Transform {
    return .{ .position = Vec3d.init(x, 0, 0) };
}

fn create(x: *Shop, from: NewThing, at: W.Transform) !W.EntityId {
    const p = &x.t.plugins[0].scene;
    return skry.idiom(p.create(x.t.idOf(0, "Example.NewThing"), @ptrCast(&from), at));
}

const tests = struct {
    test "a change its maker can put on the object doesn't make it again" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        defer x.close();
        x.close();
        x.changes = true;
        x.open();
        const e = try create(&x, .{ .size = 2 }, .{});
        for (0..2) |_| t.tick();
        const one = x.of(e).?;
        const asked = x.asked;
        try x.from.set(e, .{ .size = 5 });
        for (0..3) |_| t.tick();
        try testing.expect(x.of(e).? == one and one.size == 5);
        try testing.expectEqual(1, x.changed);
        try testing.expectEqual(asked, x.asked);

        try x.from.set(e, .{ .file = .from("crate"), .size = 7 });
        for (0..3) |_| t.tick();
        try testing.expectEqual(2, x.changed);
        try testing.expectEqual(asked + 1, x.asked);
        try testing.expectEqual(7, x.of(e).?.size);
    }

    test "a place beside what's being made is beside where it will be" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        defer x.close();
        x.is_loading = true;
        const e = try create(&x, .{}, place(2));
        t.tick();
        const beside: W.Place = .{ .position = .init(1, 0, 0) };
        try testing.expectEqual(3, x.scene.whereIs(e, beside).?.position.x);
        x.is_loading = false;
        for (0..2) |_| t.tick();
        try x.move(e, 4);

        // Another file, so it's made again
        x.is_loading = true;
        try x.from.set(e, .{ .file = .from("crate") });
        for (0..2) |_| t.tick();
        try testing.expect(x.of(e) == null);
        try testing.expectEqual(7, x.scene.whereIs(e, beside).?.position.x);
        try testing.expectEqual(7, t.view().whereIs(e, beside).?.position.x);
    }

    test "what's created is there at once, and has its object once it's made" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        defer x.close();
        x.is_loading = true;
        const e = try create(&x, .{ .size = 2 }, place(5));
        try testing.expect(t.view().exists(e) and x.isDetached(e));
        try testing.expect(x.scene.fromId(e) == null);
        try testing.expectEqualStrings("Thing", nameOf(&t, e));
        for (0..2) |_| t.tick();
        x.is_loading = false;
        x.is_away = true;
        t.tick();
        try testing.expectEqual(3, x.asked);
        try testing.expect(x.whyNot(e) == null);
        x.is_away = false;
        for (0..3) |_| t.tick();
        try testing.expectEqual(4, x.asked);
        try testing.expect(!x.isDetached(e));
        try testing.expectEqual(5, x.of(e).?.place.position.x);
        try testing.expectEqual(e, x.scene.find(handleOf(x.of(e).?)).?);
        // A hook that sees the object later gets the same entity
        try testing.expectEqual(e, x.scene.addEntity(handleOf(x.of(e).?)));

        // Changing what it's made from remakes it in place, with its edits
        try x.move(e, 3);
        try testing.expectEqual(8, x.of(e).?.place.position.x);
        try x.from.set(e, .{ .size = 7 });
        for (0..2) |_| t.tick();
        try testing.expectEqual(1, x.count());
        try testing.expectEqual(7, x.of(e).?.size);
        try testing.expectEqual(8, x.of(e).?.place.position.x);

        const was = x.of(e).?;
        was.is_there = false;
        x.scene.removeEntity(handleOf(was));
        try testing.expect(t.view().exists(e) and x.isDetached(e));
        for (0..2) |_| t.tick();
        try testing.expectEqual(1, x.count());
        try testing.expectEqual(8, x.of(e).?.place.position.x);
    }

    test "undo and redo of what's created, changed and deleted" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        defer x.close();
        const h = &t.plugins[0].history;
        const e = try create(&x, .{}, place(1));
        x.step("Add");
        t.tick();
        h.undo();
        try testing.expect(!t.view().exists(e));
        t.tick();
        try testing.expectEqual(0, x.count());
        h.redo();
        try testing.expect(t.view().exists(e));
        t.tick();
        try testing.expectEqual(1, x.of(e).?.place.position.x);

        try x.move(e, 4);
        x.step("Move");
        try x.notes.set(e, .{ .n = 6 });
        x.step("Note");
        try x.scene.delete(e);
        x.step("Delete");
        try testing.expect(!t.view().exists(e));
        t.tick();
        try testing.expectEqual(0, x.count());

        for (0..2) |_| {
            h.undo();
            t.tick();
            t.tick();
            try testing.expectEqual(5, x.of(e).?.place.position.x);
            try testing.expectEqual(6, t.now(Note, x.notes, e).?.n);
            h.redo();
            t.tick();
            try testing.expectEqual(0, x.count());
        }
        h.undo();
        h.undo();
        h.undo();
        for (0..2) |_| t.tick();
        try testing.expect(t.now(Note, x.notes, e) == null);
        try testing.expectEqual(1, x.of(e).?.place.position.x);

        // Removing what it's made from deletes it
        try x.from.remove(e);
        try testing.expect(!t.view().exists(e));
        x.step("Delete");
        const other = try create(&x, .{}, .{});
        try x.scene.delete(other);
        x.step("Nothing");
        try testing.expectEqualStrings("Delete", h.undoes().slice());
        t.tick();
        try testing.expectEqual(0, x.count());
    }

    test "what was made goes as a plugin's steps are set aside, and comes back" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        defer x.close();
        const e = try create(&x, .{ .size = 4 }, place(1));
        x.step("Add");
        t.tick();
        try x.move(e, 2);
        x.step("Move");
        t.plugins[0].history.setAside(&.{});
        t.tick();
        try testing.expect(!t.view().exists(e) and x.count() == 0);
        t.plugins[0].history.restore();
        for (0..2) |_| t.tick();
        try testing.expectEqual(4, x.of(e).?.size);
        try testing.expectEqual(3, x.of(e).?.place.position.x);
    }

    test "one that can't be made says why, till what it's made from changes" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        defer x.close();
        const e = try create(&x, .{ .size = -1 }, .{});
        for (0..3) |_| t.tick();
        try testing.expectEqual(1, x.asked);
        try testing.expectEqualStrings("barrel is too small", x.whyNot(e).?);
        try x.from.set(e, .{});
        t.tick();
        try testing.expect(x.whyNot(e) == null and x.count() == 1);

        // Its object has an entity already
        x.is_early = true;
        const early = try create(&x, .{}, .{});
        t.tick();
        try testing.expect(std.mem.startsWith(u8, x.whyNot(early).?, "its object has an entity already"));
        try testing.expectEqual(1, x.count());
        x.is_early = false;

        const own = x.scene.addEntity(handleOf(&x.things[7]));
        try testing.expectError(error.Invalid, x.from.set(own, .{}));
        try testing.expectError(error.Invalid, x.scene.delete(own));
        try testing.expectError(error.Invalid, x.scene.createNamed("Example.Note", .{}));
        try testing.expectError(error.NotFound, x.scene.createNamed("Example.None", .{}));
    }

    test "what's made goes with its maker, and comes back with the next" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        const e = try x.scene.createNamed("Example.NewThing", place(2));
        t.tick();
        try x.move(e, 1);
        x.close();
        try testing.expectEqual(0, x.count());
        try testing.expect(t.view().exists(e) and x.isDetached(e));
        try testing.expect(!canMake(&t));
        x.open();
        defer x.close();
        try testing.expect(canMake(&t));
        for (0..2) |_| t.tick();
        try testing.expectEqual(3, x.of(e).?.place.position.x);
    }

    fn nameOf(t: *Test, entity: W.EntityId) []const u8 {
        return for (t.view().entities()) |*one| {
            if (one.entity == entity) break one.name.slice();
        } else "";
    }

    fn canMake(t: *Test) bool {
        return for (t.view().types()) |x| {
            if (std.mem.eql(u8, x.name.slice(), "Example.NewThing")) break x.canMake;
        } else false;
    }

    test "copies have the state and edits of what they're of" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        defer x.close();
        const e = try create(&x, .{ .size = 3 }, place(1));
        t.tick();
        try x.move(e, 4);
        try x.notes.set(e, .{ .n = 6 });
        x.step("Set up");
        const copy = try x.scene.duplicate(e, place(20));
        x.step("Duplicate");
        for (0..2) |_| t.tick();
        try testing.expectEqual(3, x.of(copy).?.size);
        try testing.expectEqual(20, x.of(copy).?.place.position.x);
        try testing.expectEqual(6, t.now(Note, x.notes, copy).?.n);
        t.plugins[0].history.undo();
        t.tick();
        try testing.expect(!t.view().exists(copy) and x.count() == 1);

        // One of the game's own, described by its maker
        x.things[7] = .{ .is_there = true, .size = 9 };
        const own = x.scene.addEntity(handleOf(&x.things[7]));
        t.ticking();
        const like = try x.scene.duplicate(own, place(1));
        t.tick();
        t.tick();
        try testing.expectEqual(9, x.of(like).?.size);
        try testing.expectEqualStrings("found", x.from.read(t.view(), like).?.file.slice());
    }

    test "clearing takes out what was made, what was edited and the history" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: Shop = undefined;
        x.start(&t);
        defer x.close();
        const h = &t.plugins[0].history;
        x.things[7] = .{ .is_there = true, .place = place(1) };
        const own = x.scene.addEntity(handleOf(&x.things[7]));
        try x.places.add(own, .{ .held = .onTop });
        try x.move(own, 5);
        x.step("Move");
        try x.notes.set(own, .{ .n = 1 });
        x.step("Note");
        const e = try create(&x, .{}, .{});
        x.step("Add");
        const gone = try create(&x, .{}, .{});
        x.step("Add");
        t.tick();
        h.undo();
        x.scene.clear();
        try testing.expect(!t.view().exists(e) and !t.view().exists(gone));
        try testing.expectEqual(0, h.steps().len);
        for (0..2) |_| t.tick();
        try testing.expectEqual(1, x.count());
        try testing.expectEqual(1, x.things[7].place.position.x);
        try testing.expect(t.now(Note, x.notes, own) == null);
        try testing.expectEqual(0, t.scene.created.count());
    }
};

test {
    _ = tests;
}
