//! Routes the game's input and hides what it doesn't own. One per process.

const Input = @This();

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const math = @import("lib_math");
const hook = @import("host_hook");
const window = @import("lib_window");
const input = @import("root.zig");
const messages = @import("messages.zig");
const raw = @import("raw.zig");
const xinput = @import("xinput.zig");
const DInput = @import("DInput.zig");
const Held = @import("held.zig").Held;
const Pads = @import("Pads.zig");
const Focus = @import("Focus.zig");
const Ime = @import("Ime.zig");
const Gaming = @import("GamingInput.zig");
const GameInput = @import("GameInput.zig");

const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const sys = os.sys;
const F = sys.Win32.Foundation;
const M = sys.Win32.UI.WindowsAndMessaging;
const Gdi = sys.Win32.Graphics.Gdi;
const K = sys.Win32.UI.Input.KeyboardAndMouse;
const RawInput = sys.Win32.UI.Input;
const Atomic = os.atomic.Value;
const Handle = window.Handle;
const Message = window.Message;
const Method = hook.Method;
const Router = input.Router;
const Sender = input.Sender;
const Control = input.Control;
const Origin = input.Origin;
const Owner = input.Owner;
const bypass = input.bypass;
const log = std.log.scoped(.input);

/// The host's side.
pub const Listener = struct {
    ctx: *anyopaque,

    /// Everything routed, the game's included, in order, under the router's lock: queue it.
    event: *const fn (ctx: *anyopaque, event: *const Router.Event) void,

    /// Takes presses before captures do. Any thread, often: keep it cheap.
    claim: ?*const fn (ctx: *anyopaque, control: Control, mods: Ui.Mods, origin: *const Origin) ?Router.Claimed = null,

    /// Whether a window is one of ours. Any thread.
    isOurs: ?*const fn (ctx: *anyopaque, window: Handle) bool = null,

    /// The game is losing focus. Tell observers, then call `Focus.letGo()` a frame later. Null tells the game now. Window thread.
    losing: ?*const fn (ctx: *anyopaque) void = null,

    /// `post(.run)`'s got to the window thread.
    run: ?*const fn (ctx: *anyopaque) void = null,
};

pub const Options = struct {
    /// Poll controllers on a separate thread.
    pads: bool = true,
};

allocator: std.mem.Allocator,
listener: Listener,
router: Router,

/// Posted to the game's window to run what must run on its thread.
task_msg: u32,

/// The game's window, an `HWND`, or 0 until attached.
game_window: Atomic(isize) = .init(0),

/// How many messages that has taken.
messages_taken: Atomic(u64) = .init(0),

/// Guards `attached`.
lock: os.sync.Mutex = .{},

attached: ?*Attached = null,

/// Where the game's told the cursor is while it hasn't the mouse, as x << 32 | y.
cursor: Atomic(u64) = .init(0),

/// The clip area the game asked for while its mouse was taken, to restore later.
clip_lock: os.sync.Mutex = .{},

game_clip: ?F.RECT = null,

/// The game window's thread, or 0 until attached.
window_thread: Atomic(u32) = .init(0),

/// The wanted cursor state over the game. Applied on its window's thread.
cursor_want: Atomic(CursorWant) = .init(.game),

/// What the window thread has applied, its `ShowCursor` count, and what the game asked for meanwhile.
cursor_applied: CursorWant = .game,

cursor_count: i32 = 0,
game_cursor: GameCursor = .{},

/// Where the cursor was when locked, to restore later. Render thread only.
held_from: ?math.Point = null,

/// When raw input last told of the mouse moving, in `os.time.ticks`.
raw_moved: Atomic(u64) = .init(0),

/// Game-side releases for the window thread, a bit per `Control` index.
releases: [release_words]Atomic(u64) = @splat(.init(0)),

/// A fake release record being sent. `GetRawInputData` finds it by address. Window thread.
synthetic: [raw.max_size]u8 align(8) = @splat(0),

synthetic_len: u32 = 0,

/// What `GetRawInputBuffer` told the game is held, and releases for its next read.
buffer_lock: os.sync.Mutex = .{},

buffer_held: raw.Held = .{},
buffer_pending: raw.Held = .{},

/// What games read input through beside user32, hooked as each loads.
loads: ?*os.Loads = null,

/// Each is null until its DLL is loaded and hooked.
dinput: Atomic(?*DInput) = .init(null),

gaming: Atomic(?*Gaming) = .init(null),
game_input: Atomic(?*GameInput) = .init(null),
pads: ?*Pads = null,
focus: ?*Focus = null,
ime: ?*Ime = null,
sender: Sender = .{},

/// Guards `motors_stopped`, which an API that loads later goes by.
motors_lock: os.sync.Mutex = .{},
motors_stopped: bool = false,

const release_words = (Control.count + 63) / 64;

const KeyState = Method(getKeyState);
const KeyboardState = Method(getKeyboardState);
const GetCursor = Method(getCursorPos);
const CursorPos = Method(setCursorPos);
const CursorShape = Method(setCursor);
const CursorShown = Method(showCursor);
const Clip = Method(clipCursor);
const RawData = Method(getRawInputData);
const RawBuffer = Method(getRawInputBuffer);
pub const PadState = Method(xinputGetState);
const PadKeystroke = Method(xinputGetKeystroke);
const PadMotors = Method(xinputSetState);

/// What runs on the window thread, as `task_msg`'s wParam.
pub const Task = enum(usize) {
    release,
    ime,
    focus,

    /// `Listener.run`.
    run,

    /// Removes our timer from the window before releasing it.
    leave,

    /// `cursor_want` changed.
    cursor,

    /// The game moved the cursor it's told of.
    moved,

    _,
};

/// The cursor state over the game.
pub const CursorWant = enum(u8) {
    /// Leave it to the game.
    game,

    /// The arrow, whatever the game says.
    shown,

    /// None, as it's held.
    hidden,
};

/// What the game asked of its window thread's cursor while that wasn't its own.
const GameCursor = struct {
    /// Its `ShowCursor` count as it'd be.
    count: i32 = 0,

    shape: M.HCURSOR = sys.none(M.HCURSOR),
    set: bool = false,
};

/// The game's window, and what its thread keeps.
pub const Attached = struct {
    input: *Input,
    handle: Handle,
    subclass: *window.Subclass = undefined,
    translator: messages.Translator = .{},

    /// What its messages and `WM_INPUT`s told it is held.
    held: Held = .{},

    raw_held: raw.Held = .{},
};

const loadable = blk: {
    var t: []const os.Loads.Dll = &.{
        .{ .name = DInput.dll, .ready = hookDInput },
        .{ .name = Gaming.dll, .ready = hookGaming },
        .{ .name = GameInput.dll, .ready = hookGameInput },
        .{ .name = Ime.dll, .ready = hookImm },
    };
    for (xinput.dll_names) |name| t = t ++ .{os.Loads.Dll{ .name = name, .ready = hookXInput }};
    break :blk t;
};

/// Hooks the game's input APIs. Attach it to the game's window once that's known.
pub fn create(allocator: std.mem.Allocator, listener: Listener, options: Options) !*Input {
    const user32 = os.module.findBase("user32.dll") orelse return error.User32NotLoaded;
    const self = try allocator.create(Input);
    self.* = .{
        .allocator = allocator,
        .listener = listener,
        .router = .{ .sink = .{ .ctx = self, .func = onEvent } },
        .task_msg = M.RegisterWindowMessageW(std.unicode.utf8ToUtf16LeStringLiteral("WraithInputTask")),
    };
    if (listener.claim) |c| self.router.claim = .{ .ctx = listener.ctx, .func = c };

    self.gate(KeyState, user32, "GetAsyncKeyState");
    self.gate(KeyState, user32, "GetKeyState");
    self.gate(KeyboardState, user32, "GetKeyboardState");
    self.gate(GetCursor, user32, "GetCursorPos");
    self.gate(CursorPos, user32, "SetCursorPos");
    self.gate(CursorShape, user32, "SetCursor");
    self.gate(CursorShown, user32, "ShowCursor");
    self.gate(Clip, user32, "ClipCursor");
    self.gate(RawData, user32, "GetRawInputData");
    self.gate(RawBuffer, user32, "GetRawInputBuffer");
    self.ime = Ime.create(allocator, self) catch |err| no: {
        log.warn("can't hold the IME on for our text: {t}", .{err});
        break :no null;
    };
    if (listener.isOurs != null) self.focus = Focus.create(allocator, self) catch |err| no: {
        log.warn("can't keep the game active while our windows are: {t}", .{err});
        break :no null;
    };
    // Maybe not loaded yet, as when injected at launch
    self.loads = os.Loads.create(allocator, self, loadable) catch |err| no: {
        log.warn("can't hide controllers, DirectInput or the IME from the game: {t}", .{err});
        break :no null;
    };
    if (options.pads) self.pads = Pads.start(allocator, &self.router) catch |err| no: {
        log.warn("can't read controllers: {t}", .{err});
        break :no null;
    };
    return self;
}

/// Gives everything back to the game, detaches and waits for running calls. False if a call is stuck, and then it stays.
pub fn destroy(self: *Input) bool {
    if (self.pads) |p| p.stop();
    if (self.loads) |l| l.destroy();
    for (input.members(W.InputDevice)) |d| self.capture(d, Router.game);
    self.setOursFocused(false);
    var clear = self.detach();
    if (self.focus) |f| {
        if (!f.destroy()) clear = false;
    }
    if (self.ime) |i| {
        if (!i.destroy()) clear = false;
    }
    inline for (.{ &self.dinput, &self.gaming, &self.game_input }) |api| if (api.load(.acquire)) |a| {
        if (!a.destroy(self.allocator)) clear = false;
    };
    inline for (.{ KeyState, KeyboardState, GetCursor, CursorPos, CursorShape, CursorShown, Clip, RawData, RawBuffer, PadState, PadKeystroke, PadMotors }) |Of| {
        if (!Of.remove()) clear = false;
    }
    if (clear) {
        self.sender.deinit();
        self.allocator.destroy(self);
    }
    return clear;
}

/// Reads `handle`'s messages from now on, instead of the previous window's. Any thread.
pub fn attach(self: *Input, handle: Handle) !void {
    self.lock.lock();
    defer self.lock.unlock();
    if (self.gameWindow() == handle) return;
    _ = self.detachLocked();
    const a = try self.allocator.create(Attached);
    errdefer self.allocator.destroy(a);
    a.* = .{ .input = self, .handle = handle };
    a.subclass = try window.Subclass.install(self.allocator, handle, .{ .ctx = a, .func = onMessage });
    self.attached = a;
    self.game_window.store(@backingInt(handle), .release);
    self.window_thread.store(M.GetWindowThreadProcessId(handle, null), .release);
    if (self.cursor_want.load(.acquire) != .game) _ = self.post(.cursor);
}

/// Detaches from the game's window. False if its handler never left. Any thread.
pub fn detach(self: *Input) bool {
    self.lock.lock();
    defer self.lock.unlock();
    return self.detachLocked();
}

fn detachLocked(self: *Input) bool {
    const a = self.attached orelse return true;
    // Waited for, but not long, as its thread may be hung or waiting on this one
    _ = M.SendMessageTimeoutW(a.handle, self.task_msg, window.wparam(@backingInt(Task.leave)), window.lparam(0), .{ .SMTO_ABORTIFHUNG = true }, leave_ms, null);
    self.attached = null;
    self.game_window.store(0, .release);
    self.window_thread.store(0, .release);
    // A handler still running keeps it, leaked
    if (!a.subclass.uninstall()) return false;
    self.allocator.destroy(a);
    return true;
}

const leave_ms = 500;

/// The game's window, if attached.
pub fn gameWindow(self: *const Input) ?Handle {
    return sys.opt(@as(Handle, @fromBackingInt(self.game_window.load(.acquire))));
}

/// Gives `device` to `owner`, like `Router.capture`. The game's cursor freezes while it doesn't have the mouse.
pub fn capture(self: *Input, device: W.InputDevice, owner: Owner) void {
    const had = self.router.gameHas(.mouse);
    self.router.capture(device, owner);
    self.mouseMoved(had);
}

/// `owner`'s gone, as `Router.drop`.
pub fn drop(self: *Input, owner: Owner) void {
    const had = self.router.gameHas(.mouse);
    self.router.drop(owner);
    self.mouseMoved(had);
}

/// Releases mouse buttons that are really up, as we can miss their releases. Call each frame.
pub fn settleButtons(self: *Input) void {
    bypass.begin();
    defer bypass.end();
    // Polls of a button's code are of the physical one
    var vks = messages.button_vks;
    if (M.GetSystemMetrics(.SM_SWAPBUTTON) != 0) std.mem.swap(u8, &vks[0], &vks[1]);
    for (input.members(Ui.MouseButton), vks) |b, vk| {
        const control: Control = .mouseButton(b);
        if (!self.router.isHeld(control) or K.GetAsyncKeyState(vk) < 0) continue;
        _ = self.router.press(.{ .time = @truncate(os.time.ticks()) }, control, false, false);
    }
}

/// Reports the cursor while the game hasn't the mouse, as its own mouse hook can drop moves. Call each frame.
pub fn settleCursor(self: *Input) void {
    if (self.router.gameHas(.mouse) or self.cursor_want.load(.acquire) == .hidden) return;
    const handle = self.gameWindow() orelse return;
    const under = blk: {
        bypass.begin();
        defer bypass.end();
        break :blk window.underCursor() orelse return;
    };
    if (under != handle and !window.isChild(handle, under)) return;
    const at = self.cursorInWindow() orelse return;
    const origin: Origin = .{ .window = windowOf(handle), .time = @truncate(os.time.ticks()), .source = .messages };
    _ = self.router.cursor(origin, at, screenOf(handle, at));
}

/// Says whether one of our windows has the focus, which frees the mouse and gives it the keyboard. Any thread.
pub fn setOursFocused(self: *Input, on: bool) void {
    const had = self.router.gameHas(.mouse);
    if (self.router.ours_focused.swap(on, .acq_rel) == on) return;
    if (!on) self.router.letGoOurs();
    self.mouseMoved(had);
}

fn mouseMoved(self: *Input, had: bool) void {
    const has = self.router.gameHas(.mouse);
    if (had and !has) {
        if (realCursor()) |at| self.cursor.store(pack(at), .release);
        self.releaseClip();
    } else if (!had and has) self.restoreClip();
}

/// The cursor over the game is as `want` says, from its window's thread's next turn. Any thread.
pub fn wantCursor(self: *Input, want: CursorWant) void {
    if (self.cursor_want.swap(want, .acq_rel) == want) return;
    _ = self.post(.cursor);
}

/// Raw input told of a move this lately, so the cursor's is the same one.
const move_echo_ms = 250;

/// While `on`, keeps the cursor centered and turns its movement into mouse moves. Call each frame, on the render thread.
pub fn holdCursor(self: *Input, on: bool) void {
    if (!on and self.held_from == null) return;
    const handle = self.gameWindow() orelse return;
    bypass.begin();
    defer bypass.end();
    if (!on) {
        const at = self.held_from.?;
        self.held_from = null;
        {
            self.clip_lock.lock();
            defer self.clip_lock.unlock();
            _ = M.ClipCursor(if (self.router.gameHas(.mouse)) if (self.game_clip) |*rect| rect else null else null);
        }
        _ = M.SetCursorPos(at.x, at.y);
        return;
    }
    const at = realCursor() orelse return;
    var rect: F.RECT = .{};
    if (!sys.ok(M.GetClientRect(handle, &rect))) return;
    var middle: F.POINT = .{ .x = @divTrunc(rect.left + rect.right, 2), .y = @divTrunc(rect.top + rect.bottom, 2) };
    if (!sys.ok(Gdi.ClientToScreen(handle, &middle))) return;
    var corners: [2]F.POINT = .{ .{ .x = rect.left, .y = rect.top }, .{ .x = rect.right, .y = rect.bottom } };
    for (&corners) |*corner| if (!sys.ok(Gdi.ClientToScreen(handle, corner))) return;
    var inside: F.RECT = .{ .left = corners[0].x, .top = corners[0].y, .right = corners[1].x, .bottom = corners[1].y };
    _ = M.ClipCursor(&inside);
    if (at.x != middle.x or at.y != middle.y) _ = M.SetCursorPos(middle.x, middle.y);
    // It's only now in the middle, so it's not moved from there
    if (self.held_from == null) {
        self.held_from = at;
        return;
    }
    self.movedFrom(.{ .x = middle.x, .y = middle.y }, at);
}

/// Whether the game's window is active, not another program or one of our windows.
pub fn isInFront(self: *const Input) bool {
    const handle = self.gameWindow() orelse return false;
    const front = Focus.foreground() orelse return false;
    return front == handle or window.isChild(front, handle);
}

/// Whether another window's active, ours or another program's. Not while Windows switches, when none is.
pub fn isBehind(self: *const Input) bool {
    return self.gameWindow() != null and Focus.foreground() != null and !self.isInFront();
}

/// Pub for tests.
pub fn movedFrom(self: *Input, from: math.Point, to: math.Point) void {
    const now = os.time.ticks();
    if (now -% self.raw_moved.load(.acquire) < move_echo_ms) return;
    const origin: Origin = .{ .window = @bitCast(self.game_window.load(.acquire)), .time = @truncate(now), .source = .messages };
    if (to.x != from.x) _ = self.router.axis(origin, .mouseAxis(.moveX), @floatFromInt(to.x - from.x));
    if (to.y != from.y) _ = self.router.axis(origin, .mouseAxis(.moveY), @floatFromInt(to.y - from.y));
}

/// Where the cursor really is in the game window's client area, null without one. Any thread.
pub fn cursorInWindow(self: *const Input) ?math.Point {
    const handle = self.gameWindow() orelse return null;
    const at = realCursor() orelse return null;
    var p: F.POINT = .{ .x = at.x, .y = at.y };
    if (!sys.ok(Gdi.ScreenToClient(handle, &p))) return null;
    return .{ .x = p.x, .y = p.y };
}

/// Runs `task` on the game's window thread. False without a window.
pub fn post(self: *Input, task: Task) bool {
    const handle = self.gameWindow() orelse return false;
    return window.post(handle, self.task_msg, @backingInt(task), 0);
}

// Routing

fn onEvent(ctx: *anyopaque, event: *const Router.Event) void {
    const self: *Input = @ptrCast(@alignCast(ctx));
    self.listener.event(self.listener.ctx, event);
    if (!event.input.synthetic or event.owner != Router.game) return;
    switch (event.input.what.get() orelse return) {
        .release => |c| self.releaseForGame(Control.of(c).?),
        else => {},
    }
}

/// The game's lost `control` mid-press: each API it heard it through tells it it's up.
fn releaseForGame(self: *Input, control: Control) void {
    if (control.device() == .pad) return; // read as state, so a gate's enough
    if (self.dinput.load(.acquire)) |d| d.release(control);
    {
        self.buffer_lock.lock();
        defer self.buffer_lock.unlock();
        self.buffer_held.take(control, &self.buffer_pending);
    }
    const i = control.index();
    _ = self.releases[i / 64].fetchOr(@as(u64, 1) << @intCast(i % 64), .acq_rel);
    _ = self.post(.release);
}

/// What of a raw record the game sees, routing it.
pub const Seen = union(enum) { all, none, some: raw.MouseHide };

/// Tests set it to stand for the window under the cursor.
var under_cursor_for_tests: ?Handle = null;

pub fn setUnderCursorForTests(w: ?Handle) void {
    under_cursor_for_tests = w;
}

/// Whose a click at the real cursor is.
const Under = enum { game, ours, other };

fn underCursor(self: *const Input) Under {
    const under = if (builtin.is_test and under_cursor_for_tests != null) under_cursor_for_tests.? else under: {
        bypass.begin();
        defer bypass.end();
        break :under window.underCursor() orelse return .game;
    };
    if (self.listener.isOurs) |isOurs| if (isOurs(self.listener.ctx, under)) return .ours;
    const game = self.gameWindow() orelse return .game;
    if (under == game or window.isChild(game, under) or window.isChild(under, game)) return .game;
    return .other;
}

/// Pub for tests.
pub fn routeRecord(self: *Input, origin: Origin, record: []const u8, l: raw.Layout) Seen {
    switch (raw.kindOf(record)) {
        raw.keyboard_kind => {
            const k = raw.keyOf(record, l) orelse return if (self.router.gameHas(.keyboard)) .all else .none;
            // Raw input also sees keys typed in our windows, which get their own. A held key's release still counts
            if (!k.up and self.router.ours_focused.load(.acquire)) return .none;
            return if (self.router.press(origin, .key(k.key), !k.up, false)) .all else .none;
        },
        raw.mouse_kind => {
            const m = raw.mouseOf(record, l) orelse return .all;
            var hide: raw.MouseHide = .{};
            // Raw input sees clicks on any window. Ours gets its own itself, and other programs' are left to the game.
            // Releases always count, for presses made before the cursor moved.
            const pressing = m.down != 0 or m.wheel != 0 or m.hwheel != 0;
            const under: Under = if (pressing) self.underCursor() else .game;
            const ours = under == .ours;
            const away = under == .other;
            const game_has = self.router.gameHas(.mouse);
            for (input.members(Ui.MouseButton)) |b| {
                const bit = input.bitOf(b);
                // Only if it was pressed, as routing it presses it
                if (m.down & bit != 0 and (if (away) !game_has else ours or !self.router.press(origin, .mouseButton(b), true, false))) hide.buttons |= bit;
                if (m.up & bit != 0 and !self.router.press(origin, .mouseButton(b), false, false)) hide.buttons |= bit;
            }
            if (ours) {
                if (m.wheel != 0 or m.hwheel != 0) hide.wheel = true;
            } else if (!away) {
                if (m.wheel != 0 and !self.router.axis(origin, .mouseAxis(.wheelY), m.wheel)) hide.wheel = true;
                if (m.hwheel != 0 and !self.router.axis(origin, .mouseAxis(.wheelX), m.hwheel)) hide.wheel = true;
            }
            if (m.dx != 0 or m.dy != 0) self.raw_moved.store(os.time.ticks(), .release);
            if (m.dx != 0) _ = self.router.axis(origin, .mouseAxis(.moveX), @floatFromInt(m.dx));
            if (m.dy != 0) _ = self.router.axis(origin, .mouseAxis(.moveY), @floatFromInt(m.dy));
            hide.motion = !self.router.gameHas(.mouse);
            if (hide.motion) hide.wheel = true;
            // Parts the record doesn't have can't be seen anyway
            const present: u8 = m.down | m.up;
            if (hide.buttons | ~present == 0xFF and hide.motion) return .none;
            return if (hide.none()) .all else .{ .some = hide };
        },
        else => return .all,
    }
}

/// Removes anything the game mustn't see from a record it reads, based on earlier routing.
fn stripRecord(self: *const Input, record: []u8, l: raw.Layout) void {
    switch (raw.kindOf(record)) {
        raw.keyboard_kind => {
            const hidden = if (raw.keyOf(record, l)) |k|
                if (k.up) !self.router.gameHad(.key(k.key)) else !self.router.gameSees(.key(k.key))
            else
                !self.router.gameHas(.keyboard);
            if (hidden) raw.blankKey(record, l);
        },
        raw.mouse_kind => {
            const m = raw.mouseOf(record, l) orelse return;
            var hide: raw.MouseHide = .{ .motion = !self.router.gameHas(.mouse) };
            hide.wheel = hide.motion;
            for (input.members(Ui.MouseButton)) |b| {
                const bit = input.bitOf(b);
                if (m.down & bit != 0 and !self.router.gameSees(.mouseButton(b))) hide.buttons |= bit;
                if (m.up & bit != 0 and !self.router.gameHad(.mouseButton(b))) hide.buttons |= bit;
            }
            raw.stripMouse(record, l, hide);
        },
        else => {},
    }
}

// The window thread

fn onMessage(ctx: *anyopaque, m: *const Message) ?isize {
    const a: *Attached = @ptrCast(@alignCast(ctx));
    const self = a.input;
    _ = self.messages_taken.fetchAdd(1, .monotonic);
    if (m.msg == self.task_msg and m.msg != 0) {
        switch (@as(Task, @fromBackingInt(m.wparam))) {
            .release => self.replay(a),
            .ime => if (self.ime) |i| i.apply(a.handle),
            .focus => if (self.focus) |f| f.onTask(a),
            .run => if (self.listener.run) |f| f(self.listener.ctx),
            .cursor => self.applyCursor(),
            .moved => self.tellMoved(a),
            .leave => {
                self.cursor_want.store(.game, .release);
                self.applyCursor();
                self.replay(a);
                if (self.ime) |i| i.leave(a.handle);
                if (self.focus) |f| f.leave(a);
            },
            _ => {},
        }
        return 0;
    }
    if (self.focus) |f| if (f.onMessage(a, m)) |result| return result;
    if (bypass.active()) return null;
    if (m.msg == M.WM_SETCURSOR and self.cursor_applied != .game and m.lparam & 0xFFFF == M.HTCLIENT) {
        bypass.begin();
        defer bypass.end();
        window.showCursor(if (self.cursor_applied == .shown) M.IDC_ARROW else null);
        return 1;
    }
    if (m.msg == M.WM_INPUT) return self.rawInput(a, m);

    // It's locked, so this only comes from resetting its position
    if (m.msg == M.WM_MOUSEMOVE and self.cursor_want.load(.acquire) == .hidden and !self.router.gameHas(.mouse)) return 0;

    const origin: Origin = .{ .window = windowOf(m.window), .time = @bitCast(M.GetMessageTime()), .source = .messages };
    const translated = a.translator.translate(m) orelse {
        const device = messages.deviceOf(m.msg) orelse return null;
        if (self.router.gameHas(device)) return null;
        return swallowed(m);
    };
    const seen = switch (translated) {
        .press => |p| self.router.press(origin, p.control, p.down, p.repeat),
        .axis => |x| self.router.axis(origin, x.control, x.value),
        .text => |c| self.router.text(origin, c),
        .cursor => |point| seen: {
            const screen = screenOf(m.window, point);
            if (self.isFrozen(point) or self.isFrozen(screen)) return 0;
            break :seen self.router.cursor(origin, point, screen);
        },
        .leave, .focus => return null,
    };
    if (!seen) return swallowed(m);
    a.held.observe(m);
    return self.stripped(a, m);
}

/// Whether it's where the game's told the cursor is, so a move there is one it made itself.
fn isFrozen(self: *const Input, at: math.Point) bool {
    return !self.router.gameHas(.mouse) and std.meta.eql(at, unpack(self.cursor.load(.acquire)));
}

/// Tells the game of its own cursor move, as Windows would. SDL's only knows where it is by this.
fn tellMoved(self: *Input, a: *Attached) void {
    if (self.router.gameHas(.mouse)) return;
    const at = unpack(self.cursor.load(.acquire));
    var p: F.POINT = .{ .x = at.x, .y = at.y };
    var rect: F.RECT = .{};
    if (!sys.ok(Gdi.ScreenToClient(a.handle, &p)) or !sys.ok(M.GetClientRect(a.handle, &rect))) return;
    // It'd be another window's
    if (p.x < 0 or p.y < 0 or p.x >= rect.right or p.y >= rect.bottom) return;
    const place = (@as(isize, p.y) << 16) | @as(isize, p.x);
    a.held.mouse_lparam = place;
    _ = a.subclass.callOriginal(M.WM_MOUSEMOVE, 0, place);
}

fn screenOf(w: Handle, point: math.Point) math.Point {
    return window.toScreen(w, point);
}

/// Hides a message from the game. Alt+F4 and the IME still work.
fn swallowed(m: *const Message) isize {
    if (messages.isIme(m.msg)) return window.defaultProc(m);
    const alt = m.lparam & (1 << 29) != 0;
    const repeat = m.lparam & (1 << 30) != 0;
    if (m.msg == M.WM_SYSKEYDOWN and m.wparam == @backingInt(K.VIRTUAL_KEY.VK_F4) and alt and !repeat) _ = window.post(m.window, M.WM_SYSCOMMAND, M.SC_CLOSE, 0);
    return 0;
}

/// A mouse message without held buttons and modifiers the game doesn't own, as SDL treats those as presses.
fn stripped(self: *Input, a: *Attached, m: *const Message) ?isize {
    if (m.msg < M.WM_MOUSEMOVE or m.msg > M.WM_MOUSEHWHEEL) return null;
    const hidden: u32 = @bitCast(sys.Win32.System.SystemServices.MODIFIERKEYS_FLAGS{
        .MK_LBUTTON = !self.gameHolds(.mouseButton(.left)),
        .MK_RBUTTON = !self.gameHolds(.mouseButton(.right)),
        .MK_MBUTTON = !self.gameHolds(.mouseButton(.middle)),
        .MK_XBUTTON1 = !self.gameHolds(.mouseButton(.x1)),
        .MK_XBUTTON2 = !self.gameHolds(.mouseButton(.x2)),
        .MK_SHIFT = !self.gameHolds(.key(.leftShift)) and !self.gameHolds(.key(.rightShift)),
        .MK_CONTROL = !self.gameHolds(.key(.leftCtrl)) and !self.gameHolds(.key(.rightCtrl)),
    });
    if (m.wparam & hidden == 0) return null;
    return a.subclass.callOriginal(m.msg, m.wparam & ~@as(usize, hidden), m.lparam);
}

fn gameHolds(self: *const Input, control: Control) bool {
    return self.router.ownerOf(control) == Router.game;
}

fn rawInput(self: *Input, a: *Attached, m: *const Message) ?isize {
    var buf: [raw.max_size]u8 align(8) = undefined;
    const record = blk: {
        bypass.begin();
        defer bypass.end();
        break :blk raw.read(RawInput.GetRawInputData, m.lparam, &buf) orelse return null;
    };
    const origin: Origin = .{ .window = windowOf(m.window), .time = @bitCast(M.GetMessageTime()), .source = .rawInput };
    switch (self.routeRecord(origin, record, raw.native)) {
        // Windows frees it
        .none => return window.defaultProc(m),
        .all => a.raw_held.observe(record, raw.native),
        .some => |hide| {
            raw.stripMouse(record, raw.native, hide);
            a.raw_held.observe(record, raw.native);
        },
    }
    return null;
}

/// Sends releases for keys the window lost while held, through each API it uses.
fn replay(self: *Input, a: *Attached) void {
    for (&self.releases, 0..) |*word, w| {
        var bits = word.swap(0, .acq_rel);
        while (bits != 0) : (bits &= bits - 1) {
            const control = Control.fromIndex(@intCast(w * 64 + @ctz(bits)));
            if (a.held.take(control)) |up| _ = a.subclass.callOriginal(up.msg, up.wparam, up.lparam);
            var one: raw.Held = .{};
            a.raw_held.take(control, &one);
            var buf: [raw.max_size]u8 align(8) = undefined;
            while (one.nextRelease(&buf, raw.native)) |record| {
                @memcpy(self.synthetic[0..record.len], record);
                self.synthetic_len = @intCast(record.len);
                _ = a.subclass.callOriginal(M.WM_INPUT, 0, @bitCast(@intFromPtr(&self.synthetic)));
                self.synthetic_len = 0;
            }
        }
    }
}

/// Applies the wanted cursor, on the window thread. Keeps the game's `ShowCursor` count right when giving it back.
fn applyCursor(self: *Input) void {
    const want = self.cursor_want.load(.acquire);
    if (want == self.cursor_applied) return;
    bypass.begin();
    defer bypass.end();
    if (self.cursor_applied == .game) {
        self.cursor_count = M.ShowCursor(sys.of(true));
        self.game_cursor = .{ .count = self.cursor_count - 1 };
    }
    self.cursor_applied = want;
    switch (want) {
        .game => {
            const game = self.game_cursor;
            while (self.cursor_count > game.count) self.cursor_count = M.ShowCursor(sys.of(false));
            while (self.cursor_count < game.count) self.cursor_count = M.ShowCursor(sys.of(true));
            if (game.set) _ = M.SetCursor(game.shape);
            return;
        },
        .shown => while (self.cursor_count < 0) {
            self.cursor_count = M.ShowCursor(sys.of(true));
        },
        .hidden => while (self.cursor_count >= 0) {
            self.cursor_count = M.ShowCursor(sys.of(false));
        },
    }
    window.showCursor(if (want == .shown) M.IDC_ARROW else null);
}

/// Whether the game's cursor changes are held back.
fn holdsCursor(self: *const Input) bool {
    return !bypass.active() and self.cursor_applied != .game and os.thread.currentId() == self.window_thread.load(.acquire);
}

// Gates, on the game's threads

fn gate(self: *Input, comptime Of: type, base: usize, comptime name: []const u8) void {
    const at = os.module.findExport(base, name) orelse return log.warn("no {s} to hide input from", .{name});
    _ = Of.add(self, at, input.hooking) catch |err| log.warn("can't hide {s} from the game: {t}", .{ name, err });
}

fn realCursor() ?math.Point {
    bypass.begin();
    defer bypass.end();
    var p: F.POINT = .{};
    return if (sys.ok(M.GetCursorPos(&p))) .{ .x = p.x, .y = p.y } else null;
}

/// Whether the game mustn't see `vk` held.
fn hidesVk(self: *const Input, vk: i32) bool {
    if (vk < 0 or vk > 255 or bypass.active()) return false;
    // Windows.Gaming.Input's gamepad keys
    if (vk >= 0xC3 and vk <= 0xDA) return !self.router.gameHas(.pad);
    const controls = messages.controlsOfVk(@intCast(vk));
    if (controls.len == 0) return false;
    for (controls) |c| if (self.router.gameSees(c)) return false;
    return true;
}

fn getKeyState(self: *Input, original: K.GetKeyState_fn, vk: i32) i16 {
    if (self.hidesVk(vk)) return 0;
    return original(vk);
}

fn getKeyboardState(self: *Input, original: K.GetKeyboardState_fn, state: *u8) F.BOOL {
    const result = original(state);
    if (!sys.ok(result) or bypass.active()) return result;
    for (@as(*[256]u8, @ptrCast(state)), 0..) |*key, vk| {
        // The rest says whether it's toggled
        if (key.* & 0x80 != 0 and self.hidesVk(@intCast(vk))) key.* &= 0x01;
    }
    return result;
}

fn getCursorPos(self: *Input, original: M.GetCursorPos_fn, point: *F.POINT) F.BOOL {
    if (bypass.active() or self.router.gameHas(.mouse)) return original(point);
    const at = unpack(self.cursor.load(.acquire));
    point.* = .{ .x = at.x, .y = at.y };
    return sys.of(true);
}

fn setCursorPos(self: *Input, original: M.SetCursorPos_fn, x: i32, y: i32) F.BOOL {
    if (bypass.active() or self.router.gameHas(.mouse)) return original(x, y);
    const to = pack(.{ .x = x, .y = y });
    if (self.cursor.swap(to, .acq_rel) != to) _ = self.post(.moved);
    return sys.of(true);
}

fn showCursor(self: *Input, original: M.ShowCursor_fn, show: F.BOOL) i32 {
    if (!self.holdsCursor()) return original(show);
    self.game_cursor.count += if (sys.ok(show)) 1 else -1;
    return self.game_cursor.count;
}

fn setCursor(self: *Input, original: M.SetCursor_fn, cursor: M.HCURSOR) M.HCURSOR {
    if (!self.holdsCursor()) return original(cursor);
    const was = self.game_cursor.shape;
    self.game_cursor.shape = cursor;
    self.game_cursor.set = true;
    return was;
}

fn clipCursor(self: *Input, original: M.ClipCursor_fn, rect: ?*F.RECT) F.BOOL {
    if (bypass.active() or self.router.gameHas(.mouse)) return original(rect);
    // Applied once it has the mouse back
    self.clip_lock.lock();
    defer self.clip_lock.unlock();
    self.game_clip = if (rect) |r| r.* else null;
    return sys.of(true);
}

fn releaseClip(self: *Input) void {
    if (Clip.count() == 0) return;
    bypass.begin();
    defer bypass.end();
    self.clip_lock.lock();
    defer self.clip_lock.unlock();
    var rect: F.RECT = .{};
    self.game_clip = if (sys.ok(M.GetClipCursor(&rect))) rect else null;
    _ = M.ClipCursor(null);
}

fn restoreClip(self: *Input) void {
    if (Clip.count() == 0) return;
    bypass.begin();
    defer bypass.end();
    self.clip_lock.lock();
    defer self.clip_lock.unlock();
    _ = M.ClipCursor(if (self.game_clip) |*rect| rect else null);
}

fn getRawInputData(self: *Input, original: raw.GetData, handle: RawInput.HRAWINPUT, command: RawInput.RAW_INPUT_DATA_COMMAND_FLAGS, data: ?*anyopaque, size: *u32, header_size: u32) u32 {
    if (@as(usize, @bitCast(@backingInt(handle))) == @intFromPtr(&self.synthetic)) {
        const len: u32 = if (command == .RID_HEADER) @intCast(raw.native.header) else self.synthetic_len;
        const out = data orelse {
            size.* = len;
            return 0;
        };
        if (size.* < len) {
            size.* = len;
            return raw.failed;
        }
        @memcpy(@as([*]u8, @ptrCast(out))[0..len], self.synthetic[0..len]);
        return len;
    }
    const len = original(handle, command, data, size, header_size);
    if (command == .RID_INPUT and len != raw.failed and len != 0 and !bypass.active()) {
        if (data) |d| self.stripRecord(@as([*]u8, @ptrCast(d))[0..len], raw.native);
    }
    return len;
}

fn getRawInputBuffer(self: *Input, original: raw.GetBuffer, data: ?*RawInput.RAWINPUT, size: *u32, header_size: u32) u32 {
    const capacity = size.*;
    const count = original(data, size, header_size);
    const buffer: [*]u8 = @ptrCast(data orelse return count);
    if (count == raw.failed or bypass.active()) return count;
    const l = raw.bufferLayout();
    const Unheld = struct {
        input: *Input,
        layout: raw.Layout,
        origin: Origin,

        fn passes(k: @This(), record: []u8) bool {
            switch (k.input.routeRecord(k.origin, record, k.layout)) {
                .none => return false,
                .all => {},
                .some => |hide| raw.stripMouse(record, k.layout, hide),
            }
            return true;
        }
    };
    const origin: Origin = .{ .window = @bitCast(self.game_window.load(.acquire)), .time = @truncate(os.time.ticks()), .source = .rawInput };
    const left = raw.compact(buffer, count, l, Unheld{ .input = self, .layout = l, .origin = origin }, Unheld.passes);

    self.buffer_lock.lock();
    defer self.buffer_lock.unlock();
    var records: raw.Records = .{ .data = buffer, .left = left, .layout = l };
    while (records.next()) |record| self.buffer_held.observe(record, l);
    return left + self.buffer_pending.appendReleases(buffer[0..capacity], records.offset, l);
}

// Hooks each API when it loads, on the `loads` thread

fn hookDInput(ctx: *anyopaque, _: usize) void {
    hookApi(DInput, ctx, "dinput", "DirectInput 8");
}

fn hookGaming(ctx: *anyopaque, _: usize) void {
    hookApi(Gaming, ctx, "gaming", "Windows.Gaming.Input");
}

fn hookGameInput(ctx: *anyopaque, _: usize) void {
    hookApi(GameInput, ctx, "game_input", "GameInput");
}

fn hookApi(comptime Api: type, ctx: *anyopaque, comptime field: []const u8, comptime name: []const u8) void {
    const self: *Input = @ptrCast(@alignCast(ctx));
    const made = Api.create(self.allocator, &self.router) catch |err| {
        // Its DLL's there without it, so the game has none either
        if (err == error.NoGameInput) return;
        return log.warn("can't hide " ++ name ++ " from the game: {t}", .{err});
    };
    self.motors_lock.lock();
    defer self.motors_lock.unlock();
    @field(self, field).store(made, .release);
    if (@hasField(Api, "motors")) made.motors.stop(self.motors_stopped);
    log.debug("hiding " ++ name ++ " from the game too", .{});
}

fn hookImm(ctx: *anyopaque, base: usize) void {
    const self: *Input = @ptrCast(@alignCast(ctx));
    if (self.ime) |i| i.hookAt(base);
}

/// Once per DLL. Some forward to another's code, which gets one hook.
fn hookXInput(ctx: *anyopaque, base: usize) void {
    const self: *Input = @ptrCast(@alignCast(ctx));
    for ([_]?usize{ os.module.findExport(base, "XInputGetState"), os.module.findOrdinal(base, xinput.get_state_ex_ordinal) }) |target| {
        _ = PadState.add(self, target orelse continue, input.hooking) catch |err| log.warn("can't hide controllers from the game: {t}", .{err});
    }
    if (os.module.findExport(base, "XInputSetState")) |motors| {
        _ = PadMotors.add(self, motors, input.hooking) catch |err| log.warn("can't share controllers' motors with the game: {t}", .{err});
    }
    const keystroke = os.module.findExport(base, "XInputGetKeystroke") orelse return;
    _ = PadKeystroke.add(self, keystroke, input.hooking) catch |err| log.warn("can't hide controller keystrokes from the game: {t}", .{err});
}

/// Stops every controller's motors, or runs them as they were last set. Any thread.
pub fn stopMotors(self: *Input, on: bool) void {
    self.motors_lock.lock();
    defer self.motors_lock.unlock();
    self.motors_stopped = on;
    self.sender.stopMotors(on);
    inline for (.{ &self.gaming, &self.game_input }) |api| if (api.load(.acquire)) |a| a.motors.stop(on);
}

fn xinputSetState(self: *Input, original: Sender.SetState, user: u32, vibration: *Sender.Vibration) u32 {
    return self.sender.gameSets(original, user, vibration);
}

/// Hidden pads stay connected but at rest, so games don't ask for them back.
fn xinputGetState(self: *Input, original: xinput.GetState, user: u32, state: *xinput.State) u32 {
    const result = original(user, state);
    if (result != xinput.success or bypass.active() or user >= input.max_pads) return result;
    var hidden: u32 = 0;
    for (input.members(Ui.PadButton)) |b| {
        if (!self.router.gameSees(.padButton(user, b))) hidden |= input.padBitOf(b);
    }
    xinput.strip(&state.Gamepad, hidden, !self.router.gameHas(.pad));
    return result;
}

/// Hidden keystrokes are read and dropped, so they don't all arrive later.
fn xinputGetKeystroke(self: *Input, original: xinput.GetKeystroke, user: u32, reserved: u32, keystroke: *xinput.Keystroke) u32 {
    for (0..64) |_| {
        const result = original(user, reserved, keystroke);
        if (result != xinput.success or bypass.active() or !self.hidesKeystroke(keystroke)) return result;
    }
    return xinput.empty;
}

/// Pub for tests.
pub fn hidesKeystroke(self: *const Input, k: *const xinput.Keystroke) bool {
    const b = xinput.buttonOfKeystroke(k.VirtualKey) orelse return !self.router.gameHas(.pad);
    if (k.UserIndex >= input.max_pads) return !self.router.gameHas(.pad);
    return !self.router.gameSees(.padButton(k.UserIndex, b));
}

fn pack(at: math.Point) u64 {
    return (@as(u64, @as(u32, @bitCast(at.x))) << 32) | @as(u32, @bitCast(at.y));
}

fn unpack(value: u64) math.Point {
    return .{ .x = @bitCast(@as(u32, @truncate(value >> 32))), .y = @bitCast(@as(u32, @truncate(value))) };
}

fn windowOf(handle: Handle) usize {
    return @bitCast(@backingInt(handle));
}
