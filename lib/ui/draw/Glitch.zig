//! The glitch effect for showing and hiding: a fade, cut into three shifted strips with coloured edges. Only what's drawn shifts, not the mouse areas. With motion reduced, it only fades.

const std = @import("std");
const paint = @import("paint.zig");
const Theme = @import("Theme.zig");
const motion = @import("motion.zig");
const Rect = paint.Rect;

const Glitch = @This();

/// In seconds.
pub const in = 0.3;
pub const out = 0.4;
const fade_in = 0.15;

/// The largest element moved by the normal step.
const usual = 380;

/// How far it's come, from 0 to 1.
at: f32 = 0,

alpha: f32 = 0,

/// There, and still.
pub const there: Glitch = .{ .at = 1, .alpha = 1 };

/// How it's out of place: in three strips, each moved, with its colours at their ends.
pub const Jolt = struct {
    /// Where the strips meet, from 0 to 1 across it.
    cuts: [2]f32,

    by: [3]f32,
    apart: f32,
};

/// Fewer at the start, more at the end.
const jolts = [_]Jolt{
    .{ .cuts = .{ 0.3, 0.6 }, .by = .{ -6, 9, -3 }, .apart = 5 },
    .{ .cuts = .{ 0.45, 0.7 }, .by = .{ 4, -6, 2 }, .apart = 4 },
    .{ .cuts = .{ 0.2, 0.8 }, .by = .{ -2, 3, -2 }, .apart = 3 },
    .{ .cuts = .{ 0.55, 0.75 }, .by = .{ 0, 2, 0 }, .apart = 1.5 },
};

/// Each frame. From wherever it is, if it turns round.
pub fn step(g: *Glitch, seconds: f32, show: bool) void {
    if (show) {
        g.at = @min(1, g.at + seconds / in);
        g.alpha = @min(1, g.alpha + seconds / fade_in);
        return;
    }
    const to = @max(0, g.at - seconds / out);
    // Both end together
    g.alpha = if (g.at > 0) g.alpha * to / g.at else 0;
    g.at = to;
}

pub fn isGone(g: *const Glitch) bool {
    return g.at == 0;
}

/// Null while it's still.
pub fn jolt(g: *const Glitch) ?Jolt {
    if (g.at >= 1 or motion.isReduced()) return null;
    return jolts[@intFromFloat(g.at * jolts.len)];
}

/// Applies it to everything painted since `from`, covering `r` and its surroundings. Its ends have no `colors` if that's null.
pub fn apply(g: *const Glitch, p: paint.Painter, from: paint.Mark, r: Rect, colors: ?*const Theme.Colors) void {
    if (g.jolt()) |one| {
        var j = one;
        const scale = std.math.clamp(@max(r.w, r.h) / usual, 1, 3);
        for (&j.by) |*by| by.* *= scale;
        j.apart *= scale;
        p.glitch(from, r, j, if (colors) |t| .{ paint.fade(t.accent, 0.7), paint.fade(t.second, 0.7) } else .{ 0, 0 });
    }
    if (g.alpha < 1) p.dim(from, g.alpha);
}

const tests = struct {
    const testing = std.testing;

    test "it's less out of place as it comes, more as it goes, and still between" {
        var g: Glitch = .{};
        try testing.expect(g.isGone());
        try testing.expectEqual(jolts[0], g.jolt().?);
        motion.reduce(true);
        try testing.expectEqual(null, g.jolt());
        motion.reduce(false);
        g.step(in * 0.6, true);
        try testing.expectEqual(jolts[2], g.jolt().?);
        try testing.expectEqual(1, g.alpha);
        g.step(in, true);
        try testing.expectEqual(null, g.jolt());
        g.step(out * 0.1, false);
        try testing.expectEqual(jolts[3], g.jolt().?);
        g.step(out * 0.8, false);
        try testing.expectEqual(jolts[0], g.jolt().?);
        g.step(out, false);
        try testing.expect(g.isGone() and g.alpha == 0);
    }

    test "turned round, it goes on from where it is" {
        var g: Glitch = .{};
        g.step(0.09, true);
        const alpha = g.alpha;
        g.step(0.001, false);
        try testing.expectApproxEqAbs(alpha, g.alpha, 0.01);
        g.step(0.001, true);
        try testing.expectApproxEqAbs(alpha, g.alpha, 0.01);
    }

    test "what's painted is cut across its length, its strips moved, and each clipped to where it's cut" {
        const Surface = @import("../surface/Surface.zig");
        const c = @import("lib_imgui").c;
        const items = @import("lib_imgui").items;
        var surface: Surface = try .init(testing.allocator, Surface.test_options);
        defer surface.deinit();
        surface.begin(800, 600, 1, 0.02);
        defer surface.end();
        surface.ui.begin();
        const p: paint.Painter = .{ .list = c.ImGui_GetForegroundDrawList().? };
        for ([_]Rect{ .{ .x = 100, .y = 100, .w = 200, .h = 50 }, .{ .x = 100, .y = 100, .w = 50, .h = 200 } }) |r| {
            // Not started yet
            p.fill(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, paint.rgb(0xffffff));
            const from = p.mark();
            p.fill(r, paint.rgb(0xffffff));
            const commands = p.list.CmdBuffer.Size;
            const count: usize = @as(usize, @intCast(p.list.VtxBuffer.Size)) - from.vertex;
            p.glitch(from, r, jolts[0], .{ 0, 0 });
            const v = items(p.list.VtxBuffer);
            try testing.expect(v[from.vertex - 1].col == paint.rgb(0xffffff));
            for (v[from.vertex..][0..count]) |one| try testing.expectEqual(0, one.col >> 24);
            const across = r.w > r.h;
            for (jolts[0].by, 1..) |by, strip| {
                const was = v[from.vertex].pos;
                const now = v[from.vertex + strip * count].pos;
                try testing.expectEqual(if (across) by else 0, now.x - was.x);
                try testing.expectEqual(if (across) 0 else by, now.y - was.y);
            }
            // The first strip ends at its cut
            const first = items(p.list.CmdBuffer)[@intCast(commands)].ClipRect;
            try testing.expectEqual(115, if (across) first.w else first.z);
        }
    }
};

test {
    _ = tests;
}
