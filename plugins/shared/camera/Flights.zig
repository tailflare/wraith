//! The cameras a tool's views move. One that comes to rest is parked as an edit, which can be undone.

const std = @import("std");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Flight = @import("Flight.zig");
const framing = @import("framing.zig");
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

/// For the game's thread.
const Ask = struct { flight: *Flight, around: Around, how: enum { orbits, turns, frames, brings } = .orbits };

/// The size framed around a bone or a place, in metres.
const around_part = 0.15;

/// The size framed around an entity without a box, in metres.
const around_entity = 0.5;

/// The farthest that moved things can be, as a multiple of the framed distance.
const furthest = 3;

/// Tried in turn until it fits in the picture.
const further = [_]f64{ 1, 1.25, 1.5, 2, 2.5, furthest };

/// In radians, if the game doesn't say.
const usual_fov = std.math.degreesToRadians(50);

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

/// The first view's, whether it's open or not.
first: Flight = undefined,

/// Guards the fields below.
lock: std.Io.Mutex = .init,

/// The other views' flights. Closed ones are reused, as a panel may still have one.
others: std.ArrayList(*Flight) = .empty,

/// The last used view's. Null for `first`.
used: ?*Flight = null,

asked: ?Ask = null,

/// Where the last camera that was moved started.
before: ?struct { camera: W.EntityId, view: W.CameraView } = null,

/// Must not move in memory after this.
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

/// Call once its views are gone.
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

/// For a view of `camera`, or of the game's if null, until `remove`.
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
        }
    }
    control.drop();
}

/// The last used view's. Tool's thread only.
pub fn now(m: *Flights) *Flight {
    return m.used orelse &m.first;
}

/// Its view is in use.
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

pub fn isMoving(m: *Flights) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    for (m.others.items) |x| if (x.isMoving()) return true;
    return m.first.isMoving();
}

fn moves(m: *Flights, camera: W.EntityId) bool {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    for (m.others.items) |x| if (x.isMoving() and x.camera() == camera) return true;
    return m.first.isMoving() and m.first.camera() == camera;
}

/// The one being flown. Call with the lock held.
pub fn flown(m: *Flights) ?*Flight {
    if (m.first.control.flying() != null) return &m.first;
    return for (m.others.items) |x| {
        if (x.control.table != null and x.control.flying() != null) break x;
    } else null;
}

pub fn parkAll(m: *Flights) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.first.park();
    for (m.others.items) |x| x.park();
}

/// Gives every camera back to the game.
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

/// All edits to the cameras are pinned, skipping moving ones. Null without edits.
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

/// Pins places and lenses, or lets them follow the game from there. Skips moving cameras.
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

/// Any has edits or is moving.
pub fn canReset(m: *Flights, entities: []const W.EntityId) bool {
    for (entities) |entity| if (m.moves(entity)) return true;
    return m.pinned(entities) != null;
}

/// Back to the game, as their plugin holds them. The caller makes the undo step.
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

/// If it moves one of `entities`.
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
    const v = m.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    if (it.how == .brings) return m.bring(v, it.flight) catch |err| std.log.warn("can't move it to the camera: {t}", .{err});
    const at = m.middle(v, it.around) orelse return;
    const box = if (it.how == .frames) m.boxOfPicks(v) else undefined;
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const control = it.flight.control;
    if (control.table == null) return;
    switch (it.how) {
        .turns => control.face(at),
        .frames => {
            const to = m.framed(v, it.flight, box) orelse return control.face(at);
            control.orbit(null);
            control.goTo(to);
        },
        .orbits => {
            // So it turns even while orbiting something else
            control.orbit(null);
            control.orbit(.{ .at = at });
        },
        .brings => unreachable,
    }
}

/// Moves the selection in front of the camera as one. Things with a box stand on the nearest visible floor, if it's near enough.
fn bring(m: *Flights, v: W.SceneView, x: *const Flight) !void {
    const scene = m.api.scene();
    const seen = m.seenBy(v, x) orelse return;
    var box: framing.Box = .{};
    var wholes: std.ArrayList(W.EntityId) = .empty;
    defer wholes.deinit(m.a);
    var parts: std.ArrayList(W.Pick) = .empty;
    defer parts.deinit(m.a);
    for (m.selection.all()) |pick| {
        if (pick.entity == W.game_entity or m.cameras.raw(pick.entity) != null) continue;
        if (pose.placeOf(v, pick) != null) {
            try parts.append(m.a, pick);
            m.addTo(&box, v, pick);
            continue;
        }
        // Bones move their whole character
        const whole = pose.topOf(scene, v, pick.entity);
        if (!m.places.canSet(whole) or std.mem.findScalar(W.EntityId, wholes.items, whole) != null) continue;
        try wholes.append(m.a, whole);
        m.addTo(&box, v, .{ .entity = whole });
    }
    const middle_now = box.middle() orelse return;
    const way = framing.ahead(seen.view, box, seen.fov, seen.shape) orelse return;
    const floating = seen.view.position.add(way).sub(middle_now);

    var base = middle_now;
    var stands = false;
    for (wholes.items) |one| {
        if (m.boxes.raw(one) == null) continue;
        const low = v.toWraith(one, m.places.raw(one) orelse continue).position.y;
        base.y = if (stands) @min(base.y, low) else low;
        stands = true;
    }
    const by = if (!stands) floating else for (further) |times| {
        const to = seen.view.position.add(way.scale(times)).sub(middle_now);
        const stood = standing(scene, v, seen, base, to, furthest * way.length(), wholes.items) orelse break floating;
        if (middle_now.add(stood).distance(seen.view.position) > furthest * way.length()) continue;
        const reaches = framing.filled(seen.view, box.movedBy(stood), seen.fov, seen.shape) orelse continue;
        if (@max(reaches[0], reaches[1]) <= 1) break stood;
    } else standing(scene, v, seen, base, floating, 1, wholes.items) orelse floating;

    for (wholes.items) |one| try m.places.set(one, movedBy(v, one, m.places.raw(one) orelse continue, by));
    for (parts.items) |pick| {
        const place = pose.placeOf(v, pick) orelse continue;
        // It moves with what it's beside
        if (std.mem.findScalar(W.EntityId, wholes.items, place.place.on.get() orelse pick.entity) != null) continue;
        try scene.movePlace(pick.entity, place.part, movedBy(v, pick.entity, place.at, by));
    }
    m.api.history().step("Move to camera");
}

/// How far to move `base` for a free spot near `base + by`, which is in front of the camera.
fn standing(scene: W.Scene, v: W.SceneView, seen: Seen, base: Vec3d, by: Vec3d, below: f64, moving: []const W.EntityId) ?Vec3d {
    const near = v.fromWraith(W.game_entity, .{ .position = base.add(by) }).position;
    const from = v.fromWraith(W.game_entity, .{ .position = seen.view.position }).position;
    const spot = scene.freeSpot(.{ .near = near, .from = .from(from), .below = below, .moving = .from(moving) }) orelse return null;
    return v.toWraith(W.game_entity, .{ .position = spot }).position.sub(base);
}

/// `by` is in Wraith's space.
fn movedBy(v: W.SceneView, entity: W.EntityId, at: W.Transform, by: Vec3d) W.Transform {
    var there = v.toWraith(entity, at);
    there.position = there.position.add(by);
    var to = at;
    to.position = v.fromWraith(entity, there).position;
    return to;
}

const Seen = struct { view: W.CameraView, fov: f64, shape: f64 };

/// How `x`'s camera sees now, or will once it arrives.
fn seenBy(m: *const Flights, v: W.SceneView, x: *const Flight) ?Seen {
    const entity = x.camera() orelse return null;
    const view = x.control.target() orelse Flight.viewOf(v, entity, m.places.raw(entity) orelse return null);
    const lens_fov = if (m.cameras.raw(entity)) |lens| lens.fov else 0;
    return .{ .view = view, .fov = view.fov.get() orelse if (lens_fov > 0) lens_fov else usual_fov, .shape = x.shape.load(.acquire) };
}

fn framed(m: *const Flights, v: W.SceneView, x: *const Flight, box: framing.Box) ?W.CameraView {
    const seen = m.seenBy(v, x) orelse return null;
    return framing.frame(seen.view, box, seen.fov, seen.shape);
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

/// Around everything selected, in Wraith's space.
fn boxOfPicks(m: *const Flights, v: W.SceneView) framing.Box {
    var out: framing.Box = .{};
    for (m.selection.all()) |pick| m.addTo(&out, v, pick);
    return out;
}

fn addTo(m: *const Flights, out: *framing.Box, v: W.SceneView, pick: W.Pick) void {
    const at = m.middleOf(v, pick) orelse return;
    if (pick.part.get() != null) return out.addAround(at, around_part);
    const raw = m.boxes.raw(pick.entity) orelse return out.addAround(at, around_entity);
    const box: framing.Box = .{ .low = raw.min, .high = raw.max };
    for (box.corners()) |corner| out.add(v.toWraith(pick.entity, .{ .position = corner, .rotation = .identity }).position);
    // Some are flat or empty
    out.addAround(at, around_part);
}

fn middleOf(m: *const Flights, v: W.SceneView, pick: W.Pick) ?Vec3d {
    // It can't orbit itself
    if (pick.entity == W.game_entity or m.cameras.raw(pick.entity) != null) return null;
    const at: Vec3d = if (pick.part.get()) |id| bone: {
        const scene = m.api.scene();
        const i = pose.indexOf(pose.bonesOf(scene, v, pick.entity), id) orelse break :bone (pose.placeOf(v, pick) orelse return null).at.position;
        const worlds = pose.worldsOf(scene, v, pick.entity);
        break :bone if (i < worlds.len) worlds[i].getTranslation() else return null;
    } else if (m.boxes.raw(pick.entity)) |box| box.min.lerp(box.max, 0.5) else (m.places.raw(pick.entity) orelse return null).position;
    return v.toWraith(pick.entity, .{ .position = at, .rotation = .identity }).position;
}
