//! Shows a `Surface` in any window, with its own D3D11 device, remade if lost. Window thread only. `Window` also makes the window and thread.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const native = @import("lib_window");
const drawing = @import("lib_gpu").d3d11.drawing;
const c = @import("lib_imgui").c;
const Surface = @import("Surface.zig");
const messages = @import("messages.zig");
const Widgets = @import("../widgets/Widgets.zig");

const log = std.log.scoped(.ui);

const Shown = @This();

/// How often it's asked what its display is like, which takes a while.
const look_again = 2 * std.time.ns_per_s;

/// Its widgets, each frame.
pub const Draw = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, s: *Surface) void,
};

window: native.Handle,
surface: Surface,
on: ?Gpu = null,

/// When its last frame was, in nanoseconds.
last: u64 = 0,

shape: c.ImGuiMouseCursor = c.ImGuiMouseCursor_Arrow,
caret: ?Surface.Caret = null,

/// It sets the cursor and where the IME is. If not, whoever has the window does, from its surface.
follows: bool = true,

/// How solid its ground is, if the window's clear.
opacity: f32 = 1,

/// Its display blends windows in linear light, as of `looked`, in nanoseconds.
linear: bool = false,
looked: u64 = 0,

/// Its GPU's trouble has been logged.
complained: bool = false,

const Gpu = struct {
    device: drawing.On,
    drawer: drawing.Drawer,
    screen: drawing.Screen,
};

pub fn init(a: std.mem.Allocator, window: native.Handle, options: Surface.Options) !Shown {
    return .{ .window = window, .surface = try .init(a, options) };
}

/// Call before its window is gone.
pub fn deinit(s: *Shown) void {
    s.letGo();
    s.surface.deinit();
    s.* = undefined;
}

/// Makes `shown` for `window`, on its thread. From any other.
pub fn start(shown: *?Shown, a: std.mem.Allocator, thread: *native.Thread, window: native.Handle, options: Surface.Options) !void {
    const Make = struct {
        shown: *?Shown,
        a: std.mem.Allocator,
        window: native.Handle,
        options: *const Surface.Options,
        failed: ?anyerror = null,

        fn go(m: *@This()) void {
            m.shown.* = init(m.a, m.window, m.options.*) catch |err| {
                m.failed = err;
                return;
            };
        }
    };
    var make: Make = .{ .shown = shown, .a = a, .window = window, .options = &options };
    try thread.run(&make, Make.go);
    if (make.failed) |err| return err;
}

/// Undoes `start`, before its window is gone. From any thread but the window's.
pub fn stop(shown: *?Shown, thread: *native.Thread) void {
    thread.run(shown, struct {
        fn go(x: *?Shown) void {
            if (x.*) |*s| s.deinit();
            x.* = null;
        }
    }.go) catch {};
}

/// Each of the window's messages. A result is what its proc returns.
pub fn message(s: *Shown, m: *const native.Message) ?isize {
    return messages.give(&s.surface, m);
}

/// `drawn` and `show`.
pub fn frame(s: *Shown, draw: Draw) bool {
    return s.drawn(draw) and s.show();
}

/// Draws a frame. False if it has no size.
pub fn drawn(s: *Shown, draw: Draw) bool {
    const size = native.clientSize(s.window);
    if (size.width == 0 or size.height == 0) return false;
    const now = os.time.nanos();
    defer s.last = now;
    const step: f32 = if (s.last == 0) 1.0 / 60.0 else @as(f32, @floatFromInt(now - s.last)) / std.time.ns_per_s;
    if (s.opacity < 1 and (s.looked == 0 or now - s.looked > look_again)) {
        s.linear = native.display.of(s.window).hdr;
        s.looked = now;
    }
    s.surface.ui.opacity = if (s.linear) Widgets.inLinear(s.opacity) else s.opacity;
    messages.letGo(&s.surface);
    s.surface.begin(size.width, size.height, native.dpiScale(s.window), step);
    draw.func(draw.ctx, &s.surface);
    s.surface.end();
    if (s.follows) s.follow();
    s.paint(size) catch |err| {
        s.failed(err);
        return false;
    };
    return true;
}

/// How long it waits for the display to take a frame.
const longest_ms = 100;

/// Shows the frame, then waits until the next can be. Returns false without waiting if it's hidden.
pub fn show(s: *Shown) bool {
    const on = if (s.on) |*on| on else return false;
    const shown = on.screen.present(true) catch |err| {
        s.failed(err);
        return false;
    };
    s.complained = false;
    if (shown) _ = on.screen.ready(longest_ms);
    return shown;
}

/// A lost device is remade next frame.
fn failed(s: *Shown, err: anyerror) void {
    if (err != error.DeviceLost and !s.complained) log.err("can't draw a window: {t}", .{err});
    s.complained = err != error.DeviceLost;
    s.letGo();
}

fn paint(s: *Shown, size: math.Size) !void {
    if (s.on == null) s.on = try startGpu(s.window, size);
    const on = &s.on.?;
    try on.screen.resize(size.width, size.height);
    const target = try on.screen.target();
    on.drawer.clear(target, .{ 0, 0, 0, if (native.isClear(s.window)) 0 else 1 });
    try s.surface.draw(&on.drawer, target);
}

fn startGpu(window: native.Handle, size: math.Size) !Gpu {
    const device: drawing.On = try .create();
    errdefer device.release();
    var drawer: drawing.Drawer = try .init(device);
    errdefer drawer.deinit();
    return .{ .device = device, .drawer = drawer, .screen = try .init(device, window, .{ .width = size.width, .height = size.height, .clear = native.isClear(window) }) };
}

/// Frees its GPU resources until its next frame.
pub fn letGo(s: *Shown) void {
    if (s.on) |*on| {
        s.surface.release(&on.drawer);
        on.screen.deinit();
        on.drawer.deinit();
        on.device.release();
    }
    s.on = null;
}

/// Updates the cursor even if the mouse doesn't move, and moves the IME to the caret.
fn follow(s: *Shown) void {
    const shape = s.surface.cursor();
    if (shape != s.shape and c.ImGui_IsMousePosValid(null)) messages.showCursor(shape);
    s.shape = shape;
    if (std.meta.eql(s.caret, s.surface.caret)) return;
    s.caret = s.surface.caret;
    if (s.caret) |at| native.placeIme(s.window, .{ .at = .{ .x = @intFromFloat(at.at.x), .y = @intFromFloat(at.at.y) }, .line_height = @intFromFloat(at.height) });
}
