//! A dragged thing's name, beside the mouse.

const paint = @import("../draw/paint.zig");
const Vec2f = @import("lib_math").Vec2f;
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

/// Where the one for `name` goes, for callers that open their own window for it.
pub fn ghostAt(w: *Widgets, mouse: Vec2f, name: []const u8) Rect {
    return .{ .x = @round(mouse.x) + 10, .y = @round(mouse.y) + 8, .w = @ceil(w.strong(14).width(name)) + 24, .h = 26 };
}

/// Dimmer where it can't be dropped.
pub fn ghost(w: *Widgets, r: Rect, name: []const u8, lands: bool) void {
    const colors = &w.theme.colors;
    w.p.fill(r, colors.card);
    w.p.outline(.rect(r), if (lands) colors.accent else colors.lineStrong, 1);
    w.p.textIn(w.strong(14).in(if (lands) colors.text else colors.dim), r, .center, name);
}
