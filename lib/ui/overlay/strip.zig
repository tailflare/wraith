//! A panel at an edge of the game, with no title. It's where it's told, and can't be moved.

const std = @import("std");
const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Draw = @import("Windows.zig").Draw;
const flags = @import("frame.zig").flags;

/// In `r`, in a window of its own, for `content` to fill. `id` is the same each frame.
pub fn draw(w: *Widgets, id: u32, r: paint.Rect, content: Draw) void {
    var name: [24]u8 = undefined;
    c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowViewport(c.ImGui_GetMainViewport().*.ID);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    defer c.ImGui_PopStyleVarEx(2);
    _ = c.ImGui_Begin(std.fmt.bufPrintSentinel(&name, "Strip {d}", .{id}, 0) catch unreachable, null, flags | c.ImGuiWindowFlags_NoFocusOnAppearing | w.inputFlags());
    defer c.ImGui_End();
    const back = w.p;
    defer w.p = back;
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    const t = &w.theme.colors;
    const cut = w.theme.cuts.panel;
    const shape: paint.Shape = if (cut == 0) .rect(r) else .cut(r, cut, cut);
    w.p.fillShape(shape, paint.fade(t.bg, 0.9));
    w.p.outline(shape, t.line, 1);
    content.func(content.ctx, w, r);
}
