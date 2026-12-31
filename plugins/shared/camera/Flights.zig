//! The cameras a tool's views move. One that comes to rest is parked as an edit, which can be undone.

const std = @import("std");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Flight = @import("Flight.zig");
const Steps = @import("../Steps.zig");
const pose = @import("../scene/pose.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Vec3d = math.Vec3d;

const Flights = @This();

const io = @import("shared_builtin").io;

pub const Around = union(enum) {
    picks,
    one: W.Pick,
};

/// To be done on the game's thread.
const Ask = struct { flight: *Flight, around: Around, only_turns: bool = false };

a: std.mem.Allocator,
api: W.Api,

/// What the controls are for, like `Studio`.
title: []const u8,

steps: *Steps,
selection: W.Selection,
cameras: W.Components(W.Camera) = .none,
places: W.Components(W.Transform) = .none,
boxes: W.Components(W.Bounds) = .none,
ticks: Skry.Owned = .none,

/// For the first view, open or not.
first: Flight = undefined,

/// For what follows.
lock: std.Io.Mutex = .init,

/// Those of the other views, and closed ones to use again, as a panel may still have one.
others: std.ArrayList(*Flight) = .empty,

/// That of the view last used. Null for `first`.
used: ?*Flight = null,

asked: ?Ask = null,

/// Where the last camera that was moved started.
before: ?struct { camera: W.EntityId, view: W.CameraView } = null,

/// It can't be moved after this.
pub fn start(m: *Flights) error{Closing}!void {
    const scene = m.api.scene();
    m.cameras = scene.components(W.Camera);
    m.places = scene.components(W.Transform);
    m.boxes = scene.components(W.Bounds);
    m.first = .{ .of = m, .control = .none };
    m.first.control = try m.newControl();
    m.ticks = m.api.phases().before(W.Update, .init(m, tick));
    if (m.ticks.table == null) return error.Closing;
}

/// Once its views are gone.
pub fn stop(m: *Flights) void {
    m.ticks.drop();
    m.ticks = .none;
    m.first.control.drop();
    m.first.control = .none;
    for (m.others.items) |x| {
        x.control.drop();
        m.a.destroy(x);
    }
    m.others.deinit(m.a);
}

fn newControl(m: *Flights) error{Closing}!W.CameraControl {
    const control = m.api.cameras().control(m.title);
    if (control.table == null) return error.Closing;
    control.rests(.init(m, parked));
    return control;
}

/// For a view of `camera`, or of the game's for null, until `remove`.
pub fn add(m: *Flights, camera: ?W.EntityId) error{ OutOfMemory, Closing }!*Flight {
    const control = try m.newControl();
    errdefer control.drop();
    control.choose(camera);
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const x = for (m.others.items) |x| {
        if (x.control.table == null) break x;
    } else new: {
        try m.others.ensureUnusedCapacity(m.a, 1);
        const x = try m.a.create(Flight);
        m.others.appendAssumeCapacity(x);
        break :new x;
    };
    x.* = .{ .of = m, .control = control };
    return x;
}

pub fn remove(m: *Flights, x: *Flight) void {
    const control = x.control;
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        x.control = .none;
        if (m.used == x) m.used = null;
        if (m.asked) |ask_| if (ask_.flight == x) {
            m.asked = null;
        };
    }
    control.drop();
}

/// That of the view last used. The tool's thread only.
pub fn now(m: *Flights) *Flight {
    return m.used orelse &m.first;
}

/// Its view's in use.
pub fn use(m: *Flights, x: *Flight) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.used = if (x == &m.first) null else x;
}

pub fn ask(m: *Flights, what: Ask) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.asked = what;
}

/// The camera of any view is moving.
pub fn isMoving(m: *Flights) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    for (m.others.items) |x| if (x.isMoving()) return true;
    return m.first.isMoving();
}

/// Whether a view moves `camera`.
fn moves(m: *Flights, camera: W.EntityId) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    for (m.others.items) |x| if (x.isMoving() and x.camera() == camera) return true;
    return m.first.isMoving() and m.first.camera() == camera;
}

/// The one that's flown. Under the lock.
pub fn flown(m: *Flights) ?*Flight {
    if (m.first.control.flying() != null) return &m.first;
    return for (m.others.items) |x| {
        if (x.control.table != null and x.control.flying() != null) break x;
    } else null;
}

/// They're parked where they are.
pub fn parkAll(m: *Flights) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.first.park();
    for (m.others.items) |x| x.park();
}

/// The game has every camera back.
pub fn letGo(m: *Flights) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    letGoOf(&m.first);
    for (m.others.items) |x| letGoOf(x);
}

fn letGoOf(x: *Flight) void {
    if (x.control.table == null) return;
    x.control.orbit(null);
    x.control.letGo();
}

/// Back to where the last flight started.
pub fn goBack(m: *Flights) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const x = m.flown() orelse return;
    const to = m.before orelse return;
    if (to.camera != x.camera()) return;
    x.control.orbit(null);
    x.control.goTo(to.view);
}

/// Whether something other than a camera is selected.
pub fn hasPicks(m: *const Flights) bool {
    const v = m.api.scene().view();
    if (v.table == null) return false;
    defer v.drop();
    for (m.selection.all()) |pick| if (pick.entity != W.game_entity and m.cameras.read(v, pick.entity) == null) return true;
    return false;
}

/// The orbit point of the view in use, in its world, if only its camera is selected. For `Marks.circled`.
pub fn circled(ctx: *anyopaque, view: W.SceneView) ?Vec3d {
    const m: *Flights = @ptrCast(@alignCast(ctx));
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const x = m.now();
    const picks = m.selection.all();
    if (picks.len != 1 or x.camera() != picks[0].entity) return null;
    const pivot = x.pivot() orelse return null;
    return view.fromWraith(picks[0].entity, .{ .position = pivot.at, .rotation = .identity }).position;
}

// Edits to cameras

/// Whether the edits to them, but a moving one's, are all pinned. Null with none.
pub fn pinned(m: *Flights, entities: []const W.EntityId) ?bool {
    var is_any = false;
    for (entities) |entity| {
        if (m.moves(entity)) continue;
        for ([_]?W.Held{ m.places.held(entity), m.cameras.held(entity) }) |held| {
            is_any = is_any or held != null;
            if (held != null and held != .pinned) return false;
        }
    }
    return if (is_any) true else null;
}

/// Pins where they are and their lenses, or has them follow the game from there, but a moving one's.
pub fn togglePin(m: *Flights, entities: []const W.EntityId) void {
    const on = !(m.pinned(entities) orelse false);
    const held: skry.Opt(W.Held) = if (on) .from(.pinned) else .none;
    for (entities) |entity| {
        if (m.moves(entity)) continue;
        m.places.hold(entity, held.get()) catch |err| std.log.warn("can't pin the camera: {t}", .{err});
        m.cameras.hold(entity, held.get()) catch |err| std.log.warn("can't pin the camera: {t}", .{err});
    }
    if (!on) m.steps.did("Unpin camera");
}

/// Whether any has edits or is moving.
pub fn canReset(m: *Flights, entities: []const W.EntityId) bool {
    for (entities) |entity| if (m.moves(entity)) return true;
    return m.pinned(entities) != null;
}

/// The game has them back, as their plugin holds them. The caller makes the step.
pub fn reset(m: *Flights, entities: []const W.EntityId) void {
    {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        stopIn(&m.first, entities);
        for (m.others.items) |x| stopIn(x, entities);
    }
    for (entities) |entity| {
        m.places.letGo(entity) catch |err| std.log.warn("can't reset the camera: {t}", .{err});
        m.cameras.letGo(entity) catch |err| std.log.warn("can't reset the camera: {t}", .{err});
    }
}

/// If it moves one of them.
fn stopIn(x: *Flight, entities: []const W.EntityId) void {
    if (!x.isMoving()) return;
    if (std.mem.findScalar(W.EntityId, entities, x.camera() orelse return) != null) letGoOf(x);
}

// On the game's thread

fn tick(m: *Flights) void {
    const it = asked: {
        m.lock.lockUncancelable(io);
        defer m.lock.unlock(io);
        defer m.asked = null;
        break :asked m.asked orelse return;
    };
    const at = at: {
        const v = m.api.scene().view();
        if (v.table == null) return;
        defer v.drop();
        break :at m.middle(v, it.around) orelse return;
    };
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const control = it.flight.control;
    if (control.table == null) return;
    if (it.only_turns) return control.face(at);
    // Turns to it, also from something else
    control.orbit(null);
    control.orbit(.{ .at = at });
}

/// Still driven, so the undo step starts from where the game had it.
fn parked(m: *Flights, x: W.CameraRest) void {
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

fn middle(m: *const Flights, v: W.SceneView, of: Around) ?Vec3d {
    return switch (of) {
        .picks => m.middleOfPicks(v),
        .one => |one| m.middleOf(v, one),
    };
}

/// The middle of everything selected, in Wraith's space: bones by position, the rest by their box.
fn middleOfPicks(m: *const Flights, v: W.SceneView) ?Vec3d {
    var sum: Vec3d = .zero;
    var count: f64 = 0;
    for (m.selection.all()) |pick| {
        sum = sum.add(m.middleOf(v, pick) orelse continue);
        count += 1;
    }
    return if (count > 0) sum.scale(1 / count) else null;
}

fn middleOf(m: *const Flights, v: W.SceneView, pick: W.Pick) ?Vec3d {
    // It can't orbit itself
    if (pick.entity == W.game_entity or m.cameras.raw(pick.entity) != null) return null;
    const at: Vec3d = if (pick.part.get()) |id| bone: {
        const scene = m.api.scene();
        const i = pose.indexOf(pose.bonesOf(scene, v, pick.entity), id) orelse return null;
        const worlds = pose.worldsOf(scene, v, pick.entity);
        break :bone if (i < worlds.len) worlds[i].getTranslation() else return null;
    } else if (m.boxes.raw(pick.entity)) |box| box.min.lerp(box.max, 0.5) else (m.places.raw(pick.entity) orelse return null).position;
    return v.toWraith(pick.entity, .{ .position = at, .rotation = .identity }).position;
}
