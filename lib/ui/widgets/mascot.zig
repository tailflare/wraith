//! The ghost, floating over its shadow.

const std = @import("std");
const paint = @import("../draw/paint.zig");
const motion = @import("../draw/motion.zig");
const icon = @import("../draw/icon.zig");
const Widgets = @import("Widgets.zig");
const Image = @import("lib_gpu").Image;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("lib_math").Vec2f;
const Rect = paint.Rect;

/// How long it takes to go up and down, in seconds.
const period = 3;

/// How far, as part of its side.
const far = 0.03;

const leans = std.math.degreesToRadians(1.5);

/// The icon's size, as part of its side. It's 1.3 times as tall, so this makes it as tall as the picture's.
const icon_part = 0.725;

pub const Pose = struct {
    look: Ui.Ghost = .color,

    /// Never, while motion's reduced.
    floats: bool = true,
    shadow: bool = true,
};

/// Around `at`, `side` across.
pub fn mascot(w: *Widgets, at: Vec2f, side: f32, pose: Pose) void {
    const p = w.p;
    const moves = pose.floats and !motion.isReduced();
    const turn: f32 = @floatCast(@mod(w.time / period, 1) * std.math.tau);
    const up: f32 = if (moves) @sin(turn) else 0;
    if (pose.shadow) p.light(.{ .x = at.x, .y = at.y + side * 0.55 }, side * 0.45, side * 0.08 * (1.1 - 0.2 * up), paint.fade(w.theme.colors.accent, 0.25));
    const r: Rect = .{ .x = at.x - side / 2, .y = at.y - side / 2 - side * far * up, .w = side, .h = side };
    const from = p.mark();
    if (pose.look == .plain) w.icon(r, side * icon_part, switch (w.theme.shade) {
        .dark => 0xFFFFFFFF,
        .light => 0xFF000000,
    }, icon.named("wraith")) else {
        const image = w.ghost_image orelse image: {
            w.ghost_image = Image.read(w.a, @embedFile("mascot.png"), null) catch return;
            break :image w.ghost_image.?;
        };
        w.picture(p, .{ .image = image }, paint.Shape.rect(r).slice(), r, 0xFFFFFFFF, false);
    }
    if (moves) p.tilt(from, .{ .x = at.x, .y = at.y }, -leans * @cos(turn));
}

const tests = struct {
    test "either look stays in its side" {
        const c = @import("lib_imgui").c;
        const items = @import("lib_imgui").items;
        const Surface = @import("../surface/Surface.zig");
        var surface: Surface = try .init(std.testing.allocator, Surface.test_options);
        defer surface.deinit();
        for ([_]Ui.Ghost{ .color, .plain }) |look| {
            surface.begin(400, 400, 1, 0.5);
            defer surface.end();
            surface.ui.begin();
            surface.ui.p = .{ .list = c.ImGui_GetForegroundDrawList().? };
            const from = surface.ui.p.mark();
            surface.ui.mascot(.{ .x = 200, .y = 200 }, 180, .{ .look = look, .floats = false, .shadow = false });
            const drawn = items(surface.ui.p.list.VtxBuffer)[from.vertex..];
            try std.testing.expect(drawn.len > 0);
            // A pixel over, as a picture's edge is smoothed
            for (drawn) |v| {
                try std.testing.expect(@abs(v.pos.x - 200) <= 91);
                try std.testing.expect(@abs(v.pos.y - 200) <= 91);
            }
        }
    }

    test "it floats, but not with motion reduced" {
        const c = @import("lib_imgui").c;
        const items = @import("lib_imgui").items;
        const Surface = @import("../surface/Surface.zig");
        var surface: Surface = try .init(std.testing.allocator, Surface.test_options);
        defer surface.deinit();
        defer motion.reduce(false);
        for ([_]bool{ false, true }) |is_reduced| for ([_]Ui.Ghost{ .color, .plain }) |look| {
            motion.reduce(is_reduced);
            var tops: [2]f32 = undefined;
            for (&tops) |*top| {
                surface.begin(400, 400, 1, 0.5);
                defer surface.end();
                surface.ui.begin();
                surface.ui.p = .{ .list = c.ImGui_GetForegroundDrawList().? };
                const from = surface.ui.p.mark();
                surface.ui.mascot(.{ .x = 200, .y = 200 }, 100, .{ .look = look, .shadow = false });
                top.* = items(surface.ui.p.list.VtxBuffer)[from.vertex].pos.y;
            }
            try std.testing.expectEqual(is_reduced, tops[0] == tops[1]);
        };
    }
};

test {
    _ = tests;
}
