//! `Wraith.Windows`: plugins' windows, on one thread. Their messages go to `Input`, never the game.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const window = @import("lib_window");
const presents = @import("host_gpu").presents;
const lib = @import("host_input");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const Docked = @import("Docked.zig");
const Input = @import("../input/Input.zig");
const HeldMouse = @import("HeldMouse.zig");
const ToolLoops = @import("ToolLoops.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;

const Windows = @This();

const log = std.log.scoped(.windows);
const sys = os.sys;
const F = sys.Win32.Foundation;
const M = sys.Win32.UI.WindowsAndMessaging;
const K = sys.Win32.UI.Input.KeyboardAndMouse;
const Atomic = os.atomic.Value;
const Handle = window.Handle;
const literal = std.unicode.utf8ToUtf16LeStringLiteral;

/// How long to reuse the monitor list.
const monitors_ms = 1000;

a: std.mem.Allocator,
input: *Input,

/// For starting `thread`.
lock: os.sync.Mutex = .{},
thread: ?*window.Thread = null,

/// Held for `all` and their titles, and never while waiting for a window's thread.
all_lock: os.sync.Mutex = .{},

/// Every window, oldest first.
all: std.ArrayList(*Window) = .empty,

/// Tools' frames.
loops: ToolLoops,

monitors_lock: os.sync.Mutex = .{},
monitors: std.ArrayList(W.Monitor) = .empty,
monitors_at: u64 = 0,

/// One of our windows was told the monitors changed.
monitors_stale: Atomic(bool) = .init(true),

/// Who has the mouse, if anyone. It's hidden over our windows then.
held: Atomic(?*HeldMouse) = .init(null),

/// The docked tool that's in use.
front: Front = .{},

pub const Front = struct {
    lock: os.sync.Mutex = .{},
    tool: ?*Docked = null,

    /// Whether `x` has the focus. False once it's ending.
    pub fn say(f: *Front, x: *Docked, focused: bool) void {
        f.lock.lock();
        defer f.lock.unlock();
        if (focused) f.tool = x else if (f.tool == x) f.tool = null;
    }

    /// With a reference.
    pub fn take(f: *Front) ?*Docked {
        f.lock.lock();
        defer f.lock.unlock();
        const x = f.tool orelse return null;
        x.thing.ref();
        return x;
    }
};

/// Once no plugin's left.
pub fn deinit(s: *Windows) void {
    if (s.thread) |t| t.stop();
    s.all.deinit(s.a);
    s.monitors.deinit(s.a);
    s.loops.deinit();
}

fn started(s: *Windows) !*window.Thread {
    s.lock.lock();
    defer s.lock.unlock();
    if (s.thread == null) s.thread = try .start(s.a, .{ .icon = icon() });
    return s.thread.?;
}

pub fn icon() window.Icon {
    return .load(literal("WRAITH_ICON"));
}

/// Receives a tool window's messages, on its thread.
pub const Sink = struct {
    ctx: *anyopaque,

    /// Its input, instead of `Input`'s observers.
    input: *const fn (ctx: *anyopaque, e: *const W.InputEvent) void,

    /// Each before anything else. A result eats it.
    message: *const fn (ctx: *anyopaque, m: *const window.Message) ?isize,

    /// The tool's main window, for its others. It gets the focus as one closes.
    main: ?Handle = null,
};

/// A window, which its holder can have after it's closed. Then it does nothing.
pub const Window = struct {
    thing: Things.Thing,
    windows: *Windows,
    sink: ?Sink,

    /// For `owned`. Nothing waits for its thread under it.
    lock: os.sync.Mutex = .{},
    on: ?*window.Window = null,
    cursor: Atomic(W.CursorShape) = .init(.arrow),

    /// Under `all_lock`.
    title: std.ArrayList(u8) = .empty,

    /// Its thread's.
    translator: lib.messages.Translator = .{},

    /// Made hidden on `t`, for the caller to give `things`.
    pub fn create(s: *Windows, things: *Things, shape: W.WindowShape, t: *window.Thread, sink: ?Sink) !*Window {
        const w = try s.a.create(Window);
        errdefer s.a.destroy(w);
        w.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .windows = s, .sink = sink };
        const o: *window.Window = try .create(s.a, t, shapeOf(shape), .{ .ctx = w, .func = onMessage });
        errdefer o.destroy();
        // Ours before it can be shown or present
        try presents.our_windows.add(s.a, o.handle);
        errdefer presents.our_windows.remove(s.a, o.handle);
        try s.input.addWindow(o.handle, sink != null);
        errdefer s.input.removeWindow(o.handle, null);
        w.on = o;
        s.all_lock.lock();
        defer s.all_lock.unlock();
        try s.all.append(s.a, w);
        return w;
    }

    /// It's destroyed, if it hasn't been.
    pub fn close(w: *Window) void {
        w.windows.forget(w);
        const o = mine: {
            w.lock.lock();
            defer w.lock.unlock();
            defer w.on = null;
            break :mine w.on orelse return;
        };
        w.windows.input.removeWindow(o.handle, if (w.sink) |s| s.main else null);
        presents.our_windows.remove(w.windows.a, o.handle);
        o.destroy();
    }

    fn end(t: *Things.Thing) void {
        t.as(Window).close();
    }

    fn destroy(t: *Things.Thing) void {
        const w = t.as(Window);
        w.title.deinit(w.windows.a);
        w.windows.a.destroy(w);
    }

    /// Null once it's closed.
    pub fn hwnd(w: *Window) ?Handle {
        w.lock.lock();
        defer w.lock.unlock();
        return if (w.on) |o| o.handle else null;
    }

    /// In `id`'s taskbar group. On its own thread.
    pub fn setAppId(w: *Window, id: []const u8) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.setAppId(id);
    }

    // `Wraith.Window`

    pub fn handle(w: *Window) usize {
        return valueOf(w.hwnd() orelse return 0);
    }

    pub fn rect(w: *Window) math.Rect {
        return window.screenRect(w.hwnd() orelse return .{});
    }

    pub fn setShape(w: *Window, shape: W.WindowShape) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.setShape(shapeOf(shape));
    }

    pub fn setRect(w: *Window, r: math.Rect) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.setRect(r);
    }

    pub fn setTitle(w: *Window, title: []const u8) void {
        {
            const s = w.windows;
            s.all_lock.lock();
            defer s.all_lock.unlock();
            w.title.clearRetainingCapacity();
            w.title.appendSlice(s.a, title) catch {};
        }
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.setTitle(title);
    }

    pub fn setAlpha(w: *Window, alpha: f32) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.setAlpha(alpha);
    }

    pub fn show(w: *Window, activate: bool) void {
        // In front of the game before it's seen, as activating it doesn't put it over a topmost one
        w.windows.input.windowShown(w.hwnd() orelse return);
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.show(activate);
    }

    pub fn hide(w: *Window) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.hide();
    }

    pub fn focus(w: *Window) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.focus();
    }

    pub fn isFocused(w: *Window) bool {
        // The truth, which the game's told otherwise
        lib.bypass.begin();
        defer lib.bypass.end();
        w.lock.lock();
        defer w.lock.unlock();
        return if (w.on) |o| o.isFocused() else false;
    }

    pub fn isMinimized(w: *Window) bool {
        w.lock.lock();
        defer w.lock.unlock();
        return if (w.on) |o| o.isMinimized() else false;
    }

    pub fn setMaximized(w: *Window, on: bool) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.setMaximized(on);
    }

    pub fn isMaximized(w: *Window) bool {
        w.lock.lock();
        defer w.lock.unlock();
        return if (w.on) |o| o.isMaximized() else false;
    }

    pub fn setGrips(w: *Window, grips: []const math.Rect) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.setGrips(grips);
    }

    pub fn dpiScale(w: *Window) f32 {
        return window.dpiScale(w.hwnd() orelse return 1);
    }

    pub fn changes(w: *Window) W.WindowChanges {
        w.lock.lock();
        defer w.lock.unlock();
        const c = if (w.on) |o| o.takeChanges() else return .{};
        return .{ .moved = c.moved, .resized = c.resized, .close = c.close };
    }

    pub fn setCursor(w: *Window, shape: W.CursorShape) void {
        if (w.cursor.swap(shape, .acq_rel) == shape) return;
        const h = w.hwnd() orelse return;
        // Now, rather than as the mouse next moves
        if (underCursor() == h) _ = window.post(h, M.WM_SETCURSOR, valueOf(h), M.HTCLIENT);
    }

    pub fn placeCaret(w: *Window, at: math.Point, line_height: i32) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| o.placeCaret(.{ .at = at, .line_height = line_height });
    }

    pub fn setTyping(w: *Window, box: W.TextBox) void {
        w.lock.lock();
        defer w.lock.unlock();
        if (w.on) |o| w.windows.input.setTypingIn(o.handle, box);
    }

    pub fn drop(w: *Window) void {
        w.thing.drop();
    }

    /// On its thread.
    fn onMessage(ctx: *anyopaque, o: *window.Window, m: *const window.Message) ?isize {
        const w: *Window = @ptrCast(@alignCast(ctx));
        const i = w.windows.input;
        if (w.sink) |s| if (s.message(s.ctx, m)) |result| return result;
        switch (m.msg) {
            M.WM_ACTIVATE => if (m.wparam & 0xFFFF != M.WA_INACTIVE) i.windowActivated(m.window),
            // lParam's the thread taking over
            M.WM_ACTIVATEAPP => if (m.wparam == 0) i.windowsDeactivated(@truncate(@as(usize, @bitCast(m.lparam)))),
            M.WM_SETCURSOR => if (m.lparam & 0xFFFF == M.HTCLIENT) {
                applyCursor(if (w.windows.held.load(.acquire) != null) .none else w.cursor.load(.acquire));
                return 1;
            },
            M.WM_DISPLAYCHANGE, M.WM_DPICHANGED => w.windows.monitors_stale.store(true, .release),
            else => {},
        }
        const got = w.translator.translate(m) orelse return null;
        const routed = i.routeOurs(o.handle, got, w.sink != null) orelse return null;
        if (w.sink) |s| s.input(s.ctx, &routed);
        return null;
    }
};

fn applyCursor(shape: W.CursorShape) void {
    window.showCursor(switch (shape) {
        .none => null,
        .text => M.IDC_IBEAM,
        .resizeAll => M.IDC_SIZEALL,
        .resizeNs => M.IDC_SIZENS,
        .resizeEw => M.IDC_SIZEWE,
        .resizeNesw => M.IDC_SIZENESW,
        .resizeNwse => M.IDC_SIZENWSE,
        .hand => M.IDC_HAND,
        .wait => M.IDC_WAIT,
        .progress => M.IDC_APPSTARTING,
        .notAllowed => M.IDC_NO,
        else => M.IDC_ARROW,
    });
}

fn shapeOf(s: W.WindowShape) window.Window.Shape {
    return .{
        .x = s.rect.x,
        .y = s.rect.y,
        .width = @max(s.rect.width, 1),
        .height = @max(s.rect.height, 1),
        .decorated = s.decorated,
        .drawn_frame = s.drawnFrame,
        .taskbar = s.taskbar,
        .topmost = s.topmost,
        .owner = if (s.owner != 0) handleOf(s.owner) else null,
        .no_activate = s.noActivate,
        .click_through = s.clickThrough,
        .clear = s.clear,
    };
}

fn valueOf(h: anytype) usize {
    return @bitCast(@backingInt(h));
}

fn handleOf(v: usize) Handle {
    return @fromBackingInt(@bitCast(v));
}

/// The window under the real cursor. Don't hold a lock, as it can wait for that window's thread.
pub fn underCursor() ?Handle {
    lib.bypass.begin();
    defer lib.bypass.end();
    return window.underCursor();
}

fn forget(s: *Windows, w: *Window) void {
    s.all_lock.lock();
    defer s.all_lock.unlock();
    const i = std.mem.findScalar(*Window, s.all.items, w) orelse return;
    _ = s.all.orderedRemove(i);
}

/// What `Wraith.Windows.shown` has, in `a`.
fn shown(s: *Windows, a: std.mem.Allocator) error{OutOfMemory}![]W.ShownWindow {
    const front = lib.Focus.foreground();
    s.all_lock.lock();
    defer s.all_lock.unlock();
    var out: std.ArrayList(W.ShownWindow) = try .initCapacity(a, s.all.items.len);
    for (s.all.items) |w| {
        if (w.title.items.len == 0) continue;
        // Windows aren't closed while they're in the list
        const h = w.on.?.handle;
        if (!window.isVisible(h)) continue;
        out.appendAssumeCapacity(.{
            .handle = valueOf(h),
            .plugin = .from(w.thing.things.id),
            .title = .from(try a.dupe(u8, w.title.items)),
            .focused = front == h,
            .minimized = w.on.?.isMinimized(),
        });
    }
    return out.items;
}

fn act(s: *Windows, handle: usize, action: W.WindowAction) bool {
    s.all_lock.lock();
    defer s.all_lock.unlock();
    for (s.all.items) |w| {
        const o = w.on.?;
        if (valueOf(o.handle) != handle) continue;
        switch (action) {
            .focus => o.focus(),
            .minimize => o.minimize(),
            .close => _ = window.post(o.handle, M.WM_CLOSE, 0, 0),
            _ => return false,
        }
        return true;
    }
    return false;
}

/// A copy in `a`. Cached for a second, or until a window is told the monitors changed.
pub fn list(s: *Windows, a: std.mem.Allocator) error{OutOfMemory}![]W.Monitor {
    s.monitors_lock.lock();
    defer s.monitors_lock.unlock();
    const now = os.time.ticks();
    if (s.monitors_stale.swap(false, .acq_rel) or now -% s.monitors_at > monitors_ms) {
        errdefer s.monitors_stale.store(true, .release);
        const all = try window.monitors(a);
        defer a.free(all);
        try s.monitors.ensureTotalCapacity(s.a, all.len);
        s.monitors.clearRetainingCapacity();
        for (all) |m| s.monitors.appendAssumeCapacity(.{ .area = m.area, .work = m.work, .dpiScale = m.dpi_scale, .primary = m.primary, .hdr = window.display.on(m.handle).hdr, .handle = valueOf(m.handle) });
        s.monitors_at = now;
    }
    return a.dupe(W.Monitor, s.monitors.items);
}

/// The mouse as it is. Any thread.
pub fn mouseNow() W.MouseState {
    // Ours, which the gates let through
    lib.bypass.begin();
    defer lib.bypass.end();
    var p: F.POINT = .{};
    _ = M.GetCursorPos(&p);
    // Polls are of the physical buttons
    var vks = lib.messages.button_vks;
    if (M.GetSystemMetrics(.SM_SWAPBUTTON) != 0) std.mem.swap(u8, &vks[0], &vks[1]);
    var down: u8 = 0;
    for (lib.members(Ui.MouseButton), vks) |b, vk| if (K.GetAsyncKeyState(vk) < 0) {
        down |= lib.bitOf(b);
    };
    // A null or blank cursor's hidden too, as some games hide it that way
    var info: M.CURSORINFO = .{ .cbSize = @sizeOf(M.CURSORINFO) };
    const visible = sys.ok(M.GetCursorInfo(&info)) and @backingInt(info.flags) & @backingInt(M.CURSORINFO_FLAGS.CURSOR_SHOWING) != 0 and !sys.isNull(info.hCursor) and !isBlank(info.hCursor);
    return .{ .at = .{ .x = p.x, .y = p.y }, .visible = visible, .buttons = @bitCast(down) };
}

/// The last cursors looked at, as looking is slow.
var last_blank: Atomic(usize) = .init(0);
var last_drawn: Atomic(usize) = .init(0);

fn isBlank(cursor: M.HCURSOR) bool {
    const value: usize = @bitCast(@backingInt(cursor));
    if (last_drawn.load(.monotonic) == value) return false;
    if (last_blank.load(.monotonic) == value) return true;
    const blank = window.isBlankCursor(cursor);
    (if (blank) &last_blank else &last_drawn).store(value, .monotonic);
    return blank;
}

/// A plugin's `Things`, as its `Wraith.Windows`.
pub const Api = opaque {
    fn things(x: *Api) *Things {
        return @ptrCast(@alignCast(x));
    }

    fn of(x: *Api) *Windows {
        return &x.things().display.windows;
    }

    pub fn create(x: *Api, shape: W.WindowShape) W.Window {
        const s = x.of();
        const w = make(s, x.things(), shape) catch |err| {
            if (err != error.Closing) log.warn("can't make {s}'s window: {t}", .{ x.things().id, err });
            return .none;
        };
        return .from(w);
    }

    fn make(s: *Windows, t: *Things, shape: W.WindowShape) !*Window {
        const w: *Window = try .create(s, t, shape, try s.started(), null);
        errdefer {
            w.close();
            w.thing.unref();
        }
        try t.add(&w.thing);
        return w;
    }

    pub fn monitors(x: *Api) skry.Slice(W.Monitor) {
        const a = Answers.fresh() catch return .empty;
        return .from(x.of().list(a) catch return .empty);
    }

    pub fn shown(x: *Api) skry.ConstSlice(W.ShownWindow) {
        const a = Answers.fresh() catch return .empty;
        return .from(x.of().shown(a) catch return .empty);
    }

    pub fn act(x: *Api, handle: usize, action: W.WindowAction) bool {
        return x.of().act(handle, action);
    }

    pub fn underCursor(x: *Api) usize {
        const i = x.of().input;
        const under = Windows.underCursor() orelse return 0;
        if (i.isOurs(under)) return valueOf(under);
        const game_window = i.gameWindow() orelse return 0;
        return if (under == game_window or window.isChild(game_window, under)) valueOf(game_window) else 0;
    }

    pub fn focused(x: *Api) usize {
        const i = x.of().input;
        const front = lib.Focus.foreground() orelse return 0;
        return if (i.isOurs(front) or front == i.gameWindow()) valueOf(front) else 0;
    }

    pub fn game(x: *Api) usize {
        return valueOf(x.of().input.gameWindow() orelse return 0);
    }

    pub fn mouse(_: *Api) W.MouseState {
        return mouseNow();
    }

    pub fn holdMouse(x: *Api) W.HeldMouse {
        const s = x.of();
        const a = Answers.fresh() catch return .none;
        const h = HeldMouse.create(s, x.things(), s.list(a) catch &.{}) catch |err| {
            if (err != error.Closing and err != error.Held) log.warn("can't hold the mouse for {s}: {t}", .{ x.things().id, err });
            return .none;
        };
        return .from(h);
    }

    pub fn clientRect(_: *Api, w: usize) math.Rect {
        return if (w == 0) .{} else window.screenRect(handleOf(w));
    }
};

test {
    _ = HeldMouse;
    _ = @import("tests.zig");
}
