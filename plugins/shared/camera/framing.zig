//! Where a camera goes to see all of something.

const std = @import("std");
const math = @import("wraith_math").Wraith.Math;
const W = @import("wraith").Wraith;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

/// The most of the picture's height or width it fills.
const share = 0.5;

/// In radians. Straight up or down has no yaw.
const steepest = std.math.degreesToRadians(89.5);

pub const Box = struct {
    low: Vec3d = .splat(std.math.inf(f64)),
    high: Vec3d = .splat(-std.math.inf(f64)),

    pub fn add(b: *Box, point: Vec3d) void {
        b.low = b.low.min(point);
        b.high = b.high.max(point);
    }

    pub fn addAround(b: *Box, point: Vec3d, radius: f64) void {
        b.add(point.sub(.splat(radius)));
        b.add(point.add(.splat(radius)));
    }

    pub fn movedBy(b: Box, by: Vec3d) Box {
        return .{ .low = b.low.add(by), .high = b.high.add(by) };
    }

    pub fn middle(b: Box) ?Vec3d {
        const size = b.high.sub(b.low);
        for ([_]f64{ size.x, size.y, size.z }) |x| if (!std.math.isFinite(x) or x < 0) return null;
        return b.low.lerp(b.high, 0.5);
    }

    pub fn corners(b: Box) [8]Vec3d {
        var out: [8]Vec3d = undefined;
        for (&out, 0..) |*x, i| x.* = .init(if (i & 1 == 0) b.low.x else b.high.x, if (i & 2 == 0) b.low.y else b.high.y, if (i & 4 == 0) b.low.z else b.high.z);
        return out;
    }
};

/// Turns to the box and moves straight to fit it. `fov` is vertical, in radians, and `shape` is width divided by height.
pub fn frame(from: W.CameraView, box: Box, fov: f64, shape: f64) ?W.CameraView {
    const middle = box.middle() orelse return null;
    var to = from;
    const way = middle.sub(from.position);
    const length = way.length();
    if (length > 1e-3) {
        to.angles.x = std.math.clamp(-std.math.asin(std.math.clamp(way.y / length, -1, 1)), -steepest, steepest);
        to.angles.y = std.math.atan2(way.x, way.z);
    }
    to.position = middle.sub(ahead(to, box, fov, shape) orelse return null);
    return to;
}

/// From `view` to the box's middle once it's framed, without turning.
pub fn ahead(view: W.CameraView, box: Box, fov: f64, shape: f64) ?Vec3d {
    const middle = box.middle() orelse return null;
    const turned: Quatd = .fromAngles(view.angles);
    const tall = @tan(fov / 2) * share;
    const wide = tall * shape;
    var far: f64 = 0;
    for (box.corners()) |corner| {
        const seen = turned.conjugate().rotate(corner.sub(middle));
        far = @max(far, @abs(seen.y) / tall - seen.z, @abs(seen.x) / wide - seen.z);
    }
    return turned.rotate(.init(0, 0, 1)).scale(far);
}

/// How far `box` reaches from the picture's middle, where 1 is the edge. Null if any is behind the camera.
pub fn filled(view: W.CameraView, box: Box, fov: f64, shape: f64) ?[2]f64 {
    const turned: Quatd = .fromAngles(view.angles);
    const tall = @tan(fov / 2);
    var most: [2]f64 = .{ 0, 0 };
    for (box.corners()) |corner| {
        const seen = turned.conjugate().rotate(corner.sub(view.position));
        if (seen.z <= 0) return null;
        most[0] = @max(most[0], @abs(seen.y) / seen.z / tall);
        most[1] = @max(most[1], @abs(seen.x) / seen.z / tall / shape);
    }
    return most;
}

const tests = struct {
    const testing = std.testing;

    test "a tall box fills half the height, a wide one half the width" {
        const from: W.CameraView = .{ .position = .init(3, 8, -20), .angles = .init(0.3, 2, 0.2) };
        const shape = 16.0 / 9.0;
        const tall: Box = .{ .low = .init(-0.5, 0, 9.5), .high = .init(0.5, 6, 10.5) };
        const wide: Box = .{ .low = .init(-20, 0, 9.5), .high = .init(20, 1, 10.5) };
        for ([_]Box{ tall, wide }, 0..) |box, i| {
            const view = frame(from, box, 0.8, shape).?;
            const most = filled(view, box, 0.8, shape).?;
            try testing.expectApproxEqAbs(share, most[i], 1e-9);
            try testing.expect(most[1 - i] < share);
            // Stays on the line to the box
            const was = from.position.sub(box.middle().?).normalize();
            const is = view.position.sub(box.middle().?).normalize();
            try testing.expect(was.approxEql(is, 1e-9));
            try testing.expectEqual(from.angles.z, view.angles.z);
        }
    }

    test "what's moved to the camera is framed there" {
        const view: W.CameraView = .{ .position = .init(3, 8, -20), .angles = .init(0.3, 2, 0) };
        const box: Box = .{ .low = .init(40, 0, 9), .high = .init(41, 2, 10) };
        const by = view.position.add(ahead(view, box, 0.8, 1.5).?).sub(box.middle().?);
        const most = filled(view, box.movedBy(by), 0.8, 1.5).?;
        try testing.expectApproxEqAbs(share, @max(most[0], most[1]), 1e-9);
    }

    test "one from inside or right above is still framed" {
        const box: Box = .{ .low = .init(-1, -1, -1), .high = .init(1, 1, 1) };
        for ([_]Vec3d{ .init(0, 0, 0), .init(0.2, 0.1, 0), .init(0, 30, 0) }) |position| {
            const view = frame(.{ .position = position, .angles = .init(0, 1, 0) }, box, 1, 1).?;
            const most = filled(view, box, 1, 1).?;
            try testing.expectApproxEqAbs(share, @max(most[0], most[1]), 1e-9);
        }
        try testing.expect(frame(.{ .position = .zero, .angles = .zero }, .{}, 1, 1) == null);
    }
};

test {
    _ = tests;
}
