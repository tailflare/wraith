//! Where a camera is as it orbits something, in Wraith's space. It looks at `offset` from `centre`, `distance` away.

const std = @import("std");
const math = @import("lib_math");
const Flight = @import("Flight.zig");
const W = @import("wraith").Wraith;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const Orbit = @This();

centre: Vec3d,
to_offset: Vec3d = .init(0, 0, 0),
offset: Vec3d,
to_distance: f64,
distance: f64,

/// As in `Quatd.fromAngles`. `y` can be any number of turns.
to_angles: Vec3d,

angles: Vec3d,

/// In radians. Null if the game doesn't say.
to_fov: ?f64,

fov: ?f64,

const steepest = Flight.steepest;
const least_fov = Flight.least_fov;
const most_fov = Flight.most_fov;

/// In metres.
const nearest = 0.2;

const furthest = 100;

/// Orbits `centre` from `view`, turning to face it.
pub fn start(view: W.CameraView, centre: Vec3d) Orbit {
    const way = centre.sub(view.position);
    const far = way.length();
    var o: Orbit = .{
        .centre = centre,
        .offset = view.position.add(ahead(view.angles).scale(far)).sub(centre),
        .to_distance = allowed(far),
        .distance = far,
        .to_angles = view.angles,
        .angles = view.angles,
        .to_fov = view.fov.get(),
        .fov = view.fov.get(),
    };
    if (facing(view, centre)) |to| o.turnTo(to);
    return o;
}

/// How `view` is turned to look at `at`. Null if it's there already.
pub fn facing(view: W.CameraView, at: Vec3d) ?Vec3d {
    const way = at.sub(view.position);
    const far = way.length();
    if (far < 1e-3) return null;
    return .init(-std.math.asin(std.math.clamp(way.y / far, -1, 1)), std.math.atan2(way.x, way.z), view.angles.z);
}

pub fn step(o: *Orbit, in: Flight.Input) W.CameraView {
    if (in.level) o.level();
    const to = &o.to_angles;
    to.* = .init(std.math.clamp(to.x - in.up, -steepest, steepest), to.y + in.right, to.z + in.roll);
    if (o.to_fov) |fov| o.setFov(fov * @exp(-in.zoom));
    // The keys move what it looks at
    const untipped: Quatd = .fromAngles(.init(to.x, to.y, 0));
    const move = untipped.rotate(.init(in.move.x, 0, in.move.z)).add(.init(0, in.move.y, 0));
    o.to_offset = o.to_offset.add(move.scale(in.speed * in.seconds / @max(move.length(), 1)));
    o.to_distance = allowed(o.to_distance * std.math.pow(f64, 1.2, -in.closer));

    const part = if (in.smoothing <= 0) 1 else 1 - @exp(-in.seconds * 4.6 / in.smoothing);
    o.angles = o.angles.lerp(o.to_angles, part);
    o.offset = o.offset.lerp(o.to_offset, part);
    o.distance += (o.to_distance - o.distance) * part;
    if (o.fov) |fov| o.fov = fov + ((o.to_fov orelse fov) - fov) * part;
    return .{ .position = o.position(), .angles = o.angles, .fov = .from(o.fov) };
}

/// Where it is, and how it'll be turned.
pub fn target(o: Orbit) W.CameraView {
    return .{ .position = o.position(), .angles = Flight.within(o.to_angles), .fov = .from(o.to_fov) };
}

fn position(o: Orbit) Vec3d {
    return o.centre.add(o.offset).sub(ahead(o.angles).scale(o.distance));
}

fn ahead(angles: Vec3d) Vec3d {
    return Quatd.fromAngles(angles).rotate(.init(0, 0, 1));
}

/// Looks at `at` instead.
pub fn lookAt(o: *Orbit, at: Vec3d) void {
    o.to_offset = at.sub(o.centre);
}

/// What it'll look at.
pub fn point(o: Orbit) Vec3d {
    return o.centre.add(o.to_offset);
}

pub fn allowed(far: f64) f64 {
    return std.math.clamp(far, nearest, furthest);
}

pub fn setFov(o: *Orbit, fov: f64) void {
    if (o.to_fov != null) o.to_fov = std.math.clamp(fov, least_fov, most_fov);
}

/// Smoothly, the short way round.
pub fn turnTo(o: *Orbit, angles: Vec3d) void {
    o.to_angles = .init(std.math.clamp(angles.x, -steepest, steepest), nearestTurn(angles.y, o.angles.y), nearestTurn(angles.z, o.angles.z));
}

pub fn level(o: *Orbit) void {
    o.to_angles.z = nearestTurn(0, o.angles.z);
}

const turn = 2 * std.math.pi;

fn nearestTurn(x: f64, to: f64) f64 {
    return x - turn * @round((x - to) / turn);
}

const from: W.CameraView = .{ .position = .init(1, 2, 3), .angles = .init(0, 0, 0.2), .fov = .from(1) };

const tests = struct {
    const testing = std.testing;

    /// `asked`, in one step of `seconds`.
    fn input(asked: anytype, smoothing: f64, seconds: f64) Flight.Input {
        var out: Flight.Input = .{ .smoothing = smoothing, .seconds = seconds };
        inline for (@typeInfo(@TypeOf(asked)).@"struct".field_names) |name| @field(out, name) = @field(asked, name);
        return out;
    }

    test "it turns to what it orbits without a jump, and goes about it as far away" {
        const centre: Vec3d = .init(5, 3, 3);
        const far = centre.distance(from.position);
        var o: Orbit = .start(from, centre);
        try testing.expect(o.step(input(.{}, 0.5, 1e-6)).position.approxEql(from.position, 1e-3));
        const there = o.step(input(.{}, 0, 0.1));
        try testing.expect(there.position.approxEql(from.position, 1e-3));
        try testing.expect(ahead(there.angles).approxEql(centre.sub(there.position).scale(1 / far), 1e-4));
        try testing.expectApproxEqAbs(far, centre.distance(o.step(input(.{ .right = 2, .up = 0.3 }, 0, 0.1)).position), 1e-3);
        try testing.expectApproxEqAbs(far / 1.2, centre.distance(o.step(input(.{ .closer = 1 }, 0, 0.1)).position), 1e-3);
    }

    test "it goes about where it's put, and the keys move that" {
        var o: Orbit = .start(from, .init(5, 3, 3));
        const at: Vec3d = .init(0, 0, 9);
        o.lookAt(at);
        o.to_distance = 4;
        const there = o.step(input(.{}, 0, 0.1));
        try testing.expectApproxEqAbs(4, at.distance(there.position), 1e-6);
        try testing.expect(o.point().approxEql(at, 1e-9));
        _ = o.step(input(.{ .move = Vec3d.init(0, 1, 0) }, 0, 0.5));
        try testing.expect(o.point().approxEql(.init(0, 0.5, 9), 1e-6));
    }

    test "it turns the short way, no further than up, and zooms within its ends" {
        var o: Orbit = .start(.{ .position = .zero, .angles = .init(0, 3, 6), .fov = .from(1) }, .zero);
        o.turnTo(.init(-9, -3, 0.5));
        try testing.expectApproxEqAbs(2 * std.math.pi - 3, o.to_angles.y, 1e-6);
        try testing.expectApproxEqAbs(-steepest, o.to_angles.x, 1e-6);
        o.level();
        try testing.expectApproxEqAbs(2 * std.math.pi, o.to_angles.z, 1e-6);
        try testing.expectApproxEqAbs(least_fov, o.step(input(.{ .zoom = 50 }, 0, 0.1)).fov.get().?, 1e-6);
    }
};

test {
    _ = tests;
}
