//! The background for bars. Drawn in front, and glitches or slides in and out.

const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Glitch = @import("../draw/Glitch.zig");
const Widgets = @import("../widgets/Widgets.zig");
const window_flags = @import("frame.zig").flags;
const Rect = paint.Rect;

const Base = @This();

comes: union(enum) {
    glitch: Glitch,

    /// How visible it is, from 0 to 1, animated.
    slide: f32,
},

/// Where it is, while it's shown.
rect: ?Rect = null,

const Opened = struct { mark: paint.Mark, back: paint.Painter };

/// Call first each frame. False if nothing is visible.
pub fn step(b: *Base, w: *Widgets, show: bool) bool {
    switch (b.comes) {
        .glitch => |*g| g.step(w.step, show),
        .slide => |*shown| shown.* = w.ease(shown.*, show),
    }
    b.rect = null;
    return !b.isGone();
}

pub fn isGone(b: *const Base) bool {
    return switch (b.comes) {
        .glitch => |*g| g.isGone(),
        .slide => |shown| shown == 0,
    };
}

/// How far it still has to slide.
pub fn left(b: *const Base) f32 {
    const to_go = switch (b.comes) {
        .glitch => return 0,
        .slide => |shown| 1 - shown,
    };
    return @round(48 * to_go * to_go);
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
    switch (b.comes) {
        .glitch => |*g| g.apply(w.p, o.mark, b.rect.?, &w.theme.colors),
        .slide => |shown| if (shown < 1) w.p.dim(o.mark, shown),
    }
    w.p = o.back;
    c.ImGui_End();
}
