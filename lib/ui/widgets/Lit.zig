//! The highlighted row under a search box, moved with Up and Down.

const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

const Lit = @This();

at: usize = 0,

reveal: bool = false,

/// Stops the arrow keys from moving focus. Call after the text box.
pub fn claim() void {
    for ([_]c.ImGuiKey{ c.ImGuiKey_DownArrow, c.ImGuiKey_UpArrow, c.ImGuiKey_PageDown, c.ImGuiKey_PageUp }) |key| _ = c.ImGui_SetItemKeyOwner(key);
}

/// For `n` rows of `row_h`, with `high` visible. True on Enter.
pub fn keys(l: *Lit, n: usize, high: f32, row_h: f32) bool {
    const page: usize = @trunc(@max(high / row_h - 1, 1));
    const was = l.at;
    if (c.ImGui_IsKeyPressed(c.ImGuiKey_DownArrow)) l.at = if (l.at + 1 >= n) 0 else l.at + 1;
    if (c.ImGui_IsKeyPressed(c.ImGuiKey_UpArrow)) l.at = if (l.at == 0) n - 1 else l.at - 1;
    if (c.ImGui_IsKeyPressed(c.ImGuiKey_PageDown)) l.at = @min(l.at + page, n - 1);
    if (c.ImGui_IsKeyPressed(c.ImGuiKey_PageUp)) l.at -|= page;
    if (l.at != was) l.reveal = true;
    return c.ImGui_IsKeyPressedEx(c.ImGuiKey_Enter, false) or c.ImGui_IsKeyPressedEx(c.ImGuiKey_KeypadEnter, false);
}

pub const Row = struct { i: usize, r: Rect, over: bool, clicked: bool };

/// The visible rows of `n`, the first at `top`. Call inside the scroll area.
pub fn rows(l: *Lit, w: *Widgets, r: Rect, top: f32, n: usize, row_h: f32) Rows {
    const down = r.y - top;
    if (l.reveal) {
        l.reveal = false;
        const y = @as(f32, @floatFromInt(l.at)) * row_h;
        if (y < down) c.ImGui_SetScrollY(y) else if (y + row_h > down + r.h) c.ImGui_SetScrollY(y + row_h - r.h);
    }
    const first: usize = @trunc(@max(down, 0) / row_h);
    return .{ .w = w, .r = r, .top = top, .row_h = row_h, .i = first, .end = @min(first + @as(usize, @trunc(r.h / row_h)) + 2, n) };
}

pub const Rows = struct {
    w: *Widgets,
    r: Rect,
    top: f32,
    row_h: f32,
    i: usize,
    end: usize,
    within: bool = false,

    /// Each row has its own ID until the next.
    pub fn next(s: *Rows) ?Row {
        if (s.within) c.ImGui_PopID();
        s.within = s.i < s.end;
        if (!s.within) return null;
        defer s.i += 1;
        c.ImGui_PushIDInt(@intCast(s.i));
        const r: Rect = .{ .x = s.r.x, .y = s.top + @as(f32, @floatFromInt(s.i)) * s.row_h, .w = s.r.w, .h = s.row_h };
        const on = s.w.press("row", r);
        return .{ .i = s.i, .r = r, .over = on.over, .clicked = on.clicked };
    }
};
