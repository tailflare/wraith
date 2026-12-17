//! A UI window with its own frame and thread, for programs. For someone else's window, use `Shown`.

const std = @import("std");
const os = @import("lib_os");
const c = @import("lib_imgui").c;
const native = @import("lib_window");
const paint = @import("../draw/paint.zig");
const ui_frame = @import("frame.zig");
const Shown = @import("Shown.zig");
const Surface = @import("Surface.zig");

const M = os.sys.Win32.UI.WindowsAndMessaging;

const Window = @This();

pub const Options = struct {
    title: []const u8,

    /// Before the display's scale, as much of it as fits, in its middle.
    width: u32,
    height: u32,
    icon: native.Icon = .{},
    surface: Surface.Options,

    /// In its surface's `room`.
    draw: Shown.Draw,

    /// What its banner says, if anything.
    banner: []const u8 = "",
    color: ?paint.Color = null,
    buttons: []const ui_frame.Button = &.{ .minimize, .maximize, .close },

    /// Over every other window.
    topmost: bool = false,

    /// Taking the keyboard as it shows.
    activate: bool = true,

    /// It's shown as it opens.
    visible: bool = true,

    /// Each of its messages before it's handled, on its thread. A result is what its proc returns.
    events: ?native.Window.Events = null,
};

/// How long it waits between frames no one can see.
const idle_ms = 50;

/// Keeps it drawing while the player moves or sizes it, as Windows' own loop runs then.
const sizing_timer: usize = 0x5752_4149;

a: std.mem.Allocator,
thread: *native.Thread,
on: *native.Window,
draw: Shown.Draw,
banner: []const u8,
color: ?paint.Color,
buttons: []const ui_frame.Button,
events: ?native.Window.Events,

/// How solid its ground is. Any thread.
opacity: os.atomic.Value(f32) = .init(1),
closed: os.sync.Signal = .{},

// Its thread's
shown: ?Shown = null,
framing: bool = false,

/// How active it looks.
lit: f32 = 0,

/// `options`' words outlive it.
pub fn open(a: std.mem.Allocator, options: Options) !*Window {
    const w = try a.create(Window);
    errdefer a.destroy(w);
    w.* = .{ .a = a, .thread = undefined, .on = undefined, .draw = options.draw, .banner = options.banner, .color = options.color, .buttons = options.buttons, .events = options.events };
    w.thread = try .start(a, .{ .icon = options.icon, .frame = .{ .ctx = w, .func = frame } });
    errdefer w.thread.stop();
    const at = native.centred(options.width, options.height);
    w.on = try .create(a, w.thread, .{ .x = at.x, .y = at.y, .width = at.width, .height = at.height, .decorated = true, .drawn_frame = true, .taskbar = true, .topmost = options.topmost }, .{ .ctx = w, .func = onMessage });
    errdefer w.on.destroy();
    const Make = struct {
        w: *Window,
        options: *const Options,
        failed: ?anyerror = null,

        fn go(m: *@This()) void {
            m.w.shown = Shown.init(m.w.a, m.w.on.handle, m.options.surface) catch |err| {
                m.failed = err;
                return;
            };
        }
    };
    var make: Make = .{ .w = w, .options = &options };
    try w.thread.run(&make, Make.go);
    if (make.failed) |err| return err;
    w.on.setTitle(options.title);
    if (options.visible) w.on.show(options.activate);
    return w;
}

/// Draws the first frame while hidden, so the window never shows empty. Fails if the GPU can't.
pub fn prepare(w: *Window) !void {
    const First = struct {
        w: *Window,
        drawn: bool = false,

        fn go(f: *@This()) void {
            const s = &f.w.shown.?;
            f.drawn = s.drawn(.{ .ctx = f.w, .func = paintAll });
            if (f.drawn) _ = s.show();
        }
    };
    var first: First = .{ .w = w };
    try w.thread.run(&first, First.go);
    if (!first.drawn) return error.CantDraw;
}

/// Waits until the player closes it, which hides it.
pub fn wait(w: *Window) void {
    _ = w.closed.wait(null);
}

/// On any thread but its own.
pub fn close(w: *Window) void {
    w.thread.run(w, struct {
        fn go(x: *Window) void {
            if (x.shown) |*s| s.deinit();
            x.shown = null;
        }
    }.go) catch {};
    w.on.destroy();
    w.thread.stop();
    w.a.destroy(w);
}

fn frame(ctx: *anyopaque) u32 {
    const w: *Window = @ptrCast(@alignCast(ctx));
    // Its timer can come while it's drawing
    if (w.framing) return idle_ms;
    w.framing = true;
    defer w.framing = false;
    const shown = if (w.shown) |*s| s else return idle_ms;
    if (w.on.takeChanges().close) {
        w.on.hide();
        w.closed.set();
    }
    if (!native.isVisible(w.on.handle) or w.on.isMinimized()) return idle_ms;
    shown.opacity = w.opacity.load(.monotonic);
    return if (shown.frame(.{ .ctx = w, .func = paintAll })) 0 else idle_ms;
}

/// Paints its frame and its contents.
fn paintAll(ctx: *anyopaque, s: *Surface) void {
    const w: *Window = @ptrCast(@alignCast(ctx));
    const ui = &s.ui;
    const all = s.room;
    const bar: paint.Rect = .{ .x = 0, .y = 0, .w = all.w, .h = ui_frame.high };
    const maximized = w.on.isMaximized();
    c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    _ = c.ImGui_Begin("Frame", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoBringToFrontOnFocus | c.ImGuiWindowFlags_NoNav);
    c.ImGui_PopStyleVarEx(2);
    c.wraith_to_back();
    ui.begin();
    w.lit = ui.ease(w.lit, w.on.isFocused());
    const look: ui_frame.Look = .{ .lit = w.lit, .whole = maximized, .color = w.color };
    ui.ground(all, ui.theme.colors.bg);
    ui_frame.banner(ui, bar, look);
    const pressed, const end = ui_frame.buttons(ui, bar, w.buttons, maximized);
    ui.p.textIn(ui.strong(14).in(ui.theme.colors.soft), .{ .x = 14, .y = 2, .w = @max(end - 20, 0), .h = bar.h - 3 }, .left, w.banner);
    c.ImGui_End();
    w.on.setGrips(&.{ui_frame.pixels(.{ .x = 0, .y = 0, .w = end, .h = bar.h })});
    if (pressed) |one| w.on.press(switch (one) {
        .minimize => .minimize,
        .maximize => if (maximized) .restore else .maximize,
        .close => .close,
    });
    s.room = .{ .x = 0, .y = bar.h, .w = all.w, .h = @max(all.h - bar.h, 1) };
    w.draw.func(w.draw.ctx, s);
    ui_frame.finish(ui, c.ImGui_GetMainViewport().?, all, look);
}

fn onMessage(ctx: *anyopaque, on: *native.Window, m: *const native.Message) ?isize {
    const w: *Window = @ptrCast(@alignCast(ctx));
    if (w.events) |e| if (e.func(e.ctx, on, m)) |result| return result;
    switch (m.msg) {
        M.WM_ENTERSIZEMOVE => _ = M.SetTimer(m.window, sizing_timer, 1, null),
        M.WM_EXITSIZEMOVE => _ = M.KillTimer(m.window, sizing_timer),
        M.WM_TIMER => if (m.wparam == sizing_timer) {
            _ = frame(ctx);
            return 0;
        },
        else => {},
    }
    return if (w.shown) |*s| s.message(m) else null;
}

// Tests

const testing = std.testing;

const Page = struct {
    frames: os.atomic.Value(u32) = .init(0),
    clicks: os.atomic.Value(u32) = .init(0),
    text: @import("../widgets/Widgets.zig").Text = .{},

    fn draw(ctx: *anyopaque, s: *Surface) void {
        const p: *Page = @ptrCast(@alignCast(ctx));
        const r = s.room;
        c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
        c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
        _ = c.ImGui_Begin("Page", null, c.ImGuiWindowFlags_NoDecoration);
        defer c.ImGui_End();
        s.ui.begin();
        if (s.ui.button("go", .{ .x = r.x, .y = r.y, .w = 100, .h = 40 }, .plain, "GO")) _ = p.clicks.fetchAdd(1, .monotonic);
        _ = s.ui.field("##name", .{ .x = r.x, .y = r.y + 50, .w = 200, .h = 30 }, "name", &p.text);
        _ = p.frames.fetchAdd(1, .release);
    }

    /// Waits for `count` more.
    fn after(p: *Page, count: u32) !void {
        const from = p.frames.load(.acquire);
        for (0..1000) |_| {
            if (p.frames.load(.acquire) -% from >= count) return;
            os.thread.sleepMs(5);
        }
        return error.NoFrames;
    }
};

test "a window's clicked and typed in, keeps going without its device, and is closed" {
    var page: Page = .{};
    defer page.text.deinit();
    const w = try open(testing.allocator, .{ .title = "Test", .width = 320, .height = 200, .surface = Surface.test_options, .draw = .{ .ctx = &page, .func = Page.draw }, .visible = false });
    defer w.close();
    try w.prepare();
    try testing.expect(!native.isVisible(w.on.handle) and page.frames.load(.monotonic) == 1);
    w.on.show(false);
    try page.after(2);

    // Not through its proc, as Windows would say the real mouse isn't there
    const Mouse = struct {
        w: *Window,
        msg: u32 = 0,
        x: f32,
        y: f32,

        fn click(m: @This(), p: *Page) !void {
            var now = m;
            for ([_]u32{ M.WM_MOUSEMOVE, M.WM_LBUTTONDOWN, M.WM_LBUTTONUP }) |msg| {
                now.msg = msg;
                try now.w.thread.run(&now, give);
                try p.after(2);
            }
        }

        fn give(m: *@This()) void {
            const h = m.w.on.handle;
            const by = native.dpiScale(h);
            const at = (@as(isize, @intFromFloat(m.y * by)) << 16) | @as(isize, @intFromFloat(m.x * by));
            _ = m.w.shown.?.message(&.{ .window = h, .msg = m.msg, .wparam = 0, .lparam = at });
        }
    };
    try (Mouse{ .w = w, .x = 50, .y = ui_frame.high + 20 }).click(&page);
    try testing.expectEqual(1, page.clicks.load(.monotonic));
    try (Mouse{ .w = w, .x = 100, .y = ui_frame.high + 65 }).click(&page);
    for ("ok") |unit| _ = native.send(w.on.handle, M.WM_CHAR, unit, 0);
    try page.after(6);

    const Lose = struct {
        fn go(x: *Window) void {
            x.shown.?.letGo();
        }
    };
    try w.thread.run(w, Lose.go);
    try page.after(3);

    const Look = struct {
        w: *Window,
        text: [2]u8 = undefined,
        page: *Page,
        drawing: bool = false,
        caret: bool = false,

        fn go(l: *@This()) void {
            const text = l.page.text.get();
            if (text.len == 2) l.text = text[0..2].*;
            l.drawing = l.w.shown.?.on != null;
            l.caret = l.w.shown.?.surface.caret != null;
        }
    };
    var look: Look = .{ .w = w, .page = &page };
    try w.thread.run(&look, Look.go);
    try testing.expectEqualStrings("ok", &look.text);
    try testing.expect(look.drawing and look.caret);

    _ = native.send(w.on.handle, M.WM_CLOSE, 0, 0);
    try testing.expect(w.closed.wait(5000));
}
