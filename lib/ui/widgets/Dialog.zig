//! A modal dialog, in its own window so lists and other dialogs can go on top.

const std = @import("std");
const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

const Dialog = @This();

/// The content area, with opacity `alpha`. Scrolls if too tall. Reaches the right edge, for the scroll bar.
inside: Rect,
alpha: f32,

/// By its x or Escape. The owner closes it.
closed: bool,

back: paint.Painter,

pub const edge = 26;
const bar_h = 42;

/// Minimum space around it.
const margin = 20;

pub const Options = struct {
    title: []const u8,
    alarm: bool = false,

    /// By its close button and Escape.
    closable: bool = true,

    /// Size of its contents. The width is from `room`.
    wide: f32,
    high: f32,

    over: ?Over = null,
};

/// What it's over, if not all around the current window.
pub const Over = struct {
    /// What it covers, in `viewport`.
    all: Rect,
    viewport: c.ImGuiID,

    /// What to center it on, if it fits.
    on: Rect,

    fn current() Over {
        const all = Widgets.around();
        return .{ .all = all, .viewport = c.ImGui_GetWindowViewport().*.ID, .on = all };
    }

    fn place(o: Over, wide: f32, tall: f32) Rect {
        return .{
            .x = @round(within(o.on.x + (o.on.w - wide) / 2, o.all.x, o.all.w - wide)),
            .y = @round(within(o.on.y + (o.on.h - tall) / 2, o.all.y, o.all.h - tall)),
            .w = wide,
            .h = tall,
        };
    }

    fn within(at: f32, from: f32, room_: f32) f32 {
        const least = @min(margin, room_ / 2);
        return std.math.clamp(at, from + least, from + room_ - least);
    }
};

/// Width left for contents in a dialog `wide` across.
pub fn room(wide: f32, over: ?Over) f32 {
    return @min(wide, (over orelse Over.current()).all.w - 2 * margin) - 2 * edge;
}

/// Call every frame until `close`. `name` is its window's. The owner holds `shown`, from 0.
pub fn open(w: *Widgets, name: [*:0]const u8, shown: *f32, o: Options) Dialog {
    const over = o.over orelse Over.current();
    const all = over.all;
    c.ImGui_SetNextWindowPos(.{ .x = all.x, .y = all.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowViewport(over.viewport);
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
    const tall = @min(o.high + bar_h + 2 * edge, all.h - 2 * margin);
    var r = over.place(wide, tall);
    r.y = @round(r.y + 14 * (1 - alpha));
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

const tests = struct {
    test "it's in the middle of what it's over, without leaving what it covers" {
        const game: Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
        const middle: Over = .{ .all = game, .viewport = 0, .on = game };
        try std.testing.expectEqual(Rect{ .x = 300, .y = 250, .w = 400, .h = 300 }, middle.place(400, 300));
        const cornered: Over = .{ .all = game, .viewport = 0, .on = .{ .x = 700, .y = 0, .w = 300, .h = 200 } };
        try std.testing.expectEqual(Rect{ .x = 580, .y = 20, .w = 400, .h = 300 }, cornered.place(400, 300));
        try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 1000, .h = 800 }, middle.place(1000, 800));
    }
};

test {
    _ = tests;
}
