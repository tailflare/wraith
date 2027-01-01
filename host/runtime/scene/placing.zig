//! Finds and moves each `Place` in an entity's components. Found by type, so plugins add nothing.

const std = @import("std");
const dyn = @import("skry_dyn");
const os = @import("lib_os");
const wraith = @import("wraith");
const Component = @import("Component.zig");
const Field = @import("../settings/Field.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Space = @import("Space.zig");
const Stored = @import("Stored.zig");
const Values = @import("../drawers/Values.zig");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;
const Unit = @import("skry_lang").Unit;

/// A `Place` in a component.
const Found = struct {
    part: W.PartId,
    component: *const Component,

    /// For `Values.walk`.
    path: []const u32,

    field: []const u8,
    label: []const u8,

    /// The bone its list item is for.
    of: ?W.PartId,

    place: W.Place,

    /// In the component's own unit.
    type: Stored.Type,
};

/// A component's value, with a reference.
const Held = struct { component: *const Component, value: *Stored };

/// Call with the scene's lock held.
fn valuesOf(s: *Scene, a: Allocator, entity: W.EntityId) error{OutOfMemory}![]const Held {
    var out: std.ArrayList(Held) = .empty;
    errdefer for (out.items) |x| x.value.unref();
    for (s.kinds.values()) |k| {
        const c = k.newest() orelse continue;
        if (!c.names_places or c.kind == .live) continue;
        // An edit changes the set value, not the driven one
        const value = k.wasSet(entity) orelse k.values.get(entity) orelse continue;
        try out.append(a, .{ .component = c, .value = value });
        value.ref();
    }
    return out.items;
}

/// All in `a`. Drops the references.
fn search(a: Allocator, entity: W.EntityId, values: []const Held) error{OutOfMemory}![]const Found {
    defer for (values) |x| x.value.unref();
    var out: std.ArrayList(Found) = .empty;
    for (values) |held| {
        const value = try held.value.as(a, held.component) orelse continue;
        var x: Search = .{ .a = a, .entity = entity, .component = held.component, .out = &out };
        x.search(value, null) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    return out.items;
}

/// All in `a`. Doesn't hold the scene's lock while searching, as values can be large.
fn in(s: *Scene, a: Allocator, entity: W.EntityId) error{OutOfMemory}![]const Found {
    // Components stay declared while this is held
    s.declared_lock.lockShared();
    defer s.declared_lock.unlockShared();
    const values = blk: {
        s.lock.lock();
        defer s.lock.unlock();
        break :blk try valuesOf(s, a, entity);
    };
    return search(a, entity, values);
}

/// The path to a value. Only made into text for a `Place`.
const Way = struct {
    before: ?*const Way,
    to: union(enum) { item: usize, field: struct { unit: *const Unit, is: *const Unit.Field } },

    /// Like `chains[0].target`.
    fn field(w: *const Way, a: Allocator) error{OutOfMemory}![]const u8 {
        const before = if (w.before) |x| try x.field(a) else "";
        return switch (w.to) {
            .item => |i| std.fmt.allocPrint(a, "{s}[{d}]", .{ before, i }),
            .field => |f| if (before.len == 0) f.is.name else std.fmt.allocPrint(a, "{s}.{s}", .{ before, f.is.name }),
        };
    }

    fn label(w: *const Way, a: Allocator) error{OutOfMemory}![]const u8 {
        return switch (w.to) {
            .item => |i| std.fmt.allocPrint(a, "{s} {d}", .{ if (w.before) |x| try x.label(a) else "", i + 1 }),
            .field => |f| Field.labelOf(a, f.unit, f.is.attributes, f.is.name),
        };
    }
};

const Search = struct {
    a: Allocator,
    entity: W.EntityId,
    component: *const Component,
    path: std.ArrayList(u32) = .empty,
    out: *std.ArrayList(Found),
    of: ?W.PartId = null,

    fn search(x: *Search, value: dyn.Value, way: ?*const Way) (Allocator.Error || dyn.Value.Error)!void {
        if (Field.isPlace(value.unit, value.type)) {
            if (value.size() != @sizeOf(W.Place)) return;
            return x.out.append(x.a, .{
                .part = x.partOf(),
                .component = x.component,
                .path = try x.a.dupe(u32, x.path.items),
                .field = if (way) |w| try w.field(x.a) else "",
                .label = if (way) |w| try w.label(x.a) else "",
                .of = x.of,
                .place = @as(*const W.Place, @ptrCast(@alignCast(value.ptr))).*,
                .type = .of(value),
            });
        }
        switch (value.kind()) {
            .optional => if (try value.some()) |one| try x.step(0, one, way),
            .slice, .array => for (0..@intCast(try value.len())) |i| {
                const one = try value.element(i);
                if (i == 0 and !Component.reachesPlace(one.unit, one.type)) break;
                const was = x.of;
                defer x.of = was;
                x.of = partIn(one) orelse was;
                try x.step(@intCast(i), one, &.{ .before = way, .to = .{ .item = i } });
            },
            .@"struct" => for (try value.fields(), 0..) |*f, i| {
                if (!f.only.contains(value.variant) or f.type == null) continue;
                try x.step(@intCast(i), try value.field(@intCast(i)), &.{ .before = way, .to = .{ .field = .{ .unit = value.unit, .is = f } } });
            },
            .any => if (try value.held()) |one| try x.step(Values.heldStep(one), one, way),
            else => {},
        }
    }

    /// The part a struct starts with, which it's for.
    fn partIn(value: dyn.Value) ?W.PartId {
        if (value.kind() != .@"struct") return null;
        const first = value.field(0) catch return null;
        return if (Field.isPart(first.unit, first.type)) @as(*const W.PartId, @ptrCast(@alignCast(first.ptr))).* else null;
    }

    fn step(x: *Search, i: u32, value: dyn.Value, way: ?*const Way) (Allocator.Error || dyn.Value.Error)!void {
        try x.path.append(x.a, i);
        defer _ = x.path.pop();
        return x.search(value, way);
    }

    /// A hash, so undo brings the same id back.
    fn partOf(x: *const Search) W.PartId {
        var h: std.hash.Wyhash = .init(@backingInt(x.entity));
        h.update(x.component.name);
        h.update(std.mem.sliceAsBytes(x.path.items));
        return @fromBackingInt(@max(h.final(), 1));
    }
};

/// The component `part` is a `Place` in, if it's `entity`'s. Call with the lock held.
pub fn componentOf(s: *Scene, entity: W.EntityId, part: W.PartId) ?[]const u8 {
    const room = s.scratch.take() catch return null;
    defer s.scratch.give(room);
    const a = room.arena.allocator();
    return (find(search(a, entity, valuesOf(s, a, entity) catch return null) catch return null, part) orelse return null).component.name;
}

fn find(all: []const Found, part: W.PartId) ?*const Found {
    return for (all) |*x| {
        if (x.part == part) break x;
    } else null;
}

/// Like `SceneView.places`, in `a`. `lock` is for `a`. Don't hold it while reading `v`.
pub fn listed(p: *PluginScene, v: W.SceneView, a: Allocator, lock: *os.sync.Mutex, entity: W.EntityId) error{OutOfMemory}![]const W.PlaceInfo {
    var out: std.ArrayList(W.PlaceInfo) = .empty;
    const all = blk: {
        lock.lock();
        defer lock.unlock();
        const all = try in(p.scene, a, entity);
        try out.ensureTotalCapacityPrecise(a, all.len);
        break :blk all;
    };
    for (all) |*x| out.appendAssumeCapacity(.{
        .part = x.part,
        .component = .from(x.component.name),
        .field = .from(x.field),
        .label = .from(try labelOf(p, v, a, entity, x)),
        .place = x.place,
        .at = beside(baseOfFound(p, v, entity, x) orelse continue, x.place),
    });
    return out.items;
}

/// Like "Left hand's target" for a bone's.
fn labelOf(p: *PluginScene, v: W.SceneView, a: Allocator, entity: W.EntityId, x: *const Found) error{OutOfMemory}![]const u8 {
    const part = x.of orelse return x.label;
    const skeleton = W.Scene.from(p).components(W.Skeleton).read(v, entity) orelse return x.label;
    const bone = for (skeleton.bones.slice()) |*b| {
        if (b.id == part) break b.name.slice();
    } else return x.label;
    const name = try p.things.display.aliases.find(a, "Wraith.BoneNames", bone) orelse bone;
    const label = try a.dupe(u8, x.label);
    if (label.len > 0) label[0] = std.ascii.toLower(label[0]);
    return std.fmt.allocPrint(a, "{s}'s {s}", .{ name, label });
}

/// Like `SceneView.havingPlaces`, in `a`.
pub fn having(s: *Scene, a: Allocator) error{OutOfMemory}![]const W.EntityId {
    var out: std.hash_map.Auto(W.EntityId, void) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    for (s.kinds.values()) |k| {
        const c = k.newest() orelse continue;
        if (!c.names_places or c.kind == .live) continue;
        for (try k.values.those(a)) |entity| try out.put(a, entity, {});
    }
    const all = try a.alloc(W.EntityId, out.count());
    var it = out.keyIterator();
    for (all) |*one| one.* = it.next().?.*;
    return all;
}

/// Like `SceneView.whereIs`.
pub fn whereIs(p: *PluginScene, v: W.SceneView, entity: W.EntityId, place: W.Place) ?W.Transform {
    return beside(baseOf(p, v, entity, place) orelse return null, place);
}

/// Like `Scene.whereIs`. Temporary memory comes from `a`.
pub fn whereNow(s: *Scene, a: Allocator, entity: W.EntityId, place: W.Place) error{OutOfMemory}!?W.Transform {
    const on = place.on.get() orelse entity;
    const base: W.Transform = if (place.part.get()) |part| bone: {
        const m = try s.boneNow(a, on, part) orelse return null;
        break :bone .{ .position = m.getTranslation(), .rotation = m.rotation() };
    } else if (on == W.game_entity) .{} else try s.transformNow(a, on) orelse waitingAt(s, on) orelse return null;
    if (on == entity) return beside(base, place);
    const from = s.worldOf(a, on);
    const into = s.worldOf(a, entity);
    return beside(if (std.meta.eql(from, into)) base else Space.fromWraith(into, Space.toWraith(from, base)), place);
}

/// What `place` is beside, in `entity`'s world.
fn baseOf(p: *PluginScene, v: W.SceneView, entity: W.EntityId, place: W.Place) ?W.Transform {
    const on = place.on.get() orelse entity;
    const scene: W.Scene = .from(p);
    const at: W.Transform = if (place.part.get()) |id| bone: {
        const skeleton = scene.components(W.Skeleton).read(v, on) orelse return null;
        const i = for (skeleton.bones.slice(), 0..) |*b, i| {
            if (b.id == id) break i;
        } else return null;
        const bones = (scene.components(W.Pose).read(v, on) orelse return null).bones.items();
        if (i >= bones.len) return null;
        break :bone .{ .position = bones[i].getTranslation(), .rotation = bones[i].rotation() };
    } else if (on == W.game_entity) .{} else if (scene.components(W.Transform).read(v, on)) |x| x.* else waitingAt(p.scene, on) orelse return null;
    if (on == entity or std.meta.eql(v.worldOf(on), v.worldOf(entity))) return at;
    return v.fromWraith(entity, v.toWraith(on, at));
}

/// A chain's places are beside its bones as they were before it.
fn baseOfFound(p: *PluginScene, v: W.SceneView, entity: W.EntityId, x: *const Found) ?W.Transform {
    if (x.of) |tip| if (x.place.part.get()) |bone| if ((x.place.on.get() orelse entity) == entity and std.mem.eql(u8, x.component.name, W.SkeletonOverride.skry_type.name.slice())) {
        if (p.scene.beforeIk(entity, tip, bone)) |m| return .{ .position = m.getTranslation(), .rotation = m.rotation() };
    }
    return baseOf(p, v, entity, x.place);
}

/// Where a created entity will be, so dragging continues while it's made again.
fn waitingAt(s: *Scene, entity: W.EntityId) ?W.Transform {
    const room = s.scratch.take() catch return null;
    defer s.scratch.give(room);
    s.lock.lock();
    defer s.lock.unlock();
    const created = s.created.getPtr(entity) orelse return null;
    const edit = s.transforms.edits.get(entity) orelse return created.at;
    const value = (edit.to.as(room.arena.allocator(), s.transform_type) catch return null) orelse return null;
    return @as(*const W.Transform, @ptrCast(@alignCast(value.ptr))).*;
}

/// Where `place` is, with what it's beside at `base`.
pub fn beside(base: W.Transform, place: W.Place) W.Transform {
    const turn = base.rotation.normalize();
    return .{ .position = base.position.add(turn.rotate(place.position)), .rotation = place.rotation.mul(turn).normalize() };
}

/// Moves `place` to `at`, still beside the same thing.
fn to(base: W.Transform, place: W.Place, at: W.Transform) W.Place {
    const back = base.rotation.normalize().conjugate();
    var out = place;
    out.position = back.rotate(at.position.sub(base.position));
    out.rotation = at.rotation.mul(back).normalize();
    return out;
}

/// Like `Scene.movePlace`.
pub fn move(p: *PluginScene, entity: W.EntityId, part: W.PartId, at: W.Transform) Scene.Error!void {
    const s = p.scene;
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    const a = room.arena.allocator();
    const x = find(try in(s, a, entity), part) orelse return error.NotFound;
    const v = p.view();
    if (v.table == null) return error.OutOfMemory;
    defer v.drop();
    const c = x.component;
    var moved = to(baseOfFound(p, v, entity, x) orelse return error.NotFound, x.place, at);
    const edit: Values.Edit = .{
        .label = x.label,
        .of = .{ .unit = c.unit, .type = c.type, .variant = c.variant },
        .path = x.path,
        .to = .{ .value = .at(x.type.unit, x.type.variant, x.type.type, &moved) },
    };
    return s.alter(&.{entity}, c.name, &edit, &p.history.pending);
}

const tests = struct {
    const Test = @import("tests.zig").Test;
    const Quatd = @import("lib_math").Quatd;
    const Vec3d = @import("lib_math").Vec3d;
    const skry = wraith.skry;
    const testing = std.testing;

    const source =
        \\namespace Example;
        \\use Wraith;
        \\[Component(state)] struct Beam { from: Place, [Label("Target")] to: ?Place, stops: []const Place }
    ;

    const Beam = extern struct { from: W.Place = .{}, to: skry.Opt(W.Place) = .none, stops: skry.ConstSlice(W.Place) = .empty };

    /// Two things, by entity, and a bone of the second.
    const World = struct {
        at: [2]W.Transform = .{ .{ .position = .init(10, 0, 0) }, .{ .position = .init(0, 0, 5) } },
        things: [2]W.EntityId = undefined,
        bone: W.PartId = undefined,

        fn readPlace(x: *World, entity: W.EntityId, into: *W.Transform) bool {
            into.* = x.at[std.mem.findScalar(W.EntityId, &x.things, entity) orelse return false];
            return true;
        }
    };

    fn expectAt(at: Vec3d, place: ?W.Transform) !void {
        try testing.expect((place orelse return error.Nowhere).position.approxEql(at, 1e-9));
    }

    test "a component's places are found, follow what they're beside, and are moved and undone" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        var x: World = .{};
        const scene = t.all(0);
        const transforms = scene.components(W.Transform).map(.init(&x, World.readPlace));
        var bodies: [2]u8 = undefined;
        for (&x.things, &bodies) |*e, *body| {
            e.* = scene.addEntity(.of(.{ .pointer = body }));
            try transforms.add(e.*, .{});
        }
        const mine = x.things[0];
        const other = x.things[1];
        const beams = t.components(Beam, 0, "Example.Beam");
        try testing.expectEqual(0, t.view().places(mine).len);
        try testing.expectEqual(0, t.view().havingPlaces().len);

        // Turned a quarter, so its own X is the world's -Z
        x.at[0].rotation = .fromAxisAngle(.init(0, 1, 0), std.math.pi / 2.0);
        const stops = [_]W.Place{ .{}, .{ .on = .from(other), .position = .init(0, 1, 0) } };
        try beams.set(mine, .{ .from = .{ .position = .init(2, 0, 0) }, .stops = .from(&stops) });
        // Live values are only read once something asks
        for (0..3) |_| {
            _ = t.view().places(mine);
            t.tick();
        }
        try testing.expectEqualSlices(W.EntityId, &.{mine}, t.view().havingPlaces());
        const first = t.view().places(mine);
        try testing.expectEqual(3, first.len);
        try testing.expectEqualStrings("Example.Beam", first[0].component.slice());
        try testing.expectEqualStrings("from", first[0].field.slice());
        try testing.expectEqualStrings("From", first[0].label.slice());
        try testing.expectEqualStrings("stops[1]", first[2].field.slice());
        try expectAt(Vec3d.init(10, 0, 0).add(x.at[0].rotation.rotate(.init(2, 0, 0))), first[0].at);
        try expectAt(.init(0, 1, 5), first[2].at);
        const from_part = first[0].part;
        const stop = first[2].part;
        t.plugins[0].history.step("Set");

        // Can be picked while it's there
        const selection = scene.selection();
        selection.set(@as([]const W.Pick, &.{ .{ .entity = mine, .part = .from(stop) }, .{ .entity = other, .part = .from(stop) } }));
        try testing.expectEqual(1, selection.all().len);

        try scene.movePlace(mine, from_part, .{ .position = .init(1, 2, 3) });
        try scene.movePlace(mine, stop, .{ .position = .init(7, 7, 7) });
        t.plugins[0].history.step("Move");
        t.tick();
        const moved = t.view().places(mine);
        try testing.expectEqual(from_part, moved[0].part);
        try expectAt(.init(1, 2, 3), moved[0].at);
        try testing.expect(moved[0].at.rotation.approxEql(Quatd.identity, 1e-9));
        try expectAt(.init(7, 7, 7), moved[2].at);
        try testing.expectEqual(other, moved[2].place.on.get().?);

        x.at[1].position = .init(0, 0, 6);
        try expectAt(.init(7, 7, 8), scene.whereIs(mine, moved[2].place));

        t.plugins[0].history.undo();
        t.tick();
        try expectAt(.init(0, 1, 6), t.view().places(mine)[2].at);

        try beams.set(mine, .{ .to = .from(W.Place{}) });
        try testing.expectEqual(2, t.view().places(mine).len);
        try testing.expectEqualStrings("Target", t.view().places(mine)[1].label.slice());
        try testing.expectEqual(0, selection.all().len);
        try testing.expectError(error.NotFound, scene.movePlace(mine, stop, .{}));
    }

    /// One bone, at `at`.
    const Body = struct {
        bones: [1]W.Bone = undefined,
        at: Vec3d = .init(1, 2, 3),

        fn readBones(b: *Body, _: W.EntityId, into: *W.Skeleton) bool {
            into.bones = .from(&b.bones);
            return true;
        }

        fn readPose(b: *Body, _: W.EntityId, into: *W.Pose) bool {
            if (!into.bones.resize(1)) return false;
            into.bones.items()[0] = .translation(b.at);
            return true;
        }
    };

    test "a place on a bone is where it's posed" {
        var t: Test = undefined;
        try t.initWith(.{ source, source });
        defer t.deinit();
        const scene = t.all(0);
        const skeletons = scene.components(W.Skeleton);
        const poses = scene.components(W.Pose);
        var b: Body = .{};
        const e = scene.addEntity(.of(.{ .pointer = &b }));
        const hand = skeletons.addPart(e, .of(.{ .number = 1 }));
        b.bones[0] = .{ .id = hand, .name = .from("hand"), .parent = .none };
        try skeletons.map(.init(&b, Body.readBones)).add(e, .{});
        try poses.map(.init(&b, Body.readPose)).add(e, .{});
        for (0..3) |_| {
            _ = skeletons.read(t.view(), e);
            _ = poses.read(t.view(), e);
            t.tick();
        }
        const place: W.Place = .{ .part = .from(hand), .position = .init(0, 1, 0) };
        try expectAt(.init(1, 3, 3), t.view().whereIs(e, place));
        b.at.x = 9;
        try expectAt(.init(9, 3, 3), scene.whereIs(e, place));
        try testing.expectEqual(null, scene.whereIs(e, .{ .part = .from(@as(W.PartId, @fromBackingInt(5))) }));
    }
};

test {
    _ = tests;
}
