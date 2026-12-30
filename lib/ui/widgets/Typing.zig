//! Typing a value into something dragged or picked, one at a time. Starts with a click, or a Ctrl or Shift click where a plain one does something else. Enter or a click away sets it, Escape cancels.

const std = @import("std");
const c = @import("lib_imgui").c;
const Widgets = @import("Widgets.zig");
const Rect = @import("../draw/paint.zig").Rect;

/// Whose value it is, 0 if it's none's.
id: c.ImGuiID = 0,

text: Widgets.Text = .{},

/// Frames left for its box to take the keyboard. It's over if it doesn't.
settling: u8 = 0,

/// The last frame its box was drawn in. It ends when its owner is gone.
frame: u64 = 0,

/// `id`'s is typed from the next frame, with all of `value` selected.
pub fn typeOver(w: *Widgets, id: c.ImGuiID, value: []const u8) void {
    const t = &w.typing;
    t.id = 0;
    t.text.set(w.a, value) catch return;
    t.id = id;
    t.settling = 2;
    t.frame = w.frame;
}

/// Whether `id`'s value is, or any if it's null.
pub fn isTyping(w: *const Widgets, id: ?c.ImGuiID) bool {
    const t = &w.typing;
    return t.id != 0 and t.frame + 1 >= w.frame and (id == null or t.id == id.?);
}

/// Its box. Returns the typed text when it's done, valid until the next `typeOver`.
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
