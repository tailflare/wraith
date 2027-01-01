//! Moves one view's camera. Does nothing once the view has closed.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Flights = @import("Flights.zig");
const W = wraith.Wraith;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const Flight = @This();

pub const State = enum {
    game,

    /// By its view: flying, orbiting or on its way.
    moving,

    /// The camera stays where it was set.
    parked,
};

/// Where the camera is told to be, in its world's space.
pub const Place = struct {
    at: Vec3d,

    /// As in `CameraView.angles`.
    angles: Vec3d,
};

of: *Flights,

/// None once the view has closed.
control: W.CameraControl,

/// Its picture's width divided by its height, as last drawn.
shape: atomic.Value(f64) = .init(16.0 / 9.0),

fn on(x: *const Flight) ?W.CameraControl {
    return if (x.control.table == null) null else x.control;
}

/// The view's own, or else the game's active one.
pub fn camera(x: *const Flight) ?W.EntityId {
    const c = x.on() orelse return null;
    return c.camera() orelse x.of.api.cameras().active();
}

/// It follows the game's active camera.
pub fn isGames(x: *const Flight) bool {
    const c = x.on() orelse return false;
    return c.camera() == null;
}

/// Moves `one` from now on, or the game's active camera if null. The last one stays where it is.
pub fn choose(x: *Flight, one: ?W.EntityId) void {
    const c = x.on() orelse return;
    // Choosing the same camera again would stop it
    if (c.camera() != one) c.choose(one);
}

/// The camera can be moved.
pub fn isPossible(x: *const Flight) bool {
    return x.of.places.canSet(x.camera() orelse return false);
}

pub fn state(x: *const Flight) State {
    if (x.isMoving()) return .moving;
    const entity = x.camera() orelse return .game;
    return if (x.of.places.held(entity) != null or x.of.cameras.held(entity) != null) .parked else .game;
}

pub fn isMoving(x: *const Flight) bool {
    const c = x.on() orelse return false;
    return c.isActive();
}

/// With the game's input, until it's parked.
pub fn fly(x: *Flight) void {
    const c = x.on() orelse return;
    if (x.isPossible()) c.fly(true);
}

pub fn park(x: *Flight) void {
    if (x.on()) |c| c.fly(false);
}

/// With the game's input.
pub fn flies(x: *const Flight) bool {
    const c = x.on() orelse return false;
    return c.flying() == .game;
}

pub fn orbits(x: *const Flight) bool {
    return x.pivot() != null;
}

pub fn goFree(x: *Flight) void {
    if (x.on()) |c| c.orbit(null);
}

/// Around the selection, unless that's only cameras.
pub fn goAround(x: *Flight) void {
    if (x.isPossible() and x.of.hasPicks()) x.of.ask(.{ .flight = x, .around = .picks });
}

pub fn goAroundOne(x: *Flight, one: W.Pick) void {
    x.of.ask(.{ .flight = x, .around = .{ .one = one } });
}

/// Frames the whole selection, unless it's only cameras.
pub fn frame(x: *Flight) void {
    if (x.isPossible() and x.of.hasPicks()) x.of.ask(.{ .flight = x, .around = .picks, .how = .frames });
}

/// Moves the selection to the camera, as far away as it'd be framed.
pub fn bring(x: *Flight) void {
    if (x.of.hasPicks()) x.of.ask(.{ .flight = x, .around = .picks, .how = .brings });
}

/// Turns to the selection, unless that's only cameras.
pub fn face(x: *Flight) void {
    if (x.isPossible() and x.of.hasPicks()) x.of.ask(.{ .flight = x, .around = .picks, .how = .turns });
}

pub fn pivot(x: *const Flight) ?W.CameraOrbit {
    const c = x.on() orelse return null;
    return c.orbiting();
}

/// In Wraith's space.
pub fn setPoint(x: *Flight, to: Vec3d) void {
    if (x.on()) |c| c.orbit(.{ .at = to });
}

/// In metres.
pub fn setDistance(x: *Flight, to: f64) void {
    const now = x.pivot() orelse return;
    x.control.orbit(.{ .at = now.at, .distance = .from(to) });
}

/// Where it's going, or is if nothing moves it.
fn view(x: *const Flight) ?W.CameraView {
    const c = x.on() orelse return null;
    if (c.target()) |to| return to;
    const entity = x.camera() orelse return null;
    const v = x.of.api.scene().view();
    if (v.table == null) return null;
    defer v.drop();
    const at = x.of.places.read(v, entity) orelse return null;
    return viewOf(v, entity, at.*);
}

/// For a camera at `at` in its world.
pub fn viewOf(v: W.SceneView, entity: W.EntityId, at: W.Transform) W.CameraView {
    const there = v.toWraith(entity, .{ .position = at.position, .rotation = at.rotation });
    return .{ .position = there.position, .angles = there.rotation.normalize().angles() };
}

pub fn level(x: *Flight) void {
    var to = x.view() orelse return;
    to.angles.z = 0;
    x.control.goTo(to);
}

/// In radians.
pub fn setFov(x: *Flight, to: f64) void {
    var there = x.view() orelse return;
    there.fov = .from(to);
    x.control.goTo(there);
}

/// In radians. Null if it isn't moving or the game doesn't say.
pub fn fov(x: *const Flight) ?f64 {
    if (!x.isMoving()) return null;
    return (x.control.target() orelse return null).fov.get();
}

/// The position, as in `place`.
pub fn setPlace(x: *Flight, to: Vec3d) void {
    var there = x.view() orelse return;
    const entity = x.camera() orelse return;
    const v = x.of.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    there.position = v.toWraith(entity, .{ .position = to, .rotation = .identity }).position;
    x.control.goTo(there);
}

/// As in `place`.
pub fn setAngles(x: *Flight, to: Vec3d) void {
    var there = x.view() orelse return;
    there.angles = to;
    x.control.goTo(there);
}

/// Null while it isn't moving.
pub fn place(x: *const Flight) ?Place {
    if (!x.isMoving()) return null;
    const to = x.control.target() orelse return null;
    const entity = x.camera() orelse return null;
    const v = x.of.api.scene().view();
    if (v.table == null) return null;
    defer v.drop();
    return .{ .at = v.fromWraith(entity, .{ .position = to.position, .rotation = .identity }).position, .angles = to.angles };
}

/// As `CameraView.angles`, for a `rotation` in `entity`'s world.
pub fn anglesOf(v: W.SceneView, entity: W.EntityId, rotation: Quatd) Vec3d {
    return v.toWraith(entity, .{ .position = .zero, .rotation = rotation }).rotation.normalize().angles();
}

/// The reverse of `anglesOf`.
pub fn rotationOf(v: W.SceneView, entity: W.EntityId, angles: Vec3d) Quatd {
    return v.fromWraith(entity, .{ .position = .zero, .rotation = .fromAngles(angles) }).rotation.normalize();
}
