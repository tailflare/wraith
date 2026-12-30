//! Studio's camera controls under the picture, and the selected cameras' numbers.

const std = @import("std");
const wraith = @import("wraith");
const Mover = @import("Mover.zig");
const Details = @import("Details.zig");
const Marks = @import("Marks.zig");
const Steps = @import("Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Vec3d = @import("wraith_math").Wraith.Math.Vec3d;

const Camera = @This();

a: std.mem.Allocator,
api: W.Api,
mover: *Mover,
steps: *Steps,
marks: *Marks,

const degrees = 180.0 / std.math.pi;

/// A line of the window's, always as high.
pub fn strip(p: *Camera, ui: Ui.View) void {
    const active = p.mover.pictured();
    const can = active != null and p.mover.isPossible();
    ui.with(.{ .key = .from("who"), .width = 92, .icon = .from("video"), .cut = true, .tone = if (p.mover.state() == .game) .soft else .warning }).text(if (!can) "Can't move" else p.said());
    p.whose(ui, can);
    p.modes(ui, can);
    const has_picks = p.mover.hasPicks();
    ui.with(.{ .key = .from("face"), .enabled = can and has_picks, .icon = .from("scan-eye"), .tip = .from(if (has_picks) "Turn to the selection from here. [[key:G]]" else "Select something to face first") }).button("Face selected", .init(p.mover, Mover.face));
    const entity = active orelse return;
    const pinned = p.pinnedOf(&.{entity});
    ui.with(.{ .key = .from("pin"), .icon = .from("pin"), .on = pinned orelse false, .enabled = pinned != null, .tip = .from(pin_tip) }).button("", .init(p, pinActive));
    ui.with(.{ .key = .from("reset"), .icon = .from("rotate-ccw"), .enabled = p.canReset(&.{entity}), .tip = .from(reset_tip) }).button("", .init(p, resetActive));
    const fast = ui.with(.{ .key = .from("speed"), .spacing = 6 }).row();
    fast.with(.{ .tone = .soft }).text("Speed");
    fast.with(.{ .key = .from("value"), .width = 92, .tip = .from("How fast it flies. Hold the right button and scroll to change it") }).number("", p.api.settings().of(W.Flying).get().speed, .{ .min = 0.1, .max = 100, .step = 0.1, .unit = .from(" m/s") }, .init(p, setSpeed));
    ui.with(.{ .key = .from("more"), .icon = .from("sliders-horizontal"), .tip = .from("Select the camera to see more in Details") }).button("", .init(p, pickIt));
}

/// Whether it's a camera, also with no value read yet.
pub fn isCamera(v: W.SceneView, entity: W.EntityId) bool {
    return std.mem.findScalar(W.EntityId, v.having(W.Camera), entity) != null;
}

pub const pin_tip = "Pinned stays where it is. Unpinned follows the game from there";

/// Whether the edits to them, but a flying one's, are all pinned. Null with none.
pub fn pinnedOf(p: *Camera, entities: []const W.EntityId) ?bool {
    const c = p.mover;
    const flown = if (c.placeNow() != null) c.pictured() else null;
    var is_any = false;
    for (entities) |entity| {
        if (entity == flown) continue;
        for ([_]?W.Held{ c.places.held(entity), c.cameras.held(entity) }) |held| {
            is_any = is_any or held != null;
            if (held != null and held != .pinned) return false;
        }
    }
    return if (is_any) true else null;
}

/// Pins where they are and their lenses, or has them follow the game from there, but a flying one's.
pub fn pin(p: *Camera, entities: []const W.EntityId, on: bool) void {
    const c = p.mover;
    const flown = if (c.placeNow() != null) c.pictured() else null;
    const held: skry.Opt(W.Held) = if (on) .from(.pinned) else .none;
    for (entities) |entity| {
        if (entity == flown) continue;
        c.places.hold(entity, held.get()) catch |err| std.log.warn("can't pin the camera: {t}", .{err});
        c.cameras.hold(entity, held.get()) catch |err| std.log.warn("can't pin the camera: {t}", .{err});
    }
}

/// Pins or unpins all of them.
pub fn togglePin(p: *Camera, entities: []const W.EntityId) void {
    const on = !(p.pinnedOf(entities) orelse false);
    p.pin(entities, on);
    if (!on) p.steps.did("Unpin camera");
}

fn pinActive(p: *Camera) void {
    p.togglePin(&.{p.mover.pictured() orelse return});
}

pub const reset_tip = "Reset to how the game has it";

/// Whether any has edits or is flown.
pub fn canReset(p: *Camera, entities: []const W.EntityId) bool {
    const moving = if (p.mover.placeNow() != null) p.mover.pictured() else null;
    for (entities) |entity| if (entity == moving) return true;
    return p.pinnedOf(entities) != null;
}

pub fn reset(p: *Camera, entities: []const W.EntityId) void {
    p.mover.reset(entities);
    p.steps.did("Reset camera");
}

pub fn resetActive(p: *Camera) void {
    p.reset(&.{p.mover.pictured() orelse return});
}

fn said(p: *Camera) []const u8 {
    return switch (p.mover.state()) {
        .game => if (p.mover.pickedCamera() == null) "Game" else "Not moved",
        .moving => if (p.mover.orbits()) "Orbiting" else "Flying",
        .parked => "Parked",
    };
}

fn whose(p: *Camera, ui: Ui.View, can: bool) void {
    const c = p.mover;
    if (c.flies()) ui.with(.{ .key = .from("fly"), .width = 84, .tone = .main, .icon = .from("square-parking"), .tip = .from("Keeps the camera where it is and gives the controls back to the game") }).button("Park", .init(c, Mover.park)) else ui.with(.{ .key = .from("fly"), .width = 84, .tone = .main, .enabled = can, .icon = .from("send"), .tip = .from("Fly with the game's keyboard, mouse or controller. You can also hold the right button on the picture") }).button("Fly", .init(c, Mover.fly));
}

fn modes(p: *Camera, ui: Ui.View, can: bool) void {
    const orbits = p.mover.orbits();
    const joined = ui.with(.{ .key = .from("way"), .spacing = 0 }).row();
    joined.with(.{ .key = .from("free"), .on = !orbits, .enabled = can, .tip = .from("Fly anywhere. Scroll to move forward and back") }).button("Free", .init(p.mover, Mover.goFree));
    joined.with(.{ .key = .from("orbit"), .on = orbits, .enabled = can and (orbits or p.mover.hasPicks()), .tip = .from(if (orbits or p.mover.hasPicks()) "Circle the selection. Scroll to move closer or further" else "Select something to orbit first") }).button("Orbit", .init(p.mover, Mover.goAround));
}

fn pickIt(p: *Camera) void {
    if (p.mover.pictured()) |camera| p.marks.picker.set(&[_]W.Pick{.{ .entity = camera }});
}

/// Details for the selected cameras: actions for the active one, then their numbers and flight settings.
pub fn build(p: *Camera, ui: Ui.View, picks: []const W.Pick) void {
    const c = p.mover;
    const is_active = picks.len == 1 and c.pictured() == picks[0].entity;
    const can = is_active and c.isPossible();
    if (is_active) {
        p.whose(ui.with(.{ .key = .from("now"), .spacing = 4 }).named(p.said()), can);
        p.modes(ui.with(.{ .key = .from("mode"), .spacing = 4 }).named("Mode"), can);
        if (c.orbits()) ui.with(.{ .key = .from("orbit") }).live(1, .init(p, orbit));
    }
    if (Sees.make(p, picks)) |sees| ui.with(.{ .key = .from("sees") }).live(1, .owned(sees, Sees.build, Sees.drop)) else |_| {}
    if (!is_active) return;
    const feel = p.api.settings().of(W.Flying).get();
    const flight = ui.with(.{ .key = .from("flight"), .size = .small, .spacing = 6 }).section("Flying");
    flight.with(.{ .key = .from("speed") }).named("Speed").with(.{ .grow = 1 }).number("", feel.speed, .{ .min = 0.1, .max = 100, .step = 0.1, .unit = .from(" m/s") }, .init(p, setSpeed));
    flight.slider("Smoothing", feel.smoothing, .{ .min = 0, .max = 2, .step = 0.05, .unit = .from(" s") }, .init(p, changes("smoothing")));
    flight.slider("Mouse", feel.mouse, .{ .min = 0.01, .max = 1, .step = 0.01, .unit = .from("°") }, .init(p, changes("mouse")));
    flight.with(.{ .key = .from("level"), .enabled = can, .tip = .from("Remove roll") }).button("Level", .init(c, Mover.level));
}

/// What it orbits, and the distance.
fn orbit(p: *Camera, in: Ui.View) void {
    const c = p.mover;
    const pivot = c.pivotNow() orelse return;
    const v = p.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    const camera = c.pictured() orelse return;
    const ui = in.with(.{ .spacing = 6 }).column();
    const at = v.fromWraith(camera, .{ .position = pivot.at, .rotation = .identity }).position;
    const point = ui.with(.{ .key = .from("point"), .spacing = 4 }).named("Point");
    point.with(.{ .tip = .from("What it looks at. You can also drag it in the picture") }).vectors(&[_]Vec3d{at}, .{ .speed = 0.01 * @as(f64, v.worldOf(camera).unitsPerMetre) }, .init(p, setPoint));
    point.with(.{ .key = .from("choose"), .icon = .from("crosshair"), .on = p.marks.picking.load(.acquire) and p.marks.for_orbit.load(.acquire), .tip = .from("Orbit something else. Click it in the picture or the game") }).button("", .init(p.marks, Marks.chooseOrbit));
    const far = ui.with(.{ .key = .from("distance"), .spacing = 4 }).named("Distance");
    far.with(.{ .grow = 1, .tip = .from("") }).number("", pivot.distance.get() orelse 0, .{ .min = 0.2, .max = 100, .speed = 0.02, .unit = .from(" m") }, .init(p, setDistance));
}

fn setPoint(p: *Camera, to: []const Vec3d) void {
    const v = p.api.scene().view();
    if (v.table == null or to.len != 1) return;
    defer v.drop();
    const camera = p.mover.pictured() orelse return;
    p.mover.setPoint(v.toWraith(camera, .{ .position = to[0], .rotation = .identity }).position);
}

fn setDistance(p: *Camera, to: f64) void {
    p.mover.setDistance(to);
}

fn setSpeed(p: *Camera, to: f64) void {
    changes("speed")(p, to);
}

fn changes(comptime field: []const u8) fn (*Camera, f64) void {
    return struct {
        fn changed(p: *Camera, to: f64) void {
            const setting = p.api.settings().of(W.Flying);
            var feel = setting.get();
            @field(feel, field) = to;
            setting.set(feel);
        }
    }.changed;
}

/// Their position, rotation and field of view, where they all match.
const Sees = struct {
    of: *Camera,
    entities: []const W.EntityId,
    places: []Vec3d,

    /// In degrees: up, right, and tipped to the left.
    angles: []Vec3d,

    fovs: []f64,

    fn make(p: *Camera, picks: []const W.Pick) !*Sees {
        const x = try p.a.create(Sees);
        errdefer p.a.destroy(x);
        const entities = try Details.entitiesOf(p.a, picks);
        errdefer p.a.free(entities);
        const places = try p.a.alloc(Vec3d, entities.len);
        errdefer p.a.free(places);
        const angles = try p.a.alloc(Vec3d, entities.len);
        errdefer p.a.free(angles);
        const fovs = try p.a.alloc(f64, entities.len);
        errdefer p.a.free(fovs);
        x.* = .{ .of = p, .entities = entities, .places = places, .angles = angles, .fovs = fovs };
        return x;
    }

    fn drop(x: *Sees) void {
        const a = x.of.a;
        a.free(x.entities);
        a.free(x.places);
        a.free(x.angles);
        a.free(x.fovs);
        a.destroy(x);
    }

    fn build(x: *Sees, ui: Ui.View) void {
        const c = x.of.mover;
        const v = x.of.api.scene().view();
        if (v.table == null or x.entities.len == 0) return;
        defer v.drop();
        const flown = x.flownNow();
        var is_moved = false;
        var is_zoomed = false;
        const orbits = x.entities.len == 1 and c.orbits() and c.pictured() == x.entities[0];
        for (x.entities, x.places, x.angles, x.fovs) |entity, *place, *angles, *fov| {
            if (entity != flown) {
                is_moved = is_moved or c.places.held(entity) != null;
                is_zoomed = is_zoomed or c.cameras.held(entity) != null;
            }
            const there = if (entity == flown) c.placeNow() else null;
            const at: W.Transform = if (there != null) .{} else c.places.undriven(entity) orelse return;
            place.* = if (there) |t| t.at else at.position;
            const turned = if (there) |t| t.angles else Mover.anglesOf(v, entity, at.rotation);
            angles.* = .init(rounded(-turned.x), rounded(turned.y), rounded(turned.z));
            fov.* = ((if (entity == flown) c.fovNow() else null) orelse (c.cameras.undriven(entity) orelse return).fov) * degrees;
            fov.* = @round(fov.* * 10) / 10;
        }
        const can = c.isPossible();
        // While orbiting, the target sets its position
        if (!orbits) {
            const at = ui.with(.{ .key = .from("position"), .spacing = 4 }).named("Position");
            const speed = 0.01 * @as(f64, v.worldOf(x.entities[0]).unitsPerMetre);
            at.with(.{ .enabled = can }).vectors(@as([]const Vec3d, x.places), .{ .speed = speed }, .init(x, move));
            at.with(.{ .key = .from("back"), .enabled = is_moved }).reset("Reset", .init(x, putBack));
        }
        const turns = ui.with(.{ .key = .from("rotation"), .spacing = 4 }).named("Rotation");
        turns.with(.{ .enabled = can, .tip = .from("Pitch, yaw and roll") }).vectors(@as([]const Vec3d, x.angles), .{ .step = 0.1, .speed = 0.25, .unit = .from("°") }, .init(x, turn));
        turns.with(.{ .key = .from("back"), .enabled = is_moved }).reset("Reset", .init(x, turnBack));
        if (x.fovs[0] <= 0) return;
        const row = ui.with(.{ .key = .from("fov"), .spacing = 4 }).named("Field of view");
        const range: Ui.Range = .{ .min = 5, .max = 150, .step = 1, .unit = .from("°") };
        const value = row.with(.{ .key = .from("value"), .grow = 1, .enabled = can, .tip = .from("Field of view") });
        if (x.fovs.len == 1) value.slider("", x.fovs[0], range, .init(x, setFov)) else value.numbers("", @as([]const f64, x.fovs), range, .init(x, setFovs));
        row.with(.{ .key = .from("back"), .enabled = is_zoomed }).reset("Reset", .init(x, unsetFov));
    }

    fn flownNow(x: *const Sees) ?W.EntityId {
        const c = x.of.mover;
        return if (c.placeNow() != null) c.pictured() else null;
    }

    /// Also while it's orbiting, as only flying can turn it then.
    fn steeredNow(x: *const Sees) ?W.EntityId {
        return if (x.of.mover.orbits()) x.of.mover.pictured() else x.flownNow();
    }

    fn move(x: *Sees, to: []const Vec3d) void {
        if (to.len != x.places.len) return;
        @memcpy(x.places, to);
        x.change("Position", setPosition);
    }

    fn setPosition(x: *Sees, i: usize, flown: bool, now: *Now) void {
        if (flown) x.of.mover.setPlace(x.places[i]) else now.place.position = x.places[i];
    }

    fn putBack(x: *Sees) void {
        x.letGo("Position", W.Transform);
    }

    fn turn(x: *Sees, to: []const Vec3d) void {
        if (to.len != x.angles.len) return;
        @memcpy(x.angles, to);
        x.change("Rotation", setRotation);
    }

    fn setRotation(x: *Sees, i: usize, flown: bool, now: *Now) void {
        const shown = x.angles[i];
        // Straight up and down, right is anywhere
        const angles = Vec3d.init(std.math.clamp(-shown.x, -89.5, 89.5), shown.y, shown.z).scale(1.0 / degrees);
        if (flown) return x.of.mover.setAngles(angles);
        const v = x.of.api.scene().view();
        if (v.table == null) return;
        defer v.drop();
        now.place.rotation = Mover.rotationOf(v, x.entities[i], angles);
    }

    fn turnBack(x: *Sees) void {
        x.letGo("Rotation", W.Transform);
    }

    /// In degrees, rounded to what's known.
    fn rounded(x: f64) f64 {
        return @round(x * degrees * 100) / 100 + 0;
    }

    fn setFov(x: *Sees, to: f64) void {
        x.setFovs(&[_]f64{to});
    }

    fn setFovs(x: *Sees, to: []const f64) void {
        if (to.len != x.fovs.len) return;
        @memcpy(x.fovs, to);
        x.change("Field of view", struct {
            fn set(s: *Sees, i: usize, flown: bool, now: *Now) void {
                const fov = s.fovs[i] / degrees;
                if (flown) return s.of.mover.setFov(fov);
                if (now.lens) |*l| l.fov = fov;
            }
        }.set);
    }

    fn unsetFov(x: *Sees) void {
        x.letGo("Field of view", W.Camera);
    }

    /// The game has its `T` again, but a flying camera's.
    fn letGo(x: *Sees, title: []const u8, comptime T: type) void {
        const flown = x.flownNow();
        const of = x.of.api.scene().components(T);
        for (x.entities) |entity| {
            if (entity == flown) continue;
            of.letGo(entity) catch |err| std.log.warn("can't change the camera: {t}", .{err});
        }
        x.of.steps.did(title);
    }

    /// One camera's values, as changed.
    const Now = struct { place: W.Transform, lens: ?W.Camera };

    /// A flying camera is changed by its flight, without an undo step.
    fn change(x: *Sees, title: []const u8, comptime set: fn (*Sees, usize, bool, *Now) void) void {
        const c = x.of.mover;
        const v = x.of.api.scene().view();
        if (v.table == null) return;
        defer v.drop();
        const flown = if (set == setRotation) x.steeredNow() else x.flownNow();
        for (x.entities, 0..) |entity, i| {
            if (entity == flown) {
                var unused: Now = undefined;
                set(x, i, true, &unused);
                continue;
            }
            // The last change may not be in the game yet
            const place = c.places.undriven(entity) orelse continue;
            const lens = c.cameras.undriven(entity);
            var now: Now = .{ .place = place, .lens = lens };
            set(x, i, false, &now);
            if (!std.meta.eql(now.place, place)) c.places.set(entity, now.place) catch |err| std.log.warn("can't move the camera: {t}", .{err});
            if (now.lens) |l| if (l.fov != lens.?.fov) c.cameras.set(entity, l) catch |err| std.log.warn("can't zoom the camera: {t}", .{err});
            x.of.steps.did(title);
        }
    }
};
