//! Moves the camera Studio's picture is from, and orbits with it. Let go, it's parked as an edit, which can be undone.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const posing = @import("pose.zig");
const Orbit = @import("Orbit.zig");
const Studio = @import("wraith_studio").Wraith.Studio;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const Mover = @This();

const io = @import("shared_builtin").io;

/// Who moves the active camera.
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

/// A fixed point in Wraith's space, and how far away it is, in metres.
pub const Pivot = struct { at: Vec3d, distance: f64 };

/// In its world's own space, where it's told to be.
pub const Place = struct {
    at: Vec3d,

    /// As in `CameraView.angles`.
    angles: Vec3d,
};

/// What Studio's window asked for, done on the game's thread. In Wraith's space, but `place`.
const Asks = struct {
    around: ?Around = null,
    point: ?Vec3d = null,
    distance: ?f64 = null,
    place: ?Vec3d = null,
    angles: ?Vec3d = null,
    fov: ?f64 = null,
    levels: bool = false,
    goes_back: bool = false,

    fn isAny(x: Asks) bool {
        return !std.meta.eql(x, .{});
    }
};

/// Where a camera was last drawn.
const Drawn = struct { camera: W.EntityId, at: W.DrawnCamera };

const Start = struct { camera: W.EntityId, view: W.CameraView };

api: W.Api,
cameras: W.Components(W.Camera) = .none,
places: W.Components(W.Transform) = .none,
boxes: W.Components(W.Bounds) = .none,

/// Studio's, for the selection.
picker: W.Picker = .none,

ticks: Skry.Owned = .none,

/// Always on.
reset_key: W.InputContext = .none,

/// While it's flown.
keys: W.InputContext = .none,

// What the player wants

/// Flown with the game's input.
flies: atomic.Value(bool) = .init(false),

/// Flown from Studio's picture.
aimed: atomic.Value(bool) = .init(false),

/// It's to orbit `pivot`, not fly freely.
orbits: atomic.Value(bool) = .init(false),

/// The game is to have the camera, with nothing set.
lets_go: atomic.Value(bool) = .init(false),

/// Studio's window is. Closed, what was done in it is undone until it's opened again.
is_open: atomic.Value(bool) = .init(false),

/// The picked camera's id, 0 for whichever's the game's.
chosen: atomic.Value(u64) = .init(0),

/// For what follows.
lock: std.Io.Mutex = .init,

asks: Asks = .{},

/// The wheel's before there's a flight, in notches.
closer: f64 = 0,

/// Null while it isn't moving, as is `fov`.
place: ?Place = null,

fov: ?f64 = null,

/// Where it orbits, or last did.
pivot: ?Pivot = null,

control: W.CameraControl = .none,
flight: W.CameraFlight = .none,

// The game's thread's

from: W.FlyFrom = .calls,

/// What its control was told to move.
moves: ?W.EntityId = null,

orbit: ?Orbit = null,

was_open: bool = false,

/// It's on its way until then.
moves_till: f64 = 0,

/// Where the control started, once it's known.
began: ?W.CameraView = null,

/// The game cut to another camera since.
has_cut: bool = false,

last: ?Drawn = null,

/// Where the flight before this one, and this one, started.
before: ?Start = null,

start_: ?Start = null,

pub fn start(m: *Mover) !void {
    const scene = m.api.scene();
    m.cameras = scene.components(W.Camera);
    m.places = scene.components(W.Transform);
    m.boxes = scene.components(W.Bounds);
    m.reset_key = m.api.input().context(false);
    m.keys = m.api.input().context(false);
    if (m.reset_key.table == null or m.keys.table == null) return error.Closing;
    _ = try m.reset_key.bindKey(Studio.CameraKeys, "reset", .{ .inTools = false }, .init(m, whenPressed(resetActive)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "stop", .{ .held = true }, .init(m, whenPressed(park)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "orbit", .{ .held = true }, .init(m, whenPressed(toggleOrbit)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "previous", .{ .held = true }, .init(m, whenPressed(goBack)));
    m.ticks = m.api.phases().before(W.Update, .init(m, tick));
    if (m.ticks.table == null) return error.Closing;
    m.reset_key.enable(true);
}

pub fn stop(m: *Mover) void {
    inline for (.{ &m.ticks, &m.reset_key, &m.keys }) |x| {
        x.drop();
        x.* = .none;
    }
    m.end();
}

fn whenPressed(comptime function: fn (*Mover) void) fn (*Mover, W.InputEvent) void {
    return struct {
        fn heard(m: *Mover, e: W.InputEvent) void {
            if (e.what.get()) |what| if (what == .press) function(m);
        }
    }.heard;
}

// Asked from any thread

/// As its window opens or closes.
pub fn setOpen(m: *Mover, on: bool) void {
    if (m.is_open.load(.acquire) == on) return;
    if (!on) {
        m.park();
        m.aim(false);
    }
    m.is_open.store(on, .release);
}

/// The one Studio's picture is from, which is what's moved: the picked one, or else the one the game's seen from.
pub fn pictured(m: *const Mover) ?W.EntityId {
    return m.pickedCamera() orelse m.api.cameras().active();
}

/// Null for the game's.
pub fn pickedCamera(m: *const Mover) ?W.EntityId {
    const n = m.chosen.load(.acquire);
    if (n == 0) return null;
    const camera: W.EntityId = @fromBackingInt(n);
    const v = m.api.scene().view();
    if (v.table == null) return null;
    defer v.drop();
    return if (v.exists(camera)) camera else null;
}

/// Shows and moves `camera` from here on, or the game's for null.
pub fn choose(m: *Mover, camera: ?W.EntityId) void {
    m.chosen.store(if (camera) |x| @backingInt(x) else 0, .release);
}

/// Whether anything here can move it.
pub fn isPossible(m: *const Mover) bool {
    return m.places.canSet(m.pictured() orelse return false);
}

pub fn state(m: *Mover) State {
    if (m.placeNow() != null) return .moving;
    const camera = m.pictured() orelse return .game;
    return if (m.places.held(camera) != null or m.cameras.held(camera) != null) .parked else .game;
}

/// With the game's input, until it's parked.
pub fn fly(m: *Mover) void {
    if (m.isPossible()) m.flies.store(true, .release);
}

pub fn park(m: *Mover) void {
    m.flies.store(false, .release);
}

/// Studio's picture flies it while `on`, with the mouse from `dragged`.
pub fn aim(m: *Mover, on: bool) void {
    if (m.aimed.swap(on, .acq_rel) == on or on) return;
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.closer = 0;
}

/// In pixels, and the wheel in notches.
pub fn dragged(m: *Mover, x: f64, y: f64, wheel: f64) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    if (m.flight.table != null) m.flight.mouse(x, y, wheel);
}

/// Closer, in notches, while it's `aim`ed.
pub fn scroll(m: *Mover, notches: f64) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.closer += notches;
}

/// How long it takes to get to where it's told to be, in seconds.
pub fn settles(m: *Mover) f64 {
    return m.api.settings().of(W.Flying).get().smoothing;
}

/// The game has them back, as their plugin holds them.
pub fn reset(m: *Mover, cameras: []const W.EntityId) void {
    const moving = if (m.placeNow() != null) m.pictured() else null;
    for (cameras) |camera| if (camera == moving) m.lets_go.store(true, .release) else m.unset(camera);
}

fn resetActive(m: *Mover) void {
    m.reset(&.{m.pictured() orelse return});
    m.api.history().step("Reset camera");
}

fn unset(m: *Mover, camera: W.EntityId) void {
    m.places.letGo(camera) catch |err| std.log.warn("can't reset the camera: {t}", .{err});
    m.cameras.letGo(camera) catch |err| std.log.warn("can't reset the camera: {t}", .{err});
}

fn toggleOrbit(m: *Mover) void {
    if (m.orbits.load(.acquire)) return m.goFree();
    if (m.hasPicks()) return m.goAround();
    _ = m.api.toasts().push(.{ .kind = .info, .title = .from("Nothing to orbit"), .text = .from("Select something to orbit in Studio first.") });
}

pub fn goFree(m: *Mover) void {
    m.orbits.store(false, .release);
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
    m.asks.around = to;
    m.asks.point = null;
    m.asks.distance = null;
}

/// In Wraith's space.
pub fn setPoint(m: *Mover, to: Vec3d) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asks.point = to;
    if (m.pivot) |*x| x.at = to;
}

/// In metres.
pub fn setDistance(m: *Mover, to: f64) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asks.distance = to;
    if (m.pivot) |*x| x.distance = to;
}

pub fn pivotNow(m: *Mover) ?Pivot {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.pivot;
}

pub fn level(m: *Mover) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asks.levels = true;
}

fn goBack(m: *Mover) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asks.goes_back = true;
}

/// In radians.
pub fn setFov(m: *Mover, to: f64) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asks.fov = to;
}

/// In radians. Null while it isn't moving, or if the game doesn't say.
pub fn fovNow(m: *Mover) ?f64 {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.fov;
}

/// The position, as in `placeNow`.
pub fn setPlace(m: *Mover, to: Vec3d) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asks.place = to;
    // So the next drag starts from there
    if (m.place) |*x| x.at = to;
}

/// As `placeNow` has them.
pub fn setAngles(m: *Mover, to: Vec3d) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asks.angles = to;
    if (m.place) |*x| x.angles = to;
}

/// Null while Studio isn't moving it.
pub fn placeNow(m: *Mover) ?Place {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.place;
}

/// How `rotation`, in `camera`'s world, is turned, as `CameraView.angles`.
pub fn anglesOf(v: W.SceneView, camera: W.EntityId, rotation: Quatd) Vec3d {
    return v.toWraith(camera, .{ .position = .zero, .rotation = rotation }).rotation.normalize().angles();
}

/// The other way.
pub fn rotationOf(v: W.SceneView, camera: W.EntityId, angles: Vec3d) Quatd {
    return v.fromWraith(camera, .{ .position = .zero, .rotation = .fromAngles(angles) }).rotation.normalize();
}

// On the game's thread

fn tick(m: *Mover) void {
    if (m.lets_go.swap(false, .acq_rel)) return m.giveBack();
    const is_open = m.is_open.load(.acquire);
    if (is_open != m.was_open) {
        m.was_open = is_open;
        if (is_open) m.api.history().restore() else m.setAside();
    }
    const chosen = m.pickedCamera();
    // The one before is parked where it is
    if (m.control.table != null and chosen != m.moves) m.letGo();
    m.moves = chosen;
    const now = m.api.time().real();
    const from: W.FlyFrom = if (m.aimed.load(.acquire))
        .tools
    else if (m.flies.load(.acquire))
        .game
    else if (m.isAsked() or now < m.moves_till)
        .calls
    else {
        if (m.control.table != null) m.letGo();
        return;
    };
    if (!m.take(from)) return;
    const camera = m.control.camera() orelse return;
    const view = m.control.view() orelse return;
    if (m.last) |x| if (x.camera != camera) {
        // It isn't for the camera the game cut to
        if (from == .calls) {
            m.set(x);
            return m.end();
        }
        m.has_cut = true;
    };
    if (m.began == null) {
        m.began = view;
        if (from != .calls) {
            m.before = m.start_ orelse m.before;
            m.start_ = .{ .camera = camera, .view = view };
        }
    }
    const v = m.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    m.follow(v, camera, view, now);
    if (m.control.drawn()) |at| m.last = .{ .camera = camera, .at = at };
}

/// Added cameras stay, off, so what's set on them is still theirs.
fn setAside(m: *Mover) void {
    if (m.control.table != null) m.letGo();
    m.api.history().setAside(&[_]wraith.skry.String{.from("Wraith.AddedCameras")});
}

fn isAsked(m: *Mover) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    return m.asks.isAny();
}

/// Has the camera, flown with that input. False if it can't.
fn take(m: *Mover, from: W.FlyFrom) bool {
    if (m.control.table != null and m.from == from) return true;
    const control = if (m.control.table != null) m.control else m.api.cameras().control("Studio");
    if (control.table == null) return false;
    control.choose(m.moves);
    const last = m.flight;
    const target = if (last.table != null) last.target() else null;
    const flight = control.fly(from);
    if (flight.table != null) {
        if (target) |x| flight.goTo(x);
        if (m.orbit != null) flight.steer(.init(m, circle));
    }
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        m.control = control;
        m.flight = flight;
    }
    last.drop();
    m.from = from;
    m.keys.enable(from != .calls);
    if (flight.table == null) m.end();
    return flight.table != null;
}

/// Does what's asked, and says where the camera's going.
fn follow(m: *Mover, v: W.SceneView, camera: W.EntityId, view: W.CameraView, now: f64) void {
    const asks, const closer = asked: {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        defer m.asks = .{};
        defer m.closer = 0;
        break :asked .{ m.asks, m.closer };
    };
    if (asks.isAny()) m.moves_till = now + 3 * m.settles() + 0.1;
    if (closer != 0) m.flight.closer(closer);
    const back: ?W.CameraView = if (asks.goes_back) if (m.before) |x| (if (x.camera == camera) x.view else null) else null else null;
    if (back != null) m.goFree();
    if (asks.around) |to| if (m.middle(v, to)) |at| {
        m.begin(view, at);
        m.orbits.store(true, .release);
    };
    if (!m.orbits.load(.acquire)) {
        if (m.orbit != null) m.flight.steer(.none);
        m.orbit = null;
    } else if (m.orbit == null) {
        if (m.pivotNow()) |x| m.begin(view, x.at) else m.goFree();
    }
    if (m.orbit) |*o| {
        if (asks.point) |at| o.lookAt(at);
        if (asks.distance) |far| o.to_distance = Orbit.allowed(far);
        if (asks.angles) |x| o.turnTo(x);
        if (asks.fov) |x| o.setFov(x);
        if (asks.levels) o.level();
    } else if (back != null or asks.place != null or asks.angles != null or asks.fov != null or asks.levels) {
        var to = back orelse m.flight.target() orelse view;
        if (asks.place) |at| to.position = v.toWraith(camera, .{ .position = at, .rotation = .identity }).position;
        if (asks.angles) |x| to.angles = x;
        if (asks.levels) to.angles.z = 0;
        if (asks.fov) |x| if (to.fov.get() != null) {
            to.fov = .from(x);
        };
        m.flight.goTo(to);
    }
    const target = if (m.orbit) |o| o.target() else m.flight.target() orelse view;
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    // What's been asked since is newer
    if (m.asks.isAny()) return;
    m.fov = target.fov.get();
    m.place = .{ .at = v.fromWraith(camera, .{ .position = target.position, .rotation = .identity }).position, .angles = target.angles };
    if (m.orbit) |o| m.pivot = .{ .at = o.point(), .distance = o.to_distance };
}

/// Orbits `centre` from `view`.
fn begin(m: *Mover, view: W.CameraView, centre: Vec3d) void {
    const is_new = m.orbit == null;
    m.orbit = .start(view, centre);
    if (is_new) m.flight.steer(.init(m, circle));
}

/// Where Wraith's flight has the camera as it orbits.
fn circle(m: *Mover, in: W.FlightInput) ?W.CameraView {
    return if (m.orbit) |*o| o.step(in) else null;
}

/// Parks the camera, if it's been moved.
fn letGo(m: *Mover) void {
    const began = m.began;
    if (began) |from| if (m.control.camera()) |camera| if (m.control.view()) |to| if (m.control.drawn()) |at| {
        if (m.has_cut or !isSame(from, to)) m.set(.{ .camera = camera, .at = at });
    };
    m.end();
}

fn isSame(one: W.CameraView, other: W.CameraView) bool {
    const by = 1e-9;
    if (!one.position.approxEql(other.position, by) or !one.angles.approxEql(other.angles, by)) return false;
    return @abs((one.fov.get() orelse 0) - (other.fov.get() orelse 0)) < by;
}

/// Still driven, so the undo step starts from where the game had it.
fn set(m: *Mover, x: Drawn) void {
    m.places.set(x.camera, x.at.place) catch |err| return std.log.warn("can't park the camera: {t}", .{err});
    m.places.hold(x.camera, .pinned) catch {};
    if (x.at.lens.fov > 0) {
        m.cameras.set(x.camera, x.at.lens) catch {};
        m.cameras.hold(x.camera, .pinned) catch {};
    }
    m.api.history().step("Move camera");
}

fn giveBack(m: *Mover) void {
    const camera = m.movedCamera();
    m.flies.store(false, .release);
    m.goFree();
    m.end();
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        m.pivot = null;
        m.asks = .{};
    }
    m.unset(camera orelse return);
    m.api.history().step("Reset camera");
}

fn movedCamera(m: *Mover) ?W.EntityId {
    return if (m.control.table != null) m.control.camera() else m.pictured();
}

/// Without the camera.
fn end(m: *Mover) void {
    m.lock.lockUncancelable(io);
    const control = m.control;
    const flight = m.flight;
    m.control = .none;
    m.flight = .none;
    m.place = null;
    m.fov = null;
    m.lock.unlock(io);
    if (m.keys.table != null) m.keys.enable(false);
    flight.drop();
    control.drop();
    m.orbit = null;
    m.began = null;
    m.has_cut = false;
    m.last = null;
    m.moves_till = 0;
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
