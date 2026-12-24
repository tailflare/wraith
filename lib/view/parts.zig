//! Panel parts shared by our programs and the overlay.

const std = @import("std");
const Vec2f = @import("lib_math").Vec2f;
const Ui = @import("wraith_ui").Wraith.Ui;
const Press = @import("handlers.zig").Press;

/// Makes `row` one of several choices, where `on` is the current one.
pub fn option(row: Ui.View, on: bool, clicked: Press) void {
    row.press(clicked);
    row.backdrop(if (on) .from(drawOn) else .from(drawOff));
}

fn drawOn(d: Ui.Draw, size: Vec2f) void {
    const color = d.colors().accent;
    d.rect(.zero, size, fade(color, 0.12), 0, 0);
    d.rect(.zero, .{ .x = 3, .y = size.y }, color, 0, 0);
}

fn drawOff(d: Ui.Draw, size: Vec2f) void {
    const over = d.ease(1, if (d.hovered()) 1 else 0, 0.12);
    if (over > 0) d.rect(.zero, size, fade(d.colors().second, 0.12 * over), 0, 0);
}

/// `color`, as `Draw` has them, less solid.
pub fn fade(color: u32, alpha: f32) u32 {
    const was: f32 = @floatFromInt(color & 0xFF);
    return (color & 0xFFFFFF00) | @as(u32, @intFromFloat(@round(was * std.math.clamp(alpha, 0, 1))));
}

/// `from` as far to `to` as `part`, each as `Draw` has them.
pub fn mix(from: u32, to: u32, part: f32) u32 {
    var out: u32 = 0;
    for (0..4) |i| {
        const by: u5 = @intCast(i * 8);
        const x: f32 = @floatFromInt((from >> by) & 0xFF);
        const y: f32 = @floatFromInt((to >> by) & 0xFF);
        out |= @as(u32, @intFromFloat(@round(x + (y - x) * std.math.clamp(part, 0, 1)))) << by;
    }
    return out;
}

test "fading leaves the colour" {
    try std.testing.expectEqual(0x12345680, fade(0x123456FF, 0.5));
}

test mix {
    try std.testing.expectEqual(0x804080FF, mix(0x000080FF, 0xFF8080FF, 0.5));
}
