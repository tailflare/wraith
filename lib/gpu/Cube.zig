//! How a whole cube texture is looked at, and what's under each pixel of that, as `psAround` draws it.
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

const Cube = @This();

shape: Shaders.CubeShape = .inside,

/// In radians. 0 is along +Z, more is to the right and up.
yaw: f32 = 0,
pitch: f32 = 0,

/// How much is seen from inside, top to bottom, in radians.
field: f32 = 1.5,

/// Where all of a ball or cross is, as parts of what's drawn.
at: Place = .{},

/// Which way is up in it, along an axis. The other two are in the same turn, so it's never mirrored.
up: [3]f32 = .{ 0, 1, 0 },

/// Upside down.
flip: bool = false,

pub const Place = struct { from: [2]f32 = .{ 0, 0 }, whole: [2]f32 = .{ 1, 1 } };

/// How many sides a cross is across and down.
pub const cross: [2]f32 = .{ 4, 3 };

/// The biggest one in the middle of `size`.
pub fn fitted(shape: Shaders.CubeShape, size: [2]f32) Place {
    const of: [2]f32 = if (shape == .unfolded) cross else .{ 1, 1 };
    const scale = @min(size[0] / of[0], size[1] / of[1]);
    const whole: [2]f32 = .{ of[0] * scale / size[0], of[1] * scale / size[1] };
    return .{ .from = .{ (1 - whole[0]) / 2, (1 - whole[1]) / 2 }, .whole = whole };
}

/// What the shader's given to draw `size` pixels of one whose sides are `side` pixels.
pub fn around(c: *const Cube, size: [2]f32, side: f32) Shaders.Around {
    const sin = .{ @sin(c.yaw), @sin(c.pitch) };
    const cos = .{ @cos(c.yaw), @cos(c.pitch) };
    const wide = if (c.shape == .inside) @tan(c.field / 2) else 1;
    var out: Shaders.Around = .{
        .first = undefined,
        .each = undefined,
        .right = c.turned(.{ cos[0] * wide, 0, -sin[0] * wide }),
        .up = c.turned(.{ -sin[0] * sin[1] * wide, cos[1] * wide, -cos[0] * sin[1] * wide }),
        .ahead = c.turned(.{ sin[0] * cos[1], sin[1], cos[0] * cos[1] }),
        .shape = c.shape,
        .level = 0,
        .edge = 0,
    };
    const whole: [2]f32 = .{ c.at.whole[0] * size[0], c.at.whole[1] * size[1] };
    const from: [2]f32 = .{ c.at.from[0] * size[0], c.at.from[1] * size[1] };
    switch (c.shape) {
        .unfolded => {
            // A cross is never turned
            out.right = c.turned(.{ 1, 0, 0 });
            out.up = c.turned(.{ 0, 1, 0 });
            out.ahead = c.turned(.{ 0, 0, 1 });
            out.each = .{ cross[0] / whole[0], cross[1] / whole[1] };
            out.first = .{ -from[0] * out.each[0], -from[1] * out.each[1] };
            out.level = @max(@log2(side * out.each[0]), 0);
        },
        .ball => {
            out.each = .{ 2 / whole[0], -2 / whole[1] };
            out.first = .{ -1 - from[0] * out.each[0], 1 - from[1] * out.each[1] };
            out.edge = out.each[0];
        },
        else => {
            out.each = .{ 2 / size[1], -2 / size[1] };
            out.first = .{ -size[0] / size[1], 1 };
        },
    }
    return out;
}

/// `d`, with Y up and Z ahead, as it is in the cube.
fn turned(c: *const Cube, d: [3]f32) [4]f32 {
    const ahead: [3]f32 = .{ c.up[2], c.up[0], c.up[1] };
    const y = if (c.flip) -d[1] else d[1];
    var out: [4]f32 = @splat(0);
    for (0..3) |i| {
        const j = (i + 1) % 3;
        const k = (i + 2) % 3;
        out[i] = d[0] * (c.up[j] * ahead[k] - c.up[k] * ahead[j]) + y * c.up[i] + d[2] * ahead[i];
    }
    return out;
}

/// A place on a side: 0 to 5 for +X, -X, +Y, -Y, +Z and -Z, and how far from its top left, from 0 to 1.
pub const Spot = struct {
    side: u32,
    at: [2]f32,

    /// Which of a side's `size` pixels it's on.
    pub fn pixel(s: Spot, size: u32) [2]u32 {
        const wide: f32 = @floatFromInt(size);
        return .{ @min(@as(u32, @trunc(s.at[0] * wide)), size -| 1), @min(@as(u32, @trunc(s.at[1] * wide)), size -| 1) };
    }
};

/// What's drawn at `pos`, in pixels. Null for nothing.
pub fn spotAt(a: *const Shaders.Around, pos: [2]f32) ?Spot {
    const q: [2]f32 = .{ a.first[0] + pos[0] * a.each[0], a.first[1] + pos[1] * a.each[1] };
    var d: [3]f32 = undefined;
    switch (a.shape) {
        .unfolded => d = unfolded(q) orelse return null,
        .ball => {
            const r = q[0] * q[0] + q[1] * q[1];
            if (r > 1) return null;
            const z = @sqrt(1 - r);
            d = .{ 2 * z * q[0], 2 * z * q[1], 1 - 2 * z * z };
        },
        else => d = .{ q[0], q[1], 1 },
    }
    var way: [3]f32 = undefined;
    for (&way, 0..) |*to, i| to.* = d[0] * a.right[i] + d[1] * a.up[i] + d[2] * a.ahead[i];
    return spotOf(way);
}

/// The way to a place on the cross, in sides.
fn unfolded(q: [2]f32) ?[3]f32 {
    if (q[0] < 0 or q[1] < 0 or q[0] >= cross[0] or q[1] >= cross[1]) return null;
    const column = @floor(q[0]);
    const row = @floor(q[1]);
    if (row != 1 and column != 1) return null;
    const u = (q[0] - column) * 2 - 1;
    const v = (q[1] - row) * 2 - 1;
    if (row == 0) return .{ u, 1, v };
    if (row == 2) return .{ u, -1, -v };
    return switch (@as(u32, @trunc(column))) {
        0 => .{ -1, -v, u },
        1 => .{ u, -v, 1 },
        2 => .{ 1, -v, -u },
        else => .{ -u, -v, -1 },
    };
}

fn spotOf(d: [3]f32) Spot {
    const x = @abs(d[0]);
    const y = @abs(d[1]);
    const z = @abs(d[2]);
    const side: u32, const u: f32, const v: f32, const by: f32 = if (x >= y and x >= z)
        (if (d[0] > 0) .{ 0, -d[2], -d[1], x } else .{ 1, d[2], -d[1], x })
    else if (y >= z)
        (if (d[1] > 0) .{ 2, d[0], d[2], y } else .{ 3, d[0], -d[2], y })
    else
        (if (d[2] > 0) .{ 4, d[0], -d[1], z } else .{ 5, -d[0], -d[1], z });
    return .{ .side = side, .at = .{ (u / by + 1) / 2, (v / by + 1) / 2 } };
}

const tests = struct {
    const std = @import("std");

    const testing = std.testing;

    fn expectSpot(side: u32, at: [2]f32, is: ?Spot) !void {
        try testing.expectEqual(side, is.?.side);
        for (at, is.?.at) |want, got| try testing.expectApproxEqAbs(want, got, 0.001);
    }

    test "each side's where it should be from inside, on a ball and unfolded" {
        const size: [2]f32 = .{ 200, 100 };
        const quarter = std.math.pi / 2.0;
        const z_up: [3]f32 = .{ 0, 0, 1 };
        for ([_]Cube{ .{}, .{ .yaw = quarter }, .{ .yaw = 2 * quarter }, .{ .yaw = -quarter }, .{ .pitch = quarter }, .{ .pitch = -quarter }, .{ .pitch = quarter, .flip = true }, .{ .up = z_up }, .{ .up = z_up, .yaw = quarter }, .{ .up = z_up, .pitch = quarter } }, [_]u32{ 4, 0, 5, 1, 2, 3, 3, 0, 2, 4 }) |c, side| {
            const a = c.around(size, 64);
            try expectSpot(side, .{ 0.5, 0.5 }, spotAt(&a, .{ 100, 50 }));
        }
        const ahead = (Cube{ .field = quarter }).around(size, 64);
        // As far up as a side is, and past its right
        try expectSpot(4, .{ 0.5, 0.005 }, spotAt(&ahead, .{ 100, 0.5 }));
        try testing.expectEqual(0, spotAt(&ahead, .{ 199, 50 }).?.side);

        const ball: Cube = .{ .shape = .ball, .at = fitted(.ball, size) };
        const around_ball = ball.around(size, 64);
        // Its middle has what's behind whoever looks
        try expectSpot(5, .{ 0.5, 0.5 }, spotAt(&around_ball, .{ 100, 50 }));
        try testing.expectEqual(0, spotAt(&around_ball, .{ 100 + 50 * @sin(0.25 * std.math.pi), 50 }).?.side);
        try testing.expectEqual(2, spotAt(&around_ball, .{ 100, 50 - 50 * @sin(0.25 * std.math.pi) }).?.side);
        try testing.expectEqual(null, spotAt(&around_ball, .{ 51, 1 }));

        const flat: Cube = .{ .shape = .unfolded, .at = fitted(.unfolded, .{ 400, 300 }) };
        const around_flat = flat.around(.{ 400, 300 }, 400);
        try testing.expectEqual(2, around_flat.level);
        for ([_][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 }, .{ 1, 0 }, .{ 1, 2 } }, [_]u32{ 1, 4, 0, 5, 2, 3 }) |cell, side|
            try expectSpot(side, .{ 0.25, 0.75 }, spotAt(&around_flat, .{ cell[0] * 100 + 25, cell[1] * 100 + 75 }));
        try testing.expectEqual(null, spotAt(&around_flat, .{ 50, 50 }));
        const around_up = (Cube{ .shape = .unfolded, .at = flat.at, .up = z_up }).around(.{ 400, 300 }, 400);
        for ([_][2]f32{ .{ 1, 1 }, .{ 1, 0 }, .{ 1, 2 } }, [_]u32{ 0, 4, 5 }) |cell, side|
            try testing.expectEqual(side, spotAt(&around_up, .{ cell[0] * 100 + 25, cell[1] * 100 + 75 }).?.side);
    }
};

test {
    _ = tests;
}
