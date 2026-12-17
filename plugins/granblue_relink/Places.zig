//! Reads and writes the name, transform and model of everything in the scene.

const std = @import("std");
const wraith = @import("wraith");
const Relink = @import("granblue_relink").GranblueRelink;
const math = @import("wraith_math").Wraith.Math;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Mat4 = math.Mat4;
const Quat = math.Quat;
const Vec3 = math.Vec3;

const Places = @This();

/// Where what an entity is in the game's found.
scene: W.Scene = .none,

/// If any of it is missing at the start, there's no camera.
drawn: ?*Relink.DrawnCamera = null,
all: *?*Relink.RenderCamera = undefined,
count: *i32 = undefined,

/// The entity of the drawn camera, whichever that is.
camera: ?W.EntityId = null,

maps: [6]Skry.Owned = @splat(.none),
active: Skry.Owned = .none,

/// Where a whole thing is, within what its node's in.
const Place = struct { position: Vec3, rotation: Quat, scale: Vec3 };

pub fn start(p: *Places, wraith_: W.Api) void {
    p.scene = wraith_.scene();
    p.maps = .{
        p.scene.components(W.World).map(.from(readWorld), .none),
        p.scene.components(W.Name).map(.init(p, readName), .none),
        p.scene.components(W.Transform).map(.init(p, readTransform), .init(p, writeTransform)),
        p.scene.components(W.Character).map(.init(p, readCharacter), .none),
        p.scene.components(W.Bounds).map(.init(p, readBounds), .none),
        p.scene.components(W.Camera).map(.init(p, readCamera), .none),
    };
    _ = p.scene.components(W.World).add(W.game_entity, .{});
    p.all = Relink.renderCameras_find() orelse return;
    p.count = Relink.renderCameraCount_find() orelse return;
    p.drawn = Relink.drawnCamera_find() orelse return;
    const camera = p.scene.addEntity(.of(.{ .pointer = p.drawn.? }));
    _ = p.scene.components(W.Name).add(camera, .{});
    _ = p.scene.components(W.Camera).add(camera, .{});
    // The game works it out again each frame
    _ = p.scene.components(W.Transform).add(camera, .{ .readOnly = true });
    p.camera = camera;
    p.active = p.scene.pushActiveCamera(camera);
}

pub fn stop(p: *Places) void {
    if (p.active.table != null) p.active.drop();
    for (p.maps) |x| if (x.table != null) x.drop();
    p.* = .{};
}

/// What it is in the game, null once it's gone.
fn pointerOf(p: *const Places, entity: W.EntityId) ?*anyopaque {
    const handle = p.scene.fromId(entity).get() orelse return null;
    return switch (handle.get() orelse return null) {
        .pointer => |x| x,
        else => null,
    };
}

pub fn actorOf(p: *const Places, entity: W.EntityId) ?*Relink.Actor {
    return @ptrCast(@alignCast(p.pointerOf(entity) orelse return null));
}

fn isCamera(p: *const Places, entity: W.EntityId) bool {
    return p.drawn != null and p.pointerOf(entity) == @as(*anyopaque, p.drawn.?);
}

/// The camera being drawn from.
pub fn cameraNow(p: *const Places) ?*Relink.RenderCamera {
    const drawn = p.drawn orelse return null;
    const first: [*]Relink.RenderCamera = @ptrCast(p.all.* orelse return null);
    return if (drawn.index >= 0 and drawn.index < p.count.*) &first[@intCast(drawn.index)] else null;
}

/// Whether it's one of the game's still.
pub fn hasCamera(p: *const Places, camera: *const Relink.RenderCamera) bool {
    const first = @intFromPtr(p.all.* orelse return false);
    const at = @intFromPtr(camera);
    return at >= first and at - first < @as(usize, @intCast(@max(p.count.*, 0))) * @sizeOf(Relink.RenderCamera);
}

/// Null while it has none.
pub fn modelOf(actor: *const Relink.Actor) ?*Relink.Model {
    const behavior = actor.behavior orelse return null;
    return (behavior.parts orelse return null).model;
}

/// The transform the whole model is placed with. Null while it has no model.
pub fn nodeOf(actor: *const Relink.Actor) ?*Relink.Node {
    const model = modelOf(actor) orelse return null;
    var node: ?*Relink.Node = null;
    _ = model.root(&node);
    return node;
}

fn readWorld(_: W.EntityId, into: *W.World) bool {
    into.* = .{ .up = .y, .forward = .minusZ, .leftHanded = false, .unitsPerMetre = 1 };
    return true;
}

fn readName(p: *Places, entity: W.EntityId, into: *W.Name) bool {
    if (p.isCamera(entity)) {
        into.text = .from("Camera");
        return true;
    }
    const actor = p.actorOf(entity) orelse return false;
    if (actor.nameLength == 0 or actor.nameLength > actor.name.len) return false;
    into.text = .from(actor.name[0..@intCast(actor.nameLength)]);
    return true;
}

pub fn isCharacter(actor: *const Relink.Actor) bool {
    const kind: Relink.ObjectKind = @fromBackingInt(@as(u16, @intCast((actor.resource orelse return false).id() >> 16)));
    return kind == .player or kind == .enemy or kind == .npc;
}

fn readCharacter(p: *Places, entity: W.EntityId, _: *W.Character) bool {
    return isCharacter(p.actorOf(entity) orelse return false);
}

fn readTransform(p: *Places, entity: W.EntityId, into: *W.Transform) bool {
    const world = if (p.isCamera(entity))
        (p.cameraNow() orelse return false).view.inverse() orelse return false
    else
        (nodeOf(p.actorOf(entity) orelse return false) orelse return false).world;
    into.* = transformOf(world);
    return true;
}

fn transformOf(world: Mat4) W.Transform {
    const at = placeOf(world);
    return .{ .position = at.position, .rotation = at.rotation, .scale = at.scale };
}

fn writeTransform(p: *Places, entity: W.EntityId, to: W.Transform) !void {
    const actor = p.actorOf(entity) orelse return error.NotFound;
    // It has no model yet
    const node = nodeOf(actor) orelse return error.NotFound;
    place(node, .transform(to.position, to.rotation.normalize(), to.scale));
    modelOf(actor).?.moved();
}

fn readBounds(p: *Places, entity: W.EntityId, into: *W.Bounds) bool {
    const model = modelOf(p.actorOf(entity) orelse return false) orelse return false;
    var middle: math.Vec4 align(16) = .{};
    var half: math.Vec4 align(16) = .{};
    _ = model.boxMiddle(&middle);
    _ = model.boxHalf(&half);
    const h = half.xyz();
    // A box that isn't computed yet is inside out, or as big as possible
    if (!(h.x >= 0 and h.y >= 0 and h.z >= 0 and h.length() > 0 and h.length() < 1e6)) return false;
    into.* = .{ .min = middle.xyz().sub(h), .max = middle.xyz().add(h) };
    return true;
}

fn readCamera(p: *Places, _: W.EntityId, into: *W.Camera) bool {
    const c = p.cameraNow() orelse return false;
    into.* = .{ .view = c.view, .projection = c.projection, .fov = c.fov, .near = c.near, .far = c.far };
    return true;
}

/// Puts it at `world`, in the world, as the game would be told to.
fn place(node: *Relink.Node, world: Mat4) void {
    const within = if (node.parent) |x| world.mul(x.world.inverse() orelse return) else world;
    const at = placeOf(within);
    node.position = at.position;
    node.rotation = at.rotation;
    node.scale = at.scale;
    node.angles = anglesOf(at.rotation);
    node.world = world;
}

fn placeOf(m: Mat4) Place {
    return .{
        .position = m.getTranslation(),
        .rotation = m.rotation(),
        .scale = .init(m.row(0).xyz().length(), m.row(1).xyz().length(), m.row(2).xyz().length()),
    };
}

/// What turns as `q` does about x, then y, then z.
fn anglesOf(q: Quat) Vec3 {
    return .init(
        std.math.atan2(2 * (q.w * q.x + q.y * q.z), 1 - 2 * (q.x * q.x + q.y * q.y)),
        std.math.asin(@min(@max(2 * (q.w * q.y - q.z * q.x), -1), 1)),
        std.math.atan2(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z)),
    );
}

test anglesOf {
    const x: Quat = .fromAxisAngle(.init(1, 0, 0), 0.4);
    const y: Quat = .fromAxisAngle(.init(0, 1, 0), -1.1);
    const z: Quat = .fromAxisAngle(.init(0, 0, 1), 2.3);
    const turn = x.toMat4().mul(y.toMat4()).mul(z.toMat4()).rotation();
    try std.testing.expect(anglesOf(turn).approxEql(.init(0.4, -1.1, 2.3), 1e-4));
}
