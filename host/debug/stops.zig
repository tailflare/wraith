//! Threads stopped in an exception, and the thread that keeps the game paused meanwhile. Never allocates or logs. They continue by themselves if nobody asks about them.

const std = @import("std");
const os = @import("lib_os");
const Cpu = @import("host_asm").Cpu;
const W = @import("wraith").Wraith;
const context = @import("context.zig");
const points = @import("points.zig");
const reading = @import("reading.zig");

const atomic = os.atomic;

pub const Why = struct {
    reason: W.StopReason,
    mode: W.StopMode,
    breakpoint: u32 = 0,

    /// For a crash.
    code: u32 = 0,
    fault: ?usize = null,
};

pub const Go = enum { run, into, crash };

/// On the stopped thread's own stack.
const Stop = struct {
    id: u32 = 0,
    thread: u32,
    why: Why,
    cpu: Cpu,

    /// `cpu` was changed, so write it back to the thread.
    edited: bool = false,
    since: u64,
    go: ?Go = null,
    signal: os.sync.Signal = .{},
    next: ?*Stop = null,
};

pub const Error = error{NotStopped};

/// How long one waits for someone to ask about it.
const patience_ms = 2000;

/// Ours can stop too, for tests.
pub var stops_ours = false;

// Under `lock`, and inside `reading`, so nothing's frozen with it
var lock: os.sync.Mutex = .{};
var first: ?*Stop = null;
var last_id: u32 = 0;

/// Threads running one instruction with the rest of the game held.
var stepping: atomic.Value(u32) = .init(0);

/// When someone last asked, in `ticks`, or 0.
var asked: atomic.Value(u64) = .init(0);

/// Threads that ask, which can't be stopped or held.
var askers: [16]atomic.Value(u32) = @splat(.init(0));
var askers_next: atomic.Value(u32) = .init(0);

fn enter() void {
    reading.enter();
    lock.lock();
}

fn leave() void {
    lock.unlock();
    reading.leave();
}

// Whoever asks

/// Marks this thread as watching for stops, which lets threads stop.
pub fn ask() void {
    const me = os.thread.currentId();
    if (!isAsker(me)) askers[askers_next.fetchAdd(1, .monotonic) % askers.len].store(me, .release);
    asked.store(os.time.ticks(), .release);
}

pub fn isAsker(thread: u32) bool {
    for (&askers) |*a| if (a.load(.acquire) == thread) return true;
    return false;
}

fn isAsked() bool {
    const at = asked.load(.acquire);
    return at != 0 and os.time.ticks() -| at < patience_ms;
}

/// Oldest first, allocated with `a`, without names.
pub fn list(a: std.mem.Allocator) error{OutOfMemory}![]W.StoppedThread {
    var out: std.ArrayList(W.StoppedThread) = .empty;
    while (true) {
        // Nothing's allocated under the lock
        try out.ensureTotalCapacity(a, count());
        out.clearRetainingCapacity();
        enter();
        defer leave();
        const now = os.time.ticks();
        var it = first;
        while (it) |s| : (it = s.next) {
            if (s.go != null) continue;
            if (out.items.len == out.capacity) break;
            out.appendAssumeCapacity(.{
                .id = s.id,
                .thread = s.thread,
                .name = .empty,
                .reason = s.why.reason,
                .breakpoint = s.why.breakpoint,
                .mode = s.why.mode,
                .cpu = s.cpu,
                .milliseconds = now -| s.since,
                .code = s.why.code,
                .fault = .from(s.why.fault),
            });
        } else return out.items;
    }
}

fn count() usize {
    enter();
    defer leave();
    var n: usize = 0;
    var it = first;
    while (it) |s| : (it = s.next) n += 1;
    return n;
}

/// The one that `thread` is in, if it's stopped.
pub fn of(thread: u32) ?u32 {
    enter();
    defer leave();
    var it = first;
    while (it) |s| : (it = s.next) if (s.thread == thread and s.go == null) return s.id;
    return null;
}

pub const Held = struct { thread: u32, cpu: Cpu, mode: W.StopMode };

pub fn get(id: u32) Error!Held {
    enter();
    defer leave();
    const s = try find(id);
    return .{ .thread = s.thread, .cpu = s.cpu, .mode = s.why.mode };
}

pub fn setCpu(id: u32, cpu: *const Cpu) Error!void {
    enter();
    defer leave();
    const s = try find(id);
    s.cpu = cpu.*;
    s.edited = true;
}

pub fn let(id: u32, how: Go) Error!void {
    enter();
    defer leave();
    const s = try find(id);
    // Counted here, so the rest isn't released in between
    if (how == .into and s.why.mode == .all) _ = stepping.fetchAdd(1, .seq_cst);
    s.go = how;
    s.signal.set();
}

pub fn letAll() void {
    enter();
    defer leave();
    var it = first;
    while (it) |s| : (it = s.next) if (s.go == null) {
        s.go = .run;
        s.signal.set();
    };
}

fn find(id: u32) Error!*Stop {
    var it = first;
    while (it) |s| : (it = s.next) if (s.id == id and s.go == null) return s;
    return error.NotStopped;
}

// Stopping

/// Waits in the exception until told how to continue, with the registers in `ctx`. Null if it can't stop, or nobody is asking.
pub fn pause(ctx: *context.CONTEXT, why: Why, from: ?W.StopMode) ?Go {
    const was_stepping = from == .all;
    const me = os.thread.currentId();
    if (!isAsked() or holding.closing.load(.acquire) or isAsker(me) or !isGames()) {
        if (was_stepping) _ = stepping.fetchSub(1, .seq_cst);
        return null;
    }
    var s: Stop = .{ .thread = me, .why = why, .cpu = context.read(ctx), .since = os.time.ticks() };
    {
        enter();
        defer leave();
        last_id +%= 1;
        s.id = last_id;
        var at = &first;
        while (at.*) |x| at = &x.next;
        at.* = &s;
        // Last, so the rest isn't released in between
        if (was_stepping) _ = stepping.fetchSub(1, .seq_cst);
    }
    holding.wake.set();
    while (!s.signal.wait(100)) if (!isAsked() or holding.closing.load(.acquire)) break;
    {
        enter();
        defer leave();
        var at = &first;
        while (at.* != &s) at = &at.*.?.next;
        at.* = s.next;
    }
    holding.wake.set();
    if (s.edited) context.write(ctx, &s.cpu);
    return s.go;
}

/// This thread's the game's, so it's counted and stopped. Wraith's own never are.
pub fn isGames() bool {
    return stops_ours or !isOurs(os.thread.startOf(null));
}

/// Started in our module.
pub fn isOurs(start: usize) bool {
    const base = os.module.selfBase();
    return start >= base and start - base < (os.module.imageSize(base) catch 0);
}

/// Our thread that holds the rest of the game.
pub const holding = struct {
    var thread: ?os.thread.Thread = null;
    var changing: os.sync.Mutex = .{};
    var wake: os.sync.Signal = .{};
    var closing: atomic.Value(bool) = .init(false);

    /// How long a step may take with the rest held, as it could be waiting for one of them.
    const step_ms = 1000;

    pub fn start() error{SystemResources}!void {
        changing.lock();
        defer changing.unlock();
        if (thread != null) return;
        closing.store(false, .release);
        thread = try os.thread.spawn("Wraith debugger", {}, run);
    }

    /// Once everything's gone on.
    pub fn end() void {
        changing.lock();
        defer changing.unlock();
        const t = thread orelse return;
        closing.store(true, .release);
        wake.set();
        t.join();
        thread = null;
        while (count() != 0) os.thread.sleepMs(1);
        asked.store(0, .release);
        stepping.store(0, .release);
        for (&askers) |*a| a.store(0, .release);
    }

    fn run(_: void) void {
        var frozen: ?os.freeze.Frozen = null;
        defer if (frozen) |*f| f.deinit();
        var tries: u32 = 0;
        var alone: ?u64 = null;
        while (!closing.load(.acquire)) {
            const state = holders();
            const now = os.time.ticks();
            if (state != .stepping) alone = null else if (alone == null) alone = now;
            const want = isAsked() and (state == .stopped or (alone != null and now - alone.? < step_ms));
            if (!want) {
                if (frozen) |*f| f.deinit();
                frozen = null;
                tries = 0;
                // A held thread can have the lock of what these use, so only now
                points.sweep(!isAsked());
            } else if (frozen == null) {
                tries +|= 1;
                frozen = freeze(tries);
            }
            _ = wake.wait(if (!want) 200 else if (frozen == null) 1 else 20);
        }
    }

    /// Read together, or a step that ends in between looks like neither and the rest is released.
    fn holders() enum { none, stopped, stepping } {
        enter();
        defer leave();
        var it = first;
        while (it) |s| : (it = s.next) if (s.why.mode == .all and s.go == null) return .stopped;
        return if (stepping.load(.seq_cst) == 0) .none else .stepping;
    }

    /// Null to try again, if a thread is in something we use, or just past an `int3`.
    fn freeze(tries: u32) ?os.freeze.Frozen {
        var f = os.freeze.threads(std.heap.page_allocator, .{ .except = .{ .func = except }, .loader_lock = true }) catch return null;
        if (!reading.isAny() and (tries > 20 or !points.isPassing())) return f;
        f.deinit();
        return null;
    }

    /// Threads that keep running: watchers, ours, stopped ones, and Windows' own that draw for them.
    fn except(_: ?*anyopaque, info: os.freeze.Info) bool {
        if (isAsker(info.id) or info.start == 0) return true;
        if (!stops_ours and isOurs(info.start)) return true;
        if (isStopped(info.id)) return true;
        const base = os.module.containingBase(info.start) orelse return false;
        const path = (os.module.pathOf(std.heap.page_allocator, base) catch return true) orelse return true;
        defer std.heap.page_allocator.free(path);
        return os.module.inSystemTree(path);
    }

    fn isStopped(id: u32) bool {
        enter();
        defer leave();
        var it = first;
        while (it) |s| : (it = s.next) if (s.thread == id) return true;
        return false;
    }
};
