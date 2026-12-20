//! Panel parts shared by our programs and the overlay.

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
    return (color & 0xFFFFFF00) | @as(u32, @intFromFloat(@round(was * alpha)));
}
