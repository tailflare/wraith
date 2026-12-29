//! The background for bars. Drawn in front, and glitches in and out.

const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Glitch = @import("../draw/Glitch.zig");
const Widgets = @import("../widgets/Widgets.zig");
const window_flags = @import("frame.zig").flags;
const Rect = paint.Rect;

const Base = @This();

comes: Glitch = .{},

/// Where it is, while it's shown.
rect: ?Rect = null,

const Opened = struct { mark: paint.Mark, back: paint.Painter };

/// Call first each frame. False if nothing is visible.
pub fn step(b: *Base, w: *Widgets, show: bool) bool {
    b.comes.step(w.step, show);
    b.rect = null;
    return !b.isGone();
}

pub fn isGone(b: *const Base) bool {
    return b.comes.isGone();
}

/// Call outside any window, and pass the result to `close`.
pub fn open(b: *Base, w: *Widgets, id: [*:0]const u8, r: Rect) Opened {
    b.rect = r;
    c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    c.ImGui_SetNextWindowViewport(c.ImGui_GetMainViewport().*.ID);
    _ = c.ImGui_Begin(id, null, window_flags | c.ImGuiWindowFlags_NoFocusOnAppearing);
    c.ImGui_PopStyleVar();
    c.wraith_to_front();
    const back = w.p;
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    // Its glow and tooltips are outside it
    c.ImDrawList_PushClipRectFullScreen(w.p.list);
    return .{ .mark = w.p.mark(), .back = back };
}

pub fn close(b: *const Base, w: *Widgets, o: Opened) void {
    c.ImDrawList_PopClipRect(w.p.list);
    b.comes.apply(w.p, o.mark, b.rect.?, &w.theme.colors);
    w.p = o.back;
    c.ImGui_End();
}
