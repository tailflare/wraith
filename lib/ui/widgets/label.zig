//! A control's label, at its left.

const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

/// The gap between it and its control.
const gap = 14;

/// `small` in a toolbar or a table's row.
pub fn labelStyle(w: *const Widgets, small: bool) paint.Style {
    return if (small) w.body(14).in(w.theme.colors.soft) else w.body(16);
}

/// The width it takes beside a control, or 0 if there's none.
pub fn labelWidth(w: *const Widgets, text: []const u8) f32 {
    return if (text.len == 0) 0 else @ceil(w.body(16).width(text)) + gap;
}

/// Where the control after it starts in `wide`, so a column of them lines up.
pub fn labelRoom(w: *const Widgets, small: bool, wide: f32, text: []const u8) f32 {
    if (text.len == 0) return 0;
    if (small) return @round(@min(@max(wide * 0.36, 70), 170));
    const least: f32 = if (wide > 400) 0.4 else if (wide > 240) 0.42 else 0;
    return @round(@max(@min(w.labelWidth(text), wide / 2), wide * least));
}

/// Returns the space after it.
pub fn labelled(w: *const Widgets, r: Rect, small: bool, text: []const u8) Rect {
    if (text.len == 0) return r;
    const s = w.labelStyle(small);
    const left = w.labelRoom(small, r.w, text);
    w.p.textWithin(s, r.x, r.y + (r.h - s.height()) / 2, @max(left - 8, 1), text);
    return .{ .x = r.x + left, .y = r.y, .w = r.w - left, .h = r.h };
}
