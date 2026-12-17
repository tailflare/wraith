//! Between two things, one over the other or `beside` it, to drag.

const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

pub const divider_h = 7;

pub const Divided = union(enum) {
    still,

    /// Where its top or left should be.
    to: f32,

    /// Double clicked to reset it.
    back,
};

pub fn divider(w: *Widgets, id: [*:0]const u8, r: Rect, beside: bool) Divided {
    const t = &w.theme.colors;
    const s = w.item(id, r, false);
    const lit = if (s.held) 1 else s.hover;
    w.p.fill(if (beside) .{ .x = r.x + @floor(r.w / 2), .y = r.y, .w = 1, .h = r.h } else .{ .x = r.x, .y = r.y + @floor(r.h / 2), .w = r.w, .h = 1 }, paint.mix(t.line, t.accent, lit));
    if (s.entered != null or s.held) c.ImGui_SetMouseCursor(if (beside) c.ImGuiMouseCursor_ResizeEW else c.ImGuiMouseCursor_ResizeNS);
    if (s.entered != null and c.ImGui_IsMouseDoubleClicked(c.ImGuiMouseButton_Left)) return .back;
    if (!s.held or !c.ImGui_IsMouseDragging(c.ImGuiMouseButton_Left, 1)) return .still;
    const mouse = c.ImGui_GetIO().*.MousePos;
    return .{ .to = if (beside) mouse.x - r.w / 2 else mouse.y - r.h / 2 };
}
