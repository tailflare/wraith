//! Labels on a graph, and the tooltip under the mouse.

const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

/// How tall a line of them is.
pub const high = 16;

/// Draws at `at`, `room` wide, or as wide as the text if 0. Returns its width.
pub fn put(d: Ui.Draw, at: Vec2f, room: f32, side: Ui.TextAlign, color: u32, text: []const u8) f32 {
    const style: Ui.TextStyle = .{ .font = .code, .size = 11, .color = color, .room = room, .@"align" = side };
    const size = d.measure(.from(text), style);
    _ = d.text(.{ .x = at.x, .y = @round(at.y + (high - size.y) / 2) }, .from(text), style);
    return size.x;
}

/// Next to `x`, on the side with space. The second line is dimmer.
pub fn note(d: Ui.Draw, size: Vec2f, x: f32, y: f32, first: []const u8, second: []const u8) void {
    const style: Ui.TextStyle = .{ .font = .code, .size = 11 };
    const wide = @ceil(@max(d.measure(.from(first), style).x, d.measure(.from(second), style).x)) + 18;
    const tall: f32 = if (second.len > 0) 2 * high + 6 else high + 6;
    const at: Vec2f = .{ .x = if (x + 8 + wide > size.x) @max(x - 8 - wide, 0) else x + 8, .y = y };
    d.rect(at, .{ .x = wide, .y = tall }, d.colors().bg, 0, 0);
    d.rect(at, .{ .x = wide, .y = tall }, d.colors().line, 0, 1);
    _ = put(d, .{ .x = at.x + 9, .y = at.y + 3 }, 0, .left, d.colors().text, first);
    if (second.len > 0) _ = put(d, .{ .x = at.x + 9, .y = at.y + 3 + high }, 0, .left, d.colors().dim, second);
}
