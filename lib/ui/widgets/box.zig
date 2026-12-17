//! What other things are in.

const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;

/// A panel with a tube of light along its top.
pub fn panel(w: *const Widgets, r: Rect) void {
    const t = &w.theme.colors;
    const s: Shape = .cut(r, w.theme.cuts.panel, w.theme.cuts.panel);
    w.p.fillShape(s, t.panel);
    lines(w, r);
    w.p.outline(s, t.line, 1);
    w.neon(.{ .x = r.x, .y = r.y, .w = r.w, .h = 2 });
}

/// A card, lit from its edges if it's `on`.
pub fn card(w: *const Widgets, r: Rect, on: bool) void {
    const t = &w.theme.colors;
    const s: Shape = .cut(r, w.theme.cuts.card, w.theme.cuts.card);
    w.p.fillShape(s, t.card);
    if (on) w.p.glowInside(s, fade(t.second, 0.32), 24);
    w.p.outline(s, if (on) t.lineOn else t.line, 1);
}

pub fn neon(w: *const Widgets, r: Rect) void {
    w.p.across(r, &w.theme.neonStops());
}

fn lines(w: *const Widgets, r: Rect) void {
    w.p.scanlines(.{ .x = r.x + 1, .y = r.y, .w = r.w - 2, .h = r.h - w.theme.cuts.panel }, fade(w.theme.colors.second, 0.06), 3, 1);
}
