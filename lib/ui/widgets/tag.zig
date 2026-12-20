//! Small labels.

const Vec2f = @import("lib_math").Vec2f;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Color = paint.Color;
const Rect = paint.Rect;
const Style = paint.Style;
const fade = paint.fade;

/// How much of something's done, from 0 to 1.
/// How far something is, or a part going across while that isn't known.
pub fn progress(w: *const Widgets, r: Rect, part: ?f32) void {
    w.p.fill(r, w.theme.colors.well);
    const filled: Rect = if (part) |x| .{ .x = r.x, .y = r.y, .w = @round(r.w * x), .h = r.h } else moving: {
        const at: f32 = @floatCast(@mod(w.time, 1.6) / 1.6);
        const one: Rect = .{ .x = r.x + r.w * (1.3 * at - 0.3), .y = r.y, .w = r.w * 0.3, .h = r.h };
        break :moving one.overlap(r);
    };
    if (filled.w > 0) w.p.fill(filled, w.theme.colors.accent);
}

pub const progress_h = 6;

/// `tag`'s text filled in with `color`.
pub fn pill(w: *const Widgets, r: Rect, color: Color, text: []const u8) void {
    w.p.fill(r, color);
    w.p.textIn(w.tagStyle(r.h < 20).in(w.theme.colors.bg), r, .center, text);
}

pub fn tagStyle(w: *const Widgets, small: bool) Style {
    return if (small) w.display(9, 1.5) else w.display(11, 2);
}

/// What a tag of `text` takes.
pub fn tagSize(w: *const Widgets, small: bool, text: []const u8) Vec2f {
    const s = w.tagStyle(small);
    return .{ .x = @ceil(s.width(text)) + if (small) @as(f32, 10) else 16, .y = @round(s.height() + if (small) @as(f32, 6) else 10) };
}

/// A small label in a line of its colour, giving its width.
pub fn tag(w: *const Widgets, x: f32, y: f32, small: bool, color: ?Color, text: []const u8) f32 {
    const t = &w.theme.colors;
    var s = w.tagStyle(small);
    s.color = color orelse t.soft;
    s.glow = .{ .color = fade(s.color, 0.55), .radius = 8 };
    const size = w.tagSize(small, text);
    const r: Rect = .{ .x = x, .y = y, .w = size.x, .h = size.y };
    w.p.glowInside(.rect(r), fade(s.color, 0.3), 10);
    w.p.outline(.rect(r), color orelse t.lineStrong, 1);
    _ = w.p.text(s, r.x + if (small) @as(f32, 5) else 8, r.y + (r.h - s.height()) / 2, text);
    return r.w;
}
