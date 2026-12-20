//! A menu in its own window at the mouse, for things without a window, like a tray icon. Runs on its own thread until something is chosen or the player clicks elsewhere.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const c = @import("lib_imgui").c;
const native = @import("lib_window");
const Menu = @import("../widgets/Menu.zig");
const Shown = @import("Shown.zig");
const Surface = @import("Surface.zig");

const M = os.sys.Win32.UI.WindowsAndMessaging;

const PopupMenu = @This();

pub const Options = struct {
    surface: Surface.Options,

    /// Goes through its commands on its thread.
    source: Menu.Source,

    /// On its thread, once it's gone from the screen, to be closed from another.
    gone: Gone,

    /// How wide it is at least.
    least: f32 = 160,
};

pub const Gone = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) void };

const idle_ms = 50;

a: std.mem.Allocator,
thread: *native.Thread,
on: *native.Window,
source: Menu.Source,
gone: Gone,
least: f32,
at: math.Point,

/// It's gone from the screen.
left: os.atomic.Value(bool) = .init(false),

// Its thread's
shown: ?Shown = null,

/// Measured on the first draw, then drawn in a window of that size, then shown.
stage: enum { measuring, sized, open } = .measuring,
size: math.Vec2f = .{ .x = 1, .y = 1 },
chosen: bool = false,

pub fn open(a: std.mem.Allocator, options: Options) !*PopupMenu {
    const m = try a.create(PopupMenu);
    errdefer a.destroy(m);
    m.* = .{ .a = a, .thread = undefined, .on = undefined, .source = options.source, .gone = options.gone, .least = options.least, .at = native.cursor() };
    m.thread = try .start(a, .{ .frame = .{ .ctx = m, .func = frame } });
    errdefer m.thread.stop();
    // Where it'll be, for its display's scale
    m.on = try .create(a, m.thread, .{ .x = m.at.x, .y = m.at.y, .width = 8, .height = 8, .topmost = true }, .{ .ctx = m, .func = onMessage });
    errdefer m.on.destroy();
    const Make = struct {
        m: *PopupMenu,
        options: *const Options,
        failed: ?anyerror = null,

        fn go(x: *@This()) void {
            x.m.shown = Shown.init(x.m.a, x.m.on.handle, x.options.surface) catch |err| {
                x.failed = err;
                return;
            };
        }
    };
    var make: Make = .{ .m = m, .options = &options };
    try m.thread.run(&make, Make.go);
    if (make.failed) |err| return err;
    return m;
}

/// On any thread but its own.
pub fn close(m: *PopupMenu) void {
    m.thread.run(m, struct {
        fn go(x: *PopupMenu) void {
            x.left.store(true, .release);
            if (x.shown) |*s| s.deinit();
            x.shown = null;
        }
    }.go) catch {};
    m.on.destroy();
    m.thread.stop();
    m.a.destroy(m);
}

fn leave(m: *PopupMenu) void {
    if (m.left.swap(true, .acq_rel)) return;
    m.on.hide();
    m.gone.func(m.gone.ctx);
}

fn frame(ctx: *anyopaque) u32 {
    const m: *PopupMenu = @ptrCast(@alignCast(ctx));
    const shown = if (m.shown) |*s| s else return idle_ms;
    if (m.left.load(.acquire)) return idle_ms;
    if (!shown.drawn(.{ .ctx = m, .func = paint })) {
        // Without a GPU the menu can't be shown
        m.leave();
        return idle_ms;
    }
    switch (m.stage) {
        .measuring => {
            const r = placed(m.at, pixels(m.size, shown.surface.scale), native.monitorAt(m.at).area);
            m.on.setShape(.{ .x = r.x, .y = r.y, .width = r.width, .height = r.height, .topmost = true });
            m.stage = .sized;
        },
        .sized => {
            _ = shown.show();
            m.on.show(true);
            m.on.focus();
            m.stage = .open;
        },
        .open => _ = shown.show(),
    }
    if (m.chosen or m.on.takeChanges().close) m.leave();
    return 0;
}

fn paint(ctx: *anyopaque, s: *Surface) void {
    const m: *PopupMenu = @ptrCast(@alignCast(ctx));
    const ui = &s.ui;
    c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = s.room.w, .y = s.room.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    _ = c.ImGui_Begin("Menu", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove);
    c.ImGui_PopStyleVarEx(2);
    defer c.ImGui_End();
    ui.begin();
    if (m.stage == .measuring) {
        m.size = Menu.measure(ui, m.least, m.source);
        return;
    }
    m.chosen = Menu.paint(ui, s.room, m.source);
    ui.neon(.{ .x = 0, .y = 0, .w = s.room.w, .h = 2 });
}

fn onMessage(ctx: *anyopaque, _: *native.Window, msg: *const native.Message) ?isize {
    const m: *PopupMenu = @ptrCast(@alignCast(ctx));
    switch (msg.msg) {
        // Clicked away from
        M.WM_ACTIVATE => if (msg.wparam & 0xFFFF == M.WA_INACTIVE and m.stage == .open) m.leave(),
        M.WM_KEYDOWN => if (msg.wparam == @backingInt(os.sys.Win32.UI.Input.KeyboardAndMouse.VIRTUAL_KEY.VK_ESCAPE)) m.leave(),
        else => {},
    }
    return if (m.shown) |*s| s.message(msg) else null;
}

fn pixels(size: math.Vec2f, scale: f32) math.Size {
    return .{ .width = @intFromFloat(@ceil(size.x * scale)), .height = @intFromFloat(@ceil(size.y * scale)) };
}

/// Down and right of `at`, or up and left of it where there isn't the room, as Windows' are.
fn placed(at: math.Point, size: math.Size, area: math.Rect) math.Rect {
    return .{ .x = along(at.x, size.width, area.x, area.width), .y = along(at.y, size.height, area.y, area.height), .width = size.width, .height = size.height };
}

fn along(at: i32, size: u32, from: i32, room: u32) i32 {
    const n: i32 = @intCast(size);
    const end = from + @as(i32, @intCast(room));
    return @max(if (at + n > end) @min(at, end) - n else at, from);
}

test placed {
    const area: math.Rect = .{ .x = 100, .y = 0, .width = 1000, .height = 500 };
    const size: math.Size = .{ .width = 200, .height = 60 };
    try std.testing.expectEqual(math.Rect{ .x = 300, .y = 40, .width = 200, .height = 60 }, placed(.{ .x = 300, .y = 40 }, size, area));
    // By the tray
    try std.testing.expectEqual(math.Rect{ .x = 850, .y = 430, .width = 200, .height = 60 }, placed(.{ .x = 1050, .y = 490 }, size, area));
    try std.testing.expectEqual(math.Rect{ .x = 100, .y = 30, .width = 2000, .height = 60 }, placed(.{ .x = 1050, .y = 30 }, .{ .width = 2000, .height = 60 }, area));
}
