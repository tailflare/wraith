//! Studio's camera controls under the picture: fly, park, give back, field of view, and a popup with its position and flight settings. Also the selected cameras' numbers in the details.

const std = @import("std");
const wraith = @import("wraith");
const Flight = @import("Flight.zig");
const Freecam = @import("Freecam.zig");
const Details = @import("Details.zig");
const Marks = @import("Marks.zig");
const Steps = @import("Steps.zig");
const Studio = @import("wraith_studio").Wraith.Studio;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Vec3 = @import("wraith_math").Wraith.Math.Vec3;

const Camera = @This();

a: std.mem.Allocator,
api: W.Api,
freecam: *Freecam,
steps: *Steps,
marks: *Marks,

const degrees = 180.0 / std.math.pi;

/// A line of the window's, always as high.
pub fn strip(p: *Camera, ui: Ui.View) void {
    const doing = p.freecam.doing.load(.acquire);
    const active = p.freecam.activeCamera();
    const can = active != null and p.freecam.isPossible();
    ui.with(.{ .key = .from("who"), .width = 92, .icon = .from("video"), .cut = true, .tone = if (doing == .off) .soft else .warning }).text(.from(if (!can) "Can't move" else p.said()));
    p.whose(ui, can, false);
    p.modes(ui, can);
    const entity = active orelse return;
    if (Sees.make(p, &.{.{ .entity = entity }}, .fov)) |sees| ui.with(.{ .key = .from("fov"), .width = 168 }).live(1, .owned(sees, Sees.build, Sees.drop)) else |_| {}
    const fast = ui.with(.{ .key = .from("speed"), .spacing = 6 }).row();
    fast.with(.{ .tone = .soft }).text(.from("Speed"));
    fast.with(.{ .key = .from("value"), .width = 92, .tip = .from("How fast it flies. Hold the right button and scroll to change it") }).number(.empty, p.api.settings().of(Studio.Flying).get().speed, .{ .min = 0.1, .max = 100, .step = 0.1, .unit = .from(" m/s") }, .init(p, setSpeed));
    ui.with(.{ .key = .from("more"), .icon = .from("sliders-horizontal"), .tip = .from("Select the camera to see more in Details") }).button(.empty, .init(p, pickIt));
}

fn said(p: *Camera) []const u8 {
    const c = p.freecam;
    return switch (c.doing.load(.acquire)) {
        .off => "Game",
        .flying => if (c.orbits.load(.acquire)) "Orbiting" else "Flying",
        .parked => "Parked",
    };
}

/// Shows who controls it. Without `is_named` there's little space.
fn whose(p: *Camera, ui: Ui.View, can: bool, is_named: bool) void {
    const c = p.freecam;
    const doing = c.doing.load(.acquire);
    const flies = ui.with(.{ .key = .from("fly"), .width = 84, .tone = .main, .enabled = can });
    if (doing == .flying) flies.with(.{ .key = .from("fly"), .width = 84, .tone = .main, .icon = .from("square-parking"), .tip = .from("Keeps the camera where it is and gives the controls back to the game") }).button(.from("Park"), .init(c, Freecam.park)) else flies.with(.{ .key = .from("fly"), .width = 84, .tone = .main, .enabled = can, .icon = .from("send"), .tip = .from("Move with the keys. Hold the right button on the picture to look around") }).button(.from("Fly"), .init(c, Freecam.fly));
    ui.with(.{ .key = .from("give"), .enabled = doing != .off, .icon = .from("undo-2"), .tip = .from("Give the camera back to the game") }).button(.from(if (is_named) "Give back" else ""), .init(c, Freecam.giveBack));
}

fn modes(p: *Camera, ui: Ui.View, can: bool) void {
    const orbits = p.freecam.orbits.load(.acquire);
    const joined = ui.with(.{ .key = .from("way"), .spacing = 0 }).row();
    joined.with(.{ .key = .from("free"), .on = !orbits, .enabled = can, .tip = .from("Fly anywhere. Scroll to move forward and back") }).button(.from("Free"), .init(p.freecam, Freecam.goFree));
    joined.with(.{ .key = .from("orbit"), .on = orbits, .enabled = can and (orbits or p.freecam.hasPicks()), .tip = .from(if (orbits or p.freecam.hasPicks()) "Circle the selection. Scroll to move closer or further" else "Select something to orbit first") }).button(.from("Orbit"), .init(p.freecam, Freecam.goAround));
}

fn pickIt(p: *Camera) void {
    if (p.freecam.activeCamera()) |camera| p.marks.picker.set(.from(&[_]W.Pick{.{ .entity = camera }}));
}

/// Details for the selected cameras: actions for the active one, then their numbers and flight settings.
pub fn build(p: *Camera, ui: Ui.View, picks: []const W.Pick) void {
    const c = p.freecam;
    const is_active = picks.len == 1 and c.activeCamera() == picks[0].entity;
    const can = is_active and c.isPossible();
    if (is_active) {
        p.whose(ui.with(.{ .key = .from("now"), .spacing = 4 }).named(.from(p.said())), can, true);
        p.modes(ui.with(.{ .key = .from("mode"), .spacing = 4 }).named(.from("Mode")), can);
        if (c.orbits.load(.acquire)) ui.with(.{ .key = .from("orbit") }).live(1, .init(p, orbit));
    }
    if (Sees.make(p, picks, .all)) |sees| ui.with(.{ .key = .from("sees") }).live(1, .owned(sees, Sees.build, Sees.drop)) else |_| {}
    if (!is_active) return;
    const feel = p.api.settings().of(Studio.Flying).get();
    const flight = ui.with(.{ .key = .from("flight"), .size = .small, .spacing = 6 }).section(.from("Flying"));
    flight.with(.{ .key = .from("speed") }).named(.from("Speed")).with(.{ .grow = 1 }).number(.empty, feel.speed, .{ .min = 0.1, .max = 100, .step = 0.1, .unit = .from(" m/s") }, .init(p, setSpeed));
    flight.slider(.from("Smoothing"), feel.smoothing, .{ .min = 0, .max = 2, .step = 0.05, .unit = .from(" s") }, .init(p, changes("smoothing")));
    flight.slider(.from("Mouse"), feel.mouse, .{ .min = 0.01, .max = 1, .step = 0.01, .unit = .from("°") }, .init(p, changes("mouse")));
    flight.with(.{ .key = .from("level"), .enabled = can, .tip = .from("Remove roll") }).button(.from("Level"), .init(c, Freecam.level));
}

/// What it orbits, and the distance.
fn orbit(p: *Camera, in: Ui.View) void {
    const c = p.freecam;
    const pivot = c.pivotNow() orelse return;
    const v = p.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    const camera = c.activeNow(v) orelse return;
    const ui = in.with(.{ .spacing = 6 }).column();
    const at = v.fromWraith(camera, .{ .position = pivot.at, .rotation = .identity }).position;
    const point = ui.with(.{ .key = .from("point"), .spacing = 4 }).named(.from("Point"));
    point.with(.{ .tip = .from("What it looks at. You can also drag it in the picture") }).vectors(.from(&[_]Vec3{at}), .{ .speed = 0.01 * @as(f64, v.worldOf(camera).unitsPerMetre) }, .init(p, setPoint));
    point.with(.{ .key = .from("choose"), .icon = .from("crosshair"), .on = p.marks.picking.load(.acquire) and p.marks.for_orbit.load(.acquire), .tip = .from("Orbit something else. Click it in the picture or the game") }).button(.empty, .init(p.marks, Marks.chooseOrbit));
    const far = ui.with(.{ .key = .from("distance"), .spacing = 4 }).named(.from("Distance"));
    far.with(.{ .grow = 1, .tip = .from("") }).number(.empty, pivot.distance, .{ .min = Flight.nearest, .max = Flight.furthest, .speed = 0.02, .unit = .from(" m") }, .init(p, setDistance));
}

fn setPoint(p: *Camera, to: skry.ConstSlice(Vec3)) void {
    const v = p.api.scene().view();
    if (v.table == null or to.len != 1) return;
    defer v.drop();
    const camera = p.freecam.activeNow(v) orelse return;
    p.freecam.setPoint(v.toWraith(camera, .{ .position = to.slice()[0], .rotation = .identity }).position);
}

fn setDistance(p: *Camera, to: f64) void {
    p.freecam.setDistance(@floatCast(to));
}

fn setSpeed(p: *Camera, to: f64) void {
    changes("speed")(p, @floatCast(to));
}

fn changes(comptime field: []const u8) fn (*Camera, f32) void {
    return struct {
        fn changed(p: *Camera, to: f32) void {
            const setting = p.api.settings().of(Studio.Flying);
            var feel = setting.get();
            @field(feel, field) = to;
            setting.set(feel);
        }
    }.changed;
}

/// Their position, rotation and field of view, where they all match.
const Sees = struct {
    of: *Camera,
    shows: enum { all, fov },
    entities: []const W.EntityId,
    places: []Vec3,

    /// In degrees: up, right, and tipped to the left.
    angles: []Vec3,
    fovs: []f64,

    fn make(p: *Camera, picks: []const W.Pick, shows: @FieldType(Sees, "shows")) !*Sees {
        const x = try p.a.create(Sees);
        errdefer p.a.destroy(x);
        const entities = try Details.entitiesOf(p.a, picks);
        errdefer p.a.free(entities);
        const places = try p.a.alloc(Vec3, entities.len);
        errdefer p.a.free(places);
        const angles = try p.a.alloc(Vec3, entities.len);
        errdefer p.a.free(angles);
        const fovs = try p.a.alloc(f64, entities.len);
        errdefer p.a.free(fovs);
        x.* = .{ .of = p, .shows = shows, .entities = entities, .places = places, .angles = angles, .fovs = fovs };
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
        const c = x.of.freecam;
        const v = x.of.api.scene().view();
        if (v.table == null or x.entities.len == 0) return;
        defer v.drop();
        const flown = x.flownNow();
        var is_moved = false;
        var is_turned = false;
        var is_zoomed = false;
        const orbits = x.entities.len == 1 and c.orbits.load(.acquire) and c.activeNow(v) == x.entities[0];
        for (x.entities, x.places, x.angles, x.fovs) |entity, *place, *angles, *fov| {
            const over: ?*const W.CameraOverride = if (entity == flown) null else c.overrides.read(v, entity);
            if (over) |o| {
                is_moved = is_moved or o.position.get() != null;
                is_turned = is_turned or o.rotation.get() != null;
                is_zoomed = is_zoomed or o.fov.get() != null;
            }
            const there = if (entity == flown) c.placeNow() else null;
            place.* = if (there) |t| t.at else (if (over) |o| o.position.get() else null) orelse if (c.places.read(v, entity)) |t| t.position else return;
            const turned = if (there) |t| t.angles else Freecam.anglesOf(v, entity, (if (over) |o| o.rotation.get() else null) orelse if (c.places.read(v, entity)) |t| t.rotation else return);
            angles.* = .init(rounded(-turned.x), rounded(turned.y), rounded(turned.z));
            fov.* = ((if (entity == flown) c.fovNow() else null) orelse (if (over) |o| o.fov.get() else null) orelse (c.cameras.read(v, entity) orelse return).fov) * degrees;
            fov.* = @round(fov.* * 10) / 10;
        }
        const can = c.isPossible();
        if (x.shows == .fov) return x.buildFov(ui, can, is_zoomed);
        // While orbiting, the target sets its position
        if (!orbits) {
            const at = ui.with(.{ .key = .from("position"), .spacing = 4 }).named(.from("Position"));
            const speed = 0.01 * @as(f64, v.worldOf(x.entities[0]).unitsPerMetre);
            at.with(.{ .enabled = can }).vectors(.from(@as([]const Vec3, x.places)), .{ .speed = speed }, .init(x, move));
            at.with(.{ .key = .from("back"), .enabled = is_moved }).reset(.from("Reset"), .init(x, putBack));
        }
        const turns = ui.with(.{ .key = .from("rotation"), .spacing = 4 }).named(.from("Rotation"));
        turns.with(.{ .enabled = can, .tip = .from("Pitch, yaw and roll") }).vectors(.from(@as([]const Vec3, x.angles)), .{ .step = 0.1, .speed = 0.25, .unit = .from("°") }, .init(x, turn));
        turns.with(.{ .key = .from("back"), .enabled = is_turned }).reset(.from("Reset"), .init(x, turnBack));
        if (x.shows == .all) x.buildFov(ui, can, is_zoomed);
    }

    fn buildFov(x: *Sees, ui: Ui.View, can: bool, is_zoomed: bool) void {
        if (x.fovs[0] <= 0) return;
        const of = ui.with(.{ .key = .from("fov"), .spacing = 4 });
        const row = if (x.shows == .all) of.named(.from("Field of view")) else of.row();
        const range: Ui.Range = .{ .min = 5, .max = Flight.most_fov * degrees, .step = 1, .unit = .from("°") };
        const value = row.with(.{ .key = .from("value"), .grow = 1, .enabled = can, .tip = .from("Field of view") });
        if (x.fovs.len == 1) value.slider(.empty, @floatCast(x.fovs[0]), range, .init(x, setFov)) else value.numbers(.empty, .from(@as([]const f64, x.fovs)), range, .init(x, setFovs));
        row.with(.{ .key = .from("back"), .enabled = is_zoomed }).reset(.from("Reset"), .init(x, unsetFov));
    }

    fn flownNow(x: *const Sees) ?W.EntityId {
        const c = x.of.freecam;
        return if (c.placeNow() != null) c.activeCamera() else null;
    }

    /// Also while it's orbiting, as only flying can turn it then.
    fn steeredNow(x: *const Sees) ?W.EntityId {
        return if (x.of.freecam.orbits.load(.acquire)) x.of.freecam.activeCamera() else x.flownNow();
    }

    fn move(x: *Sees, to: skry.ConstSlice(Vec3)) void {
        if (to.len != x.places.len) return;
        @memcpy(x.places, to.slice());
        x.change("Position", setPosition);
    }

    fn setPosition(x: *Sees, i: usize, flown: bool, now: *W.CameraOverride) void {
        if (flown) x.of.freecam.setPlace(x.places[i]) else now.position = .from(x.places[i]);
    }

    fn putBack(x: *Sees) void {
        x.change("Position", struct {
            fn set(_: *Sees, _: usize, _: bool, now: *W.CameraOverride) void {
                now.position = .none;
            }
        }.set);
    }

    fn turn(x: *Sees, to: skry.ConstSlice(Vec3)) void {
        if (to.len != x.angles.len) return;
        @memcpy(x.angles, to.slice());
        x.change("Rotation", setRotation);
    }

    fn setRotation(x: *Sees, i: usize, flown: bool, now: *W.CameraOverride) void {
        const shown = x.angles[i];
        // Straight up and down, right is anywhere
        const angles = Vec3.init(std.math.clamp(-shown.x, -89.5, 89.5), shown.y, shown.z).scale(1.0 / degrees);
        if (flown) return x.of.freecam.setAngles(angles);
        const v = x.of.api.scene().view();
        if (v.table == null) return;
        defer v.drop();
        now.rotation = .from(Freecam.rotationOf(v, x.entities[i], angles));
    }

    fn turnBack(x: *Sees) void {
        x.change("Rotation", struct {
            fn set(_: *Sees, _: usize, _: bool, now: *W.CameraOverride) void {
                now.rotation = .none;
            }
        }.set);
    }

    /// In degrees, rounded to what's known.
    fn rounded(x: f32) f32 {
        return @round(x * degrees * 100) / 100 + 0;
    }

    fn setFov(x: *Sees, to: f32) void {
        x.setFovs(.from(&[_]f64{to}));
    }

    fn setFovs(x: *Sees, to: skry.ConstSlice(f64)) void {
        if (to.len != x.fovs.len) return;
        @memcpy(x.fovs, to.slice());
        x.change("Field of view", struct {
            fn set(s: *Sees, i: usize, flown: bool, now: *W.CameraOverride) void {
                const fov: f32 = @floatCast(s.fovs[i] / degrees);
                if (flown) s.of.freecam.setFov(fov) else now.fov = .from(fov);
            }
        }.set);
    }

    fn unsetFov(x: *Sees) void {
        x.change("Field of view", struct {
            fn set(_: *Sees, _: usize, _: bool, now: *W.CameraOverride) void {
                now.fov = .none;
            }
        }.set);
    }

    /// A flying camera is changed by its flight, without an undo step.
    fn change(x: *Sees, title: []const u8, comptime set: fn (*Sees, usize, bool, *W.CameraOverride) void) void {
        const c = x.of.freecam;
        const v = x.of.api.scene().view();
        if (v.table == null) return;
        defer v.drop();
        const flown = if (set == setRotation) x.steeredNow() else x.flownNow();
        for (x.entities, 0..) |entity, i| {
            var now: W.CameraOverride = .{ .position = .none, .rotation = .none, .fov = .none };
            if (entity != flown) if (c.overrides.read(v, entity)) |o| {
                now = o.*;
            };
            set(x, i, entity == flown, &now);
            if (entity == flown) continue;
            const is_nothing = now.fov.get() == null and now.position.get() == null and now.rotation.get() == null;
            const done = if (is_nothing) c.overrides.remove(entity) else c.overrides.set(entity, now);
            done.check() catch |err| std.log.warn("can't change the camera: {t}", .{err});
            x.of.steps.did(title);
        }
    }
};
