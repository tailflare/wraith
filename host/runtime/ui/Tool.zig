//! A tool window's contents, as a `kit.Shown`. Made in a task, then used only on its own thread.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const native = @import("lib_window");
const kit = @import("lib_ui");
const c = @import("lib_imgui").c;
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const ToolThread = @import("ToolThread.zig");
const clipboard = @import("clipboard.zig");
const given = @import("give.zig");
const Picker = @import("Picker.zig");
const Viewports = @import("Viewports.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

const Tool = @This();

const log = std.log.scoped(.tool);

/// For reading the system's fonts once.
const io = std.Io.Threaded.global_single_threaded.io();

/// Between frames that can't be shown.
const unseen_ms = 30;

pub const Options = struct {
    window: W.ToolOptions,

    at: ToolThread.At = .{},

    theme: kit.Theme,

    ctx: *anyopaque,

    /// No ImGui window is open yet.
    draw: *const fn (ctx: *anyopaque, tool: *Tool, s: *kit.Surface) void,

    /// Places its other windows. With none, only menus get their own.
    places: ?Viewports.Places = null,

    changed: *const fn (ctx: *anyopaque, state: kit.Ui.TileState) void,

    /// Called last, once the window is gone.
    end: *const fn (ctx: *anyopaque) void,
};

a: std.mem.Allocator,
api: W.Api,
options: Options,

/// `thread` is set.
ready: os.atomic.Value(bool) = .init(false),

thread: *ToolThread = undefined,

/// One for its opener, one for the window.
refs: os.atomic.RefCount(u32) = .init(2),

window: W.Window = .none,

picker: Picker,

fonts: ?kit.fonts.System = null,
shown: ?kit.Shown = null,

/// Valid while `shown` is set.
viewports: Viewports = undefined,

/// A frame was built since `Viewports.after`.
framed: bool = false,

drawn: bool = false,

/// Drawing failed, which was logged.
broken: bool = false,

state: ?kit.Ui.TileState = null,

/// Since the last drawn frame.
lost: bool = false,

/// The surface was told the mouse left.
away: bool = true,

held: u8 = 0,
typing: W.TextBox = .none,

/// Call `close` when done. `end` is called on failure too.
pub fn open(a: std.mem.Allocator, things: *Things, options: Options) !*Tool {
    const x = a.create(Tool) catch |err| {
        options.end(options.ctx);
        return err;
    };
    x.* = .{ .a = a, .api = things.api, .options = options, .picker = .{ .input = things.api.input() } };
    x.thread = ToolThread.create(things, options.window, options.at, .of(x)) catch |err| {
        x.drop();
        x.release();
        return err;
    };
    x.ready.store(true, .release);
    return x;
}

/// Call in a task. `end` is called before it returns.
pub fn close(x: *Tool) void {
    x.thread.drop();
    x.release();
}

fn release(x: *Tool) void {
    if (x.refs.release()) x.a.destroy(x);
}

/// Brings it to the front. Any thread.
pub fn focus(x: *Tool) void {
    if (x.ready.load(.acquire)) x.thread.focus();
}

/// Its next frame comes now, even if minimized. Any thread.
pub fn wake(x: *Tool) void {
    if (!x.ready.load(.acquire)) return;
    if (x.thread.main.isMinimized()) x.thread.focus() else x.thread.setOpen(true);
}

/// It can be opened again. Any thread.
pub fn hide(x: *Tool) void {
    if (x.ready.load(.acquire)) x.thread.setOpen(false);
}

/// As of this frame, for any of its windows. Its own thread only.
pub fn isFocused(x: *const Tool) bool {
    return if (x.state) |s| s.focused else false;
}

/// Its own thread only.
pub fn windowOf(x: *Tool, viewport: c.ImGuiID) ?W.Window {
    return if (viewport == 0) null else x.viewports.windowOf(viewport);
}

/// `r`, moved into view if it's off every monitor. Call in `draw`.
pub fn fitted(x: *const Tool, r: kit.paint.Rect) kit.paint.Rect {
    const at = x.viewports.screenRect(r);
    const to = native.fitted(x.a, at) catch return r;
    return if (std.meta.eql(at, to)) r else x.viewports.unitsOf(to, x.viewports.main.one);
}

// `ToolThread.Content`

pub fn attach(x: *Tool, window: W.Window) void {
    x.window = window;
    x.make() catch |err| {
        log.err("the window can't be drawn: {t}", .{err});
        x.broken = true;
    };
}

fn make(x: *Tool) !void {
    x.fonts = .open(io);
    x.shown = try .init(x.a, @fromBackingInt(@bitCast(x.window.handle())), .{ .system = &x.fonts.?, .theme = x.options.theme, .clipboard = clipboard.of(&x.api) });
    // Wraith's window sets the cursor and the IME
    x.shown.?.follows = false;
    x.viewports = .{ .a = x.a, .windows = x.api.windows(), .surface = &x.shown.?.surface, .owner = .{
        .ctx = x,
        .create = createWindow,
        .drawing = drawing,
        .failed = failed,
        .places = x.options.places,
    } };
    x.viewports.start();
}

fn of(ctx: *anyopaque) *Tool {
    return @ptrCast(@alignCast(ctx));
}

fn createWindow(ctx: *anyopaque, shape: W.WindowShape) W.Window {
    const x = of(ctx);
    // `open` hasn't set `thread` yet
    if (!x.ready.load(.acquire)) return .none;
    return x.thread.window(shape);
}

fn drawing(ctx: *anyopaque) !Viewports.Drawing {
    const on = if (of(ctx).shown.?.on) |*on| on else return error.DeviceLost;
    return .{ .device = on.device, .drawer = &on.drawer };
}

fn failed(ctx: *anyopaque) void {
    of(ctx).shown.?.letGo();
}

pub fn detach(x: *Tool) void {
    if (x.shown) |*s| {
        x.viewports.stop();
        s.deinit();
    }
    x.shown = null;
    if (x.fonts) |*f| f.close(io);
    x.fonts = null;
    x.window.drop();
    x.window = .none;
}

pub fn drop(x: *Tool) void {
    x.options.end(x.options.ctx);
    x.release();
}

pub fn input(x: *Tool, e: W.InputEvent) void {
    const s = if (x.shown) |*on| &on.surface else return;
    const what = e.what.get() orelse return;
    switch (what) {
        .cursor, .axis => x.viewports.heardFrom(e.window),
        .press, .release => |control| if ((control.get() orelse return) == .mouseButton) x.viewports.heardFrom(e.window),
        else => {},
    }
    switch (what) {
        .cursor => |at| x.mouseAt(at.screen),
        .press => |control| if (!x.picker.hear(control, true)) if (e.to != .binding) x.give(control, true),
        .repeat => |control| if (e.to != .binding) x.give(control, true),
        .release => |control| if (!x.picker.hear(control, false)) x.give(control, false),
        .text => |letter| if (e.to != .binding and letter >= 32) s.char(@intCast(letter)),
        .axis => |a| given.axis(s, a),
        .focusLost => {},
    }
}

fn give(x: *Tool, control: Ui.Control, down: bool) void {
    const which = control.get() orelse return;
    if (which == .mouseButton) {
        const bit = @as(u8, 1) << @intCast(@backingInt(which.mouseButton));
        if (down) x.held |= bit else x.held &= ~bit;
    }
    given.control(&x.shown.?.surface, x.api.input(), control, down);
}

/// `at` is in screen pixels.
fn mouseAt(x: *Tool, at: math.Point) void {
    x.away = false;
    x.viewports.mouseAt(at);
}

pub fn frame(x: *Tool) void {
    x.drawn = false;
    const on = if (x.shown) |*s| s else return;
    const handle: native.Handle = @fromBackingInt(@bitCast(x.window.handle()));
    const visible = native.isVisible(handle);
    const focused = x.window.isFocused() or x.viewports.isFocused();
    const state: kit.Ui.TileState = .{ .open = visible, .focused = focused };
    if (x.state == null or !std.meta.eql(x.state.?, state)) {
        if (visible != (x.state != null and x.state.?.open)) x.markHistory(visible);
        x.options.changed(x.options.ctx, state);
        on.surface.focus(focused);
        x.lost = !focused;
        x.state = state;
    }
    if (!visible) return;
    const scale = native.dpiScale(handle);
    x.viewports.before(.{ .handle = x.window.handle(), .each = .{ .x = scale, .y = scale }, .one = scale });
    x.follow();
    x.drawn = on.drawn(.{ .ctx = x, .func = paint });
    // No frame is built while minimized
    if (!x.framed) return;
    x.framed = false;
    x.viewports.after();
    x.after();
}

fn markHistory(x: *Tool, is_open: bool) void {
    const tool = ToolThread.toolHere() orelse return;
    const title = std.fmt.allocPrint(x.a, "{s} {s}", .{ if (is_open) "Opened" else "Closed", tool.title }) catch return;
    defer x.a.free(title);
    x.api.history().mark(title);
}

pub fn show(x: *Tool) void {
    if (!x.drawn or !x.shown.?.show()) os.thread.sleepMs(unseen_ms);
}

/// Edges and title bars send no mouse input, and leaving them doesn't either.
fn follow(x: *Tool) void {
    if (x.held != 0) return;
    const windows = x.api.windows();
    const mouse = windows.mouse();
    const under = windows.underCursor();
    const r = windows.clientRect(under);
    const at: math.Point = .{ .x = mouse.at.x - r.x, .y = mouse.at.y - r.y };
    const in = at.x >= 0 and at.y >= 0 and at.x < @as(i32, @intCast(r.width)) and at.y < @as(i32, @intCast(r.height));
    if (in and (under == x.window.handle() or x.viewports.isOurs(under))) return x.mouseAt(mouse.at);
    if (!x.away) x.shown.?.surface.mouse(null);
    x.away = true;
}

fn paint(ctx: *anyopaque, s: *kit.Surface) void {
    const x = of(ctx);
    x.framed = true;
    if (x.lost) c.ImGui_SetWindowFocusStr(null);
    x.lost = false;
    x.picker.step();
    s.ui.chords = x.picker.chords();
    x.options.draw(x.options.ctx, x, s);
}

fn after(x: *Tool) void {
    const s = &x.shown.?.surface;
    x.window.setCursor(Viewports.cursorOf(s.cursor()));
    const box = Viewports.boxOf(s);
    const typing = if (x.viewports.typeIn(s.typing, box)) .none else box;
    if (typing != x.typing) x.window.setTyping(typing);
    x.typing = typing;
    if (s.caret) |at| (x.viewports.windowOf(at.viewport) orelse x.window).placeCaret(.{ .x = @intFromFloat(at.at.x), .y = @intFromFloat(at.at.y) }, @intFromFloat(at.height));
}
