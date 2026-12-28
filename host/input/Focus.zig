//! Has the game think it's active while one of our windows is, and ours stay in front. Each tick takes a step to that.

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

/// The timer on the game's window, running while a window needs raising or a focus change is pending.
const timer_id: usize = 0x5752_4146;

const timer_ms = 100;

/// How long a loss waits for observers' frame, which may not come, as while minimized.
const hold_ms = 300;

/// Where activation is.
const Where = enum { game, ours, other };

/// What a tick sees in front.
const Seen = union(enum) {
    /// No window, like while Windows switches. Goes by the last events.
    unknown,

    game,
    ours: Handle,
    other: Handle,
};

/// When the actual foreground window overrides the events.
const Trust = enum { all, ours_only };

/// A short list of our windows, in order.
const Handles = struct {
    items: [8]Handle = undefined,
    len: usize = 0,

    fn slice(h: *const Handles) []const Handle {
        return h.items[0..h.len];
    }

    fn has(h: *const Handles, w: Handle) bool {
        return std.mem.indexOfScalar(Handle, h.slice(), w) != null;
    }

    fn remove(h: *Handles, w: Handle) void {
        const i = std.mem.indexOfScalar(Handle, h.slice(), w) orelse return;
        std.mem.copyForwards(Handle, h.items[i .. h.len - 1], h.items[i + 1 .. h.len]);
        h.len -= 1;
    }

    /// Last, dropping the first if it's full.
    fn put(h: *Handles, w: Handle) void {
        h.remove(w);
        if (h.len == h.items.len) h.remove(h.items[0]);
        h.items[h.len] = w;
        h.len += 1;
    }
};

allocator: std.mem.Allocator,
in: *Input,

/// What the game's been told. Changed on its window's thread.
game_active: Atomic(bool) = .init(true),

/// Observers have had a frame since hearing the game's losing.
heard: Atomic(bool) = .init(false),

/// A step's posted to the game's window's thread.
posted: Atomic(bool) = .init(false),

/// The timer's running. Changed on the game's window's thread.
timing: Atomic(bool) = .init(false),

/// Guards the focus state and the list of raised windows.
lock: os.sync.Mutex = .{},

where: Where = .game,

/// Ours that should have the focus. Under `lock`.
expected: ?Handle = null,

/// Our windows to keep in front of the game, the last focused one last. Under `lock`.
front: Handles = .{},

/// Ours that closed, but show till they're gone. They stay in front as the game gets the focus. Under `lock`.
leaving: Handles = .{},

/// Ours brought in front of the game. Under `lock`.
raised: Handles = .{},

/// The lowest of ours put behind another program, which the game goes behind too. Under `lock`.
lowest: ?Handle = null,

/// The thread activation last went to, named in the loss given the game. Under `lock`.
lost_to: u32 = 0,

/// Deactivations held back until `WM_ACTIVATEAPP` says who's next. Window thread.
held: struct { nc: bool = false, activate: bool = false } = .{},

/// The last deactivation went to ours, for a `WM_KILLFOCUS` that names no window. Window thread.
to_ours: bool = false,

/// Deactivations eaten as ours took over, given to the game with its loss. Window thread.
hidden: struct { activate: bool = false, kill_focus: bool = false } = .{},

/// When observers were told the game's losing, which it's told once they've had a frame. Window thread.
announced: ?u64 = null,

/// The thread giving the game focus messages Windows didn't send just then. See `giving`.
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
    // Its default for WM_ACTIVATE sets the focus in the kernel, past the hooks below
    self.add(DefProc, user32, "DefWindowProcW");
    self.add(DefProc, user32, "DefWindowProcA");
    // `user32` goes through `win32u`. Before Windows 10 there's only `user32`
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

/// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
pub fn destroy(self: *Focus) bool {
    var clear = true;
    inline for (.{ GetWindow, SetWindowPos, SetWindow, SetCapture, DefProc }) |Of| {
        if (!Of.remove()) clear = false;
    }
    if (clear) self.allocator.destroy(self);
    return clear;
}

/// Our window `w` was activated, so it gets the focus. Any thread.
pub fn ourWindowActivated(self: *Focus, w: Handle) void {
    if (!self.isOurs(w)) return;
    {
        self.lock.lock();
        defer self.lock.unlock();
        self.focusOn(w);
    }
    // It gets activated before it becomes the foreground window, so don't trust that yet
    self.step(null, .ours_only);
}

/// `w` is about to show, activated or not. In front unless another program is active. Any thread.
pub fn ourWindowShown(self: *Focus, w: Handle) void {
    if (!self.isOurs(w)) return;
    {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.where != .other) self.front.put(w);
    }
    self.tick();
}

/// `closing` are, or are about to hide. If one's in the foreground, our previous window, its owner or the game is next. Any thread.
pub fn ourWindowsClosing(self: *Focus, closing: []const Handle) void {
    const w = foreground() orelse return;
    if (std.mem.indexOfScalar(Handle, closing, w) == null) return;
    const before = before: {
        self.lock.lock();
        defer self.lock.unlock();
        for (closing) |x| self.front.remove(x);
        var i = self.front.len;
        while (i > 0) {
            i -= 1;
            const x = self.front.items[i];
            if (sys.ok(M.IsWindow(x)) and sys.ok(M.IsWindowVisible(x))) break :before x;
        }
        break :before null;
    };
    const owner = if (sys.opt(M.GetWindow(w, .GW_OWNER))) |o| if (std.mem.indexOfScalar(Handle, closing, o) == null) o else null else null;
    const next = before orelse owner orelse self.in.gameWindow() orelse return;
    if (builtin.is_test) {
        foreground_for_tests = next;
        return;
    }
    _ = M.SetForegroundWindow(next);
}

/// `all` closed, but show till `ourWindowsLeft`. If one has the focus, it goes on now. Any thread.
pub fn ourWindowsLeaving(self: *Focus, all: []const Handle) void {
    const w = foreground() orelse return;
    if (std.mem.findScalar(Handle, all, w) == null) return;
    // Topmost first, so the game never covers them as it's activated
    for (all) |x| window.toTop(x);
    {
        self.lock.lock();
        defer self.lock.unlock();
        for (all) |x| {
            self.leaving.put(x);
            self.raised.put(x);
        }
    }
    self.ourWindowsClosing(all);
    self.tick();
}

/// They're hidden, or opened again. Any thread.
pub fn ourWindowsLeft(self: *Focus, all: []const Handle) void {
    {
        self.lock.lock();
        defer self.lock.unlock();
        for (all) |x| {
            self.leaving.remove(x);
            if (self.expected != x) self.front.remove(x);
        }
    }
    self.tick();
}

/// Ours lost activation to `thread`'s window. Any thread.
pub fn ourWindowsDeactivated(self: *Focus, thread: u32) void {
    // Moved to another of our windows, like a viewport, which is already active
    if (thread == 0 or !self.isOurThread(thread)) {
        const game_thread = if (self.in.gameWindow()) |g| window.threadOf(g) else 0;
        self.lock.lock();
        defer self.lock.unlock();
        self.moveTo(if (thread != 0 and thread == game_thread) .game else .other);
        self.lost_to = thread;
    }
    self.tick();
}

/// Observers have had a frame since hearing the game's losing. Any thread.
pub fn letGo(self: *Focus) void {
    self.heard.store(true, .release);
    self.tick();
}

/// A step toward what should be: each frame, as events come, and on the timer. Any thread.
pub fn tick(self: *Focus) void {
    self.step(null, .all);
}

/// Stops using the game's window thread and removes its timer.
pub fn leave(self: *Focus, a: *Input.Attached) void {
    if (self.timing.swap(false, .acq_rel)) _ = M.KillTimer(a.handle, timer_id);
}

/// Posted by a step off the game's window's thread.
pub fn onTask(self: *Focus, a: *Input.Attached) void {
    self.posted.store(false, .release);
    self.step(a, .all);
}

/// Fixes the window order, then updates the game on its window's thread, posting there if needed.
fn step(self: *Focus, on: ?*Input.Attached, trust: Trust) void {
    const game = self.in.gameWindow() orelse return;
    const seen = self.see(game);
    var front: Front = .{};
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
        in_front = self.raised.len != 0 or self.front.len != 0;
        thread = self.lost_to;
    }
    self.in.setOursFocused(loose);
    front.apply(game);
    const a = on orelse {
        if (want_active != self.game_active.load(.acquire) or (in_front and !self.timing.load(.acquire))) self.post();
        return;
    };
    const acted = self.gameStep(a, want_active, thread);
    // Keeps going while our window is raised or a loss is pending, even without frames or events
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

/// Activation moved to `to`. Ours don't stay in front if another program has it. Under `lock`.
fn moveTo(self: *Focus, to: Where) void {
    if (to == .other or (to == .game and self.where == .ours)) self.front.len = 0;
    if (to == .other) self.leaving.len = 0;
    if (to != .ours) self.expected = null;
    if (to != .other) self.lowest = null;
    self.where = to;
}

/// Our window `w` got the focus and goes on top, but only when it first gets it. Under `lock`.
fn focusOn(self: *Focus, w: Handle) void {
    self.moveTo(.ours);
    const got = self.expected != w;
    self.expected = w;
    if (got or !self.front.has(w)) self.front.put(w);
}

/// Window order changes, applied after `lock` is released.
const Front = struct {
    raise: Handles = .{},

    /// One of them's active, so they go above every program's, not just the game.
    active: bool = false,

    lower: Handles = .{},

    /// The window that took over, which lowered ones go behind.
    behind: ?Handle = null,

    fn apply(f: *const Front, game: Handle) void {
        // The first ends up lowest, as each goes right behind the program
        for (f.lower.slice()) |w| window.leaveFront(w, f.behind);
        if (!f.active) return window.bringOver(f.raise.slice(), game);
        for (f.raise.slice()) |w| window.bringToFront(w, game);
    }
};

/// Keeps ours in front of the game, even if it's topmost, and moves others back. Under `lock`.
fn frontStep(self: *Focus, game: Handle, seen: Seen) Front {
    var f: Front = .{ .active = self.where == .ours, .behind = if (seen == .other) seen.other else null };
    var i = self.front.len;
    while (i > 0) {
        i -= 1;
        const w = self.front.items[i];
        if (!sys.ok(M.IsWindow(w))) self.front.remove(w);
    }
    const was = self.raised;
    for (was.slice()) |w| {
        if (self.front.has(w) or self.leaving.has(w)) continue;
        self.raised.remove(w);
        if (sys.ok(M.IsWindow(w))) f.lower.put(w);
    }
    if (seen == .other and f.lower.len > 0) self.lowest = f.lower.items[0];
    for (self.front.slice()) |w| {
        if (self.raised.has(w) and window.isAbove(w, game)) continue;
        // All of them again, in order, so the one with the focus stays on top
        f.raise = self.front;
        self.raised = self.front;
        for (self.leaving.slice()) |x| self.raised.put(x);
        break;
    }
    return f;
}

/// Tells the game it's active while it or ours is. Observers hear of a lost focus first. Returns whether it was told.
fn gameStep(self: *Focus, a: *Input.Attached, want_active: bool, thread: u32) bool {
    const told = self.game_active.load(.acquire);
    if (want_active) {
        self.announced = null;
        if (told) return false;
        self.wake(a);
        return true;
    }
    if (!told) return false;
    // When the focus loss starts, releases held keys. Their real releases go to the other program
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

/// What's in front, from the real foreground window. The game's other windows count as the game.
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

/// A fake foreground window for tests, as they can't set the real one.
var foreground_for_tests: ?Handle = null;

/// The real foreground window, not what the hook tells the game.
pub fn foreground() ?Handle {
    if (builtin.is_test) return foreground_for_tests;
    input.bypass.begin();
    defer input.bypass.end();
    return sys.opt(M.GetForegroundWindow());
}

/// Sees the game window's messages before input does. Deactivations wait for `step` to send them. A result eats the message.
pub fn onMessage(self: *Focus, a: *Input.Attached, m: *const window.Message) ?isize {
    // Messages Windows sends while we're giving the game focus messages go straight to it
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
            // lParam's the thread being activated, there even with no foreground window
            const thread: u32 = @truncate(@as(usize, @bitCast(m.lparam)));
            const fg = foreground();
            if (fg != null and fg == self.in.gameWindow()) return 0;
            self.to_ours = if (fg) |w| self.isOurs(w) else self.isOurThread(thread);
            if (self.to_ours) {
                self.held = .{};
                self.activated(.ours, null);
            } else self.activated(.other, thread);
            self.step(a, .all);
            return 0;
        },
        // lParam's the window being activated, or null when it's another thread's, as ours are
        M.WM_ACTIVATE => if (m.wparam & 0xFFFF == inactive) {
            const target = orForeground(@as(usize, @bitCast(m.lparam))) orelse {
                self.held.activate = true;
                return 0;
            };
            if (self.isOurs(target)) {
                self.hidden.activate = true;
                return 0;
            }
            // Another thread's, so `WM_ACTIVATEAPP` follows, and it's held back with that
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
        // True lets it deactivate, but the game doesn't repaint as inactive
        M.WM_NCACTIVATE => if (m.wparam == 0) {
            const fg = foreground() orelse {
                self.held.nc = true;
                return 1;
            };
            if (self.isOurs(fg)) return 1;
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
        M.WM_WINDOWPOSCHANGING => self.belowLeaving(@ptrFromInt(@as(usize, @bitCast(m.lparam)))),
        // It may have gone over ours. Not a step here: it's inside the game's own call
        M.WM_WINDOWPOSCHANGED => self.tick(),
        M.WM_TIMER => if (m.wparam == timer_id) {
            self.step(a, .all);
            return 0;
        },
        else => {},
    }
    return null;
}

/// A topmost game goes over every window as it's activated, so it goes below those closing.
fn belowLeaving(self: *Focus, to: *M.WINDOWPOS) void {
    if (to.flags.SWP_NOZORDER or !window.isTopmost(to.hwnd)) return;
    const after = to.hwndInsertAfter;
    if (after == M.HWND_BOTTOM or after == M.HWND_NOTOPMOST) return;
    self.lock.lock();
    defer self.lock.unlock();
    if (self.leaving.len == 0) return;
    const lowest = self.leaving.items[0];
    // Behind one it owns, like its IME's, which goes to the top with it
    const top = after == M.HWND_TOP or after == M.HWND_TOPMOST or M.GetAncestor(after, .GA_ROOTOWNER) == to.hwnd;
    if (top or window.isAbove(after, lowest)) to.hwndInsertAfter = lowest;
}

/// Works out where activation went from the game window's messages.
fn activated(self: *Focus, where: Where, thread: ?u32) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.moveTo(where);
    if (thread) |t| self.lost_to = t;
}

/// Sends the game window what Windows sends on activation, so it resumes. Ours keeps the focus.
fn wake(self: *Focus, a: *Input.Attached) void {
    self.giving_thread.store(os.thread.currentId(), .release);
    defer self.giving_thread.store(0, .release);
    self.game_active.store(true, .release);
    _ = a.subclass.callOriginal(M.WM_ACTIVATEAPP, 1, 0);
    _ = a.subclass.callOriginal(M.WM_NCACTIVATE, 1, 0);
    _ = a.subclass.callOriginal(M.WM_ACTIVATE, active, 0);
    _ = a.subclass.callOriginal(M.WM_SETFOCUS, 0, 0);
    // Not Windows', so its loss won't come from Windows either: the next one takes all of it back
    self.held.nc = true;
    self.hidden = .{ .activate = true, .kill_focus = true };
}

/// The game lost the focus to `thread`'s program, so sends what was held back, in Windows' order.
fn lose(self: *Focus, a: *Input.Attached, thread: u32) void {
    self.announced = null;
    self.giving_thread.store(os.thread.currentId(), .release);
    defer self.giving_thread.store(0, .release);
    const held = self.held;
    const hidden = self.hidden;
    self.held = .{};
    self.hidden = .{};
    self.game_active.store(false, .release);
    if (held.nc) _ = a.subclass.callOriginal(M.WM_NCACTIVATE, 0, 0);
    if (held.activate or hidden.activate) _ = a.subclass.callOriginal(M.WM_ACTIVATE, inactive, 0);
    _ = a.subclass.callOriginal(M.WM_ACTIVATEAPP, 0, @bitCast(@as(usize, thread)));
    if (hidden.kill_focus) _ = a.subclass.callOriginal(M.WM_KILLFOCUS, 0, 0);
}

/// Whether a thread owns one of our windows, for messages that only name the thread.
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

/// The window a message names, or the real foreground one if it names none.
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

/// Whether this thread is sending the game a fake focus message, which mustn't really activate its window.
fn giving(self: *const Focus) bool {
    return self.giving_thread.load(.acquire) == os.thread.currentId();
}

fn setWindowPos(self: *Focus, original: Native.NtUserSetWindowPos_fn, w: Handle, after: Handle, x: i32, y: i32, cx: i32, cy: i32, flags: M.SET_WINDOW_POS_FLAGS) F.BOOL {
    if (!self.giving()) return original(w, after, x, y, cx, cy, flags);
    return original(w, self.afterFront(w, after), x, y, cx, cy, flags.with(.{ .SWP_NOACTIVATE = true }));
}

/// A game told late that it lost the focus drops behind what's in front, and ours with it, not over them.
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

/// The active window, or the focus.
fn setWindow(self: *Focus, original: Native.NtUserSetFocus_fn, w: Handle) Handle {
    if (self.giving() and !sys.isNull(w)) return w;
    return original(w);
}

/// Not the game's while ours is active: a click on a window with the mouse captured doesn't activate it.
fn setCapture(self: *Focus, original: Native.NtUserSetFocus_fn, w: Handle) Handle {
    if (sys.isNull(w) or self.isOurs(w) or !self.oursActive()) return original(w);
    return @fromBackingInt(0);
}

/// One of ours is active, and the game isn't really in front.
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
