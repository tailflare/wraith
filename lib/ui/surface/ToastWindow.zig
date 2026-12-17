//! Toasts in a corner of the screen, for things without a window. Runs on its own thread, in a window that only exists while there are toasts. Never takes the keyboard, and is hidden from screenshots.

const std = @import("std");
const os = @import("lib_os");
const c = @import("lib_imgui").c;
const native = @import("lib_window");
const math = @import("lib_math");
const Ui = @import("wraith_ui").Wraith.Ui;
const Theme = @import("../draw/Theme.zig");
const Toasts = @import("../overlay/Toasts.zig");
const Shown = @import("Shown.zig");
const Surface = @import("Surface.zig");

const log = std.log.scoped(.ui);

const ToastWindow = @This();

pub const Options = struct {
    surface: Surface.Options,

    /// Its theme, asked for each frame on its thread.
    theme: struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) *const Theme },
};

/// With none showing, it waits for one.
const forever = std.math.maxInt(u32);

/// How long it waits to try again when it can't draw.
const idle_ms = 50;

/// The minimum height before display scale, so a toast can grow without resizing the window.
const least = 190;

a: std.mem.Allocator,
thread: *native.Thread,
on: *native.Window,
theme: @FieldType(Options, "theme"),
toasts: Toasts,
last: os.atomic.Value(u32) = .init(0),

/// Hidden from screenshots, so a toast can be visible during one.
unseen: bool = false,

// Its thread's
shown: ?Shown = null,

/// First it moves to its display, then is sized for that display's scale, then drawn, then shown.
stage: enum { away, moved, sized, up } = .away,
area: math.Rect = .{},
high: f32 = 0,

pub fn open(a: std.mem.Allocator, options: Options) !*ToastWindow {
    const t = try a.create(ToastWindow);
    errdefer a.destroy(t);
    t.* = .{ .a = a, .thread = undefined, .on = undefined, .theme = options.theme, .toasts = .init(a) };
    t.thread = try .start(a, .{ .frame = .{ .ctx = t, .func = frame } });
    errdefer t.thread.stop();
    t.on = try .create(a, t.thread, shapeOf(.{ .width = 8, .height = 8 }), .{ .ctx = t, .func = onMessage });
    errdefer t.on.destroy();
    t.unseen = native.leaveOut(t.on.handle);
    const Make = struct {
        t: *ToastWindow,
        options: *const Options,
        failed: ?anyerror = null,

        fn go(x: *@This()) void {
            x.t.shown = Shown.init(x.t.a, x.t.on.handle, x.options.surface) catch |err| {
                x.failed = err;
                return;
            };
        }
    };
    var make: Make = .{ .t = t, .options = &options };
    try t.thread.run(&make, Make.go);
    if (make.failed) |err| return err;
    return t;
}

/// On any thread but its own.
pub fn close(t: *ToastWindow) void {
    t.thread.run(t, struct {
        fn go(x: *ToastWindow) void {
            if (x.shown) |*s| s.deinit();
            x.shown = null;
        }
    }.go) catch {};
    t.on.destroy();
    t.thread.stop();
    t.toasts.deinit();
    t.a.destroy(t);
}

/// Its id. Any thread.
pub fn push(t: *ToastWindow, toast: Ui.Toast) u32 {
    var id = t.last.fetchAdd(1, .monotonic) +% 1;
    if (id == 0) id = t.last.fetchAdd(1, .monotonic) +% 1;
    t.toasts.push(id, toast);
    t.thread.post(t, woken) catch {};
    return id;
}

/// Replaces `id` with `toast`, or adds it if that's gone. Any thread.
pub fn update(t: *ToastWindow, id: u32, toast: Ui.Toast) void {
    if (!t.toasts.update(id, toast)) _ = t.push(toast);
}

/// Its next frame handles what's new.
fn woken(_: *ToastWindow) void {}

fn frame(ctx: *anyopaque) u32 {
    const t: *ToastWindow = @ptrCast(@alignCast(ctx));
    const shown = if (t.shown) |*s| s else return forever;
    if (t.toasts.isEmpty()) {
        if (t.stage != .away) {
            t.on.hide();
            // There may not be another for hours
            shown.letGo();
            t.stage = .away;
        }
        return forever;
    }
    switch (t.stage) {
        .away => {
            t.area = native.monitorAt(native.cursor()).work;
            t.high = least;
            t.on.setShape(shapeOf(corner(t.area, .{ .width = 8, .height = 8 })));
            t.stage = .moved;
            return 0;
        },
        .moved => {
            t.size();
            t.stage = .sized;
            return 0;
        },
        .sized => {
            shown.last = 0;
            if (!shown.drawn(.{ .ctx = t, .func = paint })) return idle_ms;
            // Not the time its GPU took to start, which they'd come in during
            shown.last = os.time.nanos();
            _ = shown.show();
            t.on.show(false);
            native.toTop(t.on.handle);
            t.stage = .up;
            return 0;
        },
        .up => return if (shown.frame(.{ .ctx = t, .func = paint })) 0 else idle_ms,
    }
}

fn size(t: *ToastWindow) void {
    const scale = native.dpiScale(t.on.handle);
    t.on.setShape(shapeOf(corner(t.area, .{
        .width = @min(@as(u32, @intFromFloat(@ceil(Toasts.across * scale))), t.area.width),
        .height = @min(@as(u32, @intFromFloat(@ceil(t.high * scale))), t.area.height),
    })));
}

fn paint(ctx: *anyopaque, s: *Surface) void {
    const t: *ToastWindow = @ptrCast(@alignCast(ctx));
    s.ui.theme = t.theme.func(t.theme.ctx).*;
    // What isn't in a window of ImGui's is in its own, with a title
    c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = s.room.w, .y = s.room.h }, c.ImGuiCond_Always);
    _ = c.ImGui_Begin("Back", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoBringToFrontOnFocus | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoInputs);
    defer c.ImGui_End();
    s.ui.begin();
    t.toasts.draw(&s.ui, s.room, .bottomRight, null);
    const high = t.toasts.height(&s.ui, s.room.w);
    if (high <= t.high) return;
    t.high = high;
    t.size();
}

fn onMessage(ctx: *anyopaque, _: *native.Window, msg: *const native.Message) ?isize {
    const t: *ToastWindow = @ptrCast(@alignCast(ctx));
    return if (t.shown) |*s| s.message(msg) else null;
}

fn shapeOf(r: math.Rect) native.Window.Shape {
    return .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height, .topmost = true, .no_activate = true, .clear = true };
}

/// The bottom right of `area`.
fn corner(area: math.Rect, of: math.Size) math.Rect {
    return .{ .x = area.x + @as(i32, @intCast(area.width - of.width)), .y = area.y + @as(i32, @intCast(area.height - of.height)), .width = of.width, .height = of.height };
}

// Tests

const testing = std.testing;

test "it's up while there's a toast, without taking the keyboard, and gone after" {
    const theme = struct {
        fn of(_: *anyopaque) *const Theme {
            return &Surface.test_options.theme;
        }
    }.of;
    var nothing: u8 = 0;
    const t = try open(testing.allocator, .{ .surface = Surface.test_options, .theme = .{ .ctx = &nothing, .func = theme } });
    defer t.close();
    try testing.expect(!native.isVisible(t.on.handle));
    const id = t.push(.{ .text = .from("Saving..."), .seconds = 0 });
    try until(t, true);
    try testing.expect(!t.on.isFocused());
    t.update(id, .{ .kind = .success, .text = .from("Saved."), .seconds = 0.1 });
    try until(t, false);
    // Another brings it back
    _ = t.push(.{ .text = .from("Again"), .seconds = 0.1 });
    try until(t, true);
    try until(t, false);
}

fn until(t: *ToastWindow, up: bool) !void {
    for (0..2000) |_| {
        if (native.isVisible(t.on.handle) == up) return;
        os.thread.sleepMs(5);
    }
    return error.TimedOut;
}
