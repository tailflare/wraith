//! The game thinks it's active while our windows are, and ours stay in front. Each tick moves a step closer.

const Focus = @This();

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const hook = @import("host_hook");
const window = @import("lib_window");
const input = @import("root.zig");
const Input = @import("Input.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const M = sys.Win32.UI.WindowsAndMessaging;
const Native = sys.Win32.System.Native;
const Atomic = os.atomic.Value;
const Method = hook.Method;
const Handle = window.Handle;
const log = std.log.scoped(.input);

const inactive = M.WA_INACTIVE;
const active = M.WA_ACTIVE;

/// On the game's window while raising or a focus change is pending.
const timer_id: usize = 0x5752_4146;

const timer_ms = 100;

/// How long a loss waits for an observers' frame, which may not come while minimized.
const hold_ms = 300;

const Where = enum { game, ours, other };

const Seen = union(enum) {
    /// While Windows switches. The last events decide.
    unknown,

    game,
    ours: Handle,
    other: Handle,
};

const Trust = enum { all, ours_only };

/// Our windows, in order.
const Handles = struct {
    list: std.ArrayList(Handle) = .empty,

    fn slice(h: *const Handles) []const Handle {
        return h.list.items;
    }

    fn has(h: *const Handles, w: Handle) bool {
        return std.mem.findScalar(Handle, h.slice(), w) != null;
    }

    fn remove(h: *Handles, w: Handle) void {
        _ = h.list.orderedRemove(std.mem.findScalar(Handle, h.slice(), w) orelse return);
    }

    /// Adds `w` at the end, or moves it there.
    fn put(h: *Handles, a: std.mem.Allocator, w: Handle) void {
        h.remove(w);
        h.list.append(a, w) catch log.warn("out of memory to keep a window in front", .{});
    }

    fn clear(h: *Handles) void {
        h.list.clearRetainingCapacity();
    }

    fn settle(h: *Handles) void {
        var i = h.list.items.len;
        while (i > 0) {
            i -= 1;
            if (!sys.ok(M.IsWindow(h.list.items[i]))) _ = h.list.orderedRemove(i);
        }
    }
};

allocator: std.mem.Allocator,
in: *Input,

/// What the game was told. Changed on its window's thread.
game_active: Atomic(bool) = .init(true),

/// Observers had a frame since hearing of the loss.
heard: Atomic(bool) = .init(false),

/// A step is posted to the window thread.
posted: Atomic(bool) = .init(false),

/// Window thread.
timing: Atomic(bool) = .init(false),

lock: os.sync.Mutex = .{},

where: Where = .game,

/// Ours that should have the focus. Under `lock`.
expected: ?Handle = null,

/// Our windows used since the game or another program had the focus, latest last. Under `lock`.
front: Handles = .{},

/// Windows that stay over the game, so not tools. Same order. Under `lock`.
over: Handles = .{},

/// Ours brought in front of the game. Under `lock`.
raised: Handles = .{},

/// Another program took it from the game, not from ours. Under `lock`.
from_game: bool = false,

/// Our lowest window behind another program. The game goes behind it. Under `lock`.
lowest: ?Handle = null,

/// The thread last activated, named in the game's loss. Under `lock`.
lost_to: u32 = 0,

/// Deactivations held back until `WM_ACTIVATEAPP` says who's next. Window thread.
held: struct { nc: bool = false, activate: bool = false } = .{},

/// For a `WM_KILLFOCUS` that names no window. Window thread.
to_ours: bool = false,

/// Deactivations hidden as ours took over, sent with the game's real loss. Window thread.
hidden: struct { nc: bool = false, activate: bool = false, kill_focus: bool = false } = .{},

/// When observers heard of the loss. The game hears after their frame. Window thread.
announced: ?u64 = null,

/// The thread faking focus messages. See `giving`.
giving_thread: Atomic(u32) = .init(0),

const GetWindow = Method(getWindow);
const SetWindowPos = Method(setWindowPos);
const SetWindow = Method(setWindow);
const SetCapture = Method(setCapture);
const DefProc = Method(defWindowProc);

pub fn create(allocator: std.mem.Allocator, to: *Input) !*Focus {
    const user32 = os.module.findBase("user32.dll") orelse return error.User32NotLoaded;
    const self = try allocator.create(Focus);
    self.* = .{ .allocator = allocator, .in = to };
    self.add(GetWindow, user32, "GetForegroundWindow");
    self.add(GetWindow, user32, "GetActiveWindow");
    self.add(GetWindow, user32, "GetFocus");
    // WM_ACTIVATE sets the focus in the kernel, past the hooks below
    self.add(DefProc, user32, "DefWindowProcW");
    self.add(DefProc, user32, "DefWindowProcA");
    // `win32u` is new in Windows 10
    if (os.module.findBase("win32u.dll")) |win32u| {
        self.add(SetWindowPos, win32u, "NtUserSetWindowPos");
        self.add(SetWindow, win32u, "NtUserSetActiveWindow");
        self.add(SetWindow, win32u, "NtUserSetFocus");
        self.add(SetCapture, win32u, "NtUserSetCapture");
    } else {
        self.add(SetWindowPos, user32, "SetWindowPos");
        self.add(SetWindow, user32, "SetActiveWindow");
        self.add(SetWindow, user32, "SetFocus");
        self.add(SetCapture, user32, "SetCapture");
    }
    return self;
}

fn add(self: *Focus, comptime Of: type, base: usize, comptime name: []const u8) void {
    const at = os.module.findExport(base, name) orelse return;
    _ = Of.add(self, at, input.hooking) catch |err| log.warn("can't keep {s} on the game: {t}", .{ name, err });
}

/// Waits for running calls. False if one never finished, and nothing is freed.
pub fn destroy(self: *Focus) bool {
    var clear = true;
    inline for (.{ GetWindow, SetWindowPos, SetWindow, SetCapture, DefProc }) |Of| {
        if (!Of.remove()) clear = false;
    }
    if (clear) {
        for ([_]*Handles{ &self.front, &self.over, &self.raised }) |h| h.list.deinit(self.allocator);
        self.allocator.destroy(self);
    }
    return clear;
}

/// `w` gets the focus. Any thread.
pub fn ourWindowActivated(self: *Focus, w: Handle, clicked: bool) void {
    if (!self.isOurs(w)) return;
    const is_games = is_games: {
        self.lock.lock();
        defer self.lock.unlock();
        // When another program closes, Windows picks the next window down, which is ours
        if (self.from_game and !clicked and !self.isTool(w)) break :is_games true;
        self.from_game = false;
        self.focusOn(w);
        break :is_games false;
    };
    if (is_games) return activate(self.in.gameWindow() orelse return);
    // It's activated before it becomes the foreground window
    self.step(null, .ours_only);
}

/// `w` goes in front unless another program is active. Any thread.
pub fn ourWindowShown(self: *Focus, w: Handle) void {
    if (!self.isOurs(w)) return;
    {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.where != .other) self.front.put(self.allocator, w);
        if (!self.isTool(w)) self.over.put(self.allocator, w);
    }
    self.tick();
}

/// The focus goes to our previous window, its owner, its tool's `main` or the game. Any thread.
pub fn ourWindowClosing(self: *Focus, w: Handle, main: ?Handle) void {
    if (foreground() != w) return;
    const before: ?Handle = before: {
        self.lock.lock();
        defer self.lock.unlock();
        self.front.remove(w);
        var i = self.front.slice().len;
        while (i > 0) {
            i -= 1;
            const x = self.front.slice()[i];
            if (isShown(x)) break :before x;
        }
        break :before null;
    };
    const next = before orelse sys.opt(M.GetWindow(w, .GW_OWNER)) orelse over: {
        const m = main orelse break :over null;
        break :over if (isShown(m)) m else null;
    } orelse self.in.gameWindow() orelse return;
    activate(next);
}

fn activate(w: Handle) void {
    if (builtin.is_test) {
        foreground_for_tests = w;
        return;
    }
    _ = M.SetForegroundWindow(w);
}

fn isShown(w: Handle) bool {
    return sys.ok(M.IsWindow(w)) and sys.ok(M.IsWindowVisible(w)) and !sys.ok(M.IsIconic(w));
}

/// Ours lost activation to `thread`'s window. Any thread.
pub fn ourWindowsDeactivated(self: *Focus, thread: u32) void {
    if (thread == 0 or !self.isOurThread(thread)) {
        const game_thread = if (self.in.gameWindow()) |g| window.threadOf(g) else 0;
        self.lock.lock();
        defer self.lock.unlock();
        self.moveTo(if (thread != 0 and thread == game_thread) .game else .other);
        self.lost_to = thread;
    }
    self.tick();
}

/// Observers had a frame since hearing of the loss. Any thread.
pub fn letGo(self: *Focus) void {
    self.heard.store(true, .release);
    self.tick();
}

/// A step toward the wanted state, each frame, on events and by the timer. Any thread.
pub fn tick(self: *Focus) void {
    self.step(null, .all);
}

pub fn leave(self: *Focus, a: *Input.Attached) void {
    if (self.timing.swap(false, .acq_rel)) _ = M.KillTimer(a.handle, timer_id);
}

/// Runs a step posted from another thread.
pub fn onTask(self: *Focus, a: *Input.Attached) void {
    self.posted.store(false, .release);
    self.step(a, .all);
}

/// Fixes the window order, then updates the game on its window's thread.
fn step(self: *Focus, on: ?*Input.Attached, trust: Trust) void {
    const game = self.in.gameWindow() orelse return;
    const seen = self.see(game);
    var front: Front = .{};
    defer front.deinit(self.allocator);
    var loose = false;
    var want_active = true;
    var in_front = false;
    var thread: u32 = 0;
    {
        self.lock.lock();
        defer self.lock.unlock();
        switch (seen) {
            .unknown => {},
            .ours => |w| self.focusOn(w),
            .game => if (trust == .all) self.moveTo(.game),
            .other => |w| if (trust == .all) {
                self.moveTo(.other);
                self.lost_to = window.threadOf(w);
            },
        }
        front = self.frontStep(game, seen);
        loose = self.expected != null;
        want_active = self.where != .other;
        in_front = self.raised.slice().len != 0;
        thread = self.lost_to;
    }
    self.in.setOursFocused(loose);
    front.apply(game);
    const a = on orelse {
        if (want_active != self.game_active.load(.acquire) or (in_front and !self.timing.load(.acquire))) self.post();
        return;
    };
    const acted = self.gameStep(a, want_active, thread);
    // While raised or losing, even without frames or events
    const timer = in_front or self.announced != null;
    if (timer != self.timing.load(.acquire)) {
        self.timing.store(timer, .release);
        if (timer) _ = M.SetTimer(a.handle, timer_id, timer_ms, null) else _ = M.KillTimer(a.handle, timer_id);
    }
    // The game may have raised itself as it woke
    if (acted) self.step(a, trust);
}

fn post(self: *Focus) void {
    if (self.posted.swap(true, .acq_rel)) return;
    if (!self.in.post(.focus)) self.posted.store(false, .release);
}

/// Ours don't stay in front if another program has the activation. Under `lock`.
fn moveTo(self: *Focus, to: Where) void {
    if (to == .other or (to == .game and self.where == .ours)) self.front.clear();
    if (to != .ours) self.expected = null;
    if (to == .game) self.from_game = false else if (to == .other and self.where != .other) self.from_game = self.where == .game;
    if (to != .other) self.lowest = null;
    self.where = to;
}

/// Puts `w` on top if the focus is new. Under `lock`.
fn focusOn(self: *Focus, w: Handle) void {
    self.moveTo(.ours);
    const got = self.expected != w;
    self.expected = w;
    if (got or !self.front.has(w)) self.front.put(self.allocator, w);
    if (!self.isTool(w) and (got or !self.over.has(w))) self.over.put(self.allocator, w);
}

/// Window order changes, applied outside `lock`.
const Front = struct {
    /// Windows that only stay above the game.
    over: Handles = .{},

    raise: Handles = .{},

    /// One of `raise` is active, so they go over every program.
    active: bool = false,

    lower: Handles = .{},

    /// The window that took over, which lowered ones go behind.
    behind: ?Handle = null,

    fn apply(f: *const Front, game: Handle) void {
        // The first ends up lowest
        for (f.lower.slice()) |w| window.leaveFront(w, f.behind);
        window.bringOver(f.over.slice(), game);
        if (!f.active) return window.bringOver(f.raise.slice(), game);
        for (f.raise.slice()) |w| window.bringToFront(w, game);
    }

    fn deinit(f: *Front, a: std.mem.Allocator) void {
        for ([_]*Handles{ &f.over, &f.raise, &f.lower }) |h| h.list.deinit(a);
    }
};

/// Keeps ours over the game, even if it's topmost, and lowers others. Under `lock`.
fn frontStep(self: *Focus, game: Handle, seen: Seen) Front {
    const a = self.allocator;
    var f: Front = .{ .active = self.where == .ours, .behind = if (seen == .other) seen.other else null };
    for ([_]*Handles{ &self.front, &self.over, &self.raised }) |h| h.settle();
    // None while another program is active
    const over = if (self.where == .other) &.{} else self.over.slice();
    var i: usize = 0;
    while (i < self.raised.slice().len) {
        const w = self.raised.slice()[i];
        if (self.front.has(w) or std.mem.findScalar(Handle, over, w) != null) {
            i += 1;
            continue;
        }
        self.raised.remove(w);
        f.lower.put(a, w);
    }
    if (seen == .other and f.lower.slice().len > 0) self.lowest = f.lower.slice()[0];
    if (self.areRaised(over, game) and self.areRaised(self.front.slice(), game)) return f;
    // All in order, so the focused window stays on top
    for (over) |w| if (!self.front.has(w)) {
        f.over.put(a, w);
        self.raised.put(a, w);
    }
    for (self.front.slice()) |w| {
        f.raise.put(a, w);
        self.raised.put(a, w);
    }
    return f;
}

fn areRaised(self: *const Focus, all: []const Handle, game: Handle) bool {
    return for (all) |w| {
        if (!self.raised.has(w) or !window.isAbove(w, game)) break false;
    } else true;
}

/// The game is active while it or ours is. Observers hear of a loss first. Returns whether the game was told.
fn gameStep(self: *Focus, a: *Input.Attached, want_active: bool, thread: u32) bool {
    const told = self.game_active.load(.acquire);
    if (want_active) {
        self.announced = null;
        if (told) return false;
        self.wake(a);
        return true;
    }
    if (!told) return false;
    // Their real releases go to the other program
    if (self.announced == null) self.in.router.letGoAll();
    if (self.in.listener.losing) |losing| {
        const since = self.announced orelse {
            self.announced = os.time.ticks();
            self.heard.store(false, .release);
            losing(self.in.listener.ctx);
            return false;
        };
        if (!self.heard.load(.acquire) and os.time.ticks() -% since < hold_ms) return false;
    }
    self.lose(a, thread);
    return true;
}

/// From the real window. The game's other windows count as the game.
fn see(self: *const Focus, game: Handle) Seen {
    const fg = foreground() orelse return .unknown;
    if (fg == game) return .game;
    if (self.isOurs(fg)) return .{ .ours = fg };
    if (window.threadOf(fg) == window.threadOf(game)) return .game;
    return .{ .other = fg };
}

fn isOurs(self: *const Focus, w: ?Handle) bool {
    const l = self.in.listener;
    return l.isOurs.?(l.ctx, w orelse return false);
}

/// A tool goes behind the game when that's clicked.
fn isTool(self: *const Focus, w: Handle) bool {
    const l = self.in.listener;
    return (l.isTool orelse return false)(l.ctx, w);
}

/// Tests can't set the real one.
var foreground_for_tests: ?Handle = null;

/// The real one, not what the hook tells the game.
pub fn foreground() ?Handle {
    if (builtin.is_test) return foreground_for_tests;
    input.bypass.begin();
    defer input.bypass.end();
    return sys.opt(M.GetForegroundWindow());
}

/// Sees messages before input does. Deactivations wait for `step`. A result hides the message.
pub fn onMessage(self: *Focus, a: *Input.Attached, m: *const window.Message) ?isize {
    // Sent while we fake focus messages
    if (self.giving()) return null;
    switch (m.msg) {
        M.WM_ACTIVATEAPP => {
            if (m.wparam != 0) {
                self.held = .{};
                self.hidden = .{};
                self.game_active.store(true, .release);
                self.activated(.game, null);
                self.step(a, .all);
                return null;
            }
            // The thread being activated, set even with no foreground window
            const thread: u32 = @truncate(@as(usize, @bitCast(m.lparam)));
            const fg = foreground();
            if (fg != null and fg == self.in.gameWindow()) return 0;
            self.to_ours = if (fg) |w| self.isOurs(w) else self.isOurThread(thread);
            if (self.to_ours) {
                self.hidden.nc = self.hidden.nc or self.held.nc;
                self.hidden.activate = self.hidden.activate or self.held.activate;
                self.held = .{};
                self.activated(.ours, null);
            } else self.activated(.other, thread);
            self.step(a, .all);
            return 0;
        },
        // lParam is the window activated, or null on another thread, like ours
        M.WM_ACTIVATE => if (m.wparam & 0xFFFF == inactive) {
            const target = orForeground(@as(usize, @bitCast(m.lparam))) orelse {
                self.held.activate = true;
                return 0;
            };
            if (self.isOurs(target)) {
                self.hidden.activate = true;
                return 0;
            }
            // On another thread, so `WM_ACTIVATEAPP` follows
            if (m.lparam == 0 and self.in.listener.losing != null) {
                self.hidden.activate = true;
                return 0;
            }
        } else {
            self.held = .{};
            self.hidden = .{};
            self.activated(.game, null);
            self.step(a, .all);
        },
        // True allows it, but the game doesn't repaint as inactive
        M.WM_NCACTIVATE => if (m.wparam == 0) {
            const fg = foreground() orelse {
                self.held.nc = true;
                return 1;
            };
            if (self.isOurs(fg)) {
                self.hidden.nc = true;
                return 1;
            }
        },
        // wParam's the window getting the focus, or null the same way
        M.WM_KILLFOCUS => {
            if (self.announced != null) {
                self.hidden.kill_focus = true;
                return 0;
            }
            const target = orForeground(m.wparam) orelse {
                if (!self.to_ours) return null;
                self.hidden.kill_focus = true;
                return 0;
            };
            if (self.isOurs(target)) {
                self.hidden.kill_focus = true;
                return 0;
            }
        },
        // The game may be over our windows. Don't step inside its own call
        M.WM_WINDOWPOSCHANGED => self.tick(),
        M.WM_TIMER => if (m.wparam == timer_id) {
            self.step(a, .all);
            return 0;
        },
        else => {},
    }
    return null;
}

/// Who got the activation, from the game's messages.
fn activated(self: *Focus, where: Where, thread: ?u32) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.moveTo(where);
    if (thread) |t| self.lost_to = t;
}

/// Sends what Windows sends on activation, so the game resumes. Ours keeps the focus.
fn wake(self: *Focus, a: *Input.Attached) void {
    self.giving_thread.store(os.thread.currentId(), .release);
    defer self.giving_thread.store(0, .release);
    self.game_active.store(true, .release);
    _ = a.subclass.callOriginal(M.WM_ACTIVATEAPP, 1, 0);
    _ = a.subclass.callOriginal(M.WM_NCACTIVATE, 1, 0);
    _ = a.subclass.callOriginal(M.WM_ACTIVATE, active, 0);
    _ = a.subclass.callOriginal(M.WM_SETFOCUS, 0, 0);
    // Windows didn't send these, so the next loss takes them all back
    self.hidden = .{ .nc = true, .activate = true, .kill_focus = true };
}

/// Sends the messages held back, in Windows' order.
fn lose(self: *Focus, a: *Input.Attached, thread: u32) void {
    self.announced = null;
    self.giving_thread.store(os.thread.currentId(), .release);
    defer self.giving_thread.store(0, .release);
    const held = self.held;
    const hidden = self.hidden;
    self.held = .{};
    self.hidden = .{};
    self.game_active.store(false, .release);
    if (held.nc or hidden.nc) _ = a.subclass.callOriginal(M.WM_NCACTIVATE, 0, 0);
    if (held.activate or hidden.activate) _ = a.subclass.callOriginal(M.WM_ACTIVATE, inactive, 0);
    _ = a.subclass.callOriginal(M.WM_ACTIVATEAPP, 0, @bitCast(@as(usize, thread)));
    if (hidden.kill_focus) _ = a.subclass.callOriginal(M.WM_KILLFOCUS, 0, 0);
}

/// For messages that only name the thread.
fn isOurThread(self: *const Focus, thread: u32) bool {
    if (thread == 0) return false;
    const Search = struct {
        focus: *const Focus,
        found: bool = false,

        fn visit(hwnd: Handle, param: F.LPARAM) callconv(.winapi) F.BOOL {
            const s: *@This() = @ptrFromInt(@as(usize, @bitCast(@backingInt(param))));
            s.found = s.focus.isOurs(hwnd);
            return sys.of(!s.found);
        }
    };
    var search: Search = .{ .focus = self };
    _ = M.EnumThreadWindows(thread, Search.visit, window.lparam(@bitCast(@intFromPtr(&search))));
    return search.found;
}

fn orForeground(w: usize) ?Handle {
    return if (w != 0) @fromBackingInt(@bitCast(w)) else foreground();
}

/// Tells the game our windows are its own. Our threads and other windows' get the truth.
fn getWindow(self: *Focus, original: M.GetForegroundWindow_fn) Handle {
    const real = original();
    if (input.bypass.active() or !self.isOurs(sys.opt(real))) return real;
    if (window.threadOf(real) == os.thread.currentId()) return real;
    return self.in.gameWindow() orelse real;
}

/// The game gets a fake message, which mustn't really activate it.
fn giving(self: *const Focus) bool {
    return self.giving_thread.load(.acquire) == os.thread.currentId();
}

fn setWindowPos(self: *Focus, original: Native.NtUserSetWindowPos_fn, w: Handle, after: Handle, x: i32, y: i32, cx: i32, cy: i32, flags: M.SET_WINDOW_POS_FLAGS) F.BOOL {
    if (!self.giving()) return original(w, after, x, y, cx, cy, flags);
    return original(w, self.afterFront(w, after), x, y, cx, cy, flags.with(.{ .SWP_NOACTIVATE = true }));
}

/// A late loss puts the game behind the front window and ours.
fn afterFront(self: *Focus, w: Handle, after: Handle) Handle {
    if (after != M.HWND_NOTOPMOST or self.game_active.load(.acquire)) return after;
    const front = foreground() orelse return after;
    if (front == w) return after;
    self.lock.lock();
    const lowest = self.lowest;
    self.lock.unlock();
    for ([_]?Handle{ lowest, front }) |one| {
        const x = one orelse continue;
        // After a topmost one, it'd be topmost too
        if (sys.ok(M.IsWindow(x)) and !window.isTopmost(x)) return x;
    }
    return after;
}

fn setWindow(self: *Focus, original: Native.NtUserSetFocus_fn, w: Handle) Handle {
    if (self.giving() and !sys.isNull(w)) return w;
    return original(w);
}

/// Clicking a window with capture doesn't activate it, so the game can't have it while ours is active.
fn setCapture(self: *Focus, original: Native.NtUserSetFocus_fn, w: Handle) Handle {
    if (sys.isNull(w) or self.isOurs(w) or !self.oursActive()) return original(w);
    return @fromBackingInt(0);
}

fn oursActive(self: *Focus) bool {
    if (foreground()) |fg| if (fg == self.in.gameWindow()) return false;
    self.lock.lock();
    defer self.lock.unlock();
    return self.where == .ours;
}

fn defWindowProc(self: *Focus, original: M.DefWindowProcW_fn, w: Handle, msg: u32, wparam: F.WPARAM, lparam: F.LPARAM) F.LRESULT {
    if (msg == M.WM_ACTIVATE and self.giving()) return @fromBackingInt(0);
    return original(w, msg, wparam, lparam);
}

pub fn setForegroundForTests(w: ?Handle) void {
    foreground_for_tests = w;
}
