//! The gizmo at the middle of Studio's selection. Bones are moved on top of the game's animation, or their IK target is. Anything else has its `Transform` set.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Marks = @import("Marks.zig");
const pose = @import("pose.zig");
const Camera = @import("Camera.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Mat4d = math.Mat4d;
const Quatd = math.Quatd;

const Handles = @This();

const io = @import("shared_builtin").io;

/// What its axes are lined up with.
pub const Align = enum(u8) {
    world,

    /// The axes of the last selected one.
    local,

    /// The parent's axes, or the world's if their parents are turned differently.
    parent,
};

a: std.mem.Allocator,
api: W.Api,
marks: *const Marks,
gizmo: W.Gizmo = .none,

mode: atomic.Value(W.GizmoMode) = .init(.rotate),
alignment: atomic.Value(Align) = .init(.local),

/// They all turn and scale about the middle of them, not each in its place.
around: atomic.Value(bool) = .init(false),

/// It snaps without Ctrl.
snaps: atomic.Value(bool) = .init(false),

/// It's on the selection, not only on the orbit point.
up: atomic.Value(bool) = .init(false),

/// Guards `items` and `grips`, as dragging happens on another thread than Studio's.
lock: std.Io.Mutex = .init,

/// What it moves, in the gizmo's order, and the bones of those that have any.
items: std.ArrayList(Item) = .empty,

grips: std.ArrayList(Grip) = .empty,

/// It's on the orbit point. Guarded by `lock`.
is_orbit: bool = false,

// Studio's thread's

arena: std.heap.ArenaAllocator,
places: std.ArrayList(W.Transform) = .empty,

/// The last one it was given.
told: W.GizmoOptions = .{},

const Item = struct {
    entity: W.EntityId,
    first: u32,
    count: u32,

    /// It's the target of this, which is in `base`.
    chain: ?W.IkChain = null,

    base: Mat4d = .identity,

    /// Its pole instead.
    is_pole: bool = false,

    /// The chain with its target at `at`, turned only if it has a turn.
    fn aimed(x: *const Item, at: W.Transform) ?W.IkChain {
        var c = x.chain.?;
        const to = (x.base.inverse() orelse return null).transformPoint(at.position);
        if (x.is_pole) {
            c.pole = .from(to);
            return c;
        }
        c.target = to;
        if (c.rotation.get() != null) c.rotation = .from(at.rotation.mul(x.base.rotation().conjugate()).normalize());
        return c;
    }
};

/// How the gizmo holds a bone, for when it's released.
const Grip = struct {
    /// Where it'd be without its own edit.
    under: Mat4d,

    /// From where the gizmo was to where it is.
    rest: Mat4d,

    edit: W.BoneOverride,

    /// At `world`, held from `start`. Null for what can't be undone, like one with no size.
    fn of(world: Mat4d, edit: W.BoneOverride, start: W.Transform) ?Grip {
        return .{
            .under = (pose.matrixOf(&edit).inverse() orelse return null).mul(world),
            .rest = world.mul(pose.placed(start).inverse() orelse return null),
            .edit = edit,
        };
    }

    /// The new edit for a gizmo at `at`. Only changes what moved by more than rounding.
    fn to(g: *const Grip, at: W.Transform) ?W.BoneOverride {
        const local = pose.transformOf(g.rest.mul(pose.placed(at)).mul(g.under.inverse() orelse return null));
        var out = g.edit;
        if (!local.position.approxEql(out.position.get() orelse .zero, 1e-5)) out.position = .from(local.position);
        const turn: Quatd = out.rotation.get() orelse .identity;
        if (@abs(local.rotation.dot(turn)) < 1 - 1e-6) out.rotation = .from(local.rotation);
        if (!local.scale.approxEql(out.scale.get() orelse .one, 1e-4)) out.scale = .from(local.scale);
        return out;
    }
};

pub fn init(a: std.mem.Allocator, api: W.Api, marks: *const Marks) Handles {
    return .{ .a = a, .api = api, .marks = marks, .arena = .init(a) };
}

pub fn open(h: *Handles) void {
    h.gizmo = h.api.overlay().gizmo(h.told, .init(h, moved));
    if (h.gizmo.table != null) h.gizmo.show(false);
}

/// Once Studio's thread has ended.
pub fn close(h: *Handles) void {
    // Nothing's dragged after this
    h.gizmo.drop();
    h.gizmo = .none;
    h.items.deinit(h.a);
    h.grips.deinit(h.a);
    h.places.deinit(h.a);
    h.arena.deinit();
}

/// Each frame, on Studio's thread, with whether its window's seen.
pub fn follow(h: *Handles, seen: bool) void {
    if (h.gizmo.table == null) return;
    const on_game = h.marks.isOnGame(h.gizmo.asWorldDrawing());
    h.gizmo.setOnGame(on_game);
    const shown = (seen or h.marks.on_game.load(.acquire)) and !h.marks.picking.load(.acquire);
    if (h.gizmo.isHeld()) {
        // A drag continues on the same things until it's released
        h.gizmo.show(shown);
        return;
    }
    const up = shown and h.place();
    h.up.store(up and !h.is_orbit, .release);
    h.gizmo.show(up);
}

/// Puts it on the current selection. False if none of it can be moved.
fn place(h: *Handles) bool {
    h.lock.lockUncancelable(io);
    defer h.lock.unlock(io);
    h.items.clearRetainingCapacity();
    h.grips.clearRetainingCapacity();
    h.places.clearRetainingCapacity();
    if (h.marks.picker.table == null) return false;
    const picks = h.marks.picker.all();
    if (picks.len == 0) return false;
    const scene = h.api.scene();
    const view = scene.view();
    if (view.table == null) return false;
    defer view.drop();
    h.is_orbit = false;
    if (h.marks.orbited(view)) |at| {
        h.holdOrbit(picks[0].entity, at) catch return false;
    } else if (h.marks.poleOf(scene, view)) |x| {
        h.holdPole(scene, view, x.entity, x.chain) catch return false;
    } else h.hold(scene, view, picks) catch return false;
    if (h.items.items.len == 0) return false;
    h.gizmo.place(h.places.items);
    return true;
}

fn hold(h: *Handles, scene: W.Scene, view: W.SceneView, picks: []const W.Pick) !void {
    _ = h.arena.reset(.retain_capacity);
    const mode = h.mode.load(.acquire);
    const around = h.around.load(.acquire);
    // They're on these, as long as they all are
    var on: ?Quatd = null;
    var is_alike = true;
    for (try pose.heldOf(h.arena.allocator(), scene, view, picks)) |*x| {
        // Moves with its parent, but a bone also rotates in place, so a finger curls
        if (x.is_carried and (around or mode != .rotate or x.is_whole)) continue;
        const under = if (x.bones.len > 0) try h.holdBones(scene, view, x) else try h.holdFree(scene, view, x.entity);
        const one = under orelse continue;
        if (on) |was| if (@abs(was.dot(one)) < 1 - 1e-5) {
            is_alike = false;
        };
        on = one;
    }
    const metre = view.worldOf(W.game_entity).unitsPerMetre;
    const options: W.GizmoOptions = .{
        .mode = mode,
        .pivot = if (around) .middle else .each,
        .axes = switch (h.alignment.load(.acquire)) {
            .local => .none,
            .world => .from(Quatd.identity),
            .parent => .from(if (is_alike) on orelse Quatd.identity else Quatd.identity),
        },
        .snaps = h.snaps.load(.acquire),
        .snapMove = if (h.grips.items.len > 0 or h.hasChain()) metre / 100 else metre / 10,
    };
    h.tell(options);
}

fn hasChain(h: *const Handles) bool {
    for (h.items.items) |*x| if (x.chain != null) return true;
    return false;
}

fn tell(h: *Handles, options: W.GizmoOptions) void {
    if (std.meta.eql(options, h.told)) return;
    h.told = options;
    h.gizmo.set(options);
}

fn holdOrbit(h: *Handles, camera: W.EntityId, at: math.Vec3d) !void {
    try h.items.append(h.a, .{ .entity = camera, .first = 0, .count = 0 });
    try h.places.append(h.a, .{ .position = at, .rotation = .identity, .scale = .one });
    h.is_orbit = true;
    h.tell(.{ .mode = .move, .axes = .from(Quatd.identity), .snaps = h.snaps.load(.acquire), .snapMove = 0.1 });
}

fn holdPole(h: *Handles, scene: W.Scene, view: W.SceneView, entity: W.EntityId, chain: W.IkChain) !void {
    const base = pose.baseOf(pose.worldsOf(scene, view, entity), chain.space);
    try h.items.append(h.a, .{ .entity = entity, .first = 0, .count = 0, .chain = chain, .base = base, .is_pole = true });
    try h.places.append(h.a, .{ .position = base.transformPoint(chain.pole.get().?), .rotation = .identity, .scale = .one });
    h.tell(.{ .mode = .move, .axes = .from(Quatd.identity), .snaps = h.snaps.load(.acquire), .snapMove = view.worldOf(entity).unitsPerMetre / 100 });
}

/// How its parent is turned, or null if it can't be moved.
fn holdBones(h: *Handles, scene: W.Scene, view: W.SceneView, x: *const pose.Held) !?Quatd {
    if (scene.components(W.SkeletonOverride).applied() != .yes) return null;
    const bones = pose.bonesOf(scene, view, x.entity);
    const worlds = pose.worldsOf(scene, view, x.entity);
    if (worlds.len != bones.len) return null;
    if (!x.is_whole) if (pose.liveChain(pose.chainsOf(scene, view, x.entity), bones[x.bones[0]].id)) |c| {
        const base = pose.baseOf(worlds, c.space);
        const mode = h.mode.load(.acquire);
        // The tip turns and grows by its own edit, unless its turn's the target's
        if (mode == .move or (mode == .rotate and c.rotation.get() != null)) {
            const turn = if (c.rotation.get()) |q| q.mul(base.rotation()) else worlds[x.bones[0]].rotation();
            try h.items.append(h.a, .{ .entity = x.entity, .first = 0, .count = 0, .chain = c, .base = base });
            try h.places.append(h.a, .{ .position = base.transformPoint(c.target), .rotation = turn, .scale = .one });
            return base.rotation();
        }
    };
    const edits = pose.editsOf(scene, view, x.entity);
    const start = pose.transformOf(worlds[x.bones[0]]);
    const first = h.grips.items.len;
    for (x.bones) |i| {
        const id = bones[i].id;
        const edit = if (pose.find(edits, id)) |n| edits[n] else pose.unposed(id);
        // A replaced transform is relative to its parent's, not to itself
        if (edit.mode != .onTop) continue;
        try h.grips.append(h.a, Grip.of(worlds[i], edit, start) orelse continue);
    }
    if (h.grips.items.len == first) return null;
    try h.items.append(h.a, .{ .entity = x.entity, .first = @intCast(first), .count = @intCast(h.grips.items.len - first) });
    try h.places.append(h.a, start);
    if (bones[x.bones[0]].parent.get()) |i| return worlds[i].rotation();
    return h.turnOfParent(scene, view, x.entity);
}

/// A camera's is the game's.
fn holdFree(h: *Handles, scene: W.Scene, view: W.SceneView, entity: W.EntityId) !?Quatd {
    if (Camera.isCamera(view, entity)) return null;
    const at = scene.components(W.Transform).read(view, entity) orelse return null;
    try h.items.append(h.a, .{ .entity = entity, .first = 0, .count = 0 });
    try h.places.append(h.a, at.*);
    return h.turnOfParent(scene, view, entity);
}

fn turnOfParent(_: *const Handles, scene: W.Scene, view: W.SceneView, entity: W.EntityId) Quatd {
    const parent = scene.components(W.Parent).read(view, entity) orelse return .identity;
    if (parent.bone.get()) |id| if (pose.indexOf(pose.bonesOf(scene, view, parent.entity), id)) |i| {
        const worlds = pose.worldsOf(scene, view, parent.entity);
        if (i < worlds.len) return worlds[i].rotation();
    };
    return (scene.components(W.Transform).read(view, parent.entity) orelse return .identity).rotation;
}

/// On the thread it's dragged on.
fn moved(h: *Handles, to: []const W.Transform, done: bool) void {
    h.change(to) catch |err| std.log.warn("can't move it: {t}", .{err});
    if (done and !h.isOrbit()) h.api.history().step(switch (h.mode.load(.acquire)) {
        .move => "Move",
        .scale => "Scale",
        else => "Turn",
    });
}

fn isOrbit(h: *Handles) bool {
    h.lock.lockUncancelable(io);
    defer h.lock.unlock(io);
    return h.is_orbit;
}

fn change(h: *Handles, to: []const W.Transform) !void {
    h.lock.lockUncancelable(io);
    defer h.lock.unlock(io);
    if (to.len != h.items.items.len) return;
    const scene = h.api.scene();
    if (h.is_orbit) {
        const v = scene.view();
        if (v.table == null) return;
        defer v.drop();
        return h.marks.mover.setPoint(v.toWraith(h.items.items[0].entity, .{ .position = to[0].position, .rotation = .identity }).position);
    }
    var edits: std.ArrayList(pose.Edit) = .empty;
    defer edits.deinit(h.a);
    for (h.items.items, to) |x, at| {
        if (x.chain != null) {
            try edits.append(h.a, .{ .entity = x.entity, .to = .{ .chain = x.aimed(at) orelse continue } });
            continue;
        }
        if (x.count == 0) try scene.components(W.Transform).set(x.entity, at);
        for (h.grips.items[x.first..][0..x.count]) |*grip| try edits.append(h.a, .{ .entity = x.entity, .to = .{ .bone = grip.to(at) orelse continue } });
    }
    try pose.write(h.a, scene, edits.items);
}

const tests = struct {
    const testing = std.testing;

    test "it's where it's dragged to, with only what's dragged changed, on whatever the game and its own edit have" {
        const under: Mat4d = .transform(.init(3, -2, 7), .fromAxisAngle(.unit_x, 1.1), .one);
        var edit = pose.unposed(@fromBackingInt(1));
        edit.rotation = .from(Quatd.fromAxisAngle(.unit_z, 0.4));
        const world = pose.matrixOf(&edit).mul(under);
        const start = pose.transformOf(world);
        const grip = Grip.of(world, edit, start).?;

        const still = grip.to(start).?;
        try testing.expectEqual(null, still.position.get());
        try testing.expectEqual(edit.rotation.get().?, still.rotation.get().?);
        try testing.expectEqual(null, still.scale.get());

        var turned = start;
        turned.rotation = start.rotation.mul(.fromAxisAngle(.unit_y, 0.7));
        const turn = grip.to(turned).?;
        try testing.expectEqual(null, turn.position.get());
        try testing.expectEqual(null, turn.scale.get());
        try testing.expect(pose.matrixOf(&turn).mul(under).approxEql(pose.placed(turned), 1e-4));

        var elsewhere = start;
        elsewhere.position = start.position.add(.init(0, 1, 0));
        const move = grip.to(elsewhere).?;
        try testing.expectEqual(edit.rotation.get().?, move.rotation.get().?);
        try testing.expect(pose.matrixOf(&move).mul(under).approxEql(pose.placed(elsewhere), 1e-4));

        var bigger = start;
        bigger.scale = .init(2, 1, 1);
        const size = grip.to(bigger).?;
        try testing.expect(size.scale.get().?.approxEql(.init(2, 1, 1), 1e-4) and size.position.get() == null);
    }

    test "a target's where it's dragged to, in what it goes with" {
        const base: Mat4d = .transform(.init(5, 0, 2), .fromAxisAngle(.unit_y, 0.9), .one);
        const turn: Quatd = .fromAxisAngle(.unit_x, 0.3);
        const x: Item = .{ .entity = W.game_entity, .first = 0, .count = 0, .base = base, .chain = .{ .tip = @fromBackingInt(1), .target = .zero, .rotation = .from(Quatd.identity), .pole = .none } };
        const c = x.aimed(.{ .position = .init(6, 1, 2), .rotation = turn, .scale = .one }).?;
        try testing.expect(base.transformPoint(c.target).approxEql(.init(6, 1, 2), 1e-4));
        try testing.expect(@abs(c.rotation.get().?.mul(base.rotation()).dot(turn)) > 1 - 1e-5);
        var of_pole = x;
        of_pole.is_pole = true;
        const p = of_pole.aimed(.{ .position = .init(6, 1, 2), .rotation = turn, .scale = .one }).?;
        try testing.expect(base.transformPoint(p.pole.get().?).approxEql(.init(6, 1, 2), 1e-4));
        try testing.expectEqual(x.chain.?.target, p.target);
    }

    test "several bones held as one keep how they're placed beside each other" {
        const start: W.Transform = .{ .position = .init(1, 0, 0), .rotation = .identity };
        const eye: Mat4d = .translation(.init(1, 2, 0));
        const grip = Grip.of(eye, pose.unposed(@fromBackingInt(1)), start).?;
        const quarter: Quatd = .fromAxisAngle(.unit_z, std.math.pi / 2.0);
        const to: W.Transform = .{ .position = start.position, .rotation = quarter };
        const edit = grip.to(to).?;
        const world = pose.matrixOf(&edit).mul(eye);
        try testing.expect(world.getTranslation().approxEql(start.position.add(quarter.rotate(.init(0, 2, 0))), 1e-5));
    }
};

test {
    _ = tests;
}
