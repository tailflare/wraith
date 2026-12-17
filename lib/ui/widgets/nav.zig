//! A list down the side.

const std = @import("std");
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Color = paint.Color;
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;

/// On one, like how many there are.
pub const Badge = struct {
    text: []const u8,
    color: Color,

    /// Only its outline, for what counts for less.
    hollow: bool = false,
};

/// A sidebar list with the selected item filled in and an occasional sheen. `badges` go on the right.
pub fn nav(w: *Widgets, id: [*:0]const u8, r: Rect, on: bool, label: []const u8, badges: []const Badge) bool {
    const t = &w.theme.colors;
    const s = w.item(id, r, on);
    const shape: Shape = .cut(r, r.w * 0.08, r.h * 0.3);
    if (on) {
        w.p.fillShape(shape, t.accent);
        sheen(w, shape, fade(paint.rgb(0xffffff), 0.4));
    } else if (s.hover > 0) {
        w.p.fillShape(shape, fade(t.second, 0.12 * s.hover));
        w.p.fill(.{ .x = r.x, .y = r.y, .w = 2, .h = r.h }, fade(t.second, s.hover));
    }
    var text = if (on) w.strong(17).in(t.bg) else w.body(17).in(paint.mix(t.soft, t.text, s.hover));
    text.spacing = 1;
    if (!on and s.hover > 0) text.glow = .{ .color = fade(t.second, 0.9 * s.hover), .radius = 12 };
    w.p.textIn(text, .{ .x = r.x + 12, .y = r.y, .w = r.w - 24, .h = r.h }, .left, label);
    var right = r.right() - 12;
    var i = badges.len;
    while (i > 0) {
        i -= 1;
        const b = badges[i];
        const small = w.mono(12);
        const box: Rect = .{ .x = right - small.width(b.text) - 12, .y = r.y + (r.h - 18) / 2, .w = small.width(b.text) + 12, .h = 18 };
        const color = if (on) t.bg else b.color;
        if (b.hollow) w.p.outline(.rect(box), color, 1) else w.p.fill(box, color);
        w.p.textIn(small.in(if (b.hollow) color else if (on) b.color else t.bg), box, .center, b.text);
        right = box.x - 6;
    }
    return s.clicked;
}

/// Light across it, every 9 seconds.
fn sheen(w: *const Widgets, s: Shape, color: Color) void {
    const at: f32 = @floatCast(@mod(w.time, 9) / 1.8);
    if (at >= 1) return;
    const left = s.points[0].x;
    const wide = s.points[1].x - left;
    const from = left + wide * (std.math.lerp(-1, 1, at) + 0.35);
    const clear = fade(color, 0);
    w.p.shade(s.slice(), .{ .x = from, .y = 0 }, .{ .x = from + wide * 0.3, .y = 0 }, &.{ .{ .at = 0, .color = clear }, .{ .at = 0.5, .color = color }, .{ .at = 1, .color = clear } });
}
