//! A filter chip.

const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const Style = paint.Style;
const fade = paint.fade;

pub const filter_h = 34;

/// A filter chip, filled in while it's on, with an arrow if it opens.
pub fn filter(w: *Widgets, id: [*:0]const u8, r: Rect, on: bool, opens: bool, label: []const u8) bool {
    const t = &w.theme.colors;
    const s = w.item(id, r, on);
    w.p.fill(r, fade(t.accent, s.on));
    if (s.hover > 0 and !on) w.p.glowInside(.rect(r), fade(t.accent, 0.5 * s.hover), 14);
    w.p.outline(.rect(r), paint.mix(t.lineStrong, t.accent, @max(s.hover, s.on)), 1);
    const color = paint.mix(paint.mix(t.soft, t.text, s.hover), t.bg, s.on);
    w.p.textIn(filterStyle(w).in(color), .{ .x = r.x + 12, .y = r.y, .w = r.w - 24, .h = r.h }, .left, label);
    if (opens) {
        const x = r.right() - 15;
        const y = r.y + r.h / 2;
        w.p.fillShape(.{ .points = .{ .{ .x = x - 5, .y = y - 2 }, .{ .x = x + 5, .y = y - 2 }, .{ .x = x, .y = y + 3 }, undefined, undefined }, .len = 3 }, color);
    }
    return s.clicked;
}

pub fn filterWidth(w: *const Widgets, opens: bool, label: []const u8) f32 {
    return @ceil(filterStyle(w).width(label)) + if (opens) @as(f32, 44) else 24;
}

fn filterStyle(w: *const Widgets) Style {
    return w.display(11, 2);
}
