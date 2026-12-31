//! The selected cameras' numbers, in Studio's Details.

const std = @import("std");
const wraith = @import("wraith");
const Details = @import("Details.zig");
const Flight = @import("plugins_shared").Flight;
const Flights = @import("plugins_shared").Flights;
const Marks = @import("plugins_shared").Marks;
const Steps = @import("plugins_shared").Steps;
const Strip = @import("plugins_shared").Strip;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Vec3d = @import("wraith_math").Wraith.Math.Vec3d;

const Camera = @This();

a: std.mem.Allocator,
api: W.Api,
flights: *Flights,
steps: *Steps,
marks: *Marks,

const degrees = 180.0 / std.math.pi;

/// Details for the selected cameras: actions for the active one, then their numbers and flight settings.
pub fn build(p: *Camera, ui: Ui.View, picks: []const W.Pick) void {
    const c = p.flights.now();
    const is_active = picks.len == 1 and c.camera() == picks[0].entity;
    const can = is_active and c.isPossible();
    if (is_active) {
        Strip.fly(c, ui.with(.{ .key = .from("now"), .spacing = 4 }).named(Strip.said(c)), can);
        Strip.modes(c, ui.with(.{ .key = .from("mode"), .spacing = 4 }).named("Mode"), can);
        if (c.orbits()) ui.with(.{ .key = .from("orbit") }).live(1, .init(p, orbit));
    }
    if (Sees.make(p, picks)) |sees| ui.with(.{ .key = .from("sees") }).live(1, .owned(sees, Sees.build, Sees.drop)) else |_| {}
    if (!is_active) return;
    const feel = p.api.settings().of(W.Flying).get();
    const flight = ui.with(.{ .key = .from("flight"), .size = .small, .spacing = 6 }).section("Flying");
    Strip.speed(c, flight.with(.{ .key = .from("speed") }).named("Speed").with(.{ .grow = 1 }));
    flight.slider("Smoothing", feel.smoothing, .{ .min = 0, .max = 2, .step = 0.05, .unit = .from(" s") }, .init(p, changes("smoothing")));
    flight.slider("Mouse", feel.mouse, .{ .min = 0.01, .max = 1, .step = 0.01, .unit = .from("°") }, .init(p, changes("mouse")));
    flight.with(.{ .key = .from("level"), .enabled = can, .tip = .from("Remove roll") }).button("Level", .init(c, Flight.level));
}

/// What it orbits, and the distance.
fn orbit(p: *Camera, in: Ui.View) void {
    const c = p.flights.now();
    const pivot = c.pivot() orelse return;
    const v = p.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    const camera = c.camera() orelse return;
    const ui = in.with(.{ .spacing = 6 }).column();
    const at = v.fromWraith(camera, .{ .position = pivot.at, .rotation = .identity }).position;
    const point = ui.with(.{ .key = .from("point"), .spacing = 4 }).named("Point");
    point.with(.{ .tip = .from("What it looks at") }).vectors(&[_]Vec3d{at}, .{ .speed = 0.01 * @as(f64, v.worldOf(camera).unitsPerMetre) }, .init(p, setPoint));
    point.with(.{ .key = .from("choose"), .icon = .from("crosshair"), .on = p.marks.isFor(p.flights), .tip = .from("Orbit something else. Click it in the picture or the game") }).button("", .init(p, chooseOrbit));
    const far = ui.with(.{ .key = .from("distance"), .spacing = 4 }).named("Distance");
    far.with(.{ .grow = 1, .tip = .from("") }).number("", pivot.distance.get() orelse 0, .{ .min = 0.2, .max = 100, .speed = 0.02, .unit = .from(" m") }, .init(p, setDistance));
}

/// The next click is what it orbits.
fn chooseOrbit(p: *Camera) void {
    if (p.marks.isFor(p.flights)) p.marks.setPicking(false) else p.marks.pickFor(.{ .ctx = p.flights, .answer = answered });
}

fn answered(ctx: *anyopaque, one: W.Pick) void {
    const flights: *Flights = @ptrCast(@alignCast(ctx));
    flights.now().goAroundOne(one);
}

fn setPoint(p: *Camera, to: []const Vec3d) void {
    const v = p.api.scene().view();
    if (v.table == null or to.len != 1) return;
    defer v.drop();
    const c = p.flights.now();
    const camera = c.camera() orelse return;
    c.setPoint(v.toWraith(camera, .{ .position = to[0], .rotation = .identity }).position);
}

fn setDistance(p: *Camera, to: f64) void {
    p.flights.now().setDistance(to);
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
        const c = x.of.flights.now();
        const v = x.of.api.scene().view();
        if (v.table == null or x.entities.len == 0) return;
        defer v.drop();
        const flown = x.flownNow();
        var is_moved = false;
        var is_zoomed = false;
        const orbits = x.entities.len == 1 and c.orbits() and c.camera() == x.entities[0];
        for (x.entities, x.places, x.angles, x.fovs) |entity, *place, *angles, *fov| {
            if (entity != flown) {
                is_moved = is_moved or x.of.flights.places.held(entity) != null;
                is_zoomed = is_zoomed or x.of.flights.cameras.held(entity) != null;
            }
            const there = if (entity == flown) c.place() else null;
            const at: W.Transform = if (there != null) .{} else x.of.flights.places.undriven(entity) orelse return;
            place.* = if (there) |t| t.at else at.position;
            const turned = if (there) |t| t.angles else Flight.anglesOf(v, entity, at.rotation);
            angles.* = .init(rounded(-turned.x), rounded(turned.y), rounded(turned.z));
            fov.* = ((if (entity == flown) c.fov() else null) orelse (x.of.flights.cameras.undriven(entity) orelse return).fov) * degrees;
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
        const c = x.of.flights.now();
        return if (c.place() != null) c.camera() else null;
    }

    /// Also while it's orbiting, as only flying can turn it then.
    fn steeredNow(x: *const Sees) ?W.EntityId {
        return if (x.of.flights.now().orbits()) x.of.flights.now().camera() else x.flownNow();
    }

    fn move(x: *Sees, to: []const Vec3d) void {
        if (to.len != x.places.len) return;
        @memcpy(x.places, to);
        x.change("Position", setPosition);
    }

    fn setPosition(x: *Sees, i: usize, flown: bool, now: *Now) void {
        if (flown) x.of.flights.now().setPlace(x.places[i]) else now.place.position = x.places[i];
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
        if (flown) return x.of.flights.now().setAngles(angles);
        const v = x.of.api.scene().view();
        if (v.table == null) return;
        defer v.drop();
        now.place.rotation = Flight.rotationOf(v, x.entities[i], angles);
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
                if (flown) return s.of.flights.now().setFov(fov);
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
            const place = x.of.flights.places.undriven(entity) orelse continue;
            const lens = x.of.flights.cameras.undriven(entity);
            var now: Now = .{ .place = place, .lens = lens };
            set(x, i, false, &now);
            if (!std.meta.eql(now.place, place)) x.of.flights.places.set(entity, now.place) catch |err| std.log.warn("can't move the camera: {t}", .{err});
            if (now.lens) |l| if (l.fov != lens.?.fov) x.of.flights.cameras.set(entity, l) catch |err| std.log.warn("can't zoom the camera: {t}", .{err});
            x.of.steps.did(title);
        }
    }
};
