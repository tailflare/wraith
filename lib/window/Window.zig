//! One of our windows, on a `Thread`. Set its state from any thread. Only creating and destroying wait. `Events` sees messages first.

const Window = @This();

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const root = @import("root.zig");
const Thread = @import("Thread.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const W = sys.Win32.UI.WindowsAndMessaging;
const Mouse = sys.Win32.UI.Input.KeyboardAndMouse;
const HiDpi = sys.Win32.UI.HiDpi;
const Handle = root.Handle;
const Message = root.Message;

pub const Shape = struct {
    /// The client area, in screen pixels.
    x: i32 = 0,
    y: i32 = 0,
    width: u32 = 1,
    height: u32 = 1,

    decorated: bool = false,

    /// The client area covers the whole window, and it's `clear`. Moved by `grips` and sized by its edges. Needs `decorated`.
    drawn_frame: bool = false,

    taskbar: bool = false,
    topmost: bool = false,

    /// Stays above this window of ours, and minimizes with it.
    owner: ?Handle = null,

    no_activate: bool = false,

    click_through: bool = false,

    /// See-through where nothing is drawn. Can't be changed later.
    clear: bool = false,

    fn styles(s: Shape) struct { W.WINDOW_STYLE, W.WINDOW_EX_STYLE } {
        const style: W.WINDOW_STYLE = if (s.decorated) W.WINDOW_STYLE.WS_OVERLAPPEDWINDOW else .{ .WS_POPUP = true };
        var ex: W.WINDOW_EX_STYLE = if (s.taskbar) .{ .WS_EX_APPWINDOW = true } else .{ .WS_EX_TOOLWINDOW = true };
        ex.WS_EX_TOPMOST = s.topmost;
        ex.WS_EX_NOREDIRECTIONBITMAP = s.clear;
        return .{ style, ex };
    }

    fn frame(s: Shape) F.RECT {
        const style, const ex = s.styles();
        var rect: F.RECT = .{ .left = s.x, .top = s.y, .right = s.x + @as(i32, @intCast(s.width)), .bottom = s.y + @as(i32, @intCast(s.height)) };
        if (!s.hasDrawnFrame()) _ = W.AdjustWindowRectEx(&rect, style, sys.of(false), ex);
        return rect;
    }

    fn sameStyle(a: Shape, b: Shape) bool {
        return a.decorated == b.decorated and a.drawn_frame == b.drawn_frame and a.taskbar == b.taskbar;
    }

    fn hasDrawnFrame(s: Shape) bool {
        return s.decorated and s.drawn_frame;
    }
};

/// By the player or Windows, since the last check.
pub const Changes = bitpack struct(u8) {
    moved: bool = false,
    resized: bool = false,

    /// The close button or Alt+F4. The window stays until it's destroyed.
    close: bool = false,

    _: u5 = 0,
};

pub const Events = struct {
    ctx: *anyopaque,

    /// Runs on the window's thread, before the message is handled. A result eats it and is what the proc returns.
    func: *const fn (ctx: *anyopaque, window: *Window, m: *const Message) ?isize,
};

const State = struct {
    shape: Shape = .{},
    visible: bool = false,
    activate: bool = false,
    alpha: f32 = 1,
};

allocator: std.mem.Allocator,
thread: *Thread,
events: Events,

/// Set on its thread, before `create` returns.
handle: Handle = undefined,

/// Guards `want`, `title`, `focusing`, `caret` and `grips`.
lock: os.sync.Mutex = .{},

want: State = .{},

title: ?[:0]const u16 = null,

focusing: bool = false,

/// Where to put the IME's windows next.
caret: ?root.Caret = null,

/// Parts of the client area that move the window, if its frame is drawn.
grips: std.ArrayList(math.Rect) = .empty,

queued: os.atomic.Value(bool) = .init(false),
changes: os.atomic.Value(u8) = .init(0),

// Used by the window's thread
have: State = .{},

/// We're moving it, so that isn't reported as a change.
applying: bool = false,

/// Waiting for `WM_MOUSELEAVE`.
tracked: bool = false,

/// Held while the mouse is captured.
buttons: Buttons = .{},

/// Windows wants its taskbar group removed before it's destroyed.
grouped: bool = false,

const Buttons = bitpack struct(u8) {
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    x1: bool = false,
    x2: bool = false,
    _: u3 = 0,
};

/// Starts hidden.
pub fn create(allocator: std.mem.Allocator, thread: *Thread, shape: Shape, events: Events) !*Window {
    const o = try allocator.create(Window);
    errdefer allocator.destroy(o);
    o.* = .{ .allocator = allocator, .thread = thread, .events = events, .want = .{ .shape = shape } };
    var made = false;
    const Make = struct {
        o: *Window,
        made: *bool,

        fn go(m: *@This()) void {
            m.made.* = m.o.make();
        }
    };
    var make_call: Make = .{ .o = o, .made = &made };
    try thread.run(&make_call, Make.go);
    if (!made) return error.CreateWindowFailed;
    return o;
}

/// Runs its queued tasks first. It's gone when this returns.
pub fn destroy(o: *Window) void {
    o.thread.run(o, unmake) catch {};
    o.grips.deinit(o.allocator);
    if (o.title) |t| o.allocator.free(t);
    o.allocator.destroy(o);
}

/// Like `root.setAppId`, until it's destroyed. Waits for its thread.
pub fn setAppId(o: *Window, id: []const u8) void {
    const Call = struct {
        o: *Window,
        id: []const u8,

        fn go(c: *@This()) void {
            root.setAppId(c.o.handle, c.id);
            c.o.grouped = true;
        }
    };
    var call: Call = .{ .o = o, .id = id };
    o.thread.run(&call, Call.go) catch {};
}

pub fn setShape(o: *Window, shape: Shape) void {
    o.update(struct {
        fn f(w: *State, s: Shape) void {
            w.shape = s;
        }
    }.f, .{shape});
}

/// The client area, in screen pixels.
pub fn setRect(o: *Window, r: math.Rect) void {
    o.update(struct {
        fn f(w: *State, to: math.Rect) void {
            w.shape.x = to.x;
            w.shape.y = to.y;
            w.shape.width = @max(to.width, 1);
            w.shape.height = @max(to.height, 1);
        }
    }.f, .{r});
}

pub fn setTitle(o: *Window, title: []const u8) void {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(o.allocator, title) catch return;
    const was = was: {
        o.lock.lock();
        defer o.lock.unlock();
        defer o.title = wide;
        break :was o.title;
    };
    if (was) |t| o.allocator.free(t);
    o.queueApply();
}

/// 0 is clear, 1 opaque.
pub fn setAlpha(o: *Window, alpha: f32) void {
    o.update(struct {
        fn f(w: *State, a: f32) void {
            w.alpha = std.math.clamp(a, 0, 1);
        }
    }.f, .{alpha});
}

pub fn show(o: *Window, activate: bool) void {
    o.update(struct {
        fn f(w: *State, a: bool) void {
            w.visible = true;
            w.activate = a;
        }
    }.f, .{activate});
}

pub fn hide(o: *Window) void {
    o.update(struct {
        fn f(w: *State) void {
            w.visible = false;
        }
    }.f, .{});
}

/// If Windows allows.
pub fn focus(o: *Window) void {
    {
        o.lock.lock();
        defer o.lock.unlock();
        o.focusing = true;
    }
    o.queueApply();
}

/// At a text caret in the client area. Doesn't wait.
pub fn placeCaret(o: *Window, caret: root.Caret) void {
    {
        o.lock.lock();
        defer o.lock.unlock();
        o.caret = caret;
    }
    o.queueApply();
}

pub fn takeChanges(o: *Window) Changes {
    return @bitCast(o.changes.swap(0, .acq_rel));
}

pub fn isFocused(o: *const Window) bool {
    return W.GetForegroundWindow() == o.handle;
}

pub fn isMinimized(o: *const Window) bool {
    return sys.ok(W.IsIconic(o.handle));
}

/// Doesn't wait.
pub fn minimize(o: *Window) void {
    o.thread.post(o, struct {
        fn go(w: *Window) void {
            _ = W.ShowWindow(w.handle, .SW_MINIMIZE);
        }
    }.go) catch {};
}

/// On its monitor. Doesn't wait.
pub fn setMaximized(o: *Window, on: bool) void {
    const Go = struct {
        fn up(w: *Window) void {
            _ = W.ShowWindow(w.handle, .SW_MAXIMIZE);
        }

        fn back(w: *Window) void {
            _ = W.ShowWindow(w.handle, .SW_RESTORE);
        }
    };
    (if (on) o.thread.post(o, Go.up) else o.thread.post(o, Go.back)) catch {};
}

pub fn isMaximized(o: *const Window) bool {
    return sys.ok(W.IsZoomed(o.handle));
}

/// Title bar buttons, for windows that draw their own. `events` sees the same messages as from Windows'.
pub const Button = enum { minimize, maximize, restore, close };

/// Doesn't wait.
pub fn press(o: *Window, button: Button) void {
    _ = root.post(o.handle, W.WM_SYSCOMMAND, switch (button) {
        .minimize => W.SC_MINIMIZE,
        .maximize => W.SC_MAXIMIZE,
        .restore => W.SC_RESTORE,
        .close => W.SC_CLOSE,
    }, 0);
}

/// In client coordinates. If out of memory, they don't change.
pub fn setGrips(o: *Window, grips: []const math.Rect) void {
    o.lock.lock();
    defer o.lock.unlock();
    o.grips.ensureTotalCapacity(o.allocator, grips.len) catch return;
    o.grips.clearRetainingCapacity();
    o.grips.appendSliceAssumeCapacity(grips);
}

fn update(o: *Window, comptime change: anytype, args: anytype) void {
    {
        o.lock.lock();
        defer o.lock.unlock();
        @call(.auto, change, .{&o.want} ++ args);
    }
    o.queueApply();
}

fn queueApply(o: *Window) void {
    if (o.queued.swap(true, .acq_rel)) return;
    o.thread.post(o, apply) catch o.queued.store(false, .release);
}

fn note(o: *Window, c: Changes) void {
    _ = o.changes.fetchOr(@bitCast(c), .acq_rel);
}

// On the window's thread

fn make(o: *Window) bool {
    var s = o.want.shape;
    s.clear = s.clear or s.hasDrawnFrame();
    const style, const ex = s.styles();
    const rect = s.frame();
    const hwnd = sys.opt(W.CreateWindowExW(ex, Thread.class_name, std.unicode.utf8ToUtf16LeStringLiteral(""), style, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, s.owner orelse sys.none(F.HWND), sys.none(W.HMENU), o.thread.instance, null)) orelse return false;
    _ = root.setLong(hwnd, .GWLP_USERDATA, @bitCast(@intFromPtr(o)));
    _ = root.setLong(hwnd, .GWLP_WNDPROC, @bitCast(@intFromPtr(&windowProc)));
    const icon = o.thread.icon;
    if (icon.big) |b| _ = root.send(hwnd, W.WM_SETICON, W.ICON_BIG, @backingInt(b));
    if (icon.small) |sm| _ = root.send(hwnd, W.WM_SETICON, W.ICON_SMALL, @backingInt(sm));
    o.handle = hwnd;
    o.have = .{ .shape = s };
    if (s.hasDrawnFrame()) {
        root.leaveFrame(hwnd);
        // Windows measured it before our proc was set
        _ = W.SetWindowPos(hwnd, sys.none(F.HWND), 0, 0, 0, 0, .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true, .SWP_NOZORDER = true, .SWP_NOACTIVATE = true, .SWP_DRAWFRAME = true });
    }
    return true;
}

fn unmake(o: *Window) void {
    if (Mouse.GetCapture() == o.handle) _ = Mouse.ReleaseCapture();
    if (o.grouped) root.setAppId(o.handle, null);
    // Restore its proc first, so nothing reaches `o` during this
    _ = root.setLong(o.handle, .GWLP_WNDPROC, @bitCast(@intFromPtr(o.thread.default_proc)));
    _ = root.setLong(o.handle, .GWLP_USERDATA, 0);
    _ = W.DestroyWindow(o.handle);
}

fn apply(o: *Window) void {
    o.queued.store(false, .release);
    const want, const title, const focus_now, const caret = take: {
        o.lock.lock();
        defer o.lock.unlock();
        defer o.title = null;
        defer o.focusing = false;
        defer o.caret = null;
        break :take .{ o.want, o.title, o.focusing, o.caret };
    };
    defer if (title) |t| o.allocator.free(t);
    const hwnd = o.handle;
    const have = &o.have;
    o.applying = true;
    defer o.applying = false;

    var ws = want.shape;
    ws.clear = have.shape.clear;
    if (ws.owner != have.shape.owner) _ = root.setLong(hwnd, .GWLP_HWNDPARENT, if (ws.owner) |p| @backingInt(p) else 0);
    const restyled = !ws.sameStyle(have.shape);
    if (restyled) {
        const style, var ex = ws.styles();
        ex.WS_EX_LAYERED = have.alpha < 1;
        _ = root.setLong(hwnd, .GWL_STYLE, @as(i32, @bitCast(style)));
        _ = root.setLong(hwnd, .GWL_EXSTYLE, @as(i32, @bitCast(ex)));
        if (ws.hasDrawnFrame()) root.leaveFrame(hwnd);
        // Windows measures the client area from the current frame
        have.shape.decorated = ws.decorated;
        have.shape.drawn_frame = ws.drawn_frame;
    }
    const topmost_changed = ws.topmost != have.shape.topmost;
    const moved = ws.x != have.shape.x or ws.y != have.shape.y;
    const resized = ws.width != have.shape.width or ws.height != have.shape.height;
    if (restyled or moved or resized or topmost_changed) {
        const rect = ws.frame();
        var flags: W.SET_WINDOW_POS_FLAGS = .{ .SWP_NOACTIVATE = true, .SWP_NOZORDER = !topmost_changed };
        if (restyled) flags = flags.with(W.SET_WINDOW_POS_FLAGS.SWP_FRAMECHANGED);
        // Clear it first, like `toTop`
        if (topmost_changed and ws.topmost) _ = W.SetWindowPos(hwnd, W.HWND_NOTOPMOST, 0, 0, 0, 0, .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true, .SWP_NOACTIVATE = true });
        const after = if (!topmost_changed) sys.none(F.HWND) else if (ws.topmost) W.HWND_TOPMOST else W.HWND_NOTOPMOST;
        _ = W.SetWindowPos(hwnd, after, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, flags);
    }
    have.shape = ws;
    if (title) |t| _ = W.SetWindowTextW(hwnd, t);
    if (want.alpha != have.alpha) {
        makeClear(hwnd, want.alpha);
        have.alpha = want.alpha;
    }
    if (want.visible and !have.visible) {
        // `SW_SHOWNA` would put it behind the active window, even if raised
        const still: W.SET_WINDOW_POS_FLAGS = .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true, .SWP_NOZORDER = true, .SWP_NOACTIVATE = true, .SWP_SHOWWINDOW = true };
        if (want.activate) _ = W.ShowWindow(hwnd, .SW_SHOW) else _ = W.SetWindowPos(hwnd, sys.none(F.HWND), 0, 0, 0, 0, still);
        have.visible = true;
    }
    if (!want.visible and have.visible) {
        _ = W.ShowWindow(hwnd, .SW_HIDE);
        have.visible = false;
    }
    if (focus_now) {
        if (sys.ok(W.IsIconic(hwnd))) _ = W.ShowWindow(hwnd, .SW_RESTORE);
        _ = W.BringWindowToTop(hwnd);
        _ = W.SetForegroundWindow(hwnd);
    }
    if (caret) |c| root.placeIme(hwnd, c);
}

/// Later changes don't move it back from where the player or Windows put it.
fn put(o: *Window, c: Changes) void {
    if (!o.isMinimized()) {
        const r = root.screenRect(o.handle);
        o.lock.lock();
        defer o.lock.unlock();
        for ([_]*Shape{ &o.want.shape, &o.have.shape }) |s| {
            s.x = r.x;
            s.y = r.y;
            s.width = r.width;
            s.height = r.height;
        }
    }
    o.note(c);
}

fn makeClear(hwnd: Handle, alpha: f32) void {
    var ex: W.WINDOW_EX_STYLE = @bitCast(W.GetWindowLongW(hwnd, .GWL_EXSTYLE));
    ex.WS_EX_LAYERED = alpha < 1;
    _ = W.SetWindowLongW(hwnd, .GWL_EXSTYLE, @bitCast(ex));
    if (alpha < 1) _ = W.SetLayeredWindowAttributes(hwnd, sys.none(F.COLORREF), @intFromFloat(255 * alpha), .{ .LWA_ALPHA = true });
}

fn windowProc(hwnd: F.HWND, msg: u32, w: F.WPARAM, l: F.LPARAM) callconv(.winapi) F.LRESULT {
    const data: usize = @bitCast(root.getLong(hwnd, .GWLP_USERDATA));
    if (data == 0) return W.DefWindowProcW(hwnd, msg, w, l);
    const o: *Window = @ptrFromInt(data);
    switch (msg) {
        W.WM_CLOSE => {
            o.note(.{ .close = true });
            return @fromBackingInt(0);
        },
        // Alt alone or F10 would wait for a menu that isn't there
        W.WM_SYSCOMMAND => if (@backingInt(w) & 0xFFF0 == W.SC_KEYMENU) return @fromBackingInt(0),
        W.WM_MOVE => if (!o.applying) o.put(.{ .moved = true }),
        W.WM_SIZE => if (!o.applying) o.put(.{ .resized = true }),
        // Another monitor's scale, so use the size Windows suggests
        W.WM_DPICHANGED => {
            const r: *const F.RECT = @ptrFromInt(@as(usize, @bitCast(@backingInt(l))));
            _ = W.SetWindowPos(hwnd, sys.none(F.HWND), r.left, r.top, r.right - r.left, r.bottom - r.top, .{ .SWP_NOZORDER = true, .SWP_NOACTIVATE = true });
            return @fromBackingInt(0);
        },
        W.WM_MOUSEACTIVATE => if (o.have.shape.no_activate) return @fromBackingInt(W.MA_NOACTIVATE),
        W.WM_NCHITTEST => {
            if (o.have.shape.click_through) return @fromBackingInt(W.HTTRANSPARENT);
            if (o.have.shape.hasDrawnFrame()) return @fromBackingInt(@intCast(o.hit(l)));
        },
        W.WM_NCCALCSIZE => if (o.have.shape.hasDrawnFrame()) {
            // Both forms of `l` start with a `RECT`. A maximized window's border is off the screen
            const r: *F.RECT = @ptrFromInt(@as(usize, @bitCast(@backingInt(l))));
            const by = if (o.isMaximized()) o.border() else 0;
            r.* = .{ .left = r.left + by, .top = r.top + by, .right = r.right - by, .bottom = r.bottom - by };
            return @fromBackingInt(0);
        },
        W.WM_NCPAINT => if (o.have.shape.hasDrawnFrame()) return @fromBackingInt(0),
        W.WM_MOUSEMOVE => if (!o.tracked) {
            var track: Mouse.TRACKMOUSEEVENT = .{ .cbSize = @sizeOf(Mouse.TRACKMOUSEEVENT), .dwFlags = .{ .TME_LEAVE = true }, .hwndTrack = hwnd };
            o.tracked = sys.ok(Mouse.TrackMouseEvent(&track));
        },
        sys.Win32.UI.Controls.WM_MOUSELEAVE => o.tracked = false,
        else => {},
    }
    o.capture(msg, @backingInt(w));
    const m: Message = .{ .window = hwnd, .msg = msg, .wparam = @backingInt(w), .lparam = @backingInt(l) };
    if (o.events.func(o.events.ctx, o, &m)) |result| return @fromBackingInt(result);
    return W.DefWindowProcW(hwnd, msg, w, l);
}

/// How much is off the screen on each side while maximized.
fn border(o: *const Window) i32 {
    const dpi = HiDpi.GetDpiForWindow(o.handle);
    return HiDpi.GetSystemMetricsForDpi(.SM_CYSIZEFRAME, dpi) + HiDpi.GetSystemMetricsForDpi(.SM_CXPADDEDBORDER, dpi);
}

/// The part of a drawn frame at a screen position.
fn hit(o: *Window, l: F.LPARAM) u32 {
    const at = @backingInt(l);
    const r = root.screenRect(o.handle);
    const x = @as(i16, @truncate(at)) - r.x;
    const y = @as(i16, @truncate(at >> 16)) - r.y;
    if (!o.isMaximized()) if (edgeAt(x, y, @intCast(r.width), @intCast(r.height), root.dpiScale(o.handle))) |edge| return edge;
    o.lock.lock();
    defer o.lock.unlock();
    for (o.grips.items) |g| {
        if (x >= g.x and y >= g.y and x < g.x + @as(i32, @intCast(g.width)) and y < g.y + @as(i32, @intCast(g.height))) return W.HTCAPTION;
    }
    return W.HTCLIENT;
}

/// At 100% scale: the border, the corners, and the cut off bottom right corner.
const reach = 5;
const corner = 14;
pub const cut = 30;

/// Null in the middle.
fn edgeAt(x: i32, y: i32, w: i32, h: i32, scale: f32) ?u32 {
    const near: i32 = @intFromFloat(@round(reach * scale));
    const turn: i32 = @intFromFloat(@round(corner * scale));
    if (w - x + h - y <= @as(i32, @intFromFloat(@round(cut * scale)))) return W.HTBOTTOMRIGHT;
    const left = x < near or (x < turn and (y < near or y >= h - near));
    const right = x >= w - near or (x >= w - turn and (y < near or y >= h - near));
    const top = y < near or (y < turn and (x < near or x >= w - near));
    const bottom = y >= h - near or (y >= h - turn and (x < near or x >= w - near));
    if (top) return if (left) W.HTTOPLEFT else if (right) W.HTTOPRIGHT else W.HTTOP;
    if (bottom) return if (left) W.HTBOTTOMLEFT else if (right) W.HTBOTTOMRIGHT else W.HTBOTTOM;
    return if (left) W.HTLEFT else if (right) W.HTRIGHT else null;
}

/// While a button is held, so a drag that leaves the window still ends here.
fn capture(o: *Window, msg: u32, w: usize) void {
    const was = o.buttons;
    const b = &o.buttons;
    const second = (w >> 16) & 0xFFFF == 2;
    switch (msg) {
        W.WM_LBUTTONDOWN, W.WM_LBUTTONDBLCLK => b.left = true,
        W.WM_LBUTTONUP => b.left = false,
        W.WM_RBUTTONDOWN, W.WM_RBUTTONDBLCLK => b.right = true,
        W.WM_RBUTTONUP => b.right = false,
        W.WM_MBUTTONDOWN, W.WM_MBUTTONDBLCLK => b.middle = true,
        W.WM_MBUTTONUP => b.middle = false,
        W.WM_XBUTTONDOWN, W.WM_XBUTTONDBLCLK => if (second) {
            b.x2 = true;
        } else {
            b.x1 = true;
        },
        W.WM_XBUTTONUP => if (second) {
            b.x2 = false;
        } else {
            b.x1 = false;
        },
        else => return,
    }
    const none: Buttons = .{};
    if (was == none and b.* != none and sys.isNull(Mouse.GetCapture())) _ = Mouse.SetCapture(o.handle);
    if (was != none and b.* == none and Mouse.GetCapture() == o.handle) _ = Mouse.ReleaseCapture();
}

const tests = struct {
    const Ime = sys.Win32.UI.Input.Ime;

    const testing = std.testing;

    const Heard = struct {
        moves: u32 = 0,

        fn on(ctx: *anyopaque, _: *Window, m: *const Message) ?isize {
            const h: *Heard = @ptrCast(@alignCast(ctx));
            if (m.msg == W.WM_MOUSEMOVE) h.moves += 1;
            return null;
        }
    };

    test "made where asked, changed on its thread, and told what the player did" {
        const t = try Thread.start(testing.allocator, .{});
        defer t.stop();
        var heard: Heard = .{};
        const o = try create(testing.allocator, t, .{ .x = 100, .y = 120, .width = 200, .height = 150 }, .{ .ctx = &heard, .func = Heard.on });
        defer o.destroy();
        try testing.expectEqual(t.id, root.threadOf(o.handle));
        try testing.expectEqual(math.Rect{ .x = 100, .y = 120, .width = 200, .height = 150 }, root.screenRect(o.handle));

        o.setShape(.{ .x = 50, .y = 60, .width = 300, .height = 100, .decorated = true });
        @setEvalBranchQuota(10_000);
        const long = "Panel" ++ @as([400]u8, @splat('!'));
        o.setTitle(long);
        try t.run(o, struct {
            fn f(_: *Window) void {}
        }.f);
        try testing.expectEqual(math.Rect{ .x = 50, .y = 60, .width = 300, .height = 100 }, root.screenRect(o.handle));
        var title: [512]u16 = undefined;
        const n = W.GetWindowTextW(o.handle, &title[0], title.len);
        try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(long), title[0..@intCast(n)]);

        // Our own moves aren't reported, but Windows' are
        try testing.expectEqual(Changes{}, o.takeChanges());
        _ = W.SetWindowPos(o.handle, sys.none(F.HWND), 10, 10, 0, 0, .{ .SWP_NOSIZE = true, .SWP_NOZORDER = true, .SWP_NOACTIVATE = true });
        try testing.expect(o.takeChanges().moved);
        _ = root.send(o.handle, W.WM_CLOSE, 0, 0);
        try testing.expect(o.takeChanges().close);
        _ = root.send(o.handle, W.WM_MOUSEMOVE, 0, 0);
        try testing.expectEqual(1, heard.moves);
        try testing.expect(sys.ok(W.IsWindow(o.handle)));

        // Done on the window's thread
        o.placeCaret(.{ .at = .{ .x = 12, .y = 34 }, .line_height = 16 });
        const Read = struct {
            o: *Window,
            form: ?Ime.COMPOSITIONFORM = null,

            fn go(r: *@This()) void {
                const context = sys.opt(Ime.ImmGetContext(r.o.handle)) orelse return;
                defer _ = Ime.ImmReleaseContext(r.o.handle, context);
                var form: Ime.COMPOSITIONFORM = .{};
                if (sys.ok(Ime.ImmGetCompositionWindow(context, &form))) r.form = form;
            }
        };
        var read: Read = .{ .o = o };
        try t.run(&read, Read.go);
        // Null when IMM is off
        if (read.form) |form| {
            try testing.expectEqual(12, form.ptCurrentPos.x);
            try testing.expectEqual(34, form.ptCurrentPos.y);
        }
    }

    test "it keeps the mouse while a button's held, and is above its owner" {
        const t = try Thread.start(testing.allocator, .{});
        defer t.stop();
        var heard: Heard = .{};
        const events: Events = .{ .ctx = &heard, .func = Heard.on };
        const under = try create(testing.allocator, t, .{ .width = 50, .height = 50 }, events);
        defer under.destroy();
        const o = try create(testing.allocator, t, .{ .width = 50, .height = 50, .no_activate = true, .click_through = true }, events);
        defer o.destroy();
        const Held = struct {
            o: *Window,
            msg: u32,
            has: bool = false,

            fn go(h: *@This()) void {
                _ = root.send(h.o.handle, h.msg, 0, 0);
                h.has = Mouse.GetCapture() == h.o.handle;
            }
        };
        for ([_]struct { u32, bool }{ .{ W.WM_LBUTTONDOWN, true }, .{ W.WM_RBUTTONDOWN, true }, .{ W.WM_LBUTTONUP, true }, .{ W.WM_RBUTTONUP, false } }) |c| {
            var held: Held = .{ .o = o, .msg = c[0] };
            try t.run(&held, Held.go);
            try testing.expectEqual(c[1], held.has);
        }
        try testing.expectEqual(W.HTTRANSPARENT, root.send(o.handle, W.WM_NCHITTEST, 0, 0));
        try testing.expectEqual(@as(isize, W.MA_NOACTIVATE), root.send(o.handle, W.WM_MOUSEACTIVATE, 0, 0));

        o.setShape(.{ .width = 50, .height = 50, .owner = under.handle });
        o.setAlpha(0.5);
        try t.run(o, struct {
            fn f(_: *Window) void {}
        }.f);
        try testing.expectEqual(under.handle, W.GetWindow(o.handle, .GW_OWNER));
        try testing.expect(@as(W.WINDOW_EX_STYLE, @bitCast(W.GetWindowLongW(o.handle, .GWL_EXSTYLE))).WS_EX_LAYERED);
    }

    test "one whose frame is drawn is all client area, moved by its grips and sized by its edges" {
        const t = try Thread.start(testing.allocator, .{});
        defer t.stop();
        var heard: Heard = .{};
        const at: math.Rect = .{ .x = 100, .y = 120, .width = 400, .height = 300 };
        const o = try create(testing.allocator, t, .{ .x = at.x, .y = at.y, .width = at.width, .height = at.height, .decorated = true, .drawn_frame = true }, .{ .ctx = &heard, .func = Heard.on });
        defer o.destroy();
        try testing.expect(root.isClear(o.handle));
        try testing.expectEqual(at, root.screenRect(o.handle));
        var whole: F.RECT = .{};
        _ = W.GetWindowRect(o.handle, &whole);
        try testing.expectEqual(F.RECT{ .left = 100, .top = 120, .right = 500, .bottom = 420 }, whole);
        o.setGrips(&.{.{ .x = 50, .y = 0, .width = 100, .height = 30 }});
        for ([_]struct { i32, i32, u32 }{ .{ 60, 20, W.HTCAPTION }, .{ 30, 20, W.HTCLIENT }, .{ 60, 40, W.HTCLIENT }, .{ 60, 0, W.HTTOP }, .{ 0, 100, W.HTLEFT } }) |h| {
            const place = (@as(isize, at.y + h[1]) << 16) | @as(isize, at.x + h[0]);
            try testing.expectEqual(@as(isize, @intCast(h[2])), root.send(o.handle, W.WM_NCHITTEST, 0, place));
        }
        o.press(.close);
        for (0..400) |_| {
            if (o.takeChanges().close) break;
            os.thread.sleepMs(5);
        } else return error.TestUnexpectedResult;
    }

    test edgeAt {
        for ([_]struct { i32, i32, ?u32 }{
            .{ 0, 0, W.HTTOPLEFT },        .{ 10, 2, W.HTTOPLEFT },       .{ 2, 10, W.HTTOPLEFT }, .{ 50, 4, W.HTTOP },     .{ 50, 5, null },
            .{ 199, 0, W.HTTOPRIGHT },     .{ 199, 50, W.HTRIGHT },       .{ 0, 50, W.HTLEFT },    .{ 50, 99, W.HTBOTTOM }, .{ 0, 99, W.HTBOTTOMLEFT },
            .{ 199, 99, W.HTBOTTOMRIGHT }, .{ 185, 85, W.HTBOTTOMRIGHT }, .{ 184, 85, null },
        }) |x| try testing.expectEqual(x[2], edgeAt(x[0], x[1], 200, 100, 1));
        try testing.expectEqual(W.HTTOP, edgeAt(50, 9, 200, 100, 2).?);
    }

    test "its windows show the thread's icon" {
        const shared = W.LoadIconW(sys.none(F.HINSTANCE), @ptrFromInt(@as(usize, @intCast(W.IDI_APPLICATION))));
        if (sys.isNull(shared)) return error.SkipZigTest;
        const t = try Thread.start(testing.allocator, .{ .icon = .{ .big = W.CopyIcon(shared), .small = W.CopyIcon(shared) } });
        defer t.stop();
        var heard: Heard = .{};
        const o = try create(testing.allocator, t, .{ .width = 50, .height = 50, .decorated = true }, .{ .ctx = &heard, .func = Heard.on });
        defer o.destroy();
        try testing.expectEqual(@backingInt(t.icon.big.?), root.send(o.handle, W.WM_GETICON, W.ICON_BIG, 0));
        try testing.expectEqual(@backingInt(t.icon.small.?), root.send(o.handle, W.WM_GETICON, W.ICON_SMALL, 0));
    }
};

test {
    _ = tests;
}
