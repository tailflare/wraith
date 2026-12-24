//! A line of text to type in.

const std = @import("std");
const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;

/// The preferred width, and the least usable one.
pub const field_w = 220;
pub const least_field_w = 120;

pub const Text = @import("lib_view").Text;

fn resized(data: [*c]c.ImGuiInputTextCallbackData) callconv(.c) c_int {
    return resize(@ptrCast(@alignCast(data.*.UserData.?)), data);
}

/// For the callback of a widget it's the text of, as ImGui needs more room.
pub fn resize(t: *Text, data: [*c]c.ImGuiInputTextCallbackData) c_int {
    const bytes = &t.bytes;
    // Without the memory, it's cut short
    bytes.ensureTotalCapacity(t.a.?, @intCast(data.*.BufSize)) catch {};
    data.*.Buf = bytes.allocatedSlice().ptr;
    data.*.BufSize = @intCast(@min(bytes.capacity, @as(usize, @intCast(data.*.BufSize))));
    return 0;
}

/// Enter was pressed in the last one drawn, which it's left by.
pub fn entered() bool {
    return c.ImGui_IsItemDeactivated() and (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Enter, false) or c.ImGui_IsKeyPressedEx(c.ImGuiKey_KeypadEnter, false));
}

/// One line of text, after a `>`. True as it changes.
pub fn field(w: *Widgets, id: [*:0]const u8, r: Rect, hint: [*:0]const u8, has: *Text) bool {
    const changed = line(w, id, r, .{ .left = 28, .hint = hint }, has);
    w.p.textIn(w.mono(13).in(w.theme.colors.second), .{ .x = r.x + 12, .y = r.y, .w = 12, .h = r.h }, .left, ">");
    return changed;
}

/// Like `field`, for typing over a displayed value: only the text, all selected at first.
pub fn entry(w: *Widgets, id: [*:0]const u8, r: Rect, has: *Text) bool {
    return line(w, id, r, .{ .flags = c.ImGuiInputTextFlags_AutoSelectAll }, has);
}

pub const Look = struct {
    /// Where its text starts.
    left: f32 = 8,

    /// The space left after it, or the same as before it, up to 12.
    right: ?f32 = null,

    size: f32 = 13,
    hint: [*:0]const u8 = "",

    /// Smaller and plainer, for where there are many.
    small: bool = false,

    flags: c.ImGuiInputTextFlags = 0,
};

/// Just the box, however it looks.
pub fn line(w: *Widgets, id: [*:0]const u8, r: Rect, look: Look, has: *Text) bool {
    const t = &w.theme.colors;
    const style = w.mono(look.size);
    w.p.fill(r, if (look.small) t.well else t.side);
    c.ImGui_PushFontFloat(style.face.font, style.height());
    defer c.ImGui_PopFont();
    const none: c.ImVec4 = .{ .x = 0, .y = 0, .z = 0, .w = 0 };
    for ([_]c.ImGuiCol{ c.ImGuiCol_FrameBg, c.ImGuiCol_FrameBgHovered, c.ImGuiCol_FrameBgActive, c.ImGuiCol_NavCursor }) |color| c.ImGui_PushStyleColorImVec4(color, none);
    c.ImGui_PushStyleColor(c.ImGuiCol_Text, t.text);
    c.ImGui_PushStyleColor(c.ImGuiCol_TextDisabled, t.mute);
    c.ImGui_PushStyleColor(c.ImGuiCol_TextSelectedBg, fade(t.hot, 0.6));
    defer c.ImGui_PopStyleColorEx(7);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_FramePadding, .{ .x = 0, .y = (r.h - style.height()) / 2 });
    defer c.ImGui_PopStyleVar();
    c.ImGui_SetCursorScreenPos(.{ .x = r.x + look.left, .y = r.y });
    c.ImGui_SetNextItemWidth(r.w - look.left - (look.right orelse @min(look.left, 12)));
    if (has.bytes.capacity == 0) has.set(w.a, "") catch return false;
    const changed = c.ImGui_InputTextWithHintEx(id, look.hint, has.bytes.allocatedSlice().ptr, has.bytes.capacity, look.flags | c.ImGuiInputTextFlags_CallbackResize, resized, has);
    if (changed) has.bytes.items.len = std.mem.findScalar(u8, has.bytes.allocatedSlice(), 0).?;
    const active = c.ImGui_IsItemActive();
    if (active and !look.small) {
        w.p.glow(Shape.rect(r).slice(), fade(t.accent, 0.3), 14);
        w.p.glowInside(.rect(r), fade(t.accent, 0.5), 14);
    }
    w.p.outline(.rect(r), if (active) t.accent else if (look.small) t.line else t.lineStrong, 1);
    return changed;
}
