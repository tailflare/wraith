//! A modal dialog. In its own window, so it can have lists and more dialogs on top.

const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

const Dialog = @This();

/// The content area, scrolled if it's too tall, with opacity `alpha`. Goes to the right edge, so scroll bars sit beside it.
inside: Rect,
alpha: f32,

/// It's to be closed, by its x or Escape.
closed: bool,

back: paint.Painter,

pub const edge = 26;
const bar_h = 42;

pub const Options = struct {
    title: []const u8,
    alarm: bool = false,

    /// With a close button, and Escape closes it.
    closable: bool = true,

    /// The width of its contents, from `room`, and their height.
    wide: f32,
    high: f32,
};

/// How wide its contents can be, to be `wide` in total.
pub fn room(wide: f32) f32 {
    return @min(wide, Widgets.around().w - 40) - 2 * edge;
}

/// Call every frame until `close`. `name` is its window's. `shown` is the owner's, and starts at 0.
pub fn open(w: *Widgets, name: [*:0]const u8, shown: *f32, o: Options) Dialog {
    const all = Widgets.around();
    c.ImGui_SetNextWindowPos(.{ .x = all.x, .y = all.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowViewport(c.ImGui_GetWindowViewport().*.ID);
    if (shown.* == 0) c.ImGui_SetNextWindowFocus();
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    _ = c.ImGui_Begin(name, null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoSavedSettings);
    c.ImGui_PopStyleVarEx(2);
    const back = w.p;
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);

    shown.* = w.ease(shown.*, true);
    const alpha = Widgets.smooth(shown.*);
    const wide = o.wide + 2 * edge;
    const tall = @min(o.high + bar_h + 2 * edge, all.h - 40);
    const r: Rect = .{ .x = @round(all.x + (all.w - wide) / 2), .y = @round(all.y + (all.h - tall) / 2 + 14 * (1 - alpha)), .w = wide, .h = tall };
    const mark = w.p.mark();
    w.p.fill(all, paint.fade(w.theme.colors.bg, 0.8));
    w.dialog(r, bar_h, o.alarm, o.title);
    const closed = o.closable and w.button("close", .{ .x = r.right() - 42, .y = r.y + 8, .w = 30, .h = 26 }, .plain, "×");
    const left = o.closable and c.ImGui_IsWindowFocused(c.ImGuiFocusedFlags_RootAndChildWindows) and !c.ImGui_GetIO().*.WantTextInput and c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false);
    if (alpha < 1) w.p.dim(mark, alpha);
    return .{
        .inside = .{ .x = r.x + edge, .y = r.y + bar_h + edge, .w = r.w - edge, .h = r.h - bar_h - 2 * edge },
        .alpha = alpha,
        .closed = closed or left,
        .back = back,
    };
}

pub fn close(d: Dialog, w: *Widgets) void {
    c.ImGui_End();
    w.p = d.back;
}
