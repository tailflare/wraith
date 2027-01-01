//! The selection's gizmo. Moves bones, places and entities.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Marks = @import("Marks.zig");
const pose = @import("pose.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Mat4d = math.Mat4d;
const Quatd = math.Quatd;

const Handles = @This();

const io = @import("shared_builtin").io;

/// What the axes line up with.
pub const Align = enum(u8) {
    world,

    /// The last selected object's axes.
    local,

    /// The world's if the parents have different rotations.
    parent,
};

a: std.mem.Allocator,
api: W.Api,
marks: *const Marks,
gizmo: W.Gizmo = .none,

mode: atomic.Value(W.GizmoMode) = .init(.rotate),
alignment: atomic.Value(Align) = .init(.local),

/// What the selection turns and scales around.
pivot: atomic.Value(W.GizmoPivot) = .init(.each),

snaps: atomic.Value(bool) = .init(false),

/// What the gizmo does now, as poles can only be moved.
does: atomic.Value(W.GizmoMode) = .init(.rotate),

/// The camera the tool shows, if not the game's. Never gets the gizmo.
seen_from: atomic.Value(W.EntityId) = .init(W.game_entity),

/// The gizmo is shown.
up: atomic.Value(bool) = .init(false),

/// Guards `items` and `grips`, as another thread drags.
lock: std.Io.Mutex = .init,

/// What the gizmo moves, in order. Their bones are in `grips`.
items: std.ArrayList(Item) = .empty,

grips: std.ArrayList(Grip) = .empty,

// Tool's thread only

arena: std.heap.ArenaAllocator,
places: std.ArrayList(W.Transform) = .empty,

told: W.GizmoOptions = .{},

const Item = struct {
    entity: W.EntityId,
    first: u32,
    count: u32,

    /// Set if it's a `Place`.
    place: ?W.PartId = null,

    /// The tip of its rig's IK, whose `place` is made once it's moved.
    limb: ?W.PartId = null,
};

/// How the gizmo holds a bone, for when it's released.
const Grip = struct {
    /// The bone without its own edit.
    under: Mat4d,

    /// The bone relative to the gizmo.
    rest: Mat4d,

    edit: W.BoneOverride,

    /// Null if a transform can't be inverted, like at zero scale.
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

/// Call after the tool's thread ends.
pub fn close(h: *Handles) void {
    // Nothing can be dragged after this
    h.gizmo.drop();
    h.gizmo = .none;
    h.items.deinit(h.a);
    h.grips.deinit(h.a);
    h.places.deinit(h.a);
    h.arena.deinit();
}

/// Call each frame on the tool's thread.
pub fn follow(h: *Handles, seen: bool) void {
    if (h.gizmo.table == null) return;
    h.gizmo.setOnGame(h.marks.isOnGame(h.gizmo.asWorldDrawing()));
    const shown = seen and !h.marks.picking.load(.acquire);
    if (h.gizmo.isHeld()) {
        // A drag continues on the same things until released
        h.gizmo.show(shown);
        h.up.store(shown, .release);
        return;
    }
    const up = shown and h.place();
    h.up.store(up, .release);
    h.gizmo.show(up);
}

/// False if nothing selected can be moved.
fn place(h: *Handles) bool {
    h.lock.lockUncancelable(io);
    defer h.lock.unlock(io);
    h.items.clearRetainingCapacity();
    h.grips.clearRetainingCapacity();
    h.places.clearRetainingCapacity();
    const picks = h.marks.selection.all();
    if (picks.len == 0) return false;
    const scene = h.api.scene();
    const view = scene.view();
    if (view.table == null) return false;
    defer view.drop();
    h.hold(scene, view, picks) catch return false;
    if (h.items.items.len == 0) return false;
    h.gizmo.place(h.places.items);
    return true;
}

fn hold(h: *Handles, scene: W.Scene, view: W.SceneView, picks: []const W.Pick) !void {
    _ = h.arena.reset(.retain_capacity);
    const wanted = h.mode.load(.acquire);
    const mode: W.GizmoMode = if (wanted != .move and areSpots(scene, view, picks)) .move else wanted;
    h.does.store(mode, .release);
    const pivot = h.pivot.load(.acquire);
    // The parents' rotation, if all match
    var on: ?Quatd = null;
    var is_alike = true;
    for (try pose.heldOf(h.arena.allocator(), scene, view, picks)) |*x| {
        // Moves with its parent, but a bone also rotates in place, so a finger curls
        if (x.is_carried and (pivot != .each or mode != .rotate or x.is_whole)) continue;
        const under = if (x.bones.len > 0) try h.holdBones(scene, view, x, mode, picks) else try h.holdFree(scene, view, x.entity);
        const one = under orelse continue;
        if (on) |was| if (@abs(was.dot(one)) < 1 - 1e-5) {
            is_alike = false;
        }
        on = one;
    }
    if (mode != .scale) for (picks) |pick| if (pose.placeOf(view, pick)) |x| {
        const one = try h.holdPlace(view, pick.entity, x, picks, null) orelse continue;
        if (on) |was| if (@abs(was.dot(one)) < 1 - 1e-5) {
            is_alike = false;
        }
        on = one;
    }
    const metre = view.worldOf(W.game_entity).unitsPerMetre;
    const options: W.GizmoOptions = .{
        .mode = mode,
        .pivot = pivot,
        .axes = switch (h.alignment.load(.acquire)) {
            .local => .none,
            .world => .from(Quatd.identity),
            .parent => .from(if (is_alike) on orelse Quatd.identity else Quatd.identity),
        },
        .snaps = h.snaps.load(.acquire),
        .snapMove = if (h.grips.items.len > 0 or h.hasPlace()) metre / 100 else metre / 10,
    };
    h.tell(options);
}

fn hasPlace(h: *const Handles) bool {
    for (h.items.items) |*x| if (x.place != null or x.limb != null) return true;
    return false;
}

/// All are a chain's places, and none can be turned.
fn areSpots(scene: W.Scene, view: W.SceneView, picks: []const W.Pick) bool {
    for (picks) |pick| {
        const x = pose.placeOf(view, pick) orelse return false;
        const of = pose.chainOf(pose.chainsOf(scene, view, pick.entity), x) orelse return false;
        if (of.turns()) return false;
    }
    return true;
}

fn tell(h: *Handles, options: W.GizmoOptions) void {
    if (std.meta.eql(options, h.told)) return;
    h.told = options;
    h.gizmo.set(options);
}

/// The parent's rotation, or null if it can't move.
fn holdBones(h: *Handles, scene: W.Scene, view: W.SceneView, x: *const pose.Held, mode: W.GizmoMode, picks: []const W.Pick) !?Quatd {
    if (scene.components(W.SkeletonOverride).applied() != .yes) return null;
    const bones = pose.bonesOf(scene, view, x.entity);
    const worlds = pose.worldsOf(scene, view, x.entity);
    if (worlds.len != bones.len) return null;
    if (!x.is_whole) {
        const tip = bones[x.bones[0]].id;
        // The tip uses its own edit, unless the target has its rotation
        if (pose.liveIkOf(scene, view, x.entity, tip)) |c| if (mode == .move or (mode == .rotate and c.turnsTip)) {
            const chains = pose.chainsOf(scene, view, x.entity);
            if (pose.targetOf(view, chains, x.entity, tip)) |target| return h.holdPlace(view, x.entity, target, picks, tip);
            if (pose.chainAt(chains, tip) != null) return null;
            try h.items.append(h.a, .{ .entity = x.entity, .first = 0, .count = 0, .limb = tip });
            try h.places.append(h.a, pose.transformOf(worlds[x.bones[0]]));
            return h.turnOverBone(scene, view, x.entity, bones, worlds, x.bones[0]);
        }
    }
    const edits = pose.editsOf(scene, view, x.entity);
    const start = pose.transformOf(worlds[x.bones[0]]);
    const first = h.grips.items.len;
    for (x.bones) |i| {
        const id = bones[i].id;
        const edit = if (pose.find(edits, id)) |n| edits[n] else pose.unposed(id);
        // A replaced transform is relative to the parent
        if (edit.mode != .onTop) continue;
        try h.grips.append(h.a, Grip.of(worlds[i], edit, start) orelse continue);
    }
    if (h.grips.items.len == first) return null;
    try h.items.append(h.a, .{ .entity = x.entity, .first = @intCast(first), .count = @intCast(h.grips.items.len - first) });
    try h.places.append(h.a, start);
    return h.turnOverBone(scene, view, x.entity, bones, worlds, x.bones[0]);
}

fn turnOverBone(h: *const Handles, scene: W.Scene, view: W.SceneView, entity: W.EntityId, bones: []const W.Bone, worlds: []const Mat4d, at: u32) Quatd {
    return if (bones[at].parent.get()) |i| worlds[i].rotation() else h.turnOfParent(scene, view, entity);
}

/// The rotation of what it's beside. Null if something picked already moves it, except `tip`, its chain's.
fn holdPlace(h: *Handles, view: W.SceneView, entity: W.EntityId, x: *const W.PlaceInfo, picks: []const W.Pick, tip: ?W.PartId) !?Quatd {
    const on = x.place.on.get() orelse entity;
    for (picks) |one| if (tip != null and one.entity == entity and one.part.get() == tip) continue else if (one.entity == on and (one.part.get() == null or one.part.get() == x.place.part.get())) return null;
    for (h.items.items) |*one| if (one.entity == entity and one.place == x.part) return null;
    try h.items.append(h.a, .{ .entity = entity, .first = 0, .count = 0, .place = x.part });
    try h.places.append(h.a, x.at);
    return if (pose.baseOf(view, entity, x.place)) |base| base.rotation else null;
}

fn holdFree(h: *Handles, scene: W.Scene, view: W.SceneView, entity: W.EntityId) !?Quatd {
    if (entity == h.seen_from.load(.acquire) or entity == h.api.cameras().active()) return null;
    const places = scene.components(W.Transform);
    const at = places.read(view, entity) orelse return null;
    if (!places.canSet(entity)) return null;
    try h.items.append(h.a, .{ .entity = entity, .first = 0, .count = 0 });
    try h.places.append(h.a, at.*);
    return h.turnOfParent(scene, view, entity);
}

fn turnOfParent(_: *const Handles, scene: W.Scene, view: W.SceneView, entity: W.EntityId) Quatd {
    const parent = scene.components(W.Parent).read(view, entity) orelse return .identity;
    if (parent.bone.get()) |id| if (pose.indexOf(pose.bonesOf(scene, view, parent.entity), id)) |i| {
        const worlds = pose.worldsOf(scene, view, parent.entity);
        if (i < worlds.len) return worlds[i].rotation();
    }
    return (scene.components(W.Transform).read(view, parent.entity) orelse return .identity).rotation;
}

/// Runs on the dragging thread.
fn moved(h: *Handles, to: []const W.Transform, done: bool) void {
    h.change(to) catch |err| std.log.warn("can't move it: {t}", .{err});
    if (done) h.api.history().step(switch (h.does.load(.acquire)) {
        .move => "Move",
        .scale => "Scale",
        else => "Turn",
    });
}

fn change(h: *Handles, to: []const W.Transform) !void {
    h.lock.lockUncancelable(io);
    defer h.lock.unlock(io);
    if (to.len != h.items.items.len) return;
    const scene = h.api.scene();
    var edits: std.ArrayList(pose.Edit) = .empty;
    defer edits.deinit(h.a);
    for (h.items.items, to) |x, at| {
        if (x.limb) |tip| if (x.place == null) try edits.append(h.a, .{ .entity = x.entity, .to = .{ .target = .{ .tip = tip } } });
        if (x.place != null or x.limb != null) continue;
        if (x.count == 0) try scene.components(W.Transform).set(x.entity, at);
        for (h.grips.items[x.first..][0..x.count]) |*grip| try edits.append(h.a, .{ .entity = x.entity, .to = .{ .bone = grip.to(at) orelse continue } });
    }
    try pose.write(h.a, scene, edits.items);
    // After, as that writes the whole pose with its chains
    for (h.items.items, to) |*x, at| {
        if (x.limb) |tip| if (x.place == null) {
            x.place = placeOfLimb(scene, x.entity, tip);
        }
        if (x.place) |part| try scene.movePlace(x.entity, part, at);
    }
}

fn placeOfLimb(scene: W.Scene, entity: W.EntityId, tip: W.PartId) ?W.PartId {
    const view = scene.view();
    if (view.table == null) return null;
    defer view.drop();
    return (pose.targetOf(view, pose.chainsOf(scene, view, entity), entity, tip) orelse return null).part;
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
