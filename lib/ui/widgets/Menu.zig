//! Menus and their shortcuts. A `Source` lists its commands once, and that's used to measure, draw and run them.

const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const painting = @import("../draw/paint.zig");
const icon = @import("../draw/icon.zig");
const caps = @import("../draw/caps.zig");
const Widgets = @import("Widgets.zig");
const Rect = painting.Rect;
const fade = painting.fade;

const Menu = @This();

w: *Widgets,

/// Its items are bigger, for one from a big button.
big: bool = false,

/// One was chosen during painting.
chosen: bool = false,

/// There's been an item, and a line is needed before the next.
any: bool = false,
lined: bool = false,
doing: union(enum) {
    keys,
    measuring: struct { wide: f32 = 0, high: f32 = 2 * pad },
    painting: struct { x: f32, y: f32, wide: f32, n: c_int = 0 },
},

const pad = 6;
const command_h = 24;
const big_command_h = 34;
const line_h = 9;
const heading_h = 22;
const keys_h = 16;
const between = 8;

pub const Source = struct {
    ctx: *anyopaque,

    /// Through all of them, the same each time.
    func: *const fn (ctx: *anyopaque, m: *Menu) void,

    big: bool = false,
};

pub const Command = struct {
    label: []const u8,

    keys: skry.ConstSlice(Ui.Chord) = .empty,
    enabled: bool = true,

    /// It's ticked.
    on: bool = false,

    danger: bool = false,
    icon: ?u16 = null,

    /// The menu stays open, for items that are ticked together.
    stays: bool = false,

    /// What it does, once the mouse has been on it a moment.
    tip: []const u8 = "",

    /// Draws the keys and icons in its tip.
    marked: bool = false,
};

/// True when it's chosen.
pub fn command(m: *Menu, o: Command) bool {
    const w = m.w;
    if (m.lined) m.divide();
    m.lined = false;
    m.any = true;
    const high: f32 = if (m.big) big_command_h else command_h;
    const left: f32 = if (m.big) 40 else 30;
    const text = w.body(if (m.big) 16 else 14);
    switch (m.doing) {
        .keys => {
            return o.enabled and w.hears(o.keys.slice(), .{ .typing = c.ImGui_GetIO().*.WantTextInput });
        },
        .measuring => |*v| {
            const keys = if (o.keys.len > 0) 24 + keysWidth(w, o) else 0;
            v.wide = @max(v.wide, @ceil(left + text.width(o.label) + keys + 12));
            v.high += high;
            return false;
        },
        .painting => |*v| {
            const t = &w.theme.colors;
            const r: Rect = .{ .x = v.x, .y = v.y, .w = v.wide, .h = high };
            v.y += high;
            v.n += 1;
            c.ImGui_PushIDInt(v.n);
            defer c.ImGui_PopID();
            c.ImGui_BeginDisabled(!o.enabled);
            const s = w.item("command", r, false);
            c.ImGui_EndDisabled();
            if (s.entered != null) {
                c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Arrow);
                w.p.fill(.{ .x = r.x + 1, .y = r.y, .w = r.w - 2, .h = r.h }, fade(t.accent, 0.15));
            }
            const color = if (!o.enabled) t.mute else if (o.danger) t.dangerLight else t.text;
            const letter = o.icon orelse if (o.on) icon.named("check") else null;
            if (letter) |l| w.icon(.{ .x = r.x + 8, .y = r.y, .w = left - 16, .h = r.h }, if (m.big) 16 else 12, if (o.on) t.accent else if (o.enabled and !o.danger) t.dim else color, l);
            w.p.textIn(text.in(color), .{ .x = r.x + left, .y = r.y, .w = r.w - left - 12, .h = r.h }, .left, o.label);
            if (o.keys.len > 0) drawKeys(w, o, r.right() - 12, r.y + (r.h - keys_h) / 2);
            if (o.tip.len > 0 and (s.entered orelse 0) > 0.4) w.tipWith(o.tip, o.marked);
            if (s.clicked and !o.stays) {
                c.ImGui_CloseCurrentPopup();
                m.chosen = true;
            }
            return s.clicked;
        },
    }
}

fn keysWidth(w: *const Widgets, o: Command) f32 {
    var x: f32 = 0;
    for (o.keys.slice(), 0..) |one, i| x += caps.width(&w.faces, one, keys_h) + if (i > 0) between else @as(f32, 0);
    return x;
}

fn drawKeys(w: *const Widgets, o: Command, right: f32, y: f32) void {
    var x = right - keysWidth(w, o);
    for (o.keys.slice()) |one| x += caps.draw(w.p, &w.faces, .{ .x = x, .y = y }, one, keys_h, w.theme.colors.dim) + between;
}

/// A title for the items after it.
pub fn heading(m: *Menu, label: []const u8) void {
    const w = m.w;
    if (m.lined) m.divide();
    m.lined = false;
    switch (m.doing) {
        .keys => {},
        .measuring => |*v| {
            v.wide = @max(v.wide, @ceil(24 + w.body(13).width(label)));
            v.high += heading_h;
        },
        .painting => |*v| {
            w.p.textIn(w.body(13).in(w.theme.colors.dim), .{ .x = v.x + 12, .y = v.y, .w = v.wide - 24, .h = heading_h }, .left, label);
            v.y += heading_h;
        },
    }
}

/// Separates groups. Skipped if there's nothing before or after it.
pub fn line(m: *Menu) void {
    m.lined = m.any;
}

fn divide(m: *Menu) void {
    switch (m.doing) {
        .keys => {},
        .measuring => |*v| v.high += line_h,
        .painting => |*v| {
            m.w.p.fill(.{ .x = v.x, .y = v.y + 4, .w = v.wide, .h = 1 }, m.w.theme.colors.line);
            v.y += line_h;
        },
    }
}

/// Runs `source`'s commands by key. Skips them while a menu is open, or if a text box uses the key.
pub fn hear(w: *Widgets, source: Source) void {
    if (c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup)) return;
    var m: Menu = .{ .w = w, .doing = .keys };
    source.func(source.ctx, &m);
}

/// Shows menu `id` after `ImGui_OpenPopup`, at or near `at`, at least `least` wide. False if it isn't open, or has no commands.
pub fn show(w: *Widgets, id: [*:0]const u8, at: Vec2f, least: f32, source: Source) bool {
    if (!c.ImGui_IsPopupOpen(id, 0)) return false;
    var sized: Menu = .{ .w = w, .big = source.big, .doing = .{ .measuring = .{ .wide = least } } };
    source.func(source.ctx, &sized);
    const size: Vec2f = .{ .x = sized.doing.measuring.wide, .y = sized.doing.measuring.high };
    const all = Widgets.around();
    const high = @min(size.y, all.h);
    const r: Rect = .{ .x = @max(@min(at.x, all.right() - size.x), all.x), .y = @max(@min(at.y, all.bottom() - high), all.y), .w = size.x, .h = high };
    if (!Widgets.popup(id, r, pad)) return false;
    defer c.ImGui_EndPopup();
    if (!sized.any) {
        c.ImGui_CloseCurrentPopup();
        return false;
    }
    const back = w.p;
    defer w.p = back;
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    c.ImDrawList_PushClipRectFullScreen(w.p.list);
    w.shadow(r);
    ground(w, r);
    c.ImDrawList_PopClipRect(w.p.list);
    const from = c.ImGui_GetCursorScreenPos();
    var m: Menu = .{ .w = w, .big = source.big, .doing = .{ .painting = .{ .x = r.x, .y = from.y, .wide = r.w } } };
    source.func(source.ctx, &m);
    // Its full height, so it can scroll
    c.ImGui_SetCursorScreenPos(from);
    c.ImGui_Dummy(.{ .x = 1, .y = size.y - 2 * pad });
    return true;
}

/// How big `source`'s is, at least `least` wide.
pub fn measure(w: *Widgets, least: f32, source: Source) Vec2f {
    var m: Menu = .{ .w = w, .big = source.big, .doing = .{ .measuring = .{ .wide = least } } };
    source.func(source.ctx, &m);
    return .{ .x = m.doing.measuring.wide, .y = m.doing.measuring.high };
}

/// Draws `source`'s menu filling `r`, at its measured size. Returns whether any was chosen.
pub fn paint(w: *Widgets, r: Rect, source: Source) bool {
    ground(w, r);
    var m: Menu = .{ .w = w, .big = source.big, .doing = .{ .painting = .{ .x = r.x, .y = r.y + pad, .wide = r.w } } };
    source.func(source.ctx, &m);
    return m.chosen;
}

fn ground(w: *Widgets, r: Rect) void {
    const t = &w.theme.colors;
    w.p.fill(r, t.card);
    w.p.outline(.rect(r), t.lineOn, 1);
}
