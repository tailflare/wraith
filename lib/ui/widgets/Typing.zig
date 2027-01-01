//! Typing over a dragged or picked value, one at a time. Starts with a click, or Ctrl or Shift click if a click does something else. Enter or a click away sets it, Escape cancels.

const std = @import("std");
const c = @import("lib_imgui").c;
const Widgets = @import("Widgets.zig");
const Rect = @import("../draw/paint.zig").Rect;

id: c.ImGuiID = 0,

text: Widgets.Text = .{},

/// Frames left for the box to take the keyboard, or typing ends.
settling: u8 = 0,

/// The last frame the box was drawn in. Typing ends with its widget.
frame: u64 = 0,

/// Starts next frame, with all of `value` selected.
pub fn typeOver(w: *Widgets, id: c.ImGuiID, value: []const u8) void {
    const t = &w.typing;
    t.id = 0;
    t.text.set(w.a, value) catch return;
    t.id = id;
    t.settling = 2;
    t.frame = w.frame;
}

/// Null asks about any widget.
pub fn isTyping(w: *const Widgets, id: ?c.ImGuiID) bool {
    const t = &w.typing;
    return t.id != 0 and t.frame + 1 >= w.frame and (id == null or t.id == id.?);
}

/// The typed text when done, valid until the next `typeOver`.
pub fn typingBox(w: *Widgets, r: Rect) ?[]const u8 {
    const t = &w.typing;
    t.frame = w.frame;
    if (t.settling > 0) c.ImGui_SetKeyboardFocusHere();
    _ = w.entry("##typed", r, &t.text);
    if (c.ImGui_IsItemDeactivatedAfterEdit()) {
        t.id = 0;
        return t.text.get();
    }
    if (c.ImGui_IsItemActive()) {
        t.settling = 0;
    } else if (t.settling > 0) {
        t.settling -= 1;
    } else t.id = 0;
    return null;
}
