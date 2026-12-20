//! A scroll area.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

/// How wide its bar is, at its right.
pub const bar = 8;

/// What was being painted on, restored when it closes.
pub const Scrolled = struct {
    p: paint.Painter,

    /// Where its inside starts, as far as the player's scrolled.
    from: Vec2f,

    /// It scrolls through `high`.
    pub fn close(s: Scrolled, w: *Widgets, high: f32) void {
        s.closeBoth(w, .{ .x = 1, .y = high });
    }

    /// It scrolls through `size`.
    pub fn closeBoth(s: Scrolled, w: *Widgets, size: Vec2f) void {
        c.ImGui_SetCursorScreenPos(paint.im(s.from));
        c.ImGui_Dummy(paint.im(size));
        // ImGui outlines one the keyboard's in
        c.ImGui_PushStyleColor(c.ImGuiCol_NavCursor, 0);
        c.ImGui_EndChild();
        c.ImGui_PopStyleColor();
        w.p = s.p;
    }
};

/// Paints in `r` until it's closed.
pub fn scroll(w: *Widgets, id: [*:0]const u8, r: Rect) Scrolled {
    return scrollAs(w, id, r, 0);
}

/// As `scroll`, with more ImGui flags.
pub fn scrollAs(w: *Widgets, id: [*:0]const u8, r: Rect, flags: c.ImGuiWindowFlags) Scrolled {
    const t = &w.theme.colors;
    c.ImGui_SetCursorScreenPos(.{ .x = r.x, .y = r.y });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_ScrollbarSize, bar);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleColor(c.ImGuiCol_ScrollbarBg, 0);
    c.ImGui_PushStyleColor(c.ImGuiCol_ScrollbarGrab, t.lineStrong);
    c.ImGui_PushStyleColor(c.ImGuiCol_ScrollbarGrabHovered, t.second);
    c.ImGui_PushStyleColor(c.ImGuiCol_ScrollbarGrabActive, t.accent);
    _ = c.ImGui_BeginChild(id, .{ .x = @max(r.w, 1), .y = @max(r.h, 1) }, 0, c.ImGuiWindowFlags_NoBackground | w.inputFlags() | flags);
    c.ImGui_PopStyleColorEx(4);
    c.ImGui_PopStyleVarEx(2);
    const from = c.ImGui_GetCursorScreenPos();
    const s: Scrolled = .{ .p = w.p, .from = .{ .x = from.x, .y = from.y } };
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    return s;
}

/// Just a scroll bar, for something scrolled another way: `page` of `all` is visible, from `at`. Returns where it's dragged to, or null.
pub fn scrollbar(w: *Widgets, id: [*:0]const u8, r: Rect, at: f64, page: f64, all: f64) ?f64 {
    const t = &w.theme.colors;
    const high: f32 = @floatCast(std.math.clamp(r.h * page / all, @min(24, r.h), r.h));
    const room = r.h - high;
    const last = @max(all - page, 1);
    const y = r.y + room * @as(f32, @floatCast(std.math.clamp(at / last, 0, 1)));
    // Arrow keys belong to its contents
    c.ImGui_PushItemFlag(c.ImGuiItemFlags_NoNav, true);
    const s = w.item(id, r, false);
    c.ImGui_PopItemFlag();
    if (s.entered != null or s.held) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Arrow);
    w.p.fill(.{ .x = r.x + 2, .y = y, .w = r.w - 4, .h = high }, if (s.held) t.accent else paint.mix(t.lineStrong, t.second, s.hover));
    const mouse = c.ImGui_GetIO().*.MousePos.y;
    // Where on it it's held
    const hold = c.ImGuiStorage_GetFloatRef(c.ImGui_GetStateStorage(), c.ImGui_GetItemID(), 0);
    const on = mouse >= y and mouse < y + high;
    if (c.ImGui_IsItemActivated()) hold.* = if (on) mouse - y else high / 2;
    const moved = c.ImGui_GetIO().*.MouseDelta.y != 0 or (c.ImGui_IsItemActivated() and !on);
    if (!s.held or !moved or room <= 0) return null;
    return std.math.clamp((mouse - hold.* - r.y) / room, 0, 1) * last;
}
