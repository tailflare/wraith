//! `Bounds` for entities with `BoundsFromChildren` or `BoundsFromPose`, worked out only as they're read.

const std = @import("std");
const wraith = @import("wraith");
const Mat4d = @import("lib_math").Mat4d;
const Vec3d = @import("lib_math").Vec3d;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const log = std.log.scoped(.bounds);

const WorkedOutBounds = @This();

scene: W.Scene = .none,
bounds: W.Components(W.Bounds) = .none,
poses: W.Components(W.Pose) = .none,
skeletons: W.Components(W.Skeleton) = .none,
posed: W.Components(W.BoundsFromPose) = .none,

owned: [3]Skry.Owned = @splat(.none),

/// Runs on the host's plugin's task.
pub fn start(b: *WorkedOutBounds, scene: W.Scene) void {
    b.scene = scene;
    b.bounds = scene.components(W.Bounds);
    b.poses = scene.components(W.Pose);
    b.skeletons = scene.components(W.Skeleton);
    b.posed = scene.components(W.BoundsFromPose);
    b.owned = .{
        b.bounds.map(.init(b, read)).asOwned(),
        b.scene.watch(W.BoundsFromChildren, .init(b, added), .init(b, removed)),
        b.scene.watch(W.BoundsFromPose, .init(b, added), .init(b, removed)),
    };
}

/// Runs on the host's plugin's task.
pub fn stop(b: *WorkedOutBounds) void {
    var i = b.owned.len;
    while (i > 0) {
        i -= 1;
        b.owned[i].drop();
    }
    b.owned = @splat(.none);
}

fn added(b: *WorkedOutBounds, entity: W.EntityId) void {
    b.bounds.add(entity, .{}) catch |err| log.warn("can't give {d} bounds: {t}", .{ @backingInt(entity), err });
}

fn removed(b: *WorkedOutBounds, entity: W.EntityId) void {
    b.bounds.remove(entity) catch {};
}

/// Uses the last frame's values, as this frame's are still being read.
fn read(b: *WorkedOutBounds, entity: W.EntityId, into: *W.Bounds) bool {
    const v = b.scene.view();
    if (v.table == null) return false;
    defer v.drop();
    if (b.posed.read(v, entity)) |posed| {
        const bones = if (b.skeletons.read(v, entity)) |x| x.bones.slice() else &.{};
        into.* = around((b.poses.read(v, entity) orelse return false).bones.items(), bones, v.hiddenBones(entity), posed.skin) orelse return false;
        return true;
    }
    var box: ?W.Bounds = null;
    b.gather(v, entity, &box);
    into.* = box orelse return false;
    return true;
}

/// Skips hidden bones, and ones at exactly 0, which aren't placed.
fn around(pose: []const Mat4d, bones: []const W.Bone, hidden: []const W.PartId, skin: f64) ?W.Bounds {
    var box: ?W.Bounds = null;
    for (pose, 0..) |bone, i| {
        if (i < bones.len and std.mem.findScalar(W.PartId, hidden, bones[i].id) != null) continue;
        const at = bone.getTranslation();
        if (at.x == 0 and at.y == 0 and at.z == 0) continue;
        box = if (box) |was| .{ .min = was.min.min(at), .max = was.max.max(at) } else .{ .min = at, .max = at };
    }
    const x = box orelse return null;
    const far: Vec3d = .init(skin, skin, skin);
    return .{ .min = x.min.sub(far), .max = x.max.add(far) };
}

/// Everything under `entity`, as a child's bounds may not cover its own children.
fn gather(b: *WorkedOutBounds, v: W.SceneView, entity: W.EntityId, box: *?W.Bounds) void {
    for (v.children(entity)) |child| {
        if (child == entity) continue;
        if (b.bounds.read(v, child)) |x| box.* = if (box.*) |was| .{ .min = was.min.min(x.min), .max = was.max.max(x.max) } else x.*;
        b.gather(v, child, box);
    }
}
