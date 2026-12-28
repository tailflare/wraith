//! Our own window frame instead of Windows': the banner and buttons, the outline and the cut corner. Used by programs and in-game windows.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Rect = @import("lib_math").Rect;
const icon = @import("../draw/icon.zig");
const paint = @import("../draw/paint.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Area = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;
const mix = paint.mix;

/// How high a banner is.
pub const high = 36;

const button_w = 38;

/// How far in the lines across the corner are.
const grip = 30;

pub const Look = struct {
    /// How active it looks, from 0 to 1.
    lit: f32 = 1,

    /// It's maximized, so nothing's cut off it.
    whole: bool = false,

    /// Along its top, rather than the theme's neon.
    color: ?paint.Color = null,
};

pub const Button = enum {
    minimize,
    maximize,
    close,

    /// Its layout's for every game.
    every_game,

    /// Its layout's only for this one.
    this_game,
};

/// What pressing the button for that does.
pub fn scopeTip(in_game: bool) [:0]const u8 {
    return if (in_game) "Layout only for this game. Click to use every game's." else "Layout for every game. Click to have one for this game.";
}

/// Paints `r`, the top of the window. Its contents go over this.
pub fn banner(w: *Widgets, r: Area, look: Look) void {
    const t = &w.theme.colors;
    const color = look.color orelse t.second;
    w.p.fill(r, fade(color, 0.04 + 0.1 * look.lit));
    w.p.fill(.{ .x = r.x, .y = r.bottom() - 1, .w = r.w, .h = 1 }, t.line);
    const top: Area = .{ .x = r.x, .y = r.y, .w = r.w, .h = 2 };
    if (look.color) |one| return w.p.fill(top, mix(t.lineStrong, one, look.lit));
    w.p.fill(top, t.lineStrong);
    if (look.lit == 0) return;
    const mark = w.p.mark();
    w.neon(top);
    w.p.dim(mark, look.lit);
}

/// Paints `all` at the right of banner `r`. Returns the pressed one, and where they start.
pub fn buttons(w: *Widgets, r: Area, all: []const Button, maximized: bool) struct { ?Button, f32 } {
    var x = r.right() - button_w * @as(f32, @floatFromInt(all.len));
    const from = x;
    var pressed: ?Button = null;
    for (all) |one| {
        const at: Area = .{ .x = x, .y = r.y + 2, .w = button_w, .h = r.h - 3 };
        x += button_w;
        const of = switch (one) {
            .minimize => icon.named("minus"),
            .maximize => if (maximized) icon.named("copy") else icon.named("square"),
            .close => icon.named("x"),
            .every_game => icon.named("globe"),
            .this_game => icon.named("gamepad-2"),
        };
        const s = w.item(@tagName(one), at, false);
        if (s.entered != null) {
            c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Arrow);
            if (one == .every_game or one == .this_game) w.tip(scopeTip(one == .this_game));
        }
        w.p.fill(at, fade(if (one == .close) w.theme.colors.danger else w.theme.colors.second, 0.35 * s.hover));
        w.icon(at, 13, mix(w.theme.colors.dim, w.theme.colors.text, s.hover), of);
        if (s.clicked) pressed = one;
    }
    return .{ pressed, from };
}

/// Draws over the finished window, `r`: cuts the corner and draws the outline. `viewport` is the window's.
pub fn finish(w: *const Widgets, viewport: *c.ImGuiViewport, r: Area, look: Look) void {
    if (look.whole) return;
    const t = &w.theme.colors;
    const p: paint.Painter = .{ .list = c.ImGui_GetForegroundDrawListEx(viewport).? };
    const color = mix(t.line, t.lineOn, look.lit);
    const right = r.right();
    const bottom = r.bottom();
    p.erase(&.{ .{ .x = right, .y = bottom - grip }, .{ .x = right + 2, .y = bottom - grip }, .{ .x = right + 2, .y = bottom + 2 }, .{ .x = right - grip, .y = bottom + 2 }, .{ .x = right - grip, .y = bottom } });
    p.outline(.cut(r, grip, grip), color, 1);
    const far = grip + 8;
    p.line(.{ .x = right, .y = bottom - grip }, .{ .x = right - grip, .y = bottom }, mix(t.lineStrong, t.accent, look.lit), 2);
    p.line(.{ .x = right, .y = bottom - far }, .{ .x = right - far, .y = bottom }, fade(mix(t.lineStrong, t.accent, look.lit), 0.6), 1);
}

/// `r` in the window's pixels, as its grips are.
pub fn pixels(r: Area) Rect {
    const scale = c.ImGui_GetIO().*.DisplayFramebufferScale.x;
    return .{ .x = @round(r.x * scale), .y = @round(r.y * scale), .width = @round(r.w * scale), .height = @round(r.h * scale) };
}
