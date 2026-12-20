//! A title that folds its contents.

const std = @import("std");
const Vec2f = @import("lib_math").Vec2f;
const icon = @import("../draw/icon.zig");
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const fade = paint.fade;

pub const section_h = 30;

/// How far in what a `fold` folds is, as its label is after its arrow.
pub const fold_inset = 14;

/// As `section`, for one value's row: `folds` without it has no arrow.
pub fn fold(w: *Widgets, id: [*:0]const u8, r: Rect, open: f32, folds: bool, style: paint.Style, label: []const u8) bool {
    const t = &w.theme.colors;
    const s = if (folds) w.item(id, r, false) else Widgets.State{ .clicked = false, .hover = 0, .on = 0 };
    if (folds) w.icon(.{ .x = r.x, .y = r.y, .w = 10, .h = r.h }, 11, paint.mix(t.dim, t.text, s.hover), if (open < 0.5) icon.named("chevron-right") else icon.named("chevron-down"));
    w.p.textIn(style.in(paint.mix(style.color, t.text, s.hover)), .{ .x = r.x + fold_inset, .y = r.y, .w = @max(r.w - fold_inset, 1), .h = r.h }, .left, label);
    return s.clicked;
}

/// A clickable title that folds what's under it. `open` is how open it is, from 0 to 1.
pub fn section(w: *Widgets, id: [*:0]const u8, r: Rect, open: f32, label: []const u8) bool {
    const t = &w.theme.colors;
    const s = w.item(id, r, false);
    const at: Vec2f = .{ .x = r.x + 6, .y = r.y + r.h / 2 };
    var points: [3]Vec2f = .{ .{ .x = -3, .y = -5 }, .{ .x = 4, .y = 0 }, .{ .x = -3, .y = 5 } };
    const turned = open * std.math.pi / 2.0;
    for (&points) |*p| p.* = at.add(.init(p.x * @cos(turned) - p.y * @sin(turned), p.x * @sin(turned) + p.y * @cos(turned)));
    w.p.path(&points, paint.mix(t.second, t.accent, s.hover), 2, false);
    var text = w.heading(14);
    text.color = paint.mix(t.soft, t.text, @max(open, s.hover));
    w.p.textIn(text, .{ .x = r.x + 20, .y = r.y, .w = r.w - 20, .h = r.h }, .left, label);
    const from = r.x + 20 + text.width(label) + 8;
    if (from < r.right()) w.p.across(.{ .x = from, .y = r.y + r.h / 2, .w = r.right() - from, .h = 1 }, &.{ .{ .at = 0, .color = t.lineOn }, .{ .at = 1, .color = fade(t.line, 0) } });
    return s.clicked;
}

/// Only a label, like an icon, which lights up, and stays lit if it's `on`.
pub fn quiet(w: *Widgets, id: [*:0]const u8, r: Rect, label: []const u8, on: bool) bool {
    const t = &w.theme.colors;
    const s = w.item(id, r, on);
    w.p.textIn(w.body(13).in(paint.mix(t.dim, t.accent, @max(s.hover, s.on))), r, .center, label);
    return s.clicked;
}
