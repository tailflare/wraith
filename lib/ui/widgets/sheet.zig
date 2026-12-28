//! Popups and dialogs.

const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;

/// The background of a popup, like a choice's options.
pub fn sheet(w: *const Widgets, r: Rect) void {
    const t = &w.theme.colors;
    const s: Shape = .cut(r, 10, 10);
    c.ImDrawList_PushClipRectFullScreen(w.p.list);
    w.p.glow(s.slice(), fade(t.second, 0.5), 22);
    w.p.fillShape(s, t.side);
    w.p.outline(s, t.lineOn, 1);
    c.ImDrawList_PopClipRect(w.p.list);
}

/// A popup until a click elsewhere, scrolled if tall, with `pad` above and below. Close it with `ImGui_EndPopup` if it's open. Draws nothing.
pub fn popup(id: [*:0]const u8, r: Rect, pad: f32) bool {
    c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = pad });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_PopupBorderSize, 0);
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_ScrollbarSize, 8);
    defer c.ImGui_PopStyleVarEx(3);
    return c.ImGui_BeginPopup(id, c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove);
}

/// A `sheet` under `r`, which opens it on click, up to `high` tall. Escape or a click elsewhere closes it. If it's open, end it.
pub fn under(w: *Widgets, id: [*:0]const u8, r: Rect, wide: f32, high: f32) ?Modal {
    if (!c.ImGui_IsPopupOpen(id, 0)) return null;
    const edge = 4;
    const around = Widgets.around();
    const below = around.bottom() - r.bottom() - 3 * edge;
    const above = r.y - around.y - 3 * edge;
    const is_above = high > below and above > below;
    const tall = @min(high, @max(if (is_above) above else below, 60));
    const all: Rect = .{ .x = @max(@min(r.x, around.right() - wide - edge), around.x + edge), .y = if (is_above) r.y - edge - tall else r.bottom() + edge, .w = wide, .h = tall };
    if (!popup(id, all, 0)) return null;
    const m: Modal = .{ .all = all, .back = w.p };
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    w.sheet(all);
    if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) c.ImGui_CloseCurrentPopup();
    return m;
}

/// What a `modal` is drawn in, or a popup `under` something.
pub const Modal = struct {
    all: Rect,
    back: paint.Painter,

    pub fn close(m: Modal, w: *Widgets) void {
        w.p = m.back;
        c.ImGui_EndPopup();
    }
};

/// A modal over the whole window until `ImGui_CloseCurrentPopup`. Call every frame it should show. If it's open, end it.
pub fn modal(w: *Widgets, id: [*:0]const u8) ?Modal {
    if (!c.ImGui_IsPopupOpen(id, 0)) _ = c.ImGui_OpenPopup(id, 0);
    const all = Widgets.around();
    c.ImGui_SetNextWindowPos(.{ .x = all.x, .y = all.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_PopupBorderSize, 0);
    const open = c.ImGui_BeginPopupModal(id, null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoSavedSettings);
    c.ImGui_PopStyleVarEx(2);
    if (!open) return null;
    const m: Modal = .{ .all = all, .back = w.p };
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    w.p.fill(all, fade(w.theme.colors.bg, 0.7));
    return m;
}

/// A `sheet` in the middle of everything, with its title in a bar `bar` high.
pub fn dialog(w: *const Widgets, r: Rect, bar: f32, alarm: bool, label: []const u8) void {
    const t = &w.theme.colors;
    const s: Shape = .cut(r, 22, 22);
    const lit = if (alarm) t.danger else t.second;
    w.p.glow(s.slice(), fade(lit, 0.5), 46);
    w.p.fillShape(s, t.panel);
    w.p.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = bar }, fade(lit, 0.16));
    w.p.outline(s, if (alarm) t.danger else t.lineOn, 1);
    if (alarm) w.p.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 2 }, t.danger) else w.neon(.{ .x = r.x, .y = r.y, .w = r.w, .h = 2 });
    w.p.textIn(w.display(13, 2).in(if (alarm) t.dangerLight else t.text), .{ .x = r.x + 18, .y = r.y, .w = r.w - 70, .h = bar }, .left, label);
}

/// As `tip`, once the mouse has been on `id`'s a moment. For each frame it is.
pub fn rested(w: *Widgets, id: u64, text: []const u8, marked: bool) void {
    const s = &w.rests;
    if (s.id != id or s.frame + 1 < w.frame or c.ImGui_IsAnyMouseDown()) s.since = w.time;
    s.id = id;
    s.frame = w.frame;
    if (w.time - s.since >= 0.4) w.tipWith(text, marked);
}

/// What something does, beside the mouse, over everything.
pub fn tip(w: *Widgets, text: []const u8) void {
    w.tipWith(text, false);
}

/// As `tip`, with the keys and icons in it drawn if it's `marked`.
pub fn tipWith(w: *Widgets, text: []const u8, marked: bool) void {
    const back = w.p;
    defer w.p = back;
    w.p = w.painter(c.ImGui_GetForegroundDrawList().?);
    const io = c.ImGui_GetIO();
    const plain = w.body(15).in(w.theme.colors.soft);
    const style = if (marked) w.marked(plain) else plain;
    const block: paint.Block = .{ .room = 320, .fit = .wrap };
    const size = style.measure(block, text);
    const all: Vec2f = .{ .x = size.x + 24, .y = size.y + 16 };
    const around = Widgets.around();
    const x = @max(@min(io.*.MousePos.x + 14, around.right() - all.x - 8), around.x + 8);
    const below = io.*.MousePos.y + 20;
    const y = if (below + all.y < around.bottom() - 8) below else io.*.MousePos.y - all.y - 8;
    w.sheet(.{ .x = x, .y = y, .w = all.x, .h = all.y });
    _ = w.p.block(style, x + 12, y + 8, block, text);
}
