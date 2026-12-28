//! Buttons, ticks, boxes and the like in a row, from its left and then from its right.

const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const icon = @import("../draw/icon.zig");
const List = @import("List.zig");
const Widgets = @import("Widgets.zig");
const Color = paint.Color;
const Rect = paint.Rect;

const Tools = @This();

w: *Widgets,

/// The space left.
r: Rect,

/// The next goes at the right.
ending: bool = false,

/// Ticks and picks from here on can be changed.
enabled: bool = true,

pub const Draw = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, t: *Tools) void,
};

pub const gap = 6;
pub const tool_h = 24;
const clear_w = 22;

/// How much of a panel `along` takes.
pub const along_h = 35;

/// Along the top of a panel at `r`.
pub fn along(w: *Widgets, r: Rect) Tools {
    under(w, .{ .x = r.x, .y = r.y, .w = r.w, .h = along_h });
    return .within(w, .{ .x = r.x + 8, .y = r.y, .w = r.w - 16, .h = along_h - 1 });
}

/// What tools along the top of a panel are on, all of `r`.
pub fn under(w: *Widgets, r: Rect) void {
    const t = &w.theme.colors;
    w.ground(r, t.card);
    w.p.fill(.{ .x = r.x, .y = r.bottom() - 1, .w = r.w, .h = 1 }, t.line);
}

/// How much of a panel `titled` takes.
pub const titled_h = 24;

/// What a part of a panel is, along its top, giving the rest of it for tools.
pub fn titled(w: *Widgets, r: Rect, label: []const u8) Tools {
    const left = 10;
    const t = &w.theme.colors;
    const all: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = titled_h };
    w.ground(all, t.side);
    for ([_]f32{ all.y, all.bottom() - 1 }) |y| w.p.fill(.{ .x = r.x, .y = y, .w = r.w, .h = 1 }, t.line);
    var style = w.strong(14).in(t.dim);
    style.caps = true;
    const wide = @min(style.width(label), @max(r.w - left - 10, 0));
    w.p.textIn(style, .{ .x = r.x + left, .y = all.y, .w = wide, .h = all.h }, .left, label);
    return .within(w, .{ .x = r.x + left + 8 + wide, .y = all.y, .w = @max(r.w - left - 18 - wide, 0), .h = all.h });
}

/// Goes over what's already there.
pub fn within(w: *Widgets, r: Rect) Tools {
    return .{ .w = w, .r = .{ .x = r.x, .y = r.y + @round((r.h - tool_h) / 2), .w = r.w, .h = tool_h } };
}

/// From here on they go at the right, starting with the last.
pub fn end(t: *Tools) void {
    t.ending = true;
}

/// `wide` of it.
pub fn take(t: *Tools, wide: f32) Rect {
    const x = if (t.ending) t.r.right() - wide else t.r.x;
    if (!t.ending) t.r.x += wide + gap;
    t.r.w -= wide + gap;
    return .{ .x = x, .y = t.r.y, .w = wide, .h = t.r.h };
}

pub const Kind = enum {
    plain,

    /// The main action, filled in.
    main,

    /// It's on.
    on,

    danger,
};

pub const Button = struct {
    icon: ?u21 = null,

    /// Only its icon, with its label as its tip.
    bare: bool = false,

    kind: Kind = .plain,
    enabled: bool = true,
    tip: []const u8 = "",

    /// Draws the keys and icons in its tip.
    marked: bool = false,
};

/// The width of a plain one with `label`, which can include an icon.
pub fn buttonWidth(w: *const Widgets, label: []const u8) f32 {
    return @ceil(w.strong(14).width(label)) + 22;
}

pub fn button(t: *Tools, label: [:0]const u8, o: Button) bool {
    const w = t.w;
    const style = w.strong(14);
    const word = if (o.bare) 0 else @ceil(style.width(label));
    const mark: f32 = if (o.icon != null) 13 else 0;
    const both: f32 = if (word > 0 and mark > 0) 6 else 0;
    const r = t.take(word + mark + both + @as(f32, if (o.bare) 14 else 22));
    const colors = &w.theme.colors;
    c.ImGui_BeginDisabled(!o.enabled);
    const s = w.item(label, r, false);
    c.ImGui_EndDisabled();
    const lit = if (s.held) 1 else s.hover;
    const Look = struct { back: Color, text: Color, edge: Color };
    const look: Look = if (!o.enabled) .{ .back = 0, .text = colors.mute, .edge = colors.line } else switch (o.kind) {
        .plain => .{ .back = paint.mix(colors.well, colors.selected, lit), .text = paint.mix(colors.soft, colors.text, lit), .edge = paint.mix(colors.lineStrong, colors.accent, lit) },
        .main => .{ .back = paint.mix(colors.accent, colors.accentLight, lit), .text = colors.bg, .edge = paint.mix(colors.accent, colors.accentLight, lit) },
        .on => .{ .back = colors.selected, .text = colors.accentLight, .edge = colors.accent },
        .danger => .{ .back = paint.mix(colors.well, colors.dangerBg, lit), .text = colors.dangerLight, .edge = colors.danger },
    };
    w.p.fill(r, look.back);
    w.p.outline(.rect(r), look.edge, 1);
    const left = @round(r.x + (r.w - word - mark - both) / 2);
    if (o.icon) |i| w.icon(.{ .x = left, .y = r.y, .w = mark, .h = r.h }, 13, look.text, i);
    if (word > 0) w.p.textIn(style.in(look.text), .{ .x = left + mark + both, .y = r.y, .w = word + 1, .h = r.h }, .left, label);
    t.tip(s, if (o.bare and o.tip.len == 0) label else o.tip, o.marked);
    return s.clicked;
}

fn tip(t: *Tools, s: Widgets.State, text: []const u8, marked: bool) void {
    if (text.len > 0 and (s.entered orelse 0) > 0.4) t.w.tipWith(text, marked);
}

pub fn tickWidth(w: *const Widgets, label: []const u8) f32 {
    return 20 + @ceil(w.body(14).width(label));
}

/// True when it changes.
pub fn tick(t: *Tools, label: [:0]const u8, on: *bool, about: []const u8) bool {
    if (!t.ticked(label, .of(on.*), about)) return false;
    on.* = !on.*;
    return true;
}

/// Like `tick`, but the owner handles the click.
pub fn ticked(t: *Tools, label: [:0]const u8, now: Widgets.Ticked, about: []const u8) bool {
    const w = t.w;
    const colors = &w.theme.colors;
    const style = w.body(14);
    const r = t.take(tickWidth(w, label));
    c.ImGui_BeginDisabled(!t.enabled);
    const s = w.item(if (label.len > 0) label else "tick", r, now == .on);
    c.ImGui_EndDisabled();
    w.paintTick(.{ .x = r.x, .y = r.y + 5, .w = Widgets.tick_w, .h = Widgets.tick_w }, now, s.hover);
    w.p.textIn(style.in(paint.mix(colors.soft, colors.text, s.hover)), .{ .x = r.x + 20, .y = r.y, .w = r.w - 19, .h = r.h }, .left, label);
    t.fadeOut(r);
    t.tip(s, about, false);
    return s.clicked;
}

/// Over what can't be changed.
fn fadeOut(t: *Tools, r: Rect) void {
    if (!t.enabled) t.w.p.fill(r, paint.fade(t.w.theme.colors.card, 0.5));
}

/// Where text's typed, with an icon before it or not. True as it changes.
pub fn field(t: *Tools, id: [*:0]const u8, wide: f32, of: ?u21, has: *Widgets.Text) bool {
    const r = t.take(wide);
    const changed = t.w.line(id, r, .{ .left = if (of == null) 8 else 26, .size = 12, .small = true }, has);
    if (of) |i| t.w.icon(.{ .x = r.x + 8, .y = r.y, .w = 12, .h = r.h }, 12, t.w.theme.colors.dim, i);
    return changed;
}

/// What one anywhere likes to have.
pub const search_w = 200;

/// A `field` for searching, with an x to clear it.
pub fn search(t: *Tools, id: [*:0]const u8, wide: f32, has: *Widgets.Text) bool {
    return searchIn(t.w, id, t.take(wide), "", has);
}

/// Like `search`, anywhere, with `hint` shown while it's empty.
pub fn searchIn(w: *Widgets, id: [*:0]const u8, r: Rect, hint: [*:0]const u8, has: *Widgets.Text) bool {
    const colors = &w.theme.colors;
    var changed = w.line(id, r, .{ .left = 26, .right = clear_w, .size = 12, .hint = hint, .small = true }, has);
    w.icon(.{ .x = r.x + 8, .y = r.y, .w = 12, .h = r.h }, 12, colors.dim, icon.named("search"));
    if (has.get().len == 0) return changed;
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    const x: Rect = .{ .x = r.right() - clear_w, .y = r.y, .w = clear_w, .h = r.h };
    const s = w.item("clear", x, false);
    w.icon(x, 12, paint.mix(colors.dim, colors.text, s.hover), icon.named("x"));
    if ((s.entered orelse 0) > 0.4) w.tip("Clear");
    if (s.clicked) {
        has.clear();
        changed = true;
    }
    return changed;
}

pub fn note(t: *Tools, color: Color, text: []const u8) void {
    const style = t.w.body(14).in(color);
    const wide = @min(@ceil(style.width(text)), @max(t.r.w, 0));
    t.w.p.textIn(style, t.take(wide), .left, text);
}

/// Chooses one of `labels` from a searchable list. True if it changed.
pub fn pick(t: *Tools, id: [*:0]const u8, wide: f32, labels: []const []const u8, picked: *usize) bool {
    const w = t.w;
    const r = t.take(wide);
    c.ImGui_BeginDisabled(!t.enabled);
    const s = w.dropdown(id, r, labels[picked.*]);
    c.ImGui_EndDisabled();
    t.fadeOut(r);
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    if (s.clicked) List.open(w, "list");
    const to = (List{ .names = labels, .now = picked.* }).show(w, "list", r) orelse return false;
    defer picked.* = to.one;
    return to.one != picked.*;
}
