//! Where a flown camera is and where it's going, in Wraith's space: Y up, +Z forward, left-handed, in metres.

const std = @import("std");
const math = @import("lib_math");
const W = @import("wraith").Wraith;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const Flight = @This();

/// Where it's been told to be.
to: Pose,

/// On the way there.
now: Pose,

pub const Pose = struct {
    position: Vec3d,

    /// As in `Quatd.fromAngles`. `y` can be any number of turns.
    angles: Vec3d,

    /// From top to bottom, in radians. Null for one that isn't known.
    fov: ?f64,

    pub fn of(position: Vec3d, turned: Quatd, fov: ?f64) Pose {
        return .{ .position = position, .angles = turned.normalize().angles(), .fov = fov };
    }

    pub fn from(v: W.CameraView) Pose {
        return .{ .position = v.position, .angles = v.angles, .fov = v.fov.get() };
    }

    pub fn view(p: Pose) W.CameraView {
        return .{ .position = p.position, .angles = within(p.angles), .fov = .from(p.fov) };
    }

    pub fn rotation(p: Pose) Quatd {
        return .fromAngles(p.angles);
    }
};

/// The player's for one frame.
pub const Input = struct {
    /// Since the last frame.
    seconds: f64,

    /// Each from -1 to 1: right, up and ahead.
    move: Vec3d = .zero,

    /// In radians, right and up.
    right: f64 = 0,
    up: f64 = 0,

    /// To the left, in radians.
    roll: f64 = 0,

    /// In, as a part of the field of view.
    zoom: f64 = 0,

    /// Forward, in wheel notches.
    closer: f64 = 0,

    /// The roll is to be taken out.
    level: bool = false,

    /// In metres a second.
    speed: f64 = 1,

    /// Seconds to get to where it's told to be.
    smoothing: f64,
};

const radians = std.math.pi / 180.0;

/// Short of straight up, where right is anywhere.
pub const steepest = 89.5 * radians;

pub const least_fov = 5 * radians;
pub const most_fov = 150 * radians;

/// How long it'd take to fly one notch forward, in seconds.
const notch = 0.25;

pub fn at(pose: Pose) Flight {
    return .{ .to = pose, .now = pose };
}

pub fn step(f: *Flight, asked: Input) void {
    if (asked.level) f.level();
    const to = &f.to;
    to.angles.y += asked.right;
    to.angles.x = std.math.clamp(to.angles.x - asked.up, -steepest, steepest);
    to.angles.z += asked.roll;
    if (to.fov) |fov| to.fov = std.math.clamp(fov * @exp(-asked.zoom), least_fov, most_fov);
    // Up is the world's, and ahead where it looks, however it's tipped
    const untipped: Quatd = .fromAngles(.init(to.angles.x, to.angles.y, 0));
    const move = untipped.rotate(.init(asked.move.x, 0, asked.move.z)).add(.init(0, asked.move.y, 0));
    // Two ways at once is no faster than one
    const moved = move.scale(asked.speed * asked.seconds / @max(move.length(), 1));
    to.position = to.position.add(moved).add(untipped.rotate(.init(0, 0, 1)).scale(asked.closer * asked.speed * notch));

    const part = if (asked.smoothing <= 0) 1 else 1 - @exp(-asked.seconds * 4.6 / asked.smoothing);
    f.now.angles = f.now.angles.lerp(to.angles, part);
    f.now.position = f.now.position.lerp(to.position, part);
    f.now.fov = if (f.now.fov) |fov| fov + ((to.fov orelse fov) - fov) * part else to.fov;
}

/// On its way to `pose`, the short way round.
pub fn goTo(f: *Flight, pose: Pose) void {
    f.to = pose;
    f.to.angles.x = std.math.clamp(pose.angles.x, -steepest, steepest);
    f.to.fov = if (pose.fov) |fov| std.math.clamp(fov, least_fov, most_fov) else f.now.fov;
    for ([_]*f64{ &f.to.angles.y, &f.to.angles.z }, [_]f64{ f.now.angles.y, f.now.angles.z }) |x, from| {
        const turn = 2 * std.math.pi;
        x.* -= turn * @round((x.* - from) / turn);
    }
}

/// The same, with each within half a turn.
pub fn within(angles: Vec3d) Vec3d {
    const turn = 2 * std.math.pi;
    return .init(angles.x, angles.y - turn * @round(angles.y / turn), angles.z - turn * @round(angles.z / turn));
}

fn level(f: *Flight) void {
    var to = f.to;
    to.angles.z = 0;
    f.goTo(to);
}

const tests = struct {
    fn ahead(angles: Vec3d) Vec3d {
        return Quatd.fromAngles(angles).rotate(.init(0, 0, 1));
    }

    const testing = std.testing;

    /// `asked`, in one step of `seconds`.
    fn input(asked: anytype, speed: f64, smoothing: f64, seconds: f64) Input {
        var out: Input = .{ .speed = speed, .smoothing = smoothing, .seconds = seconds };
        inline for (@typeInfo(@TypeOf(asked)).@"struct".field_names) |name| @field(out, name) = @field(asked, name);
        return out;
    }

    fn still(angles: Vec3d) Flight {
        return .at(.{ .position = .init(1, 2, 3), .angles = angles, .fov = 1 });
    }

    test "it goes the way it looks, right is right, and up is the world's" {
        var f = still(.init(0, 0, 0));
        f.step(input(.{ .move = Vec3d.init(0, 0, 1) }, 2, 0, 0.5));
        try testing.expect(f.now.position.approxEql(.init(1, 2, 4), 1e-5));
        f.step(input(.{ .move = Vec3d.init(1, 0, 0) }, 2, 0, 0.5));
        try testing.expect(f.now.position.approxEql(.init(2, 2, 4), 1e-5));
        f.step(input(.{ .closer = -2 }, 2, 0, 0.01));
        try testing.expect(f.now.position.approxEql(.init(2, 2, 3), 1e-5));
        f.step(input(.{ .closer = 2 }, 2, 0, 0.01));
        // Turned right it faces +X, and when looking up E still moves along the world's up
        f.step(input(.{ .right = std.math.pi / 2.0, .up = 0.5 }, 2, 0, 0.5));
        const way = ahead(f.now.angles);
        try testing.expect(way.x > 0.8 and way.y > 0.4 and @abs(way.z) < 1e-5);
        f.step(input(.{ .move = Vec3d.init(0, 1, 0) }, 2, 0, 0.5));
        try testing.expect(f.now.position.approxEql(.init(2, 3, 4), 1e-5));
        f.step(input(.{ .move = Vec3d.init(1, 0, 1) }, 2, 0, 0.5));
        try testing.expectApproxEqAbs(1, f.now.position.distance(.init(2, 3, 4)), 1e-5);
    }

    test "it looks no further than up, zooms within its ends, and levels the short way" {
        var f = still(.init(0, 0, 0));
        f.step(input(.{ .up = 9, .zoom = 50, .roll = 6 }, 1, 0, 0.1));
        try testing.expect(f.now.angles.x < 0 and f.now.angles.x >= -std.math.pi / 2.0);
        try testing.expectApproxEqAbs(least_fov, f.now.fov.?, 1e-6);
        f.level();
        try testing.expectApproxEqAbs(2 * std.math.pi, f.to.angles.z, 1e-5);
    }

    test "it's turned to what's asked, the short way and no further than up" {
        var f = still(.init(0, 3, 0));
        f.goTo(.{ .position = .zero, .angles = .init(-9, -3, 0.5), .fov = 9 });
        try testing.expectApproxEqAbs(most_fov, f.to.fov.?, 1e-6);
        try testing.expectApproxEqAbs(2 * std.math.pi - 3, f.to.angles.y, 1e-5);
        try testing.expectApproxEqAbs(-steepest, f.to.angles.x, 1e-6);
        try testing.expect(within(f.to.angles).approxEql(.init(-steepest, -3, 0.5), 1e-5));
    }

    test "a pose comes back from its rotation, and it's as far along whatever the frame rate" {
        const p: Pose = .{ .position = .init(0, 0, 0), .angles = .init(-0.4, 0.7, 0.3), .fov = null };
        try testing.expect(Pose.of(p.position, p.rotation(), null).angles.approxEql(p.angles, 1e-4));
        var fast = still(.init(0, 0, 0));
        var slow = fast;
        fast.to.position = .init(5, 5, 5);
        slow.to.position = .init(5, 5, 5);
        for (0..10) |_| fast.step(input(.{}, 1, 0.5, 0.01));
        slow.step(input(.{}, 1, 0.5, 0.1));
        try testing.expect(fast.now.position.approxEql(slow.now.position, 1e-4));
    }
};

test {
    _ = tests;
}
