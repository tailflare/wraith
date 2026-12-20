//! Icons for games without a picture, chosen by id.

const std = @import("std");
const Ui = @import("lib_ui").Ui;
const Vec2f = @import("lib_math").Vec2f;
const colors = @import("colors.zig");

/// In a circle of radius 1.
const Emblem = struct {
    /// Its outline, or all of the circle.
    outline: ?[]const Vec2f = null,

    /// Shapes cut out of it.
    holes: []const []const Vec2f = &.{},

    /// Bands cut across it, from 0 at the top to 1.
    bars: []const [2]f32 = &.{ .{ 0.6, 0.635 }, .{ 0.72, 0.765 }, .{ 0.85, 0.905 } },
};

const all = [_]Emblem{ sun, kitsune, wolf, torii, skull };

const sun: Emblem = .{ .bars = &.{ .{ 0.5, 0.58 }, .{ 0.64, 0.72 }, .{ 0.76, 1 } } };

/// A fox mask.
const kitsune: Emblem = .{
    .outline = whole(&.{ .{ 0, -0.3 }, .{ 0.26, -0.4 }, .{ 0.74, -1 }, .{ 0.86, -0.28 }, .{ 0.7, 0.1 }, .{ 0.36, 0.46 }, .{ 0.12, 0.88 }, .{ 0, 0.94 } }),
    .holes = pair(&.{ .{ 0.2, 0.16 }, .{ 0.56, -0.12 }, .{ 0.5, 0.1 }, .{ 0.3, 0.22 } }) ++ .{whole(&.{ .{ 0, -0.22 }, .{ 0.07, -0.08 }, .{ 0, 0.06 } })},
};

const wolf: Emblem = .{
    .outline = whole(&.{ .{ 0, -0.5 }, .{ 0.2, -0.58 }, .{ 0.5, -1 }, .{ 0.66, -0.46 }, .{ 0.82, -0.1 }, .{ 0.96, 0.22 }, .{ 0.72, 0.22 }, .{ 0.76, 0.5 }, .{ 0.5, 0.46 }, .{ 0.34, 0.74 }, .{ 0.16, 0.94 }, .{ 0, 0.94 } }),
    .holes = pair(&.{ .{ 0.16, 0.1 }, .{ 0.5, -0.12 }, .{ 0.42, 0.1 } }) ++ pair(&.{ .{ 0.4, -0.66 }, .{ 0.49, -0.82 }, .{ 0.55, -0.5 } }),
};

/// A shrine's gate.
const torii: Emblem = .{
    .outline = whole(&.{ .{ 0, -0.7 }, .{ 0.5, -0.74 }, .{ 1, -0.86 }, .{ 0.92, -0.5 }, .{ 0.66, -0.46 }, .{ 0.66, -0.2 }, .{ 0.8, -0.2 }, .{ 0.8, -0.02 }, .{ 0.68, -0.02 }, .{ 0.74, 0.9 }, .{ 0.5, 0.9 }, .{ 0.46, -0.02 }, .{ 0, -0.02 } }),
    .holes = pair(&.{ .{ 0.08, -0.46 }, .{ 0.46, -0.46 }, .{ 0.46, -0.2 }, .{ 0.08, -0.2 } }),
};

const skull: Emblem = .{
    .outline = whole(&.{ .{ 0, -0.92 }, .{ 0.42, -0.84 }, .{ 0.72, -0.54 }, .{ 0.8, -0.12 }, .{ 0.7, 0.22 }, .{ 0.44, 0.36 }, .{ 0.4, 0.82 }, .{ 0, 0.82 } }),
    .holes = pair(&.{ .{ 0.16, -0.12 }, .{ 0.56, -0.22 }, .{ 0.5, 0.1 }, .{ 0.24, 0.14 } }) ++ pair(&.{ .{ 0.17, 0.56 }, .{ 0.23, 0.56 }, .{ 0.23, 0.84 }, .{ 0.17, 0.84 } }) ++ .{ whole(&.{ .{ 0, 0.16 }, .{ 0.09, 0.34 }, .{ 0, 0.34 } }), whole(&.{ .{ 0, 0.56 }, .{ 0.03, 0.56 }, .{ 0.03, 0.84 }, .{ 0, 0.84 } }) },
    .bars = &.{},
};

/// Mirrors a shape from its right half, given from the top middle down.
fn whole(comptime half: []const [2]f32) []const Vec2f {
    comptime {
        var out: []const Vec2f = &.{};
        for (half) |p| out = out ++ .{Vec2f{ .x = p[0], .y = p[1] }};
        for (0..half.len) |i| {
            const p = half[half.len - 1 - i];
            if (p[0] != 0) out = out ++ .{Vec2f{ .x = -p[0], .y = p[1] }};
        }
        return out;
    }
}

/// One on the right, and the same on the left.
fn pair(comptime right: []const [2]f32) []const []const Vec2f {
    comptime {
        var a: []const Vec2f = &.{};
        var b: []const Vec2f = &.{};
        for (right) |p| {
            a = a ++ .{Vec2f{ .x = p[0], .y = p[1] }};
            b = b ++ .{Vec2f{ .x = -p[0], .y = p[1] }};
        }
        return &.{ a, b };
    }
}

/// Draws game `id`'s icon, always the same one, with `ground` in its gaps.
pub fn draw(d: Ui.Draw, id: []const u8, middle: Vec2f, across: f32, color: u32, ground: u32) void {
    // Other bits than its colours are by
    const e = all[(colors.hash(id) >> 12) % all.len];
    const radius = across / 2;
    if (e.outline) |o| fill(d, o, middle, radius, color) else d.circle(middle, radius, color, 0);
    for (e.holes) |h| fill(d, h, middle, radius, ground);
    for (e.bars) |bar| d.rect(.{ .x = middle.x - radius - 1, .y = middle.y - radius + across * bar[0] }, .{ .x = across + 2, .y = across * (bar[1] - bar[0]) + 1 }, ground, 0, 0);
}

fn fill(d: Ui.Draw, points: []const Vec2f, middle: Vec2f, radius: f32, color: u32) void {
    const most = comptime most: {
        var n: usize = 0;
        for (all) |e| {
            if (e.outline) |o| n = @max(n, o.len);
            for (e.holes) |h| n = @max(n, h.len);
        }
        break :most n;
    };
    var at: [most]Vec2f = undefined;
    for (points, at[0..points.len]) |p, *to| to.* = middle.add(p.scale(radius));
    d.shape(.from(at[0..points.len]), color);
}
