//! The cameras `AddedCameras` lists, where no plugin applies them, each a copy of another.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const wraith = @import("wraith");
const Scene = @import("Scene.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Mat4d = math.Mat4d;
const Vec3d = math.Vec3d;
const Quatd = math.Quatd;

const log = std.log.scoped(.cameras);

const Cameras = @This();

a: Allocator = undefined,
api: W.Api = .none,
scene: W.Scene = .none,
internal: ?*Scene = null,

/// Its appliers and maps.
owned: [6]Skry.Owned = @splat(.none),

/// Runs `sync` once, after the next `ReadScene`, on the game's thread.
queue: Skry.Queue = .none,

posted: bool = false,

// Under `lock`

lock: os.sync.Mutex = .{},
made: std.ArrayList(Made) = .empty,

/// What `AddedCameras` last asked.
wanted: std.ArrayList(Want) = .empty,

names: std.heap.ArenaAllocator = undefined,

/// The game's thread's.
next: u64 = 1,

const Want = struct { key: u32, name: []const u8, like: ?W.EntityId };

const Made = struct {
    key: u32,
    entity: W.EntityId,
    handle: u64,
    name: []const u8,
    position: math.Vec3d,
    rotation: Quatd,

    /// From top to bottom, in radians.
    fov: f64,

    /// From its world to its view, as the engine has it: the copied one's world, then its view.
    axes: Mat4d,

    /// The copied one's, at `copied_fov`.
    projection: Mat4d,

    copied_fov: f64,
    near: f64,
    far: f64,
    screen: Mat4d,

    fn camera(m: *const Made) W.Camera {
        const world = math.Mat4d.transform(m.position, m.rotation, .one);
        var projection = m.projection;
        if (m.copied_fov > 0 and m.fov > 0) {
            const k = @tan(m.copied_fov / 2) / @tan(m.fov / 2);
            projection.m[0] *= k;
            projection.m[5] *= k;
        }
        return .{ .view = (world.inverse() orelse math.Mat4d.identity).mul(m.axes), .projection = projection, .fov = m.fov, .near = m.near, .far = m.far, .screen = m.screen };
    }
};

/// On the host's plugin's task.
pub fn start(c: *Cameras, api: W.Api, internal: *Scene) void {
    c.a = internal.a;
    c.api = api;
    c.scene = api.scene();
    c.internal = internal;
    c.names = .init(c.a);
    c.needs(internal, true) catch return log.err("out of memory for cameras", .{});
    c.queue = api.phases().queue(W.ReadScene, .after);
    internal.drawing.store(c, .release);
    const s = c.scene;
    c.owned = .{
        s.components(W.Name).map(.init(c, readName), .none, .none),
        s.components(W.AddedCamera).map(.init(c, readAdded), .none, .none),
        s.components(W.Camera).map(.init(c, readCamera), .init(c, writeCamera), .none),
        s.components(W.Transform).map(.init(c, readTransform), .init(c, writeTransform), .none),
        s.components(W.AddedCameras).apply(.init(c, applyAdded)),
        s.components(W.ActiveCameraOverride).apply(.from(applyShown)),
    };
}

/// Whether the host's appliers of these count only while a plugin writes `Camera`.
fn needs(_: *Cameras, internal: *Scene, on: bool) error{OutOfMemory}!void {
    const needed = try internal.kindNamed("Wraith.Camera");
    for ([_][]const u8{ "Wraith.AddedCameras", "Wraith.ActiveCameraOverride" }) |name| {
        const k = try internal.kindNamed(name);
        internal.lock.lock();
        defer internal.lock.unlock();
        k.needs = if (on) needed else null;
    }
}

/// On the host's plugin's task.
pub fn stop(c: *Cameras) void {
    const internal = c.internal orelse return;
    internal.drawing.store(null, .release);
    if (c.queue.table != null) c.queue.drop();
    c.queue = .none;
    var i = c.owned.len;
    while (i > 0) {
        i -= 1;
        if (c.owned[i].table != null) c.owned[i].drop();
    }
    c.owned = @splat(.none);
    var space: Space = undefined;
    for (c.made.items) |m| {
        c.scene.removeEntity(handleOf(m.handle, &space));
        c.a.free(m.name);
    }
    c.made.deinit(c.a);
    c.wanted.deinit(c.a);
    c.names.deinit();
    c.needs(internal, false) catch {};
    c.* = .{};
}

// What's asked, on the host's plugin's tasks

fn applyAdded(c: *Cameras, entity: W.EntityId, to: skry.Opt(W.AddedCameras)) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    {
        c.lock.lock();
        defer c.lock.unlock();
        c.wanted.clearRetainingCapacity();
        _ = c.names.reset(.retain_capacity);
        const all: []const W.NewCamera = if (to.get()) |x| x.cameras.slice() else &.{};
        for (all) |x| {
            const name = c.names.allocator().dupe(u8, x.name.slice()) catch return error.Failed;
            c.wanted.append(c.a, .{ .key = x.key, .name = name, .like = x.like.get() }) catch return error.Failed;
        }
    }
    c.post();
}

fn applyShown(_: W.EntityId, _: skry.Opt(W.ActiveCameraOverride)) W.SceneError.Error!void {}

fn post(c: *Cameras) void {
    if (@atomicRmw(bool, &c.posted, .Xchg, true, .acq_rel)) return;
    if (c.queue.table == null or !c.queue.post(.init(c, sync))) @atomicStore(bool, &c.posted, false, .release);
}

/// Under the lock.
fn find(c: *Cameras, entity: W.EntityId) ?*Made {
    for (c.made.items) |*m| if (m.entity == entity) return m;
    return null;
}

// Doing it, on the game's thread, where raw values can be read

fn sync(c: *Cameras) void {
    @atomicStore(bool, &c.posted, false, .release);
    var arena: std.heap.ArenaAllocator = .init(c.a);
    defer arena.deinit();
    const a = arena.allocator();
    const wants = copied: {
        c.lock.lock();
        defer c.lock.unlock();
        const wants = a.alloc(Want, c.wanted.items.len) catch return log.err("out of memory for cameras", .{});
        for (wants, c.wanted.items) |*to, from| to.* = .{ .key = from.key, .name = a.dupe(u8, from.name) catch return, .like = from.like };
        break :copied wants;
    };
    c.removeGone(wants);
    for (wants) |w| if (!c.has(w.key)) c.make(w);
}

fn has(c: *Cameras, key: u32) bool {
    c.lock.lock();
    defer c.lock.unlock();
    for (c.made.items) |m| if (m.key == key) return true;
    return false;
}

fn removeGone(c: *Cameras, wants: []const Want) void {
    var i: usize = 0;
    var space: Space = undefined;
    while (true) {
        const gone = gone: {
            c.lock.lock();
            defer c.lock.unlock();
            while (i < c.made.items.len) : (i += 1) {
                const m = c.made.items[i];
                for (wants) |w| {
                    if (w.key == m.key) break;
                } else break :gone c.made.orderedRemove(i);
            }
            return;
        };
        c.scene.removeEntity(handleOf(gone.handle, &space));
        c.a.free(gone.name);
    }
}

const Space = [32]u8;

/// Text, as a number could be one of the game's.
fn handleOf(n: u64, space: *Space) W.GameHandle {
    return .of(.{ .text = .from(std.fmt.bufPrint(space, "wraith.camera.{d}", .{n}) catch unreachable) });
}

/// A copy of `like` or else the active camera, where it is with its edits.
fn make(c: *Cameras, w: Want) void {
    const from = w.like orelse c.active() orelse return log.warn("no camera to copy for {s}", .{w.name});
    const transforms = c.scene.components(W.Transform);
    const cameras = c.scene.components(W.Camera);
    const place = transforms.edited(from, .none).get() orelse transforms.raw(from).get() orelse return log.warn("{s}'s camera has no place to start from", .{w.name});
    const raw = cameras.raw(from).get() orelse return log.warn("{s}'s camera can't be read", .{w.name});
    const camera = cameras.edited(from, .from(raw)).get() orelse raw;
    const world = math.Mat4d.transform(place.position, place.rotation, .one);
    const name = c.a.dupe(u8, w.name) catch return log.err("out of memory for a camera", .{});
    const handle = c.next;
    c.next += 1;
    var space: Space = undefined;
    const e = c.scene.addEntity(handleOf(handle, &space));
    {
        c.lock.lock();
        defer c.lock.unlock();
        c.made.append(c.a, .{
            .key = w.key,
            .entity = e,
            .handle = handle,
            .name = name,
            .position = place.position,
            .rotation = place.rotation,
            .fov = camera.fov,
            .axes = world.mul(camera.view),
            .projection = camera.projection,
            .copied_fov = camera.fov,
            .near = camera.near,
            .far = camera.far,
            .screen = camera.screen,
        }) catch {
            c.a.free(name);
            c.scene.removeEntity(handleOf(handle, &space));
            return log.err("out of memory for a camera", .{});
        };
    }
    inline for (.{ W.Name, W.AddedCamera, W.Camera, W.Transform }) |T| c.scene.components(T).add(e, .{}).check() catch {};
}

/// Like `Wraith.Scene.drawnAs`. Any thread.
pub fn drawnAs(c: *Cameras, camera: W.EntityId, place: W.Transform, lens: W.Camera) ?W.DrawnCamera {
    const drawn = c.internal.?.drawnFrom(camera);
    const transforms = c.scene.components(W.Transform);
    const cameras = c.scene.components(W.Camera);
    if (drawn == camera) {
        const moved = transforms.edited(camera, .from(place)).get();
        const changed = cameras.edited(camera, .from(lens)).get();
        if (moved == null and changed == null) return null;
        return .{ .place = moved orelse place, .lens = changed orelse lens };
    }
    const at = transforms.edited(drawn, .none).get() orelse transforms.raw(drawn).get() orelse return null;
    return .{ .place = at, .lens = cameras.edited(drawn, .none).get() orelse cameras.raw(drawn).get() orelse lens };
}

fn active(c: *Cameras) ?W.EntityId {
    const v = c.scene.view();
    if (v.table == null) return null;
    defer v.drop();
    return (c.scene.components(W.ActiveCamera).read(v, W.game_entity) orelse return null).camera;
}

// Its cameras' values, for the scene

fn readName(c: *Cameras, entity: W.EntityId, into: *W.Name) bool {
    c.lock.lock();
    defer c.lock.unlock();
    const m = c.find(entity) orelse return false;
    into.* = .{ .text = .from(m.name) };
    return true;
}

fn readAdded(c: *Cameras, entity: W.EntityId, into: *W.AddedCamera) bool {
    c.lock.lock();
    defer c.lock.unlock();
    const m = c.find(entity) orelse return false;
    into.* = .{ .key = m.key };
    return true;
}

fn readCamera(c: *Cameras, entity: W.EntityId, into: *W.Camera) bool {
    c.lock.lock();
    defer c.lock.unlock();
    const m = c.find(entity) orelse return false;
    into.* = m.camera();
    return true;
}

/// Only its field of view, as the rest follows from it and its place.
fn writeCamera(c: *Cameras, entity: W.EntityId, to: W.Camera) W.SceneError.Error!void {
    c.lock.lock();
    defer c.lock.unlock();
    const m = c.find(entity) orelse return error.NotFound;
    m.fov = to.fov;
}

fn readTransform(c: *Cameras, entity: W.EntityId, into: *W.Transform) bool {
    c.lock.lock();
    defer c.lock.unlock();
    const m = c.find(entity) orelse return false;
    into.* = .{ .position = m.position, .rotation = m.rotation };
    return true;
}

fn writeTransform(c: *Cameras, entity: W.EntityId, to: W.Transform) W.SceneError.Error!void {
    c.lock.lock();
    defer c.lock.unlock();
    const m = c.find(entity) orelse return error.NotFound;
    m.position = to.position;
    m.rotation = to.rotation;
}
