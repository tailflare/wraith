//! `Wraith.Input`: hooks the game's input and routes it to modes and bindings. Events come on the render thread as a frame starts.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const math = @import("lib_math");
const usage = @import("lib_usage");
const window = @import("lib_window");
const lib = @import("host_input");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const parks = @import("../parks.zig");
const Things = @import("../Things.zig");
const Store = @import("../settings/Store.zig");
const WindowThread = @import("WindowThread.zig");
const Fibers = @import("host_fibers").Fibers;
const Swapped = @import("lib_memory").Swapped;
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Input = @This();

const log = std.log.scoped(.input);
const M = os.sys.Win32.UI.WindowsAndMessaging;
const Atomic = os.atomic.Value;
const Control = lib.Control;
const Owner = lib.Owner;
const Router = lib.Router;
const Handle = window.Handle;
const devices = lib.members(W.InputDevice);

/// `fn(event: InputEvent) void`, as the API hands it over.
const Handler = @typeInfo(@TypeOf(W.Input.observe)).@"fn".param_types[1].?;

/// `fn(active: bool) void`.
const Changed = @typeInfo(@TypeOf(W.Input.pushMode)).@"fn".param_types[2].?;

a: std.mem.Allocator,

/// Null until `start`, or if hooking failed.
hooked: ?*lib.Input = null,

/// Where tasks go to be on the game window's thread.
window_thread: WindowThread,

/// Routes our own windows' input while nothing's hooked.
unhooked: Router,

/// For what follows. Never taken under `contexts_lock` or the router's.
lock: os.sync.Mutex = .{},

/// Whoever has an owner's id.
owners: std.hash_map.Auto(Owner, *Hearer) = .empty,

next_owner: Owner = 1,
observers: std.ArrayList(*Hearer) = .empty,

/// Pushed, the newest last, which counts.
modes: std.ArrayList(*Mode) = .empty,

active: ?*Mode = null,

/// Who has each of `devices`, as the router was last told.
holders: [devices.len]Owner = @splat(Router.game),

/// What the active mode says of the cursor, read each frame without `lock`.
cursor: Atomic(bool) = .init(false),

hold: Atomic(bool) = .init(false),

/// Best first. The router reads it on any thread, so don't take `lock` or call the router while holding this.
contexts_lock: os.sync.RwLock = .{},

contexts: std.ArrayList(*Context) = .empty,

/// A bit for each `Control` bound in an active context, so most presses skip `contexts_lock`.
bound: [(Control.count + 63) / 64]Atomic(u64) = @splat(.init(0)),

/// Routed input for the next frame.
queue: Swapped(Router.Event, 8192),

/// The list `deliver` goes through, reused. Render thread only.
telling: std.ArrayList(*Hearer) = .empty,

/// Our windows, for focus.
ours_lock: os.sync.Mutex = .{},

ours: std.ArrayList(Handle) = .empty,

/// The ones that belong to tools.
tools: std.ArrayList(Handle) = .empty,

/// Which text box has the keyboard. `typing_lock` is taken inside the router's lock, and takes no others.
typing_game: Atomic(W.TextBox) = .init(.none),

typing_lock: os.sync.Mutex = .{},
typing_ours: std.array_hash_map.Auto(usize, W.TextBox) = .empty,

/// Frames delivered, and the first a `pauseBindings` doesn't cover.
delivered: Atomic(u64) = .init(0),

paused_until: Atomic(u64) = .init(0),

/// Frames to be shown before the game's told it's lost focus, 0 when it's not losing it.
losing: Atomic(u32) = .init(0),

game_mouse: Things.Newest(W.GameMouse, unheardMouse),
pads_withheld: Things.Newest(bool, unheard),

/// What plugins run the controllers' motors at.
rumbles: std.ArrayList(*Rumble) = .empty,

/// Who has every motor stopped, guarded by `stops_lock`.
stops: std.ArrayList(*RumbleStop) = .empty,
stops_lock: os.sync.Mutex = .{},

/// Other UIs over the game, guarded by `others_lock`.
others: std.ArrayList(*OtherUi) = .empty,
others_lock: os.sync.Mutex = .{},

/// From our drawing of a frame till it's shown, so what's drawn meanwhile is over ours.
presenting: Atomic(bool) = .init(false),

/// Our overlay goes over `others`, and not under. Guarded by `others_lock`, like the next four.
is_over: bool = true,

/// Our overlay's drawn in this frame already, before one of `others`.
is_drawn: bool = false,

/// It's to be drawn after the last of `others`.
is_owed: bool = false,

was_dragging: bool = false,

/// Frames left for one of `others` to say a press is on it. One over a window that wasn't in front only hears of the mouse after.
press_left: u8 = 0,

/// Our overlay's last frame, null with nothing to draw. Guarded by the render lock.
built: ?Built = null,

/// One of `others` has the mouse. Changed under `lock`.
other_has_mouse: Atomic(bool) = .init(false),

/// The value of `pads_withheld` when modes last changed. Guarded by `lock`.
pads_game: bool = false,

/// The last window that couldn't be attached to, so it isn't tried each frame. The render thread's.
refused: ?Handle = null,

/// Set while one of our windows routes its own input, so it gets events back instead of queuing them.
threadlocal var taking: ?*?W.InputEvent = null;

fn unheard(_: ?bool) void {}

fn unheardMouse(_: ?W.GameMouse) void {}

/// Don't move it after this. Hooks nothing until `start`.
pub fn init(i: *Input, a: std.mem.Allocator, fibers: *Fibers) void {
    i.* = .{
        .a = a,
        .window_thread = undefined,
        .unhooked = .{ .sink = .{ .ctx = i, .func = onRouted }, .claim = .{ .ctx = i, .func = claim } },
        .queue = .{ .a = a },
        .game_mouse = .{ .a = a },
        .pads_withheld = .{ .a = a },
    };
    i.window_thread.init(fibers, &i.hooked);
}

/// Hooks what the game reads input through.
pub fn start(i: *Input) void {
    // Tests don't use real controllers, as their sticks would add events
    i.hooked = lib.Input.create(i.a, .{ .ctx = i, .event = onRouted, .claim = claim, .isOurs = isOursAt, .losing = gameLosing, .run = runTasks }, .{ .pads = !builtin.is_test }) catch |err| {
        return log.warn("can't share input with the game: {t}", .{err});
    };
}

/// Call once no plugins or windows are left. False if a call is stuck in a hook.
pub fn deinit(i: *Input) bool {
    if (i.hooked) |h| if (!h.destroy()) return false;
    i.owners.deinit(i.a);
    i.observers.deinit(i.a);
    i.modes.deinit(i.a);
    i.contexts.deinit(i.a);
    i.queue.deinit();
    i.telling.deinit(i.a);
    i.ours.deinit(i.a);
    i.tools.deinit(i.a);
    i.typing_ours.deinit(i.a);
    i.game_mouse.deinit();
    i.pads_withheld.deinit();
    i.rumbles.deinit(i.a);
    i.stops.deinit(i.a);
    i.others.deinit(i.a);
    return true;
}

/// Where everything's routed.
pub fn router(i: *Input) *Router {
    return if (i.hooked) |h| &h.router else &i.unhooked;
}

/// What the game presents to, once it's seen.
pub fn gameWindow(i: *const Input) ?Handle {
    return if (i.hooked) |h| h.gameWindow() else null;
}

fn focus(i: *const Input) ?*lib.Focus {
    return if (i.hooked) |h| h.focus else null;
}

// Frames, on the render thread

/// The game presents to `w`.
pub fn attach(i: *Input, w: Handle) void {
    const h = i.hooked orelse return;
    if (h.gameWindow() == w or i.refused == w or os.sys.isNull(w)) return;
    h.attach(w) catch |err| {
        i.refused = w;
        return log.warn("can't see the game window's input: {t}", .{err});
    };
    i.window_thread.attached();
}

/// Call at the start of a frame. Sends queued input to observers and its receivers.
pub fn deliver(i: *Input) void {
    const frame = i.delivered.fetchAdd(1, .acq_rel) + 1;
    if (i.hooked) |h| {
        h.settleButtons();
        h.settleCursor();
        h.sender.settle();
        const held = i.hold.load(.acquire);
        h.wantCursor(if (held) .hidden else if (i.cursor.load(.acquire) or h.isBehind()) .shown else .game);
        h.holdCursor(held and h.isInFront());
        // Focus steps toward what it should be each frame
        if (h.focus) |f| f.tick();
    }
    i.withholdPads(i.pads_withheld.get() orelse false);
    i.settleOthers();
    i.presenting.store(true, .release);
    const events = i.queue.take();
    i.window_thread.retry();
    if (events.len == 0) return;
    {
        i.lock.lock();
        defer i.lock.unlock();
        i.telling.clearRetainingCapacity();
        for (i.observers.items) |h| i.tell(h, frame);
        for (events) |*e| if (e.input.to == .mode or e.input.to == .binding) if (i.owners.get(e.owner)) |h| {
            e.input.plugin = .from(h.thing.things.id);
        }
        for (events) |*e| for ([_]Owner{ e.owner, e.also }) |owner| if (i.owners.get(owner)) |h| i.tell(h, frame);
    }
    for (i.telling.items) |h| {
        h.hear(events);
        h.thing.unref();
    }
}

/// Gives the mouse to another UI that's over ours, or takes it back. Not in the middle of a drag.
fn settleOthers(i: *Input) void {
    const has = has: {
        i.others_lock.lock();
        defer i.others_lock.unlock();
        if (i.others.items.len == 0) break :has false;
        var any = false;
        for (i.others.items) |o| {
            any = any or (o.has_drawn and o.is_under_mouse);
            o.is_awaited = o.has_drawn and o.is_after;
            o.has_drawn = false;
        }
        const is_dragging = isDragging();
        if (is_dragging and !i.was_dragging) i.press_left = 4;
        i.was_dragging = is_dragging;
        if (i.press_left != 0) {
            i.press_left = if (any) 0 else i.press_left - 1;
            if (any) i.is_over = false;
        }
        if (is_dragging) return;
        break :has any and !i.is_over and !i.hold.load(.acquire) and !i.isUnderOurs();
    };
    const turn = turn: {
        i.lock.lock();
        defer i.lock.unlock();
        if (i.other_has_mouse.load(.acquire) == has) return;
        i.other_has_mouse.store(has, .release);
        break :turn i.settle();
    };
    turn.tell();
}

/// Our overlay goes over other UIs.
pub fn raise(i: *Input) void {
    i.others_lock.lock();
    defer i.others_lock.unlock();
    i.is_over = true;
    i.press_left = 0;
}

/// Our overlay's frame is built. Whether to draw it now, or `OtherUi` has or will.
pub fn drawsNow(i: *Input) bool {
    i.others_lock.lock();
    defer i.others_lock.unlock();
    if (i.is_drawn) return false;
    if (!i.is_over) return true;
    for (i.others.items) |o| i.is_owed = i.is_owed or o.is_awaited;
    return !i.is_owed;
}

pub const Built = struct { ctx: *anyopaque, draw: *const fn (ctx: *anyopaque) void };

/// Tests set it to stand for a button that's down.
var dragging_for_tests = false;

pub fn setDraggingForTests(on: bool) void {
    dragging_for_tests = on;
}

/// A mouse button's really down.
fn isDragging() bool {
    if (builtin.is_test) return dragging_for_tests;
    lib.bypass.begin();
    defer lib.bypass.end();
    return for (lib.messages.button_vks) |vk| {
        if (os.sys.Win32.UI.Input.KeyboardAndMouse.GetAsyncKeyState(vk) < 0) break true;
    } else false;
}

/// The cursor's over a window of ours.
fn isUnderOurs(i: *Input) bool {
    lib.bypass.begin();
    defer lib.bypass.end();
    return i.isOurs(window.underCursor() orelse return false);
}

/// No mode has the controllers while `on`.
fn withholdPads(i: *Input, on: bool) void {
    const turn = turn: {
        i.lock.lock();
        defer i.lock.unlock();
        if (i.pads_game == on) return;
        i.pads_game = on;
        break :turn i.settle();
    };
    turn.tell();
}

/// Under `lock`.
fn tell(i: *Input, h: *Hearer, frame: u64) void {
    if (h.told == frame) return;
    i.telling.append(i.a, h) catch return;
    h.told = frame;
    h.thing.ref();
}

/// A frame's been shown.
pub fn shown(i: *Input) void {
    i.presenting.store(false, .release);
    {
        i.others_lock.lock();
        defer i.others_lock.unlock();
        i.is_drawn = false;
        i.is_owed = false;
    }
    const left = i.losing.load(.acquire);
    if (left == 0) return;
    // Another focus loss meanwhile starts this again
    if (i.losing.cmpxchgStrong(left, left - 1, .acq_rel, .monotonic) == null and left == 1) if (i.focus()) |f| f.letGo();
}

/// Delays telling the game it lost focus until a frame has been shown, as it may stop drawing then. On its window's thread.
fn gameLosing(ctx: *anyopaque) void {
    const i: *Input = @ptrCast(@alignCast(ctx));
    i.queue.post(.{ .owner = Router.nobody, .input = .{ .what = .of(.focusLost), .to = .nobody, .time = @truncate(os.time.ticks()), .source = .messages } });
    // Twice, so a frame starts after the event's queued
    if (i.delivered.load(.acquire) != 0) return i.losing.store(2, .release);
    if (i.focus()) |f| f.letGo();
}

/// On the game window's thread.
fn runTasks(ctx: *anyopaque) void {
    const i: *Input = @ptrCast(@alignCast(ctx));
    i.window_thread.run();
}

// Routing, under the router's lock

fn onRouted(ctx: *anyopaque, e: *const Router.Event) void {
    const i: *Input = @ptrCast(@alignCast(ctx));
    if (e.owner == Router.ours) if (taking) |t| {
        t.* = e.input;
        return;
    }
    i.queue.post(e.*);
}

fn claim(ctx: *anyopaque, control: Control, mods: Ui.Mods, origin: *const lib.Origin) ?Router.Claimed {
    const i: *Input = @ptrCast(@alignCast(ctx));
    if (i.delivered.load(.acquire) < i.paused_until.load(.acquire)) return null;
    const at = control.index();
    if (i.bound[at / 64].load(.acquire) & (@as(u64, 1) << @intCast(at % 64)) == 0) return null;
    const typing = i.typingAt(origin);
    const in_tool = i.isToolAt(origin);
    i.contexts_lock.lockShared();
    defer i.contexts_lock.unlockShared();
    for (i.contexts.items) |c| {
        if (!c.enabled) continue;
        for (c.bindings.items) |b| {
            if (!b.hearsIn(typing) or !(b.in_tools or !in_tool)) continue;
            for (b.chords) |chord| {
                const fits = if (b.held) @as(u8, @bitCast(chord.mods)) & ~@as(u8, @bitCast(mods)) == 0 else chord.mods == mods;
                if (chord.control == control and fits) return .{ .owner = b.hearer.owner, .through = b.passthrough };
            }
        }
    }
    return null;
}

/// Under `contexts_lock`, held to write.
fn rebound(i: *Input) void {
    var bits: [@typeInfo(@FieldType(Input, "bound")).array.len]u64 = @splat(0);
    for (i.contexts.items) |c| if (c.enabled) for (c.bindings.items) |b| for (b.chords) |chord| {
        const at = chord.control.index();
        bits[at / 64] |= @as(u64, 1) << @intCast(at % 64);
    }
    for (&i.bound, bits) |*word, v| word.store(v, .release);
}

/// A key setting changed, so update the bindings that use it.
pub fn keysChanged(i: *Input) void {
    i.contexts_lock.lock();
    defer i.contexts_lock.unlock();
    for (i.contexts.items) |c| for (c.bindings.items) |b| if (b.key) |k| {
        // Without the room for them, it has none
        const now = c.thing.things.settings.store.keysOf(i.a, k) catch &.{};
        i.a.free(b.chords);
        b.chords = now;
    }
    i.rebound();
}

fn isOursAt(ctx: *anyopaque, w: Handle) bool {
    const i: *Input = @ptrCast(@alignCast(ctx));
    return i.isOurs(w);
}

// Our own windows. Any thread

pub fn isOurs(i: *Input, w: Handle) bool {
    i.ours_lock.lock();
    defer i.ours_lock.unlock();
    return std.mem.indexOfScalar(Handle, i.ours.items, w) != null;
}

/// Keeps the game active while `w` is.
pub fn addWindow(i: *Input, w: Handle, is_tool: bool) error{OutOfMemory}!void {
    i.ours_lock.lock();
    defer i.ours_lock.unlock();
    if (is_tool) try i.tools.ensureUnusedCapacity(i.a, 1);
    try i.ours.append(i.a, w);
    if (is_tool) i.tools.appendAssumeCapacity(w);
}

/// Before it's destroyed. `main` is its tool's main window, if it's another of a tool's.
pub fn removeWindow(i: *Input, w: Handle, main: ?Handle) void {
    // While it's still ours
    if (i.focus()) |f| f.ourWindowClosing(w, main);
    i.setTypingIn(w, .none);
    i.ours_lock.lock();
    defer i.ours_lock.unlock();
    if (std.mem.indexOfScalar(Handle, i.ours.items, w)) |at| _ = i.ours.swapRemove(at);
    if (std.mem.indexOfScalar(Handle, i.tools.items, w)) |at| _ = i.tools.swapRemove(at);
}

fn isToolAt(i: *Input, origin: *const lib.Origin) bool {
    if (!origin.ours) return false;
    i.ours_lock.lock();
    defer i.ours_lock.unlock();
    for (i.tools.items) |w| if (valueOf(w) == origin.window) return true;
    return false;
}

/// Sets the state of any text box focused in it.
pub fn setTypingIn(i: *Input, w: Handle, box: W.TextBox) void {
    i.typing_lock.lock();
    defer i.typing_lock.unlock();
    if (box == .none) _ = i.typing_ours.swapRemove(valueOf(w)) else i.typing_ours.put(i.a, valueOf(w), box) catch {};
}

/// What a text box is doing where `origin` was sent.
fn typingAt(i: *Input, origin: *const lib.Origin) W.TextBox {
    if (!origin.ours) return i.typing_game.load(.acquire);
    i.typing_lock.lock();
    defer i.typing_lock.unlock();
    return i.typing_ours.get(origin.window) orelse .none;
}

pub fn windowActivated(i: *Input, w: Handle) void {
    if (i.focus()) |f| f.ourWindowActivated(w);
}

/// About to show, activated or not.
pub fn windowShown(i: *Input, w: Handle) void {
    if (i.focus()) |f| f.ourWindowShown(w);
}

/// Our window lost the focus to one of `thread`'s, from `WM_ACTIVATEAPP`'s lParam.
pub fn windowsDeactivated(i: *Input, thread: u32) void {
    if (i.focus()) |f| f.ourWindowsDeactivated(thread);
}

/// Routes a message sent to one of our windows. Bindings get it first, then the window.
pub fn routeOurs(i: *Input, w: Handle, got: lib.messages.Input, take: bool) ?W.InputEvent {
    const origin: lib.Origin = .{ .window = valueOf(w), .time = @bitCast(M.GetMessageTime()), .source = .messages, .ours = true };
    var taken: ?W.InputEvent = null;
    taking = if (take) &taken else null;
    defer taking = null;
    const r = i.router();
    switch (got) {
        .press => |p| _ = r.press(origin, p.control, p.down, p.repeat),
        .axis => |x| _ = r.axis(origin, x.control, x.value),
        .text => |c| _ = r.text(origin, c),
        .cursor => |p| {
            const s = window.toScreen(w, p);
            _ = r.cursor(origin, p, s);
        },
        .leave, .focus => {},
    }
    return taken;
}

fn valueOf(w: Handle) usize {
    return @bitCast(@backingInt(w));
}

// Who hears what

/// Something of a plugin's that hears input: an observer, a mode or a binding.
const Hearer = struct {
    thing: Things.Thing,
    input: *Input,
    handler: Things.Callback(Handler),

    /// Whose events it hears, or `nobody` for them all.
    owner: Owner = Router.nobody,

    /// What its plugin's handlers take.
    time: *usage.timing.Record,

    /// The last frame `deliver` listed it in.
    told: u64 = 0,

    /// Presses it's heard, a futex for `Binding.next`.
    presses: Atomic(u32) = .init(0),

    /// Its holder's reference, and that of whatever lists it.
    fn init(i: *Input, things: *Things, handler: Handler, end: *const fn (*Things.Thing) void, destroy: *const fn (*Things.Thing) void) error{OutOfMemory}!Hearer {
        const time = try usage.timing.find(things.id, .input, "");
        return .{ .time = time, .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .input = i, .handler = .init(things, handler) };
    }

    /// Gives it a new owner. Returned by `retire`. Call with `lock` held.
    fn register(h: *Hearer) error{OutOfMemory}!void {
        const i = h.input;
        if (i.owners.count() >= std.math.maxInt(Owner) - 3) return error.OutOfMemory;
        while (i.next_owner == Router.game or i.next_owner == Router.nobody or i.next_owner == Router.ours or i.owners.contains(i.next_owner)) i.next_owner +%= 1;
        try i.owners.put(i.a, i.next_owner, h);
        h.owner = i.next_owner;
        i.next_owner +%= 1;
    }

    /// Releases its owner. Keys it held stay hidden until they're released. Call with `lock` held.
    fn retire(h: *Hearer) void {
        _ = h.input.owners.remove(h.owner);
        if (h.input.hooked) |x| x.drop(h.owner) else h.input.unhooked.drop(h.owner);
    }

    const Round = struct { hearer: *Hearer, events: []const Router.Event };

    /// Handles the ones in `events` that are for it, in one go.
    fn hear(h: *Hearer, events: []const Router.Event) void {
        if (h.handler.enter()) h.thing.things.tasks.runTimed(Round{ .hearer = h, .events = events }, inside);
    }

    fn inside(r: Round) void {
        const h = r.hearer;
        const span = usage.timing.begin(h.time);
        var pressed: u32 = 0;
        for (r.events) |*e| {
            if (h.handler.isOver()) break;
            if (h.owner == Router.nobody or h.owner == e.owner or h.owner == e.also) {
                h.handler.invoke(.{e.input});
                if (e.input.what.get().? == .press) pressed += 1;
            }
        }
        _ = span.end();
        h.handler.leave();
        if (pressed > 0) h.wake(pressed);
    }

    /// Whatever waits on `presses` sees them.
    fn wake(h: *Hearer, pressed: u32) void {
        _ = h.presses.fetchAdd(pressed, .acq_rel);
        h.thing.things.tasks.futexWake(&h.presses.raw, std.math.maxInt(u32));
    }
};

const Observer = struct {
    hearer: Hearer,

    fn create(things: *Things, handler: Handler) error{ OutOfMemory, Closing }!*Observer {
        const i = &things.display.input;
        const o = try i.a.create(Observer);
        errdefer i.a.destroy(o);
        o.* = .{ .hearer = try .init(i, things, handler, end, destroy) };
        errdefer o.hearer.handler.forget();
        i.lock.lock();
        defer i.lock.unlock();
        try i.observers.ensureUnusedCapacity(i.a, 1);
        try things.add(&o.hearer.thing);
        i.observers.appendAssumeCapacity(&o.hearer);
        return o;
    }

    pub fn drop(o: *Observer) void {
        o.hearer.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const h = t.as(Hearer);
        {
            h.input.lock.lock();
            defer h.input.lock.unlock();
            _ = h.input.observers.orderedRemove(std.mem.indexOfScalar(*Hearer, h.input.observers.items, h).?);
        }
        h.handler.end();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const h = t.as(Hearer);
        h.input.a.destroy(@as(*Observer, @alignCast(@fieldParentPtr("hearer", h))));
    }
};

/// A mode on the stack.
const Mode = struct {
    hearer: Hearer,

    /// Under `lock`.
    mode: W.InputMode,

    changed: Things.Callback(Changed),

    fn create(things: *Things, mode: W.InputMode, changed: Changed, handler: Handler) error{ OutOfMemory, Closing }!*Mode {
        const i = &things.display.input;
        const m = try i.a.create(Mode);
        errdefer i.a.destroy(m);
        m.* = .{ .hearer = try .init(i, things, handler, end, destroy), .mode = mode, .changed = .init(things, changed) };
        errdefer m.hearer.handler.forget();
        errdefer m.changed.forget();
        const turn = next: {
            i.lock.lock();
            defer i.lock.unlock();
            try i.modes.ensureUnusedCapacity(i.a, 1);
            try m.hearer.register();
            things.add(&m.hearer.thing) catch |err| {
                m.hearer.retire();
                return err;
            };
            i.modes.appendAssumeCapacity(m);
            break :next i.settle();
        };
        turn.tell();
        return m;
    }

    pub fn set(m: *Mode, mode: W.InputMode) void {
        const i = m.hearer.input;
        const turn = next: {
            i.lock.lock();
            defer i.lock.unlock();
            m.mode = mode;
            break :next i.settle();
        };
        turn.tell();
    }

    pub fn isActive(m: *Mode) bool {
        const i = m.hearer.input;
        i.lock.lock();
        defer i.lock.unlock();
        return i.active == m;
    }

    pub fn drop(m: *Mode) void {
        m.hearer.thing.drop();
    }

    fn of(t: *Things.Thing) *Mode {
        return @alignCast(@fieldParentPtr("hearer", t.as(Hearer)));
    }

    /// The one before counts again, and is told. It isn't itself.
    fn end(t: *Things.Thing) void {
        const m = of(t);
        const i = m.hearer.input;
        const turn = next: {
            i.lock.lock();
            defer i.lock.unlock();
            _ = i.modes.orderedRemove(std.mem.indexOfScalar(*Mode, i.modes.items, m).?);
            m.hearer.retire();
            break :next i.settle();
        };
        m.changed.end();
        m.hearer.handler.end();
        turn.tell();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const m = of(t);
        m.hearer.input.a.destroy(m);
    }
};

/// Who to tell after unlocking, each with a reference.
const Turn = struct {
    lost: ?*Mode = null,
    got: ?*Mode = null,

    fn tell(t: Turn) void {
        for ([_]?*Mode{ t.lost, t.got }, [_]bool{ false, true }) |who, has| if (who) |m| {
            m.changed.call(.{has});
            m.hearer.thing.unref();
        }
    }
};

/// What `Api.holds` gives, in `a`.
fn listHolds(i: *Input, a: std.mem.Allocator) error{OutOfMemory}![]W.InputHold {
    var out: std.ArrayList(W.InputHold) = .empty;
    const blank: W.InputHold = .{ .kind = .mode, .plugin = .empty, .mode = .none, .ui = false, .active = false, .gameMouse = .none, .chords = .empty };
    var observers: std.ArrayList(W.InputHold) = .empty;
    {
        i.lock.lock();
        defer i.lock.unlock();
        for (i.modes.items) |m| {
            var h = blank;
            h.plugin = .from(try a.dupe(u8, m.hearer.thing.things.id));
            h.mode = .from(m.mode);
            h.active = i.active == m;
            try out.append(a, h);
        }
        for (i.observers.items) |o| {
            var h = blank;
            h.kind = .observer;
            h.plugin = .from(try a.dupe(u8, o.thing.things.id));
            try observers.append(a, h);
        }
    }
    {
        i.contexts_lock.lockShared();
        defer i.contexts_lock.unlockShared();
        for (i.contexts.items) |c| {
            var chords: std.Io.Writer.Allocating = .init(a);
            for (c.bindings.items) |b| for (b.chords) |chord| {
                if (chords.written().len > 0) chords.writer.writeAll(", ") catch return error.OutOfMemory;
                chords.writer.print("{f}", .{chord}) catch return error.OutOfMemory;
            }
            var h = blank;
            h.kind = .context;
            h.plugin = .from(try a.dupe(u8, c.thing.things.id));
            h.ui = c.ui;
            h.active = c.enabled;
            h.chords = .from(chords.written());
            try out.append(a, h);
        }
    }
    try out.appendSlice(a, observers.items);
    inline for (.{ .{ W.InputHoldKind.gameMouse, &i.game_mouse }, .{ W.InputHoldKind.padsWithheld, &i.pads_withheld } }) |said| {
        const kind, const list = said;
        list.lock.lock();
        defer list.lock.unlock();
        for (list.all.items, 0..) |s, at| {
            var h = blank;
            h.kind = kind;
            h.plugin = .from(try a.dupe(u8, s.thing.things.id));
            h.active = at == list.all.items.len - 1;
            if (kind == .gameMouse) h.gameMouse = .from(s.value);
            try out.append(a, h);
        }
    }
    i.stops_lock.lock();
    defer i.stops_lock.unlock();
    for (i.stops.items) |s| {
        var h = blank;
        h.kind = .rumbleStopped;
        h.plugin = .from(try a.dupe(u8, s.thing.things.id));
        h.active = true;
        try out.append(a, h);
    }
    return out.items;
}

/// Gives each device to the newest mode, or the game, and notifies modes that changed. Under `lock`.
fn settle(i: *Input) Turn {
    const best = i.modes.getLastOrNull();
    const mode: W.InputMode = if (best) |m| m.mode else .{};
    i.cursor.store(mode.cursor, .release);
    i.hold.store(mode.holdMouse, .release);
    for (devices, &i.holders) |device, *holder| {
        const takes = switch (device) {
            .keyboard => mode.takes.keyboard,
            .mouse => mode.takes.mouse and !i.other_has_mouse.load(.acquire),
            .pad => mode.takes.pads and !i.pads_game,
            else => false,
        };
        const owner = if (takes) best.?.hearer.owner else Router.game;
        if (holder.* == owner) continue;
        holder.* = owner;
        if (i.hooked) |h| h.capture(device, owner) else i.unhooked.capture(device, owner);
    }
    const was = i.active;
    if (best == was) return .{};
    i.active = best;
    var t: Turn = .{};
    // Still pushed, so a newer one came
    if (was) |m| if (std.mem.indexOfScalar(*Mode, i.modes.items, m) != null) {
        m.hearer.thing.ref();
        t.lost = m;
    }
    if (best) |m| {
        m.hearer.thing.ref();
        t.got = m;
    }
    return t;
}

const Binding = struct {
    hearer: Hearer,

    /// Any of these triggers it. Empty while its key setting is. Guarded by `contexts_lock`.
    chords: []const lib.Chord,

    key: ?Store.Key,
    while_typing: bool,
    undoes: bool,
    in_tools: bool,
    held: bool,
    passthrough: bool,

    /// Listing it, null once it isn't. Under `contexts_lock`.
    context: ?*Context,

    /// Ended, so `next` gives up.
    unbound: Atomic(bool) = .init(false),

    const To = struct { chord: ?lib.Chord = null, key: ?Store.Key = null };

    fn create(c: *Context, to: To, options: W.BindOptions, handler: Handler) error{ OutOfMemory, Closing }!*Binding {
        const i = c.input;
        const things = c.thing.things;
        const chords = if (to.key) |k| try things.settings.store.keysOf(i.a, k) else try i.a.dupe(lib.Chord, &.{to.chord.?});
        errdefer i.a.free(chords);
        const b = try i.a.create(Binding);
        errdefer i.a.destroy(b);
        b.* = .{ .hearer = try .init(i, things, handler, end, destroy), .chords = chords, .key = to.key, .while_typing = options.whileTyping, .undoes = options.undoes, .in_tools = options.inTools, .held = options.held, .passthrough = options.passthrough, .context = null };
        errdefer b.hearer.handler.forget();
        {
            i.lock.lock();
            defer i.lock.unlock();
            try b.hearer.register();
        }
        errdefer {
            i.lock.lock();
            b.hearer.retire();
            i.lock.unlock();
        }
        i.contexts_lock.lock();
        defer i.contexts_lock.unlock();
        if (c.over) return error.Closing;
        try c.bindings.ensureUnusedCapacity(i.a, 1);
        try things.add(&b.hearer.thing);
        c.bindings.appendAssumeCapacity(b);
        b.context = c;
        i.rebound();
        return b;
    }

    /// Whether it takes its chord where a text box is doing that.
    fn hearsIn(b: *const Binding, box: W.TextBox) bool {
        return switch (box) {
            .none => true,
            .typing => b.while_typing or b.undoes,
            else => b.while_typing,
        };
    }

    pub fn drop(b: *Binding) void {
        b.hearer.thing.drop();
    }

    pub fn next(b: *Binding) W.InputError {
        b.hearer.thing.ref();
        defer b.hearer.thing.unref();
        const seen = b.hearer.presses.load(.acquire);
        while (b.hearer.presses.load(.acquire) == seen) {
            if (b.unbound.load(.acquire)) return .Unbound;
            if (!b.hearer.thing.things.tasks.futexWait(&b.hearer.presses.raw, seen, -1, true)) return .Cancelled;
        }
        return if (b.unbound.load(.acquire)) .Unbound else @fromBackingInt(0);
    }

    pub fn nextAsync(b: *Binding) Skry.Promise(W.InputError) {
        return parks.later(b.hearer.thing.things.tasks, next, .{b});
    }

    fn of(t: *Things.Thing) *Binding {
        return @alignCast(@fieldParentPtr("hearer", t.as(Hearer)));
    }

    fn end(t: *Things.Thing) void {
        const b = of(t);
        const i = b.hearer.input;
        const listed = listed: {
            i.contexts_lock.lock();
            defer i.contexts_lock.unlock();
            const c = b.context orelse break :listed false;
            _ = c.bindings.orderedRemove(std.mem.indexOfScalar(*Binding, c.bindings.items, b).?);
            b.context = null;
            i.rebound();
            break :listed true;
        };
        {
            i.lock.lock();
            defer i.lock.unlock();
            b.hearer.retire();
        }
        b.hearer.handler.end();
        b.unbound.store(true, .release);
        b.hearer.wake(1);
        if (listed) t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const b = of(t);
        b.hearer.input.a.free(b.chords);
        b.hearer.input.a.destroy(b);
    }
};

const Context = struct {
    thing: Things.Thing,
    input: *Input,
    ui: bool,

    // Under `contexts_lock`
    enabled: bool = false,
    over: bool = false,
    bindings: std.ArrayList(*Binding) = .empty,

    fn create(things: *Things, ui: bool) error{ OutOfMemory, Closing }!*Context {
        const i = &things.display.input;
        const c = try i.a.create(Context);
        errdefer i.a.destroy(c);
        c.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .input = i, .ui = ui };
        i.contexts_lock.lock();
        defer i.contexts_lock.unlock();
        try i.contexts.ensureUnusedCapacity(i.a, 1);
        try things.add(&c.thing);
        // UI ones first, then the newest
        var at: usize = 0;
        if (!ui) while (at < i.contexts.items.len and i.contexts.items[at].ui) : (at += 1) {}
        i.contexts.insertAssumeCapacity(at, c);
        return c;
    }

    pub fn bind(c: *Context, chord: Ui.Chord, options: W.BindOptions, handler: Handler) W.InputError.Error!W.Binding {
        return c.bindTo(if (if (options.held) lib.Chord.held(chord) else lib.Chord.of(chord)) |x| .{ .chord = x } else null, options, handler);
    }

    pub fn bindKey(c: *Context, T: Skry.TypeId, field: skry.String, options: W.BindOptions, handler: Handler) skry.Result(W.InputError, W.Binding) {
        return .from(c.bindTo(if (c.thing.things.settings.keyIn(T.name.slice(), field.slice())) |k| .{ .key = k } else null, options, handler));
    }

    pub fn bindKeyNamed(c: *Context, setting: []const u8, options: W.BindOptions, handler: Handler) W.InputError.Error!W.Binding {
        return c.bindTo(if (c.thing.things.settings.keyNamed(setting)) |k| .{ .key = k } else null, options, handler);
    }

    fn bindTo(c: *Context, to: ?Binding.To, options: W.BindOptions, handler: Handler) W.InputError.Error!W.Binding {
        const b = Binding.create(c, to orelse {
            handler.drop();
            return error.Invalid;
        }, options, handler) catch {
            handler.drop();
            return error.Unloading;
        };
        return W.Binding.from(b);
    }

    pub fn enable(c: *Context, on: bool) void {
        c.input.contexts_lock.lock();
        defer c.input.contexts_lock.unlock();
        c.enabled = on and !c.over;
        c.input.rebound();
    }

    pub fn isEnabled(c: *Context) bool {
        c.input.contexts_lock.lockShared();
        defer c.input.contexts_lock.unlockShared();
        return c.enabled;
    }

    pub fn drop(c: *Context) void {
        c.thing.drop();
    }

    /// Its bindings go with it.
    fn end(t: *Things.Thing) void {
        const c = t.as(Context);
        const i = c.input;
        var bindings = mine: {
            i.contexts_lock.lock();
            defer i.contexts_lock.unlock();
            _ = i.contexts.orderedRemove(std.mem.indexOfScalar(*Context, i.contexts.items, c).?);
            c.enabled = false;
            c.over = true;
            defer c.bindings = .empty;
            for (c.bindings.items) |b| b.context = null;
            i.rebound();
            break :mine c.bindings;
        };
        defer bindings.deinit(i.a);
        for (bindings.items) |b| {
            b.hearer.thing.expire();
            b.hearer.thing.unref();
        }
    }

    fn destroy(t: *Things.Thing) void {
        const c = t.as(Context);
        c.input.a.destroy(c);
    }
};

/// A key or mouse button a plugin holds down for the game.
const Press = struct {
    thing: Things.Thing,
    sender: *lib.Sender,
    a: std.mem.Allocator,
    control: Control,

    fn create(things: *Things, control: Control) (lib.Sender.Error || error{ OutOfMemory, Closing })!*Press {
        const i = &things.display.input;
        const h = i.hooked orelse return error.NotInFront;
        const p = try i.a.create(Press);
        errdefer i.a.destroy(p);
        p.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .sender = &h.sender, .a = i.a, .control = control };
        try p.sender.press(control);
        errdefer p.sender.release(control);
        try things.add(&p.thing);
        return p;
    }

    pub fn drop(p: *Press) void {
        p.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const p = t.as(Press);
        p.sender.release(p.control);
    }

    fn destroy(t: *Things.Thing) void {
        const p = t.as(Press);
        p.a.destroy(p);
    }
};

/// A plugin's say on a controller's motors.
const Rumble = struct {
    thing: Things.Thing,
    input: *Input,
    pad: u8,
    motors: lib.Sender.Vibration,

    fn create(things: *Things, pad: u8, motors: lib.Sender.Vibration) error{ OutOfMemory, Closing, NoPad }!*Rumble {
        const i = &things.display.input;
        const h = i.hooked orelse return error.NoPad;
        if (pad >= h.sender.ours.len) return error.NoPad;
        const r = try i.a.create(Rumble);
        errdefer i.a.destroy(r);
        r.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .input = i, .pad = pad, .motors = motors };
        i.lock.lock();
        defer i.lock.unlock();
        try i.rumbles.ensureUnusedCapacity(i.a, 1);
        if (!h.sender.rumble(pad, motors)) return error.NoPad;
        errdefer i.settleRumble(pad);
        try things.add(&r.thing);
        i.rumbles.appendAssumeCapacity(r);
        return r;
    }

    pub fn drop(r: *Rumble) void {
        r.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const r = t.as(Rumble);
        const i = r.input;
        i.lock.lock();
        defer i.lock.unlock();
        _ = i.rumbles.orderedRemove(std.mem.indexOfScalar(*Rumble, i.rumbles.items, r).?);
        i.settleRumble(r.pad);
    }

    fn destroy(t: *Things.Thing) void {
        const r = t.as(Rumble);
        r.input.a.destroy(r);
    }
};

/// Every motor stopped, while there's one.
const RumbleStop = struct {
    thing: Things.Thing,
    input: *Input,

    fn create(things: *Things) error{ OutOfMemory, Closing }!*RumbleStop {
        const i = &things.display.input;
        const s = try i.a.create(RumbleStop);
        errdefer i.a.destroy(s);
        s.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .input = i };
        i.stops_lock.lock();
        defer i.stops_lock.unlock();
        try i.stops.ensureUnusedCapacity(i.a, 1);
        try things.add(&s.thing);
        i.stops.appendAssumeCapacity(s);
        if (i.hooked) |h| h.stopMotors(true);
        return s;
    }

    pub fn drop(s: *RumbleStop) void {
        s.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const s = t.as(RumbleStop);
        const i = s.input;
        i.stops_lock.lock();
        defer i.stops_lock.unlock();
        _ = i.stops.orderedRemove(std.mem.indexOfScalar(*RumbleStop, i.stops.items, s).?);
        if (i.hooked) |h| h.stopMotors(i.stops.items.len > 0);
    }

    fn destroy(t: *Things.Thing) void {
        const s = t.as(RumbleStop);
        s.input.a.destroy(s);
    }
};

/// Something else's UI over the game. Its fields are guarded by `others_lock`.
pub const OtherUi = struct {
    thing: Things.Thing,
    input: *Input,

    /// It's drawn since our last frame.
    has_drawn: bool = false,

    /// It draws between our drawing and the frame being shown.
    is_after: bool = false,

    /// It did in the last frame, so it should in this one.
    is_awaited: bool = false,

    is_under_mouse: bool = false,

    /// What it was last told, which stays through a drag.
    has_mouse: bool = true,

    pub fn create(things: *Things) error{ OutOfMemory, Closing }!*OtherUi {
        const i = &things.display.input;
        const o = try i.a.create(OtherUi);
        errdefer i.a.destroy(o);
        o.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .input = i };
        i.others_lock.lock();
        defer i.others_lock.unlock();
        try i.others.ensureUnusedCapacity(i.a, 1);
        try things.add(&o.thing);
        i.others.appendAssumeCapacity(o);
        return o;
    }

    pub fn hasMouse(o: *OtherUi) bool {
        const i = o.input;
        const ours = ours: {
            i.lock.lock();
            defer i.lock.unlock();
            break :ours i.holders[@backingInt(W.InputDevice.mouse)] != Router.game;
        };
        const is_covered = i.hold.load(.acquire) or i.isUnderOurs();
        i.others_lock.lock();
        defer i.others_lock.unlock();
        if (!isDragging()) o.has_mouse = !is_covered and (!i.is_over or !ours);
        return o.has_mouse;
    }

    pub fn draws(o: *OtherUi, is_under_mouse: bool) void {
        const i = o.input;
        {
            i.others_lock.lock();
            defer i.others_lock.unlock();
            o.has_drawn = true;
            o.is_after = i.presenting.load(.acquire);
            o.is_under_mouse = is_under_mouse;
            // One that draws after ours has it under already
            if (i.is_over or o.is_after or i.is_drawn) return;
            i.is_drawn = true;
        }
        o.drawOurs();
    }

    pub fn drawn(o: *OtherUi) void {
        const i = o.input;
        {
            i.others_lock.lock();
            defer i.others_lock.unlock();
            if (!i.is_owed) return;
            for (i.others.items) |x| if (x.is_awaited and !x.has_drawn) return;
            i.is_owed = false;
        }
        o.drawOurs();
    }

    fn drawOurs(o: *OtherUi) void {
        const g = &o.thing.things.display.graphics;
        g.lockRender();
        defer g.unlockRender();
        if (o.input.built) |b| b.draw(b.ctx);
    }

    pub fn drop(o: *OtherUi) void {
        o.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const o = t.as(OtherUi);
        const i = o.input;
        i.others_lock.lock();
        defer i.others_lock.unlock();
        _ = i.others.orderedRemove(std.mem.indexOfScalar(*OtherUi, i.others.items, o).?);
    }

    fn destroy(t: *Things.Thing) void {
        const o = t.as(OtherUi);
        o.input.a.destroy(o);
    }
};

/// The newest's, or the game's own without one. Under `lock`.
fn settleRumble(i: *Input, pad: u8) void {
    var newest: ?lib.Sender.Vibration = null;
    for (i.rumbles.items) |r| if (r.pad == pad) {
        newest = r.motors;
    }
    _ = i.hooked.?.sender.rumble(pad, newest);
}

fn codeOf(err: (lib.Sender.Error || error{ OutOfMemory, Closing, NoPad })) W.InputError.Error {
    return switch (err) {
        error.Invalid => error.Invalid,
        error.NotInFront => error.NotInFront,
        error.NoPad => error.NoPad,
        error.OutOfMemory, error.Closing => error.Unloading,
    };
}

/// How long a `tap` is, over a frame at 30 fps.
const tap_ms = 50;

/// A plugin's `Things`, as its `Wraith.Input`.
pub const Api = opaque {
    fn things(x: *Api) *Things {
        return @ptrCast(@alignCast(x));
    }

    fn of(x: *Api) *Input {
        return &x.things().display.input;
    }

    pub fn isHeld(x: *Api, control: Ui.Control) bool {
        const c = Control.of(control) orelse return false;
        return c.isButton() and x.of().router().isHeld(c);
    }

    pub fn mods(x: *Api) Ui.Mods {
        return x.of().router().mods();
    }

    pub fn gameHas(x: *Api, device: W.InputDevice) bool {
        return x.of().router().gameHas(device);
    }

    pub fn observe(x: *Api, handler: Handler) Skry.Owned {
        return .from(Observer.create(x.things(), handler) catch {
            handler.drop();
            return .none;
        });
    }

    pub fn pushMode(x: *Api, mode_: W.InputMode, changed: Changed, handler: Handler) W.PushedMode {
        return .from(Mode.create(x.things(), mode_, changed, handler) catch {
            changed.drop();
            handler.drop();
            return .none;
        });
    }

    pub fn mode(x: *Api) W.InputMode {
        const i = x.of();
        i.lock.lock();
        defer i.lock.unlock();
        return if (i.modes.getLastOrNull()) |m| m.mode else .{};
    }

    pub fn context(x: *Api, ui: bool) W.InputContext {
        return .from(Context.create(x.things(), ui) catch return .none);
    }

    pub fn pauseBindings(x: *Api) void {
        const i = x.of();
        i.paused_until.store(i.delivered.load(.acquire) + 2, .release);
    }

    pub fn setTyping(x: *Api, box: W.TextBox) void {
        const i = x.of();
        i.typing_game.store(box, .release);
        if (i.hooked) |h| if (h.ime) |ime| ime.setTyping(box != .none);
    }

    pub fn placeCaret(x: *Api, at: math.Point, line_height: i32) void {
        if (x.of().hooked) |h| if (h.ime) |ime| ime.place(.{ .at = at, .line_height = line_height });
    }

    pub fn setGameMouse(x: *Api, how: W.GameMouse) Skry.Owned {
        return .from(x.of().game_mouse.say(x.things(), how) catch return .none);
    }

    pub fn gameMouse(x: *Api) W.GameMouse {
        return x.of().game_mouse.get() orelse .look;
    }

    pub fn mousePos(x: *Api) skry.Opt(math.Point) {
        const h = x.of().hooked orelse return .none;
        return .from(h.cursorInWindow());
    }

    pub fn padAxes(x: *Api, pad: ?u8) ?W.PadAxes {
        const h = x.of().hooked orelse return null;
        const pads = h.pads orelse return null;
        return pads.axes(pad);
    }

    pub fn withholdPads(x: *Api) Skry.Owned {
        return .from(x.of().pads_withheld.say(x.things(), true) catch return .none);
    }

    pub fn otherHasMouse(x: *Api) bool {
        return x.of().other_has_mouse.load(.acquire);
    }

    pub fn isTyping(x: *Api) bool {
        const i = x.of();
        if (i.typing_game.load(.acquire) != .none) return true;
        i.typing_lock.lock();
        defer i.typing_lock.unlock();
        return i.typing_ours.count() > 0;
    }

    pub fn holds(x: *Api) skry.ConstSlice(W.InputHold) {
        const a = Answers.fresh() catch return .empty;
        return .from(x.of().listHolds(a) catch return .empty);
    }

    pub fn allHeld(x: *Api) skry.ConstSlice(Ui.Control) {
        const a = Answers.fresh() catch return .empty;
        const r = x.of().router();
        var out: std.ArrayList(Ui.Control) = .empty;
        for (0..Control.count) |at| {
            const c = Control.fromIndex(at);
            if (c.isButton() and r.isHeld(c)) out.append(a, c.api()) catch return .empty;
        }
        return .from(out.items);
    }

    pub fn chord(_: *Api, text: []const u8) ?Ui.Chord {
        return if (lib.Chord.parse(text)) |c| c.api() else null;
    }

    pub fn chordText(_: *Api, c: Ui.Chord) skry.String {
        return written("{f}", c);
    }

    pub fn chordMark(_: *Api, c: Ui.Chord) skry.String {
        return written("[[key:{f}]]", c);
    }

    fn written(comptime as: []const u8, c: Ui.Chord) skry.String {
        const valid = lib.Chord.held(c) orelse return .empty;
        const a = Answers.fresh() catch return .empty;
        return .from(std.fmt.allocPrint(a, as, .{valid}) catch return .empty);
    }

    pub fn press(x: *Api, control: Ui.Control) W.InputError.Error!Skry.Owned {
        const c = Control.of(control) orelse return error.Invalid;
        return .from(Press.create(x.things(), c) catch |err| return codeOf(err));
    }

    pub fn tap(x: *Api, control: Ui.Control) W.InputError {
        const held = x.press(control) catch |err| return .from(@as(W.InputError.Error!void, err));
        defer held.drop();
        return if (x.things().tasks.sleep(tap_ms * std.time.ns_per_ms)) @fromBackingInt(0) else .Cancelled;
    }

    pub fn tapAsync(x: *Api, control: Ui.Control) Skry.Promise(W.InputError) {
        return parks.later(x.things().tasks, tap, .{ x, control });
    }

    pub fn turn(x: *Api, axis: Ui.MouseAxis, amount: f32) W.InputError.Error!void {
        const h = x.of().hooked orelse return error.NotInFront;
        return h.sender.turn(axis, amount) catch |err| codeOf(err);
    }

    pub fn rumble(x: *Api, pad: u8, slow: f32, fast: f32) W.InputError.Error!Skry.Owned {
        const speed = lib.Sender.speed;
        return .from(Rumble.create(x.things(), pad, .{ .wLeftMotorSpeed = speed(slow), .wRightMotorSpeed = speed(fast) }) catch |err| return codeOf(err));
    }

    pub fn stopRumble(x: *Api) Skry.Owned {
        return .from(RumbleStop.create(x.things()) catch return .none);
    }
};

test {
    _ = @import("tests.zig");
}
