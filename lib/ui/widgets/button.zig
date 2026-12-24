//! A button, and what one shows while its work isn't done.

const std = @import("std");
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Color = paint.Color;
const Rect = paint.Rect;
const Shape = paint.Shape;
const Style = paint.Style;
const fade = paint.fade;

pub const Kind = enum {
    plain,

    /// Its line in the second colour.
    edge,

    danger,

    /// Filled, with a corner off.
    main,

    /// As `main`, but big, and it glitches.
    play,

    /// `play` with a menu joined to its right.
    split,
};

pub const button_h = Widgets.control_h;
pub const big_button_h = 58;
const arrow_w = 48;

pub fn buttonWidth(w: *const Widgets, big: bool, kind: Kind, label: []const u8) f32 {
    // Only an arrow or an icon
    if (kind == .play and (std.unicode.utf8CountCodepoints(label) catch 0) == 1) return arrow_w;
    if (kind == .play or kind == .split) return @ceil(w.heavy(20, 4).width(label)) + 80;
    var s = w.strong(if (big) 16 else 15);
    s.spacing = 2;
    return @max(@ceil(s.width(label)) + @as(f32, if (big) 48 else 26), button_h);
}

pub fn button(w: *Widgets, id: [*:0]const u8, r: Rect, kind: Kind, label: []const u8) bool {
    const t = &w.theme.colors;
    const s = w.item(id, r, false);
    const hover = if (s.held) 1 else s.hover;
    const is_big = kind == .play or kind == .split;
    if (kind == .main or is_big) {
        const shape: Shape = if (kind == .split) .rect(r) else .cut(r, @max(r.w * 0.12, r.h * 0.3), r.h * 0.35);
        if (is_big) w.p.glow(shape.slice(), fade(t.accent, 0.5 + 0.3 * hover), 30);
        w.p.fillShape(shape, paint.mix(t.accent, t.accentLight, hover));
        sweep(w, shape, s, fade(paint.rgb(0xffffff), 0.8));
        const text = if (is_big) w.heavy(20, 4) else w.strong(15);
        if (is_big) split(w, text.in(t.bg), r, s, t.hot, paint.rgb(0xffffff), label) else w.p.textIn(text.in(t.bg), r, .center, label);
        return s.clicked;
    }
    const lit = if (kind == .danger) t.danger else t.accent;
    const rest = switch (kind) {
        .edge => t.second,
        .danger => t.danger,
        else => t.lineStrong,
    };
    w.p.fill(r, fade(lit, 0.1 * hover));
    if (hover > 0) w.p.glowInside(.rect(r), fade(lit, 0.5 * hover), 14);
    sweep(w, .rect(r), s, fade(lit, 0.35));
    w.p.outline(.rect(r), paint.mix(rest, lit, hover), 1);
    var text = w.strong(if (r.h < 36) 14 else 16);
    text.spacing = 2;
    text.color = if (kind == .danger) t.dangerLight else t.text;
    if (hover > 0) text.glow = .{ .color = fade(lit, 0.8 * hover), .radius = 12 };
    w.p.textIn(text, r, .center, label);
    return s.clicked;
}

/// Its colours coming apart for a moment as the mouse comes.
fn split(w: *const Widgets, style: Style, r: Rect, s: Widgets.State, one: Color, other: Color, label: []const u8) void {
    const steps = [_][4]f32{ .{ 4, 0, -3, 0 }, .{ -3, 1, 3, 0 }, .{ 2, 0, -2, -1 }, .{ -1, 0, 1, 0 } };
    const at = (s.entered orelse 1) / 0.35 * steps.len;
    if (at < steps.len) {
        const d = steps[@intFromFloat(at)];
        w.p.textIn(style.in(other), .{ .x = r.x + d[2], .y = r.y + d[3], .w = r.w, .h = r.h }, .center, label);
        w.p.textIn(style.in(one), .{ .x = r.x + d[0], .y = r.y + d[1], .w = r.w, .h = r.h }, .center, label);
    }
    w.p.textIn(style, r, .center, label);
}

/// Drawn over a button while its work isn't done.
pub fn busy(w: *const Widgets, r: Rect) void {
    const t = &w.theme.colors;
    const at: f32 = @floatCast(@mod(w.time, 1.2) / 1.2);
    const line: Rect = .{ .x = r.x, .y = r.bottom() - 2, .w = r.w, .h = 2 };
    w.p.clip(line);
    defer w.p.unclip();
    const clear = fade(t.accent, 0);
    w.p.across(.{ .x = r.x + r.w * (1.5 * at - 0.5), .y = line.y, .w = r.w * 0.5, .h = line.h }, &.{ .{ .at = 0, .color = clear }, .{ .at = 0.5, .color = t.accent }, .{ .at = 1, .color = clear } });
}

/// A band of light up it, once as the mouse comes.
fn sweep(w: *const Widgets, shape: Shape, s: Widgets.State, color: Color) void {
    const at = (s.entered orelse return) / 0.6;
    if (at >= 1) return;
    const top = shape.points[0].y;
    const high = shape.points[shape.len - 1].y - top;
    const middle = top + high * std.math.lerp(1.3, -0.3, 1 - (1 - at) * (1 - at));
    const clear = fade(color, 0);
    w.p.shade(shape.slice(), .{ .x = 0, .y = middle - high * 0.3 }, .{ .x = 0, .y = middle + high * 0.3 }, &.{ .{ .at = 0, .color = clear }, .{ .at = 0.5, .color = fade(color, 1 - at) }, .{ .at = 1, .color = clear } });
}
