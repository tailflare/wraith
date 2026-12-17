//! Where a flown camera is and where it's going, in Wraith's space: Y up, +Z forward, left-handed, in metres.

const std = @import("std");
const math = @import("wraith_math").Wraith.Math;
const Quat = math.Quat;
const Vec3 = math.Vec3;

const Flight = @This();

/// Where it's been told to be.
to: Pose,

/// On the way there.
now: Pose,

/// What it turns about. Null while it flies freely.
around: ?Around = null,

/// Orbiting: its position comes from these. It looks at `offset` from `centre`, `distance` away.
pub const Around = struct {
    /// The followed target, which isn't smoothed as it's the game's.
    centre: Vec3,
    to_offset: Vec3 = .init(0, 0, 0),
    offset: Vec3,
    to_distance: f32,
    distance: f32,
};

pub const Pose = struct {
    position: Vec3,

    /// As in `Quat.fromAngles`: `x` is down, `y` right and `z` tilts left. `y` can be any number of turns.
    angles: Vec3,

    /// From top to bottom, in radians. Null for one that isn't known.
    fov: ?f32,

    pub fn of(position: Vec3, turned: Quat, fov: ?f32) Pose {
        return .{ .position = position, .angles = turned.normalize().angles(), .fov = fov };
    }

    pub fn rotation(p: Pose) Quat {
        return .fromAngles(p.angles);
    }
};

/// The input for one step.
pub const Asked = struct {
    /// Each from -1 to 1: right, up, and ahead.
    move: Vec3 = .init(0, 0, 0),

    /// In radians: right, and up.
    turn: [2]f32 = .{ 0, 0 },

    /// To the left, in radians.
    roll: f32 = 0,

    /// In, as a part of the field of view in all.
    zoom: f32 = 0,

    /// Towards the orbit point, or forward without one, in wheel notches.
    closer: f32 = 0,
};

const radians = std.math.pi / 180.0;

/// Short of straight up, where right is anywhere.
const steepest = 89.5 * radians;
const least_fov = 5 * radians;
pub const most_fov = 150 * radians;

/// The least distance from the orbit point, in metres.
pub const nearest = 0.2;
pub const furthest = 100;

/// How long it'd take to fly one notch forward, in seconds.
const notch = 0.25;

pub fn at(pose: Pose) Flight {
    return .{ .to = pose, .now = pose };
}

/// `speed` is in metres a second, and `dt` and `smoothing` in seconds.
pub fn step(f: *Flight, asked: Asked, speed: f32, smoothing: f32, dt: f32) void {
    const to = &f.to;
    to.angles.y += asked.turn[0];
    to.angles.x = std.math.clamp(to.angles.x - asked.turn[1], -steepest, steepest);
    to.angles.z += asked.roll;
    if (to.fov) |fov| setFov(to, fov * @exp(-asked.zoom));
    // Up is the world's, and ahead where it looks, however it's tipped
    const untipped: Quat = .fromAngles(.init(to.angles.x, to.angles.y, 0));
    const move = untipped.rotate(.init(asked.move.x, 0, asked.move.z)).add(.init(0, asked.move.y, 0));
    const far = move.length();
    // Two ways at once is no faster than one
    const moved = move.scale(speed * dt / @max(far, 1));
    if (f.around) |*a| {
        a.to_offset = a.to_offset.add(moved);
        a.to_distance = std.math.clamp(a.to_distance * std.math.pow(f32, 1.2, -asked.closer), nearest, furthest);
    } else to.position = to.position.add(moved).add(untipped.rotate(.init(0, 0, 1)).scale(asked.closer * speed * notch));

    const part = if (smoothing <= 0) 1 else 1 - @exp(-dt * 4.6 / smoothing);
    f.now.angles = f.now.angles.lerp(to.angles, part);
    if (f.around) |*a| {
        a.offset = a.offset.lerp(a.to_offset, part);
        a.distance += (a.to_distance - a.distance) * part;
        f.now.position = a.centre.add(a.offset).sub(ahead(f.now.angles).scale(a.distance));
        // So it's from there that it flies on
        to.position = f.now.position;
    } else f.now.position = f.now.position.lerp(to.position, part);
    f.now.fov = if (f.now.fov) |fov| fov + ((to.fov orelse fov) - fov) * part else to.fov;
}

fn ahead(angles: Vec3) Vec3 {
    return Quat.fromAngles(angles).rotate(.init(0, 0, 1));
}

/// Goes about `centre` from here on, turning to face it from where it is.
pub fn orbit(f: *Flight, centre: Vec3) void {
    const way = centre.sub(f.now.position);
    const far = way.length();
    f.around = .{ .centre = centre, .offset = f.now.position.add(ahead(f.now.angles).scale(far)).sub(centre), .to_distance = allowed(far), .distance = far };
    if (far < 1e-3) return;
    var to = f.to;
    to.angles = .init(std.math.clamp(-std.math.asin(std.math.clamp(way.y / far, -1, 1)), -steepest, steepest), std.math.atan2(way.x, way.z), f.to.angles.z);
    f.goTo(to);
}

pub fn allowed(far: f32) f32 {
    return std.math.clamp(far, nearest, furthest);
}

/// Flies freely from where it is.
pub fn leave(f: *Flight) void {
    f.around = null;
    f.to.position = f.now.position;
}

pub fn setFov(p: *Pose, fov: f32) void {
    p.fov = std.math.clamp(fov, least_fov, most_fov);
}

/// On its way to `pose`, the short way round.
pub fn goTo(f: *Flight, pose: Pose) void {
    f.to = pose;
    for ([_]*f32{ &f.to.angles.y, &f.to.angles.z }, [_]f32{ f.now.angles.y, f.now.angles.z }) |x, from| {
        const turn = 2 * std.math.pi;
        x.* -= turn * @round((x.* - from) / turn);
    }
}

pub fn turnTo(f: *Flight, angles: Vec3) void {
    var to = f.to;
    to.angles = .init(std.math.clamp(angles.x, -steepest, steepest), angles.y, angles.z);
    f.goTo(to);
}

/// The same, with each within half a turn.
pub fn within(angles: Vec3) Vec3 {
    const turn = 2 * std.math.pi;
    return .init(angles.x, angles.y - turn * @round(angles.y / turn), angles.z - turn * @round(angles.z / turn));
}

pub fn level(f: *Flight) void {
    var to = f.to;
    to.angles.z = 0;
    f.goTo(to);
}

const testing = std.testing;

fn still(angles: Vec3) Flight {
    return .at(.{ .position = .init(1, 2, 3), .angles = angles, .fov = 1 });
}

test "it goes the way it looks, right is right, and up is the world's" {
    var f = still(.init(0, 0, 0));
    f.step(.{ .move = .init(0, 0, 1) }, 2, 0, 0.5);
    try testing.expect(f.now.position.approxEql(.init(1, 2, 4), 1e-5));
    f.step(.{ .move = .init(1, 0, 0) }, 2, 0, 0.5);
    try testing.expect(f.now.position.approxEql(.init(2, 2, 4), 1e-5));
    f.step(.{ .closer = -2 }, 2, 0, 0.01);
    try testing.expect(f.now.position.approxEql(.init(2, 2, 3), 1e-5));
    f.step(.{ .closer = 2 }, 2, 0, 0.01);
    // Turned right it faces +X, and when looking up E still moves along the world's up
    f.step(.{ .turn = .{ std.math.pi / 2.0, 0.5 } }, 2, 0, 0.5);
    const way = ahead(f.now.angles);
    try testing.expect(way.x > 0.8 and way.y > 0.4 and @abs(way.z) < 1e-5);
    f.step(.{ .move = .init(0, 1, 0) }, 2, 0, 0.5);
    try testing.expect(f.now.position.approxEql(.init(2, 3, 4), 1e-5));
    f.step(.{ .move = .init(1, 0, 1) }, 2, 0, 0.5);
    try testing.expectApproxEqAbs(1, f.now.position.distance(.init(2, 3, 4)), 1e-5);
}

test "it looks no further than up, zooms within its ends, and levels the short way" {
    var f = still(.init(0, 0, 0));
    f.step(.{ .turn = .{ 0, 9 }, .zoom = 50, .roll = 6 }, 1, 0, 0.1);
    try testing.expect(f.now.angles.x < 0 and f.now.angles.x >= -std.math.pi / 2.0);
    try testing.expectApproxEqAbs(least_fov, f.now.fov.?, 1e-6);
    f.level();
    try testing.expectApproxEqAbs(2 * std.math.pi, f.to.angles.z, 1e-5);
}

test "it's turned to what's asked, the short way and no further than up" {
    var f = still(.init(0, 3, 0));
    f.turnTo(.init(-9, -3, 0.5));
    try testing.expectApproxEqAbs(2 * std.math.pi - 3, f.to.angles.y, 1e-5);
    try testing.expectApproxEqAbs(-steepest, f.to.angles.x, 1e-6);
    try testing.expect(within(f.to.angles).approxEql(.init(-steepest, -3, 0.5), 1e-5));
}

test "it turns to what it's around without a jump, goes about it as far away, and follows it" {
    var f = still(.init(0, 0, 0.2));
    const centre: Vec3 = .init(5, 3, 3);
    const far = centre.distance(f.now.position);
    f.orbit(centre);
    f.step(.{}, 1, 0.5, 1e-6);
    try testing.expect(f.now.position.approxEql(.init(1, 2, 3), 1e-3));
    f.step(.{}, 1, 0, 0.1);
    try testing.expect(f.now.position.approxEql(.init(1, 2, 3), 1e-3));
    try testing.expect(ahead(f.now.angles).approxEql(centre.sub(f.now.position).scale(1 / far), 1e-4));
    f.step(.{ .turn = .{ 2, 0.3 } }, 1, 0, 0.1);
    try testing.expectApproxEqAbs(far, centre.distance(f.now.position), 1e-3);
    f.step(.{ .closer = 1 }, 1, 0, 0.1);
    try testing.expectApproxEqAbs(far / 1.2, centre.distance(f.now.position), 1e-3);
    const before = f.now.position;
    f.around.?.centre = centre.add(.init(0, 0, 2));
    f.step(.{}, 1, 0.5, 0.01);
    try testing.expect(f.now.position.approxEql(before.add(.init(0, 0, 2)), 1e-3));
    // It stays where it was left
    const there = f.now.position;
    f.leave();
    f.step(.{}, 1, 0.5, 0.01);
    try testing.expect(f.now.position.approxEql(there, 1e-4));
}

test "a pose comes back from its rotation, and it's as far along whatever the frame rate" {
    const p: Pose = .{ .position = .init(0, 0, 0), .angles = .init(-0.4, 0.7, 0.3), .fov = null };
    try testing.expect(Pose.of(p.position, p.rotation(), null).angles.approxEql(p.angles, 1e-4));
    var fast = still(.init(0, 0, 0));
    var slow = fast;
    fast.to.position = .init(5, 5, 5);
    slow.to.position = .init(5, 5, 5);
    for (0..10) |_| fast.step(.{}, 1, 0.5, 0.01);
    slow.step(.{}, 1, 0.5, 0.1);
    try testing.expect(fast.now.position.approxEql(slow.now.position, 1e-4));
}
