//! Toasts in a corner of the screen, for things without a window. Never takes the keyboard, and hidden from screenshots. Has its own thread, and a window while there are toasts.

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

    /// Called each frame on the window's thread.
    theme: struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) *const Theme },
};

/// Waits for a toast.
const forever = std.math.maxInt(u32);

/// Before trying to draw again.
const idle_ms = 50;

/// Minimum height before display scale, so a toast can grow without resizing the window.
const least = 190;

a: std.mem.Allocator,
thread: *native.Thread,
on: *native.Window,
theme: @FieldType(Options, "theme"),
toasts: Toasts,
last: os.atomic.Value(u32) = .init(0),

/// Hidden from screenshots.
unseen: bool = false,

// For the window's thread
shown: ?Shown = null,

/// Moved to its display, sized for that display's scale, then drawn and shown.
stage: enum { away, moved, sized, up } = .away,

area: math.Rect = .{},
high: f32 = 0,

pub fn open(a: std.mem.Allocator, options: Options) !*ToastWindow {
    const t = try a.create(ToastWindow);
    errdefer a.destroy(t);
    t.* = .{ .a = a, .thread = undefined, .on = undefined, .theme = options.theme, .toasts = .init(a) };
    t.thread = try .start(a, .{ .name = "Notifications", .frame = .{ .ctx = t, .func = frame } });
    errdefer t.thread.stop();
    t.on = try .create(a, t.thread, shapeOf(.{ .width = 8, .height = 8 }), .{ .ctx = t, .func = onMessage });
    errdefer t.on.destroy();
    t.unseen = native.leaveOut(t.on.handle);
    try Shown.start(&t.shown, t.a, t.thread, t.on.handle, options.surface);
    return t;
}

/// Not from the window's thread.
pub fn close(t: *ToastWindow) void {
    Shown.stop(&t.shown, t.thread);
    t.on.destroy();
    t.thread.stop();
    t.toasts.deinit();
    t.a.destroy(t);
}

/// Returns its id. Any thread.
pub fn push(t: *ToastWindow, toast: Ui.Toast) u32 {
    var id = t.last.fetchAdd(1, .monotonic) +% 1;
    if (id == 0) id = t.last.fetchAdd(1, .monotonic) +% 1;
    t.toasts.push(id, toast);
    t.thread.post(t, woken) catch {};
    return id;
}

/// Adds it if `id` is gone. Any thread.
pub fn update(t: *ToastWindow, id: u32, toast: Ui.Toast) void {
    if (!t.toasts.update(id, toast)) _ = t.push(toast);
}

/// The next frame handles what's new.
fn woken(_: *ToastWindow) void {}

fn frame(ctx: *anyopaque) u32 {
    const t: *ToastWindow = @ptrCast(@alignCast(ctx));
    const shown = if (t.shown) |*s| s else return forever;
    if (t.toasts.isEmpty()) {
        if (t.stage != .away) {
            t.on.hide();
            // The next may be hours away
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
            // Leaves out the GPU's start, or the animation would be over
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
    // Else ImGui makes a default window with a title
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

fn corner(area: math.Rect, of: math.Size) math.Rect {
    return .{ .x = area.x + @as(i32, @intCast(area.width - of.width)), .y = area.y + @as(i32, @intCast(area.height - of.height)), .width = of.width, .height = of.height };
}

const tests = struct {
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
};

test {
    _ = tests;
}
