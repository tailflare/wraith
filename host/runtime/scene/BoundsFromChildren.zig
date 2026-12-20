//! `Bounds` for entities with `BoundsFromChildren`: their children's together, worked out only as they're read.

const std = @import("std");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const log = std.log.scoped(.bounds);

const BoundsFromChildren = @This();

scene: W.Scene = .none,
bounds: W.Components(W.Bounds) = .none,

/// Its map and watch.
owned: [2]Skry.Owned = @splat(.none),

/// On the host's plugin's task.
pub fn start(b: *BoundsFromChildren, scene: W.Scene) void {
    b.scene = scene;
    b.bounds = b.scene.components(W.Bounds);
    b.owned = .{
        b.bounds.map(.init(b, read), .none, .none),
        b.scene.watch(.from("Wraith.BoundsFromChildren"), .init(b, added), .init(b, removed)),
    };
}

/// On the host's plugin's task.
pub fn stop(b: *BoundsFromChildren) void {
    var i = b.owned.len;
    while (i > 0) {
        i -= 1;
        if (b.owned[i].table != null) b.owned[i].drop();
    }
    b.owned = @splat(.none);
}

fn added(b: *BoundsFromChildren, entity: W.EntityId) void {
    b.bounds.add(entity, .{}).check() catch |err| log.warn("can't give {d} bounds: {t}", .{ @backingInt(entity), err });
}

fn removed(b: *BoundsFromChildren, entity: W.EntityId) void {
    b.bounds.remove(entity).check() catch {};
}

/// From the last frame's, as they're read in the same one.
fn read(b: *BoundsFromChildren, entity: W.EntityId, into: *W.Bounds) bool {
    const v = b.scene.view();
    if (v.table == null) return false;
    defer v.drop();
    var box: ?W.Bounds = null;
    b.gather(v, entity, &box);
    into.* = box orelse return false;
    return true;
}

/// Every one under `entity`, as a child's own needn't hold its children.
fn gather(b: *BoundsFromChildren, v: W.SceneView, entity: W.EntityId, box: *?W.Bounds) void {
    for (v.children(entity).slice()) |child| {
        if (child == entity) continue;
        if (b.bounds.read(v, child)) |x| box.* = if (box.*) |was| .{ .min = was.min.min(x.min), .max = was.max.max(x.max) } else x.*;
        b.gather(v, child, box);
    }
}
