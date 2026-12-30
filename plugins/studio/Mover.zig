//! The cameras Studio's views move, by Wraith's own controls. One that comes to rest is parked as an edit, which can be undone.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const posing = @import("pose.zig");
const Studio = @import("wraith_studio").Wraith.Studio;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const Mover = @This();

const io = @import("shared_builtin").io;

/// Who moves the camera of Studio's picture.
pub const State = enum {
    game,

    /// Studio, as it's flown, orbits or is on its way.
    moving,

    /// Nobody, as it's been set.
    parked,
};

pub const Around = union(enum) {
    picks,
    one: W.Pick,
};

/// In its world's own space, where it's told to be.
pub const Place = struct {
    at: Vec3d,

    /// As in `CameraView.angles`.
    angles: Vec3d,
};

/// To be done on the game's thread, by the flown view or Studio's own picture.
const Ask = struct { around: Around, by_flown: bool = false, only_turns: bool = false };

a: std.mem.Allocator,
api: W.Api,
cameras: W.Components(W.Camera) = .none,
places: W.Components(W.Transform) = .none,
boxes: W.Components(W.Bounds) = .none,

/// Studio's, for the selection.
picker: W.Picker = .none,

ticks: Skry.Owned = .none,

/// Always on.
reset_key: W.InputContext = .none,

/// While any view's flown.
keys: W.InputContext = .none,

/// For Studio's own picture.
control: W.CameraControl = .none,

/// Studio's window is. Closed, what was done in it is undone until it's opened again.
is_open: atomic.Value(bool) = .init(false),

/// For what follows.
lock: std.Io.Mutex = .init,

/// Those of the other views.
others: std.ArrayList(W.CameraControl) = .empty,

ask: ?Ask = null,

/// Where the last camera that was moved started.
before: ?struct { camera: W.EntityId, view: W.CameraView } = null,

// The game's thread's

was_open: bool = false,
has_keys: bool = false,

pub fn start(m: *Mover) !void {
    const scene = m.api.scene();
    m.cameras = scene.components(W.Camera);
    m.places = scene.components(W.Transform);
    m.boxes = scene.components(W.Bounds);
    m.control = try m.newControl();
    m.reset_key = m.api.input().context(false);
    m.keys = m.api.input().context(false);
    if (m.reset_key.table == null or m.keys.table == null) return error.Closing;
    _ = try m.reset_key.bindKey(Studio.CameraKeys, "reset", .{ .inTools = false }, .init(m, whenPressed(resetActive)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "stop", .{ .held = true }, .init(m, whenPressed(stopFlown)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "orbit", .{ .held = true }, .init(m, whenPressed(toggleOrbit)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "previous", .{ .held = true }, .init(m, whenPressed(goBack)));
    m.ticks = m.api.phases().before(W.Update, .init(m, tick));
    if (m.ticks.table == null) return error.Closing;
    m.reset_key.enable(true);
}

pub fn stop(m: *Mover) void {
    inline for (.{ &m.ticks, &m.reset_key, &m.keys, &m.control }) |x| {
        x.drop();
        x.* = .none;
    }
    m.others.deinit(m.a);
}

fn whenPressed(comptime function: fn (*Mover) void) fn (*Mover, W.InputEvent) void {
    return struct {
        fn heard(m: *Mover, e: W.InputEvent) void {
            if (e.what.get()) |what| if (what == .press) function(m);
        }
    }.heard;
}

fn newControl(m: *Mover) error{Closing}!W.CameraControl {
    const control = m.api.cameras().control("Studio");
    if (control.table == null) return error.Closing;
    control.rests(.init(m, parked));
    return control;
}

/// For another view, until `remove`.
pub fn add(m: *Mover, camera: ?W.EntityId) !W.CameraControl {
    const control = try m.newControl();
    errdefer control.drop();
    control.choose(camera);
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    try m.others.append(m.a, control);
    return control;
}

pub fn remove(m: *Mover, control: W.CameraControl) void {
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        for (m.others.items, 0..) |x, i| if (x.self == control.self) {
            _ = m.others.swapRemove(i);
            break;
        };
    }
    control.drop();
}

// Asked from any thread

/// As its window opens or closes.
pub fn setOpen(m: *Mover, on: bool) void {
    if (m.is_open.swap(on, .acq_rel) == on or on) return;
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.control.fly(false);
    for (m.others.items) |x| x.fly(false);
}

/// The one Studio's picture is from, which is what's moved: the picked one, or else the one the game's seen from.
pub fn pictured(m: *const Mover) ?W.EntityId {
    return m.pickedCamera() orelse m.api.cameras().active();
}

/// Null for the game's.
pub fn pickedCamera(m: *const Mover) ?W.EntityId {
    return m.control.camera();
}

/// Shows and moves `camera` from here on, or the game's for null.
pub fn choose(m: *Mover, camera: ?W.EntityId) void {
    m.control.choose(camera);
}

/// Whether anything here can move it.
pub fn isPossible(m: *const Mover) bool {
    return m.places.canSet(m.pictured() orelse return false);
}

pub fn state(m: *Mover) State {
    if (m.isMoving()) return .moving;
    const camera = m.pictured() orelse return .game;
    return if (m.places.held(camera) != null or m.cameras.held(camera) != null) .parked else .game;
}

pub fn isMoving(m: *const Mover) bool {
    return m.control.isActive();
}

/// With the game's input, until it's parked.
pub fn fly(m: *Mover) void {
    if (m.isPossible()) m.control.fly(true);
}

pub fn park(m: *Mover) void {
    m.control.fly(false);
}

/// With the game's input.
pub fn flies(m: *const Mover) bool {
    return m.control.flying() == .game;
}

/// The game has them back, as their plugin holds them.
pub fn reset(m: *Mover, cameras: []const W.EntityId) void {
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        m.stopIn(m.control, cameras);
        for (m.others.items) |x| m.stopIn(x, cameras);
    }
    for (cameras) |camera| {
        m.places.letGo(camera) catch |err| std.log.warn("can't reset the camera: {t}", .{err});
        m.cameras.letGo(camera) catch |err| std.log.warn("can't reset the camera: {t}", .{err});
    }
}

/// If it moves one of them.
fn stopIn(m: *Mover, control: W.CameraControl, cameras: []const W.EntityId) void {
    const camera = control.camera() orelse m.api.cameras().active() orelse return;
    if (!control.isActive() or std.mem.findScalar(W.EntityId, cameras, camera) == null) return;
    control.orbit(null);
    control.letGo();
}

fn resetActive(m: *Mover) void {
    m.reset(&.{m.pictured() orelse return});
    m.api.history().step("Reset camera");
}

/// It circles something instead of flying freely.
pub fn orbits(m: *const Mover) bool {
    return m.control.orbiting() != null;
}

pub fn goFree(m: *Mover) void {
    m.control.orbit(null);
}

/// Orbits the selection, if that isn't only cameras.
pub fn goAround(m: *Mover) void {
    if (m.hasPicks()) m.setAround(.picks);
}

/// Whether something other than a camera is selected.
pub fn hasPicks(m: *const Mover) bool {
    if (m.picker.table == null) return false;
    const v = m.api.scene().view();
    if (v.table == null) return false;
    defer v.drop();
    for (m.picker.all()) |pick| if (pick.entity != W.game_entity and m.cameras.read(v, pick.entity) == null) return true;
    return false;
}

pub fn setAround(m: *Mover, to: Around) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.ask = .{ .around = to };
}

/// Turns to the selection from where it is, if that isn't only cameras.
pub fn face(m: *Mover) void {
    if (!m.isPossible() or !m.hasPicks()) return;
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.ask = .{ .around = .picks, .only_turns = true };
}

/// What it orbits, or null.
pub fn pivotNow(m: *const Mover) ?W.CameraOrbit {
    return m.control.orbiting();
}

/// In Wraith's space.
pub fn setPoint(m: *Mover, to: Vec3d) void {
    m.control.orbit(.{ .at = to });
}

/// In metres.
pub fn setDistance(m: *Mover, to: f64) void {
    const now = m.control.orbiting() orelse return;
    m.control.orbit(.{ .at = now.at, .distance = .from(to) });
}

/// Where it's going, or where it is while nothing moves it.
fn viewNow(m: *Mover) ?W.CameraView {
    if (m.control.target()) |x| return x;
    const camera = m.pictured() orelse return null;
    const v = m.api.scene().view();
    if (v.table == null) return null;
    defer v.drop();
    const at = m.places.read(v, camera) orelse return null;
    const there = v.toWraith(camera, .{ .position = at.position, .rotation = at.rotation });
    return .{ .position = there.position, .angles = there.rotation.normalize().angles() };
}

pub fn level(m: *Mover) void {
    var to = m.viewNow() orelse return;
    to.angles.z = 0;
    m.control.goTo(to);
}

/// In radians.
pub fn setFov(m: *Mover, to: f64) void {
    var view = m.viewNow() orelse return;
    view.fov = .from(to);
    m.control.goTo(view);
}

/// In radians. Null while it isn't moving, or if the game doesn't say.
pub fn fovNow(m: *Mover) ?f64 {
    if (!m.isMoving()) return null;
    return (m.control.target() orelse return null).fov.get();
}

/// The position, as in `placeNow`.
pub fn setPlace(m: *Mover, to: Vec3d) void {
    var view = m.viewNow() orelse return;
    const camera = m.pictured() orelse return;
    const v = m.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    view.position = v.toWraith(camera, .{ .position = to, .rotation = .identity }).position;
    m.control.goTo(view);
}

/// As `placeNow` has them.
pub fn setAngles(m: *Mover, to: Vec3d) void {
    var view = m.viewNow() orelse return;
    view.angles = to;
    m.control.goTo(view);
}

/// Null while Studio isn't moving it.
pub fn placeNow(m: *Mover) ?Place {
    if (!m.isMoving()) return null;
    const to = m.control.target() orelse return null;
    const camera = m.pictured() orelse return null;
    const v = m.api.scene().view();
    if (v.table == null) return null;
    defer v.drop();
    return .{ .at = v.fromWraith(camera, .{ .position = to.position, .rotation = .identity }).position, .angles = to.angles };
}

/// How `rotation`, in `camera`'s world, is turned, as `CameraView.angles`.
pub fn anglesOf(v: W.SceneView, camera: W.EntityId, rotation: Quatd) Vec3d {
    return v.toWraith(camera, .{ .position = .zero, .rotation = rotation }).rotation.normalize().angles();
}

/// The other way.
pub fn rotationOf(v: W.SceneView, camera: W.EntityId, angles: Vec3d) Quatd {
    return v.fromWraith(camera, .{ .position = .zero, .rotation = .fromAngles(angles) }).rotation.normalize();
}

// By the keys, for the view that's flown

/// Under the lock.
fn flown(m: *const Mover) ?W.CameraControl {
    if (m.control.flying() != null) return m.control;
    return for (m.others.items) |x| {
        if (x.flying() != null) break x;
    } else null;
}

fn stopFlown(m: *Mover) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    if (m.flown()) |x| x.fly(false);
}

fn toggleOrbit(m: *Mover) void {
    const has_picks = m.hasPicks();
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        const x = m.flown() orelse return;
        if (x.orbiting() != null) return x.orbit(null);
        if (has_picks) {
            m.ask = .{ .around = .picks, .by_flown = true };
            return;
        }
    }
    _ = m.api.toasts().push(.{ .kind = .info, .title = .from("Nothing to orbit"), .text = .from("Select something to orbit in Studio first.") });
}

fn goBack(m: *Mover) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const x = m.flown() orelse return;
    const to = m.before orelse return;
    if (to.camera != (x.camera() orelse m.api.cameras().active())) return;
    x.orbit(null);
    x.goTo(to.view);
}

// On the game's thread

fn tick(m: *Mover) void {
    const has_keys, const is_moving, const ask = now: {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        defer m.ask = null;
        const is_moving = for (m.others.items) |x| {
            if (x.isActive()) break true;
        } else m.control.isActive();
        break :now .{ m.flown() != null, is_moving, m.ask };
    };
    if (has_keys != m.has_keys) m.keys.enable(has_keys);
    m.has_keys = has_keys;
    if (ask) |x| m.goAbout(x);
    const is_open = m.is_open.load(.acquire);
    // Closed, what's still moving is parked first
    if (is_open == m.was_open or (!is_open and is_moving)) return;
    m.was_open = is_open;
    // Added cameras stay, off, so what's set on them is still theirs
    if (is_open) m.api.history().restore() else m.api.history().setAside(&[_]wraith.skry.String{.from("Wraith.AddedCameras")});
}

/// Turns to it, also from something else.
fn goAbout(m: *Mover, ask: Ask) void {
    const at = at: {
        const v = m.api.scene().view();
        if (v.table == null) return;
        defer v.drop();
        break :at m.middle(v, ask.around) orelse return;
    };
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const x = (if (ask.by_flown) m.flown() else null) orelse m.control;
    if (ask.only_turns) return x.face(at);
    x.orbit(null);
    x.orbit(.{ .at = at });
}

/// Still driven, so the undo step starts from where the game had it.
fn parked(m: *Mover, x: W.CameraRest) void {
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        m.before = .{ .camera = x.camera, .view = x.from };
    }
    m.places.set(x.camera, x.drawn.place) catch |err| return std.log.warn("can't park the camera: {t}", .{err});
    m.places.hold(x.camera, .pinned) catch {};
    if (x.drawn.lens.fov > 0) {
        m.cameras.set(x.camera, x.drawn.lens) catch {};
        m.cameras.hold(x.camera, .pinned) catch {};
    }
    m.api.history().step("Move camera");
}

fn middle(m: *const Mover, v: W.SceneView, of: Around) ?Vec3d {
    return switch (of) {
        .picks => m.middleOfPicks(v),
        .one => |one| m.middleOf(v, one),
    };
}

/// The middle of everything selected, in Wraith's space: bones by position, the rest by their box.
fn middleOfPicks(m: *const Mover, v: W.SceneView) ?Vec3d {
    if (m.picker.table == null) return null;
    var sum: Vec3d = .zero;
    var count: f64 = 0;
    for (m.picker.all()) |pick| {
        sum = sum.add(m.middleOf(v, pick) orelse continue);
        count += 1;
    }
    return if (count > 0) sum.scale(1 / count) else null;
}

fn middleOf(m: *const Mover, v: W.SceneView, pick: W.Pick) ?Vec3d {
    // It can't orbit itself
    if (pick.entity == W.game_entity or m.cameras.raw(pick.entity) != null) return null;
    const at: Vec3d = if (pick.part.get()) |id| bone: {
        const scene = m.api.scene();
        const i = posing.indexOf(posing.bonesOf(scene, v, pick.entity), id) orelse return null;
        const worlds = posing.worldsOf(scene, v, pick.entity);
        break :bone if (i < worlds.len) worlds[i].getTranslation() else return null;
    } else if (m.boxes.raw(pick.entity)) |box| box.min.lerp(box.max, 0.5) else (m.places.raw(pick.entity) orelse return null).position;
    return v.toWraith(pick.entity, .{ .position = at, .rotation = .identity }).position;
}
