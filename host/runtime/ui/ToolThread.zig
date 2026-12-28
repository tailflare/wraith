//! A tool's windows and their thread, which draws even when the game doesn't.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const usage = @import("lib_usage");
const Swapped = @import("lib_memory").Swapped;
const native = @import("lib_window");
const Glitch = @import("lib_ui").Glitch;
const math = @import("lib_math");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const ToolLoops = @import("ToolLoops.zig");
const Windows = @import("Windows.zig");
const Input = @import("../input/Input.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const ToolThread = @This();

const log = std.log.scoped(.tools);
const M = os.sys.Win32.UI.WindowsAndMessaging;

/// How long it waits for its start, or a frame it's already in, to end.
const idle_ms = 50;

/// How long each frame takes at least while the player isn't using it.
const resting_ns = std.time.ns_per_s / 60;

/// How long after input it draws at the display's full rate.
const active_ns = std.time.ns_per_s / 2;

/// How much faster it comes and goes than what's smaller, as the overlay's windows do.
const faster = 2;

/// The longest a frame counts for in that, so a slow first one doesn't skip it.
const longest_ns = std.time.ns_per_s / 30;

/// Keeps it drawing while the player moves or sizes it, as Windows' own loop runs then.
const sizing_timer: usize = 0x5752_4150;

/// The tool's contents. Called on its thread, and dropped after the last call.
pub const Content = struct {
    ctx: *anyopaque,
    calls: *const Calls,

    const Calls = struct {
        /// Gives it its window, valid until `detach`.
        attach: *const fn (ctx: *anyopaque, window: W.Window) void,

        /// What a window of its was sent, before the frame after it.
        input: *const fn (ctx: *anyopaque, e: W.InputEvent) void,

        /// Over and over, and a few times a second while it's hidden.
        frame: *const fn (ctx: *anyopaque) void,

        /// Shows what `frame` drew. Waiting for the display here paces it.
        show: *const fn (ctx: *anyopaque) void,

        /// Once, if `attach` was called.
        detach: *const fn (ctx: *anyopaque) void,

        drop: *const fn (ctx: *anyopaque) void,
    };

    /// `x` has each of `Calls` as a method.
    pub fn of(x: anytype) Content {
        const P = @TypeOf(x);
        const T = @typeInfo(P).pointer.child;
        const to = struct {
            fn at(ctx: *anyopaque) P {
                return @ptrCast(@alignCast(ctx));
            }

            fn attach(ctx: *anyopaque, window_: W.Window) void {
                T.attach(at(ctx), window_);
            }

            fn input(ctx: *anyopaque, e: W.InputEvent) void {
                T.input(at(ctx), e);
            }

            fn frame_(ctx: *anyopaque) void {
                T.frame(at(ctx));
            }

            fn show_(ctx: *anyopaque) void {
                T.show(at(ctx));
            }

            fn detach(ctx: *anyopaque) void {
                T.detach(at(ctx));
            }

            fn drop_(ctx: *anyopaque) void {
                T.drop(at(ctx));
            }
        };
        return .{ .ctx = x, .calls = &.{ .attach = to.attach, .input = to.input, .frame = to.frame_, .show = to.show_, .detach = to.detach, .drop = to.drop_ } };
    }
};

thing: Things.Thing,
a: std.mem.Allocator,
content: Content,

/// Its frames, and in them drawing each and showing it.
frames: *ToolLoops.One,

time: *usage.timing.Record,
showing_time: *usage.timing.Record,
thread: *native.Thread,
thread_id: u32 = 0,
main: *Windows.Window,

/// Its windows' taskbar group.
id: []const u8,

/// Everything is created.
ready: os.atomic.Value(bool) = .init(false),

/// What any thread asks of it.
lock: os.sync.Mutex = .{},

open: bool,
focusing: bool = false,

/// `thread` has gone, or is about to. Under `lock`.
over: bool = false,

// Its thread's
attached: bool = false,

/// When its last input came, in nanoseconds.
touched: u64 = 0,

showing: bool = false,

/// To do as it's first shown.
maximizes: bool,

/// Closed, and shown till it's gone.
leaving: bool = false,

/// How far it's come or gone, which its content draws.
comes: Glitch = .{},

/// When it last stepped that, in nanoseconds.
stepped: u64 = 0,

framing: bool = false,

/// It's let its content go.
ended: bool = false,

/// Events since its last frame, and the ones being handled. Both reused.
waiting: Swapped(W.InputEvent, 8192),

/// Its content's other windows.
others: std.ArrayList(Other) = .empty,

const Other = struct {
    window: *Windows.Window,

    /// Hidden as the tool was, so shown again with it.
    hidden: bool = false,
};

/// Where its window is, on the screen.
pub const At = struct {
    /// While it isn't maximized. Null is the middle of the primary display.
    rect: ?math.Rect = null,

    maximized: bool = false,
};

/// `content` is still the caller's on an error.
pub fn create(things: *Things, options: W.ToolOptions, at: At, content: Content) !*ToolThread {
    const s = &things.display.windows;
    const a = s.a;
    const title = options.title.slice();
    const tool = try a.create(ToolThread);
    errdefer a.destroy(tool);
    const id = try std.fmt.allocPrint(a, "Wraith.{s}.{s}", .{ things.id, options.key.slice() });
    errdefer a.free(id);
    const frames = try s.loops.open(id, things.id, title);
    errdefer s.loops.close(frames);
    tool.* = .{
        .thing = .{ .things = things, .end = end, .destroy = destroy },
        .a = a,
        .waiting = .{ .a = a },
        .content = content,
        .frames = frames,
        .time = try usage.timing.find(things.id, .tool, title),
        .showing_time = try usage.timing.find(things.id, .show, title),
        .thread = undefined,
        .main = undefined,
        .id = id,
        .open = options.open,
        .maximizes = at.maximized,
    };
    tool.thread = try .start(a, .{ .name = title, .icon = Windows.icon(), .frame = .{ .ctx = tool, .func = frame } });
    errdefer tool.thread.stop();
    tool.thread_id = tool.thread.id;
    tool.main = try .create(s, things, shapeFor(options.size, at), tool.thread, .{ .ctx = tool, .input = onInput, .message = onMessage });
    errdefer tool.letGo(tool.main);
    tool.main.setTitle(options.title.slice());
    // Before it shows
    try tool.thread.run(tool, dress);
    // Its content may use the window until it's detached
    tool.main.thing.ref();
    errdefer tool.main.thing.unref();
    try things.add(&tool.thing);
    things.lend(&tool.main.thing);
    tool.ready.store(true, .release);
    tool.lock.lock();
    defer tool.lock.unlock();
    tool.nudge();
    return tool;
}

fn dress(tool: *ToolThread) void {
    tool.main.setAppId(tool.id);
    if (tool.main.hwnd()) |h| native.setDarkTitle(h, true);
}

fn letGo(_: *ToolThread, w: *Windows.Window) void {
    w.close();
    w.thing.unref();
}

/// Frees its content on its thread, then its windows and the thread. Call on any other thread.
fn end(t: *Things.Thing) void {
    const tool = t.as(ToolThread);
    {
        tool.lock.lock();
        defer tool.lock.unlock();
        tool.open = false;
        tool.over = true;
    }
    tool.thread.run(tool, finish) catch |err| log.err("can't release {s}: {t}", .{ tool.id, err });
    for (tool.others.items) |o| {
        o.window.thing.expire();
        o.window.thing.unref();
    }
    tool.letGo(tool.main);
    tool.thread.stop();
    tool.frames.in.close(tool.frames);
}

fn destroy(t: *Things.Thing) void {
    const tool = t.as(ToolThread);
    tool.others.deinit(tool.a);
    tool.waiting.deinit();
    tool.a.free(tool.id);
    tool.a.destroy(tool);
}

// Any thread

pub fn drop(tool: *ToolThread) void {
    const tasks = tool.thing.things.tasks;
    if (!tool.isCurrent() or tool.isOver()) return tool.thing.drop();
    // Its thread can't wait for itself. If it's refused it's ended already, or about to be
    _ = tasks.serve(tool, dropOff);
}

fn dropOff(tool: *ToolThread) void {
    tool.thing.things.tasks.fibers.runBlocking(&tool.thing, Things.Thing.drop);
}

/// On its own thread, which may be gone.
fn isCurrent(tool: *const ToolThread) bool {
    return os.thread.currentId() == tool.thread_id;
}

fn isOver(tool: *ToolThread) bool {
    tool.lock.lock();
    defer tool.lock.unlock();
    return tool.over;
}

pub fn setTitle(tool: *ToolThread, title: []const u8) void {
    tool.lock.lock();
    defer tool.lock.unlock();
    // Its window's gone after
    if (!tool.over) tool.main.setTitle(title);
}

pub fn isOpen(tool: *ToolThread) bool {
    tool.lock.lock();
    defer tool.lock.unlock();
    return tool.open;
}

pub fn setOpen(tool: *ToolThread, open: bool) void {
    tool.ask(open, false);
}

pub fn focus(tool: *ToolThread) void {
    tool.ask(true, true);
}

fn ask(tool: *ToolThread, open: bool, focusing: bool) void {
    tool.lock.lock();
    defer tool.lock.unlock();
    if (tool.over) return;
    tool.open = open;
    if (focusing) tool.focusing = true;
    tool.nudge();
}

/// Its next frame comes now, rather than once it's done waiting. Under `lock`.
fn nudge(tool: *ToolThread) void {
    if (!tool.over) tool.thread.post(tool, struct {
        fn nothing(_: *ToolThread) void {}
    }.nothing) catch {};
}

/// Only on its own thread, where `others` is used and it can't end during the call.
pub fn window(tool: *ToolThread, shape: W.WindowShape) W.Window {
    if (!tool.isCurrent() or tool.ended) return .none;
    return .from(tool.makeOther(shape) catch |err| {
        log.warn("can't make another window for {s}: {t}", .{ tool.id, err });
        return .none;
    });
}

fn makeOther(tool: *ToolThread, shape: W.WindowShape) !*Windows.Window {
    const things = tool.thing.things;
    try tool.others.ensureUnusedCapacity(tool.a, 1);
    const w: *Windows.Window = try .create(&things.display.windows, things, shape, tool.thread, .{ .ctx = tool, .input = onInput, .message = onMessage });
    errdefer tool.letGo(w);
    // Under its taskbar entry
    w.setAppId(tool.id);
    // Once it's added, its plugin unloading can end it
    w.thing.ref();
    errdefer w.thing.unref();
    try things.addUnder(&w.thing);
    tool.others.appendAssumeCapacity(.{ .window = w });
    return w;
}

// Its thread

/// Runs a frame. Returns how long to wait for messages before the next.
fn frame(ctx: *anyopaque) u32 {
    const tool: *ToolThread = @ptrCast(@alignCast(ctx));
    if (!tool.ready.load(.acquire) or tool.ended or tool.framing) return idle_ms;
    tool.framing = true;
    const began = os.time.nanos();
    const loop = &tool.frames.loop;
    // All it does is in its frames, its messages between them too
    usage.timing.set(loop.node);
    defer tool.framing = false;
    const w = tool.main;
    const close = w.changes().close;
    const open, const focusing = asked: {
        tool.lock.lock();
        defer tool.lock.unlock();
        // Closing it hides it
        if (close) tool.open = false;
        defer tool.focusing = false;
        break :asked .{ tool.open, tool.focusing };
    };
    tool.come(open, began);
    if (focusing and open) w.focus();
    tool.thing.things.tasks.runTimed(tool, draw);
    // Hidden, it waits for opening, restoring or ending to wake it
    if (!tool.showing or (open and w.isMinimized())) {
        loop.pause();
        return os.sys.Win32.System.Threading.INFINITE;
    }
    tool.thing.things.tasks.runTimed(tool, show);
    loop.shown();
    const now = os.time.nanos();
    if (now -| tool.touched < active_ns or tool.comes.at < 1) return 0;
    // Any message ends the wait, so input is never late
    return @intCast((resting_ns -| (now - began)) / std.time.ns_per_ms);
}

/// Shows it as it opens. As it closes, it's only hidden once it's gone.
fn come(tool: *ToolThread, open: bool, now: u64) void {
    const w = tool.main;
    // Tests don't take the keyboard from whoever's typing
    const takes = !builtin.is_test;
    if (open and !tool.showing) {
        w.show(takes);
        if (tool.maximizes) w.setMaximized(true);
        tool.maximizes = false;
        tool.showing = true;
        tool.showOthers(true);
    } else if (open and tool.leaving) {
        tool.tell(.windowsLeft);
        if (takes) w.focus();
    }
    // The game or our last window gets the keyboard now, not once it's gone
    if (!open and tool.showing and !tool.leaving) tool.tell(.windowsLeaving);
    tool.leaving = tool.showing and !open;
    const step: f32 = @floatFromInt(@min(now -| tool.stepped, longest_ns));
    tool.stepped = now;
    if (tool.showing) tool.comes.step(faster * step / std.time.ns_per_s, open);
    // Minimized, there's nothing to see go
    if (!tool.leaving or !(tool.comes.isGone() or w.isMinimized())) return;
    w.hide();
    tool.showOthers(false);
    tool.tell(.windowsLeft);
    tool.comes = .{};
    tool.showing = false;
    tool.leaving = false;
}

/// Moves its window, by the next frame.
pub fn place(tool: *ToolThread, size: math.Size, at: At) void {
    const w = tool.main;
    if (w.isMaximized()) w.setMaximized(false);
    w.setRect(shapeFor(size, at).rect);
    if (at.maximized) w.setMaximized(true);
}

/// Tells the input what its windows do.
fn tell(tool: *ToolThread, comptime what: enum { windowsLeaving, windowsLeft }) void {
    var all: std.ArrayList(native.Handle) = .empty;
    defer all.deinit(tool.a);
    all.ensureTotalCapacity(tool.a, 1 + tool.others.items.len) catch return;
    if (tool.main.hwnd()) |h| all.appendAssumeCapacity(h);
    for (tool.others.items) |o| all.appendAssumeCapacity(o.window.hwnd() orelse continue);
    @field(Input, @tagName(what))(tool.main.windows.input, all.items);
}

/// Its content's part of it.
fn draw(tool: *ToolThread) void {
    const span = usage.timing.begin(tool.time);
    defer _ = span.end();
    if (!tool.attached) {
        tool.attached = true;
        tool.content.calls.attach(tool.content.ctx, .from(tool.main));
    }
    for (tool.waiting.take()) |e| tool.content.calls.input(tool.content.ctx, e);
    tool.content.calls.frame(tool.content.ctx);
}

fn show(tool: *ToolThread) void {
    const span = usage.timing.begin(tool.showing_time);
    defer _ = span.end();
    tool.content.calls.show(tool.content.ctx);
}

/// Its last.
fn finish(tool: *ToolThread) void {
    tool.ended = true;
    tool.thing.things.tasks.runInGame(tool, struct {
        fn run(x: *ToolThread) void {
            if (x.attached) x.content.calls.detach(x.content.ctx);
            x.content.calls.drop(x.content.ctx);
        }
    }.run);
}

/// Hides or shows its other windows with it, and forgets dropped ones.
fn showOthers(tool: *ToolThread, open: bool) void {
    var i: usize = 0;
    while (i < tool.others.items.len) {
        const o = &tool.others.items[i];
        const h = o.window.hwnd() orelse {
            o.window.thing.unref();
            _ = tool.others.swapRemove(i);
            continue;
        };
        i += 1;
        if (!open and native.isVisible(h)) {
            o.window.hide();
            o.hidden = true;
        } else if (open and o.hidden) {
            o.window.show(false);
            o.hidden = false;
        }
    }
}

fn onInput(ctx: *anyopaque, e: *const W.InputEvent) void {
    const tool: *ToolThread = @ptrCast(@alignCast(ctx));
    tool.touched = os.time.nanos();
    tool.waiting.post(e.*);
}

fn onMessage(ctx: *anyopaque, m: *const native.Message) ?isize {
    const tool: *ToolThread = @ptrCast(@alignCast(ctx));
    _ = tool.frames.loop.messages.fetchAdd(1, .monotonic);
    switch (m.msg) {
        M.WM_ENTERSIZEMOVE => _ = M.SetTimer(m.window, sizing_timer, 1, null),
        M.WM_EXITSIZEMOVE => _ = M.KillTimer(m.window, sizing_timer),
        M.WM_TIMER => if (m.wparam == sizing_timer) {
            _ = frame(ctx);
            return 0;
        },
        else => {},
    }
    return null;
}

/// Somewhere in view, or in the middle of the primary display, as big as `size` is at its scale.
fn shapeFor(size: math.Size, at: At) W.WindowShape {
    const r = if (at.rect) |r| native.fitted(std.heap.smp_allocator, r) catch r else native.centred(size.width, size.height);
    return .{ .rect = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height }, .drawnFrame = true };
}
