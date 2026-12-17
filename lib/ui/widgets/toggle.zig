//! A switch.

const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;

pub const switch_w = 48;
pub const switch_h = 26;

/// A switch at the right of `r` with its label on the left. Returns true when clicked, with `on` changed.
pub fn switched(w: *Widgets, id: [*:0]const u8, r: Rect, label: []const u8, on: *bool, partly: bool) bool {
    const s = w.labelStyle(false);
    _ = w.p.block(s, r.x, r.y + (r.h - s.height()) / 2, .{ .room = r.w - switch_w - 10, .fit = .cut }, label);
    return w.toggle(id, r.right() - switch_w, r.y + (r.h - switch_h) / 2, on, partly);
}

/// True when it's clicked, with `on` changed. If it's off but `partly` on, it's shown in the middle.
pub fn toggle(w: *Widgets, id: [*:0]const u8, x: f32, y: f32, on: *bool, partly: bool) bool {
    const t = &w.theme.colors;
    const r: Rect = .{ .x = x, .y = y, .w = switch_w, .h = switch_h };
    const s = w.item(id, r, on.*);
    if (s.clicked) on.* = !on.*;
    const along = if (partly) @max(s.on, 0.5) else s.on;
    if (s.on > 0) w.p.glow(Shape.rect(r).slice(), fade(t.accent, 0.55 * s.on), 12);
    w.p.fill(r, paint.mix(t.well, t.accent, s.on));
    w.p.outline(.rect(r), paint.mix(paint.mix(t.lineStrong, t.accent, s.hover), t.accent, s.on), 1);
    w.p.fill(.{ .x = r.x + 4 + (r.w - 26) * along, .y = r.y + 4, .w = 18, .h = 18 }, paint.mix(if (partly) t.accent else t.lineStrong, t.bg, s.on));
    return s.clicked;
}
