//! `Wraith.Tasks` for one plugin: fibers, or threads for code that can't use them. Unloading cancels everything and waits.

const std = @import("std");
const os = @import("lib_os");
const atomic = @import("lib_atomic");
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const wraith = @import("wraith");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const Answers = @import("game/Answers.zig");
const Scopes = @import("Scopes.zig");
const parks = @import("parks.zig");
const Progress = @import("Progress.zig");
const Things = @import("Things.zig");
const Phases = @import("graphics/Phases.zig");
const PluginPhases = @import("graphics/PluginPhases.zig").PluginPhases;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Tasks = @This();

/// `fn() void`, as the API hands it over.
pub const Work = @typeInfo(@TypeOf(W.Tasks.spawn)).@"fn".param_types[1].?;

a: std.mem.Allocator,
fibers: *Fibers,

/// Its plugin's, for game phases and the game window's thread. Null without a game.
things: ?*Things = null,

/// Makes `delayAsync`'s promises.
runtime: rt.Runtime,

/// Whether its code can run on a fiber.
on_fibers: bool,

/// The time of tasks that have no scope.
time: *usage.timing.Record,

/// Tasks that aren't in a `TaskGroup`.
group_: Fibers.Group = .{},

/// How many tasks and delays are pending. A futex for `wait`.
live: atomic.Value(u32) = .init(0),

closing: atomic.Value(bool) = .init(false),

/// Held for `groups` and `delays`.
lists_lock: os.sync.Mutex = .{},

groups: std.DoublyLinkedList = .{},
delays: std.DoublyLinkedList = .{},

/// Starts nothing new, and asks running tasks to stop.
pub fn cancel(t: *Tasks) void {
    t.closing.store(true, .seq_cst);
    t.group_.requestCancel(t.fibers);
    {
        t.lists_lock.lock();
        defer t.lists_lock.unlock();
        var at = t.groups.first;
        while (at) |n| : (at = n.next) Group.of(n).group.requestCancel(t.fibers);
    }
    while (t.takeDelay()) |d| d.settle(.gone);
}

/// One that won't ring now, off the list. Any ringing already ends itself.
fn takeDelay(t: *Tasks) ?*Delay {
    t.lists_lock.lock();
    defer t.lists_lock.unlock();
    while (t.delays.popFirst()) |n| {
        const d = Delay.of(n);
        d.listed = false;
        if (t.fibers.takeAlarm(&d.alarm)) return d;
    }
    return null;
}

/// After `cancel`, parks until nothing is running, then frees what the plugin left.
pub fn wait(t: *Tasks) void {
    while (true) {
        const n = t.live.load(.acquire);
        if (n == 0) break;
        t.fibers.futexWait(&t.live.raw, n, false, null) catch unreachable;
    }
    t.group_.wait(t.fibers);
    while (t.groups.popFirst()) |n| {
        const g = Group.of(n);
        g.group.wait(t.fibers);
        t.a.destroy(g);
    }
}

/// Whether its code is to run on fibers.
pub fn usesFibers(t: *const Tasks) bool {
    return t.on_fibers and !t.fibers.disabled.load(.acquire);
}

pub fn disableFibers(t: *Tasks) void {
    if (!t.fibers.disable()) return;
    const things = t.things orelse return;
    if (things.api.table != null) things.api.log().write(.info, "fibers are off, so every plugin runs on threads");
}

/// Runs `function(ctx)` where the plugin's code can: here, or off this task's fiber.
pub fn runHere(t: *Tasks, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    if (t.usesFibers()) return function(ctx);
    const Carried = Scopes.Carried(@TypeOf(ctx), function);
    t.fibers.runOnThread(Carried.init(ctx), Carried.run);
}

/// Runs `function(ctx)` off this task's fiber, still in its scope.
pub fn runOffFiber(t: *Tasks, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    const Carried = Scopes.Carried(@TypeOf(ctx), function);
    t.fibers.runOffFiber(Carried.init(ctx), Carried.run);
}

/// Runs a detour as a task on this thread. If already in a task, runs right away and keeps that task's answers.
pub fn runDetour(t: *Tasks, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    t.runCounted(ctx, true, function);
}

fn runCounted(t: *Tasks, ctx: anytype, counted: bool, comptime function: fn (@TypeOf(ctx)) void) void {
    const C = struct { tasks: *Tasks, ctx: @TypeOf(ctx), counted: bool };
    if (t.fibers.inTask()) {
        const aside = Answers.setAside();
        defer Answers.restore(aside);
        return function(ctx);
    }
    t.group_.runHere(t.fibers, C{ .tasks = t, .ctx = ctx, .counted = counted }, struct {
        fn run(c: C) void {
            if (c.counted) {
                c.tasks.meter();
                enterTiming(c.tasks.time);
            }
            c.tasks.fibers.setFrom(@intFromPtr(&function));
            function(c.ctx);
            skry_rt.letGo();
            // There may be one each frame
            Answers.clear();
            Scopes.set(null);
        }
    }.run);
}

/// Runs a call from the game's thread into the plugin, as a detour or off fibers if needed.
pub fn runInGame(t: *Tasks, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    if (t.usesFibers()) t.runDetour(ctx, function) else t.runOffFiber(ctx, function);
}

/// As `runInGame`, for what its caller times, so it isn't counted as one of its tasks too.
pub fn runTimed(t: *Tasks, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    if (t.usesFibers()) t.runCounted(ctx, false, function) else t.runOffFiber(ctx, function);
}

/// Starts host work for the plugin as one of its tasks. False if it can't.
pub fn serve(t: *Tasks, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) bool {
    if (!t.begin()) return false;
    const C = struct { tasks: *Tasks, ctx: @TypeOf(ctx), scope: ?*Scopes.Record };
    const scope = Scopes.currentOf(t.time.owner);
    t.group_.startAs(t.fibers, .{ .from = @intFromPtr(&function), .meter = t.meterIn(scope) }, C{ .tasks = t, .ctx = ctx, .scope = scope }, struct {
        fn run(c: C) void {
            defer c.tasks.end();
            Scopes.set(c.scope);
            enterTiming(c.tasks.timeIn(c.scope));
            function(c.ctx);
            letGo();
        }
    }.run) catch {
        t.end();
        return false;
    };
    return true;
}

/// Runs `function` as `serve` does and waits for it, on a thread of the game's. False if it can't run.
pub fn serveNow(t: *Tasks, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) bool {
    const C = struct {
        tasks: *Tasks,
        ctx: @TypeOf(ctx),

        /// A futex. Nothing may touch this after it's set.
        done: atomic.Value(u32) = .init(0),

        const C = @This();

        fn run(c: *C) void {
            const f = c.tasks.fibers;
            function(c.ctx);
            const word = &c.done.raw;
            c.done.store(1, .release);
            f.futexWake(word, 1);
        }
    };
    var c: C = .{ .tasks = t, .ctx = ctx };
    if (!t.serve(&c, C.run)) return false;
    while (c.done.load(.acquire) == 0) t.fibers.futexWait(&c.done.raw, 0, false, null) catch unreachable;
    return true;
}

/// Frees this task's data when it ends, as its stack is reused.
pub fn letGo() void {
    skry_rt.letGo();
    Answers.letGo();
    Scopes.set(null);
}

/// Counts this task's time for the plugin from here on.
pub fn meter(t: *Tasks) void {
    t.fibers.setMeter(meterOf(t.time));
}

/// What gets the time of a task started in `scope`.
fn meterIn(t: *Tasks, scope: ?*Scopes.Record) Fibers.Meter {
    return meterOf(t.timeIn(scope));
}

fn timeIn(t: *Tasks, scope: ?*Scopes.Record) *usage.timing.Record {
    const s = scope orelse return t.time;
    return usage.timing.find(t.time.owner, .task, s.name) catch t.time;
}

/// What this task does is in its own time, which its meter counts.
fn enterTiming(r: *usage.timing.Record) void {
    if (r.in(usage.timing.here())) |n| usage.timing.set(n);
}

/// A task of `Fibers`' with this for its `meter` is the record's.
fn meterOf(r: *usage.timing.Record) Fibers.Meter {
    return .{ .ctx = r, .add = count };
}

/// Whose a task is and the scope it was started in, by its `meter`. Null for Wraith's own.
pub fn recordOf(meter_: ?*anyopaque) ?*const usage.timing.Record {
    return @ptrCast(@alignCast(meter_ orelse return null));
}

fn count(ctx: *anyopaque, ns: u64) void {
    const time: *usage.timing.Record = @ptrCast(@alignCast(ctx));
    time.add(ns);
}

/// False once closing. `end` after each true.
fn begin(t: *Tasks) bool {
    _ = t.live.fetchAdd(1, .seq_cst);
    if (!t.closing.load(.seq_cst)) return true;
    t.end();
    return false;
}

fn end(t: *Tasks) void {
    // It can go once this is 0, and the wake only uses its address
    const f = t.fibers;
    const word = &t.live.raw;
    if (t.live.fetchSub(1, .acq_rel) == 1) f.futexWake(word, std.math.maxInt(u32));
}

fn run(t: *Tasks, g: *Fibers.Group, work: Work) bool {
    if (t.start(g, work)) return true;
    work.drop();
    return false;
}

/// `work` is still the caller's if it's false.
fn start(t: *Tasks, g: *Fibers.Group, work: Work) bool {
    if (!t.begin()) return false;
    const scope = Scopes.currentOf(t.time.owner);
    g.startAs(t.fibers, .{ .from = starter(), .meter = t.meterIn(scope) }, Job{ .tasks = t, .work = work, .scope = scope }, Job.run) catch {
        t.end();
        return false;
    };
    return true;
}

/// Where this was called from in the plugin, inside the call.
fn starter() usize {
    var all: [16]usize = undefined;
    const ours = os.module.selfBase();
    const found = os.symbols.callers(&all, 1);
    for (found) |at| if (os.module.containingBase(at) != ours) return at - 1;
    return if (found.len > 0) found[0] - 1 else 0;
}

const Job = struct {
    tasks: *Tasks,
    work: Work,
    scope: ?*Scopes.Record,

    fn run(j: Job) void {
        const t = j.tasks;
        defer t.end();
        // A thread frees its own when it ends
        defer Scopes.set(null);
        Scopes.set(j.scope);
        enterTiming(t.timeIn(j.scope));
        t.runHere(j.work, finish);
    }

    fn finish(work: Work) void {
        call(work);
        letGo();
    }

    fn call(work: Work) void {
        work.call(.{});
        work.drop();
    }

    /// Runs it on a thread that does others' work after, so it can't keep anything that its plugin owns.
    fn callElsewhere(work: Work) void {
        defer letGo();
        call(work);
    }
};

// `Wraith.Tasks`

pub fn spawn(t: *Tasks, work: Work) bool {
    return t.run(&t.group_, work);
}

pub fn group(t: *Tasks) W.TaskGroup {
    return .from(Group.create(t) orelse return .none);
}

pub fn queue(t: *Tasks) Skry.Queue {
    return .from(@as(*Queue, @ptrCast(t)));
}

pub fn blocking(t: *Tasks, work: Work) void {
    if (t.fibers.current() == null) return Job.call(work);
    const Carried = Scopes.Carried(Work, Job.callElsewhere);
    t.fibers.runBlocking(Carried.init(work), Carried.run);
}

pub fn blockingAsync(t: *Tasks, work: Work) Skry.Done {
    return parks.later(t, blocking, .{ t, work });
}

pub fn delay(t: *Tasks, ms: u32) void {
    if (!t.sleep(@as(i64, ms) * std.time.ns_per_ms)) t.recancel();
}

pub fn delayAsync(t: *Tasks, ms: u32) Skry.Done {
    return Delay.start(t, ms) catch .none;
}

pub fn sleep(t: *Tasks, ns: i64) bool {
    // Nothing wakes this, so only the time or a cancel ends it
    const never: u32 = 0;
    const started = os.time.nanos();
    while (true) {
        const left: ?u64 = if (ns < 0) null else @as(u64, @intCast(ns)) -| (os.time.nanos() - started);
        if (left == 0) return true;
        t.fibers.futexWait(&never, 0, true, left) catch return false;
    }
}

pub fn sleepAsync(t: *Tasks, ns: i64) Skry.Promise(bool) {
    return parks.later(t, sleep, .{ t, ns });
}

pub fn timeout(t: *Tasks, work: Work, ms: u32) W.TimeoutError {
    return .from(t.limited(work, ms));
}

pub fn timeoutAsync(t: *Tasks, work: Work, ms: u32) Skry.Promise(W.TimeoutError) {
    return parks.later(t, timeout, .{ t, work, ms });
}

fn limited(t: *Tasks, work: Work, ms: u32) W.TimeoutError.Error!void {
    const g = Group.create(t) orelse {
        work.drop();
        return error.Cancelled;
    };
    defer g.drop();
    if (!g.start(work)) return error.Cancelled;
    var limit: Limit = .{ .group = g };
    t.fibers.setAlarm(&limit.alarm, @as(u64, ms) * std.time.ns_per_ms) catch return error.Cancelled;
    const finished = g.wait();
    const rang = !t.fibers.takeAlarm(&limit.alarm);
    if (rang) limit.wait();
    if (!finished) return error.Cancelled;
    if (rang) return error.TimedOut;
}

/// Cancels `group` as its time's up.
const Limit = struct {
    group: *Group,
    alarm: Fibers.Alarm = .{ .ring = ring },

    /// 1 once it's done ringing, as a futex.
    rang: atomic.Value(u32) = .init(0),

    fn ring(alarm: *Fibers.Alarm) void {
        const l: *Limit = @fieldParentPtr("alarm", alarm);
        const f = l.group.tasks.fibers;
        l.group.group.requestCancel(f);
        // It can go once this is set, and the wake only uses its address
        const word = &l.rang.raw;
        l.rang.store(1, .release);
        f.futexWake(word, std.math.maxInt(u32));
    }

    fn wait(l: *Limit) void {
        while (l.rang.load(.acquire) == 0) l.group.tasks.fibers.futexWait(&l.rang.raw, 0, false, null) catch unreachable;
    }
};

pub fn within(t: *Tasks, T: Skry.TypeId, when: W.When, work: Work) W.PhaseError {
    return .from(t.runWithin(T, when, work));
}

pub fn withinAsync(t: *Tasks, T: Skry.TypeId, when: W.When, work: Work) Skry.Promise(W.PhaseError) {
    return parks.later(t, within, .{ t, T, when, work });
}

fn runWithin(t: *Tasks, T: Skry.TypeId, when: W.When, work: Work) W.PhaseError.Error!void {
    const things = t.things orelse {
        work.drop();
        return error.NoFrames;
    };
    const e = @as(*PluginPhases, @ptrCast(things)).phase(T) orelse {
        work.drop();
        return error.NoFrames;
    };
    return t.withinPhase(e, when, work);
}

/// `within`, by the phase itself.
pub fn withinPhase(t: *Tasks, e: *Phases.Phase, when: W.When, work: Work) W.PhaseError.Error!void {
    const things = t.things orelse {
        work.drop();
        return error.NoFrames;
    };
    const p = &things.display.graphics.phases;
    const m = e.moment(when) orelse {
        work.drop();
        return error.NoFrames;
    };
    if (!p.runs(e)) {
        work.drop();
        return error.NoFrames;
    }
    // A task on fibers hops there and back. One that can't move posts and waits
    if (t.usesFibers()) if (t.fibers.placeOf()) |back| moved: {
        p.enter(t.fibers, e, m) catch |err| {
            if (err == error.Deadlock) break :moved;
            work.drop();
            return err;
        };
        defer work.drop();
        work.call(.{});
        return Phases.hop(t.fibers, back) catch {};
    } else |_| {};
    if (e.pipeline.isHere()) {
        work.drop();
        skry_rt.explain.explain("Deadlock", "this is that phase's own thread, which would wait for itself");
        return error.Deadlock;
    }
    return Within.post(t, things, e, when, work);
}

pub fn withinWindow(t: *Tasks, work: Work) W.PhaseError {
    return .from(t.runWithinWindow(work));
}

pub fn withinWindowAsync(t: *Tasks, work: Work) Skry.Promise(W.PhaseError) {
    return parks.later(t, withinWindow, .{ t, work });
}

fn runWithinWindow(t: *Tasks, work: Work) W.PhaseError.Error!void {
    const things = t.things orelse {
        work.drop();
        return error.NoFrames;
    };
    const to = &things.display.input.window_thread;
    if (!to.there()) {
        work.drop();
        return error.NoFrames;
    }
    if (to.isHere()) {
        defer work.drop();
        return work.call(.{});
    }
    return Within.postTo(t, work, Within.toWindow);
}

/// Work posted to a phase or the window by `within`, while its caller waits.
const Within = struct {
    tasks: *Tasks,
    work: Work,

    /// The caller's and the posted call's.
    refs: atomic.Value(u32) = .init(2),

    /// As `State`, a futex.
    state: atomic.Value(u32) = .init(@backingInt(State.posted)),

    const State = enum(u32) { posted, running, ran, dropped, abandoned };

    fn post(t: *Tasks, things: *Things, e: *Phases.Phase, when: W.When, work: Work) W.PhaseError.Error!void {
        const To = struct { things: *Things, phase: *Phases.Phase, when: W.When };
        return postTo(t, work, To{ .things = things, .phase = e, .when = when });
    }

    /// To a phase, or `toWindow`.
    fn postTo(t: *Tasks, work: Work, to: anytype) W.PhaseError.Error!void {
        const w = t.a.create(Within) catch {
            work.drop();
            return error.Cancelled;
        };
        w.* = .{ .tasks = t, .work = work };
        const is_posted = if (@TypeOf(to) == @TypeOf(toWindow)) t.serve(w, to) else if (Phases.Call.create(to.things, to.phase, to.when, .owned(w, runWork, dropped), true)) |_| true else |_| false;
        if (!is_posted) {
            work.drop();
            t.a.destroy(w);
            return error.Cancelled;
        }
        defer w.unref();
        while (true) switch (@as(State, @fromBackingInt(@intCast(w.state.load(.acquire))))) {
            .ran => return,
            .dropped, .abandoned => return error.Cancelled,
            .running => t.fibers.futexWait(&w.state.raw, @backingInt(State.running), false, null) catch unreachable,
            .posted => t.fibers.futexWait(&w.state.raw, @backingInt(State.posted), true, null) catch {
                // Running work has to finish first, as it may use the caller's stack
                if (w.state.cmpxchgStrong(@backingInt(State.posted), @backingInt(State.abandoned), .acq_rel, .acquire) == null) return error.Cancelled;
            },
        };
    }

    /// A task of Wraith's, which can go there.
    fn toWindow(w: *Within) void {
        defer w.dropped();
        const things = w.tasks.things orelse return;
        const to = &things.display.input.window_thread;
        if (!to.there()) return;
        Phases.hop(w.tasks.fibers, &to.place) catch return;
        w.tasks.runInGame(w, runWork);
    }

    fn runWork(w: *Within) void {
        if (w.state.cmpxchgStrong(@backingInt(State.posted), @backingInt(State.running), .acq_rel, .acquire) != null) return;
        w.work.call(.{});
        w.set(.ran);
    }

    fn dropped(w: *Within) void {
        _ = w.state.cmpxchgStrong(@backingInt(State.posted), @backingInt(State.dropped), .acq_rel, .acquire);
        w.tasks.fibers.futexWake(&w.state.raw, std.math.maxInt(u32));
        w.unref();
    }

    fn set(w: *Within, to: State) void {
        w.state.store(@backingInt(to), .release);
        w.tasks.fibers.futexWake(&w.state.raw, std.math.maxInt(u32));
    }

    fn unref(w: *Within) void {
        if (w.refs.fetchSub(1, .acq_rel) != 1) return;
        w.work.drop();
        w.tasks.a.destroy(w);
    }
};

pub fn isOnWindow(t: *Tasks) bool {
    const things = t.things orelse return false;
    return things.display.input.window_thread.isHere();
}

pub fn isOnWorker(t: *Tasks) bool {
    // Off a task, as C#'s code can be, a worker's own thread still is one
    return (t.fibers.placeOf() catch return t.fibers.onWorker()) == null;
}

pub fn futexWait(t: *Tasks, word: *u32, expected: u32, ns: i64, cancelable: bool) bool {
    t.fibers.futexWait(word, expected, cancelable, if (ns < 0) null else @intCast(ns)) catch return false;
    return true;
}

pub fn futexWaitAsync(t: *Tasks, word: *u32, expected: u32, ns: i64, cancelable: bool) Skry.Promise(bool) {
    return parks.later(t, futexWait, .{ t, word, expected, ns, cancelable });
}

pub fn futexWake(t: *Tasks, word: *u32, most: u32) void {
    t.fibers.futexWake(word, most);
}

pub fn lock(t: *Tasks, l: *W.Lock, cancelable: bool) bool {
    // 0 is free, 1 taken, 2 taken with others waiting
    if (atomic.cmpxchg(u32, &l.state, 0, 1, .acquire, .monotonic) == null) return true;
    while (atomic.rmw(u32, &l.state, .Xchg, 2, .acquire) != 0) t.fibers.futexWait(&l.state, 2, cancelable, null) catch return false;
    return true;
}

pub fn lockAsync(t: *Tasks, l: *W.Lock, cancelable: bool) Skry.Promise(bool) {
    return parks.later(t, lock, .{ t, l, cancelable });
}

pub fn tryLock(_: *Tasks, l: *W.Lock) bool {
    return atomic.cmpxchg(u32, &l.state, 0, 1, .acquire, .monotonic) == null;
}

pub fn unlock(t: *Tasks, l: *W.Lock) void {
    if (atomic.rmw(u32, &l.state, .Xchg, 0, .release) == 2) t.fibers.futexWake(&l.state, 1);
}

pub fn checkCancel(t: *Tasks) bool {
    t.fibers.io().checkCancel() catch return true;
    return false;
}

pub fn recancel(t: *Tasks) void {
    t.fibers.io().recancel();
}

pub fn protect(t: *Tasks, on: bool) bool {
    return t.fibers.io().swapCancelProtection(if (on) .blocked else .unblocked) == .blocked;
}

/// The tasks as a `Skry.Queue`. Lasts as long as they do, even if dropped.
/// None without a plugin, as in tests of tasks alone.
pub fn progress(t: *Tasks, title: []const u8) W.Progress {
    return .from(Progress.create(t.things orelse return .none, title) catch return .none);
}

pub fn allProgress(t: *Tasks) []const W.ProgressInfo {
    const things = t.things orelse return &.{};
    return things.display.progress.get() catch &.{};
}

const Queue = opaque {
    pub fn post(q: *Queue, work: Work) bool {
        const t: *Tasks = @ptrCast(@alignCast(q));
        return t.start(&t.group_, work);
    }

    pub fn poll(_: *Queue) u32 {
        return 0;
    }

    pub fn drop(_: *Queue) void {}
};

/// A `Wraith.TaskGroup`.
const Group = struct {
    tasks: *Tasks,
    group: Fibers.Group = .{},
    node: std.DoublyLinkedList.Node = .{},

    fn of(n: *std.DoublyLinkedList.Node) *Group {
        return @fieldParentPtr("node", n);
    }

    /// Null once closing.
    fn create(t: *Tasks) ?*Group {
        const g = t.a.create(Group) catch return null;
        g.* = .{ .tasks = t };
        t.lists_lock.lock();
        defer t.lists_lock.unlock();
        if (t.closing.load(.seq_cst)) {
            t.a.destroy(g);
            return null;
        }
        t.groups.append(&g.node);
        return g;
    }

    pub fn start(g: *Group, work: Work) bool {
        const t = g.tasks;
        if (!t.run(&g.group, work)) return false;
        // A `cancel` ending as the tasks did could have let it go uncancelled
        if (t.closing.load(.seq_cst)) g.group.requestCancel(t.fibers);
        return true;
    }

    pub fn wait(g: *Group) bool {
        g.group.waitCancelable(g.tasks.fibers) catch {
            g.cancel();
            return false;
        };
        return true;
    }

    pub fn waitAsync(g: *Group) Skry.Promise(bool) {
        return parks.later(g.tasks, Group.wait, .{g});
    }

    pub fn cancel(g: *Group) void {
        g.group.cancel(g.tasks.fibers);
    }

    pub fn cancelAsync(g: *Group) Skry.Done {
        return parks.later(g.tasks, Group.cancel, .{g});
    }

    /// Cancels its tasks and waits for them. From one of them, that one's freed with it as it ends.
    pub fn drop(g: *Group) void {
        const t = g.tasks;
        const inside = g.group.hasCurrent(t.fibers);
        if (inside) g.group.cancelOthers(t.fibers, .{ .ctx = g, .call = destroy }) else g.cancel();
        {
            t.lists_lock.lock();
            defer t.lists_lock.unlock();
            t.groups.remove(&g.node);
        }
        if (!inside) t.a.destroy(g);
    }

    fn destroy(ctx: *anyopaque) void {
        const g: *Group = @ptrCast(@alignCast(ctx));
        g.tasks.a.destroy(g);
    }
};

/// A promise an alarm settles. Whoever takes the alarm ends it, so it's ended once.
const Delay = struct {
    a: std.mem.Allocator,
    fibers: *Fibers,
    tasks: *Tasks,
    resolver: rt.Resolver,
    alarm: Fibers.Alarm = .{ .ring = ring },
    node: std.DoublyLinkedList.Node = .{},

    /// In `delays`, under its lock.
    listed: bool = true,

    /// Held by whoever ends it and its promise, which calls it when it's cancelled.
    refs: atomic.Value(u32) = .init(2),

    fn of(n: *std.DoublyLinkedList.Node) *Delay {
        return @fieldParentPtr("node", n);
    }

    fn start(t: *Tasks, ms: u32) error{OutOfMemory}!Skry.Done {
        const pair = try rt.make(t.runtime, Skry.Done);
        if (!t.begin()) {
            pair.resolver.fail(.gone);
            return pair.promise;
        }
        const d = t.a.create(Delay) catch {
            t.end();
            pair.resolver.fail(.internal);
            return pair.promise;
        };
        d.* = .{ .a = t.a, .fibers = t.fibers, .tasks = t, .resolver = pair.resolver };
        pair.resolver.carry_on(t.queue());
        pair.resolver.on_cancel(.owned(d, cancelled, unref));
        if (!d.list(ms)) d.settle(.gone);
        return pair.promise;
    }

    /// Set and listed together, so it's listed as it rings and `cancel` finds it set.
    fn list(d: *Delay, ms: u32) bool {
        const t = d.tasks;
        t.lists_lock.lock();
        defer t.lists_lock.unlock();
        if (t.closing.load(.seq_cst)) return false;
        t.fibers.setAlarm(&d.alarm, @as(u64, ms) * std.time.ns_per_ms) catch return false;
        t.delays.append(&d.node);
        return true;
    }

    fn ring(alarm: *Fibers.Alarm) void {
        const d: *Delay = @fieldParentPtr("alarm", alarm);
        d.unlist();
        d.settle(null);
    }

    /// Its waiter's given up.
    fn cancelled(d: *Delay) void {
        if (!d.fibers.takeAlarm(&d.alarm)) return;
        d.unlist();
        d.settle(.cancelled);
    }

    fn unlist(d: *Delay) void {
        const t = d.tasks;
        t.lists_lock.lock();
        defer t.lists_lock.unlock();
        if (d.listed) t.delays.remove(&d.node);
    }

    fn settle(d: *Delay, why: ?Skry.Failure) void {
        const t = d.tasks;
        if (why) |w| d.resolver.fail(w) else rt.resolve(d.resolver, {});
        d.unref();
        t.end();
    }

    fn unref(d: *Delay) void {
        if (d.refs.fetchSub(1, .acq_rel) == 1) d.a.destroy(d);
    }
};

const tests = struct {
    const Usage = @import("Usage.zig");

    const testing = std.testing;

    /// A plugin's tasks, with nothing but them.
    const Harness = struct {
        fibers: Fibers,
        runtime: rt.Runtime,
        tasks: Tasks,

        fn init(h: *Harness, on_fibers: bool) !void {
            h.runtime = .from(try skry_rt.Runtime.create(testing.allocator));
            try h.fibers.init(testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
            h.tasks = .{ .a = testing.allocator, .fibers = &h.fibers, .runtime = h.runtime, .on_fibers = on_fibers, .time = try usage.timing.find("example.tasks", .task, "") };
        }

        fn deinit(h: *Harness) void {
            h.tasks.cancel();
            h.tasks.wait();
            h.fibers.deinit();
            h.runtime.drop();
        }
    };

    /// What tests' tasks do, counted.
    const Doing = struct {
        tasks: W.Tasks,
        did: atomic.Value(u32) = .init(0),
        cancelled: atomic.Value(u32) = .init(0),
        dropped: atomic.Value(u32) = .init(0),
        word: u32 = 0,

        fn once(d: *Doing) void {
            _ = d.did.fetchAdd(1, .acq_rel);
        }

        fn forever(d: *Doing) void {
            d.once();
            if (!d.tasks.sleep(-1)) _ = d.cancelled.fetchAdd(1, .acq_rel);
        }

        fn drop(d: *Doing) void {
            _ = d.dropped.fetchAdd(1, .acq_rel);
        }

        fn reached(d: *Doing, n: u32) !void {
            for (0..500) |_| {
                if (d.did.load(.acquire) == n) return;
                os.thread.sleepMs(10);
            }
            return error.TestUnexpectedResult;
        }
    };

    test "closing cancels what's running, waits for it and refuses more, on fibers or threads" {
        for ([_]bool{ true, false }) |on_fibers| {
            var h: Harness = undefined;
            try h.init(on_fibers);
            const w: W.Tasks = .from(&h.tasks);
            var d: Doing = .{ .tasks = w };
            // More than there are workers or blocking threads
            for (0..20) |_| try testing.expect(w.spawn(.owned(&d, Doing.forever, Doing.drop)));
            // One group left for it to free
            const g = w.group();
            for (0..5) |_| try testing.expect(g.start(.owned(&d, Doing.forever, Doing.drop)));
            try d.reached(25);
            h.tasks.cancel();
            h.tasks.wait();
            try testing.expectEqual(25, d.cancelled.load(.acquire));
            try testing.expectEqual(25, d.dropped.load(.acquire));
            try testing.expect(!w.spawn(.owned(&d, Doing.forever, Doing.drop)));
            try testing.expectEqual(26, d.dropped.load(.acquire));
            try testing.expectEqual(null, w.group().table);
            h.deinit();
        }
    }

    test "a group's waited for and cancelled, and used again" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const w: W.Tasks = .from(&h.tasks);
        var d: Doing = .{ .tasks = w };
        const g = w.group();
        for (0..10) |_| try testing.expect(g.start(.init(&d, Doing.once)));
        try testing.expect(g.wait());
        try testing.expectEqual(10, d.did.load(.acquire));
        for (0..3) |_| try testing.expect(g.start(.init(&d, Doing.forever)));
        try d.reached(13);
        g.cancel();
        try testing.expectEqual(3, d.cancelled.load(.acquire));
        try testing.expect(g.start(.init(&d, Doing.once)));
        g.drop();
        try testing.expectEqual(14, d.did.load(.acquire));
    }

    /// A group's task that drops its group once the others run.
    const Dropper = struct {
        group: W.TaskGroup,
        doing: *Doing,
        after: os.atomic.Value(u32) = .init(std.math.maxInt(u32)),

        fn run(x: *Dropper) void {
            x.doing.reached(3) catch return;
            x.group.drop();
            x.after.store(x.doing.cancelled.load(.acquire), .release);
        }
    };

    test "a group dropped from one of its tasks cancels and waits for the rest, and goes as that one ends" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const w: W.Tasks = .from(&h.tasks);
        var d: Doing = .{ .tasks = w };
        const g = w.group();
        for (0..3) |_| try testing.expect(g.start(.init(&d, Doing.forever)));
        var x: Dropper = .{ .group = g, .doing = &d };
        try testing.expect(g.start(.init(&x, Dropper.run)));
        for (0..500) |_| {
            if (x.after.load(.acquire) != std.math.maxInt(u32)) break;
            os.thread.sleepMs(10);
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(3, x.after.load(.acquire));
    }

    test "delays settle in time, end when given up on, and are gone as it closes" {
        var h: Harness = undefined;
        try h.init(true);
        const w: W.Tasks = .from(&h.tasks);
        const before = os.time.nanos();
        try rt.await(testing.io, w.delayAsync(20));
        try testing.expect(os.time.nanos() - before >= 20 * std.time.ns_per_ms);
        try testing.expect(!w.delayAsync(60_000).cancel());
        // The first is still ending itself, and the second ended when cancelled
        for (0..500) |_| {
            if (h.tasks.live.load(.acquire) == 0) break;
            os.thread.sleepMs(10);
        } else return error.TestUnexpectedResult;

        // Its waiter carries on as a task
        var d: Doing = .{ .tasks = w };
        const short = w.delayAsync(1);
        short.then(.init(&d, Doing.once), .none);
        try d.reached(1);
        try short.take();
        short.drop();

        const long = w.delayAsync(60_000);
        h.deinit();
        try testing.expect(long.settled());
        try testing.expectError(error.gone, long.take());
        long.drop();
    }

    test "what takes longer than its time's cancelled, and what's done in it isn't, on fibers or threads" {
        for ([_]bool{ true, false }) |on_fibers| {
            var h: Harness = undefined;
            try h.init(on_fibers);
            const w: W.Tasks = .from(&h.tasks);
            var d: Doing = .{ .tasks = w };
            try w.timeout(.owned(&d, Doing.once, Doing.drop), 60_000);
            try testing.expectEqual(0, d.cancelled.load(.acquire));
            try testing.expectError(error.TimedOut, w.timeout(.owned(&d, Doing.forever, Doing.drop), 10));
            try testing.expectEqual(1, d.cancelled.load(.acquire));
            // In a task, which is cancelled with it
            var l: Limited = .{ .doing = &d };
            try testing.expect(w.spawn(.init(&l, Limited.run)));
            try d.reached(3);
            h.tasks.cancel();
            h.tasks.wait();
            try testing.expectError(error.Cancelled, l.result);
            try testing.expectEqual(2, d.cancelled.load(.acquire));
            try testing.expectError(error.Cancelled, w.timeout(.owned(&d, Doing.once, Doing.drop), 10));
            try testing.expectEqual([2]u32{ 3, 4 }, .{ d.did.load(.acquire), d.dropped.load(.acquire) });
            h.deinit();
        }
    }

    const Limited = struct {
        doing: *Doing,
        result: anyerror!void = {},

        fn run(l: *Limited) void {
            l.result = l.doing.tasks.timeout(.owned(l.doing, Doing.forever, Doing.drop), 60_000);
        }
    };

    const Waiter = struct {
        doing: Doing,
        heard: bool = false,
        told_again: bool = false,
        protected: bool = false,

        fn run(x: *Waiter) void {
            const w = x.doing.tasks;
            x.doing.once();
            while (@atomicLoad(u32, &x.doing.word, .acquire) == 0) _ = w.futexWait(&x.doing.word, 0, -1, false);
            // Cancelled by now, but not told while it's protected
            _ = w.protect(true);
            x.protected = w.sleep(1_000_000) and !w.checkCancel();
            _ = w.protect(false);
            x.heard = w.checkCancel() and !w.checkCancel();
            w.recancel();
            // `delay` ends early, and says it again
            w.recancel();
            w.delay(60_000);
            x.told_again = w.checkCancel();
        }
    };

    test "what waits has an async version, begun once it's waited on, which ends as it closes" {
        for ([_]bool{ true, false }) |on_fibers| {
            var h: Harness = undefined;
            try h.init(on_fibers);
            const w: W.Tasks = .from(&h.tasks);
            try testing.expect(try rt.await(testing.io, w.sleepAsync(1)));
            const unwanted = w.sleepAsync(-1);
            try testing.expect(!unwanted.settled());
            unwanted.drop();
            var given_up: Later = .{};
            const first = w.sleepAsync(-1);
            first.then(.owned(&given_up, Later.run, Later.dropped), .none);
            try testing.expect(!first.cancel());
            var later: Later = .{};
            const last = w.sleepAsync(-1);
            last.then(.owned(&later, Later.run, Later.dropped), .none);
            h.tasks.cancel();
            h.tasks.wait();
            try testing.expectEqual(Later{ .drops = 1 }, given_up);
            try testing.expectEqual(Later{ .runs = 1, .drops = 1 }, later);
            var slept = true;
            try last.take(&slept);
            try testing.expect(!slept);
            last.drop();
            try testing.expectError(error.gone, rt.await(testing.io, w.sleepAsync(1)));
            h.deinit();
        }
    }

    /// A pending call, and how often it ran.
    const Later = struct {
        runs: u32 = 0,
        drops: u32 = 0,

        fn run(l: *Later) void {
            l.runs += 1;
        }

        fn dropped(l: *Later) void {
            l.drops += 1;
        }
    };

    test "a task waits on a word, and is told it's cancelled once" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const w: W.Tasks = .from(&h.tasks);
        var x: Waiter = .{ .doing = .{ .tasks = w } };
        try testing.expect(w.spawn(.init(&x, Waiter.run)));
        try x.doing.reached(1);
        h.tasks.cancel();
        @atomicStore(u32, &x.doing.word, 1, .release);
        w.futexWake(&x.doing.word, 1);
        h.tasks.wait();
        try testing.expect(x.protected and x.heard and x.told_again);
    }

    /// Takes a lock the test holds, to count once it has it.
    const Locker = struct {
        doing: Doing,
        lock: W.Lock = .{},
        counted: u32 = 0,

        fn run(x: *Locker) void {
            x.doing.once();
            if (!x.doing.tasks.lock(&x.lock, false)) return;
            defer x.doing.tasks.unlock(&x.lock);
            x.counted += 1;
        }
    };

    test "tasks waiting for a lock free their threads, and each takes it once it's let go" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const w: W.Tasks = .from(&h.tasks);
        var x: Locker = .{ .doing = .{ .tasks = w } };
        try testing.expect(w.lock(&x.lock, false));
        var held = true;
        // Else what waits for it can't finish
        defer if (held) w.unlock(&x.lock);
        // More than there are workers
        for (0..20) |_| try testing.expect(w.spawn(.init(&x, Locker.run)));
        try x.doing.reached(20);
        var other: Doing = .{ .tasks = w };
        try testing.expect(w.spawn(.init(&other, Doing.once)));
        try other.reached(1);
        w.unlock(&x.lock);
        held = false;
        for (0..500) |_| {
            if (w.lock(&x.lock, false)) {
                defer w.unlock(&x.lock);
                if (x.counted == 20) break;
            }
            os.thread.sleepMs(10);
        }
        try testing.expectEqual(20, x.counted);
    }

    /// Takes a `std.Io.Mutex` over the SDK's `Io`, which the test holds, to count once it has it.
    const IoLocker = struct {
        doing: Doing,
        io: @import("wraith_sdk").Io,
        lock: std.Io.Mutex = .init,
        counted: u32 = 0,

        fn run(x: *IoLocker) void {
            x.doing.once();
            x.lock.lockUncancelable(x.io.io());
            defer x.lock.unlock(x.io.io());
            x.counted += 1;
        }
    };

    test "the SDK's Io suspends tasks waiting on a std.Io.Mutex, so their threads are free" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const w: W.Tasks = .from(&h.tasks);
        var x: IoLocker = .{ .doing = .{ .tasks = w }, .io = .{ .tasks = w, .heap = try ioHeap() } };
        x.lock.lockUncancelable(x.io.io());
        var held = true;
        // Else what waits for it can't finish
        defer if (held) x.lock.unlock(x.io.io());
        // More than there are workers
        for (0..20) |_| try testing.expect(w.spawn(.init(&x, IoLocker.run)));
        try x.doing.reached(20);
        var other: Doing = .{ .tasks = w };
        try testing.expect(w.spawn(.init(&other, Doing.once)));
        try other.reached(1);
        x.lock.unlock(x.io.io());
        held = false;
        for (0..500) |_| {
            x.lock.lockUncancelable(x.io.io());
            const counted = x.counted;
            x.lock.unlock(x.io.io());
            if (counted == 20) break;
            os.thread.sleepMs(10);
        }
        try testing.expectEqual(20, x.counted);
    }

    /// A file round trip through the SDK's `Io`.
    const IoFiler = struct {
        doing: Doing,
        io: @import("wraith_sdk").Io,
        dir: std.Io.Dir,
        right: atomic.Value(u32) = .init(0),
        next: atomic.Value(u32) = .init(0),

        fn run(x: *IoFiler) void {
            defer x.doing.once();
            const io = x.io.io();
            var name_buffer: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buffer, "{d}.txt", .{x.next.fetchAdd(1, .monotonic)}) catch return;
            x.dir.writeFile(io, .{ .sub_path = name, .data = name }) catch return;
            var into: [32]u8 = undefined;
            const got = x.dir.readFile(io, name, &into) catch return;
            if (std.mem.eql(u8, got, name)) _ = x.right.fetchAdd(1, .acq_rel);
        }
    };

    test "the SDK's Io reads and writes files from tasks, on threads that can block" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const w: W.Tasks = .from(&h.tasks);
        var x: IoFiler = .{ .doing = .{ .tasks = w }, .io = .{ .tasks = w, .heap = try ioHeap() }, .dir = tmp.dir };
        // More than there are workers
        for (0..20) |_| try testing.expect(w.spawn(.init(&x, IoFiler.run)));
        try x.doing.reached(20);
        try testing.expectEqual(20, x.right.load(.acquire));
    }

    /// What the SDK's `Io` holds its tasks in.
    fn ioHeap() !W.Heap {
        return Usage.heapOf(try usage.heap.find("example.tasks", "io"));
    }

    /// Runs futures and a group through the SDK's `Io`, from a task.
    const IoSpawner = struct {
        doing: Doing,
        io: @import("wraith_sdk").Io,
        sum: atomic.Value(u32) = .init(0),
        never: std.Io.Event = .unset,
        right: bool = false,

        fn run(x: *IoSpawner) void {
            defer x.doing.once();
            const io = x.io.io();
            var a = io.concurrent(double, .{21}) catch return;
            var b = io.async(double, .{4});
            var members: std.Io.Group = .init;
            for (1..5) |n| members.concurrent(io, add, .{ x, @as(u32, @intCast(n)) }) catch return;
            members.await(io) catch return;
            var stuck = io.concurrent(waitForever, .{x}) catch return;
            const cancelled = stuck.cancel(io);
            x.right = a.await(io) == 42 and b.await(io) == 8 and x.sum.load(.acquire) == 10 and cancelled == error.Canceled;
        }

        fn double(n: u32) u32 {
            return n * 2;
        }

        fn add(x: *IoSpawner, n: u32) void {
            _ = x.sum.fetchAdd(n, .acq_rel);
        }

        fn waitForever(x: *IoSpawner) std.Io.Cancelable!void {
            return x.never.wait(x.io.io());
        }
    };

    test "the SDK's Io runs futures and groups as tasks, and cancels them, on fibers or threads" {
        for ([_]bool{ true, false }) |on_fibers| {
            var h: Harness = undefined;
            try h.init(on_fibers);
            defer h.deinit();
            const r = try usage.heap.find("example.tasks", "io");
            const w: W.Tasks = .from(&h.tasks);
            var x: IoSpawner = .{ .doing = .{ .tasks = w }, .io = .{ .tasks = w, .heap = Usage.heapOf(r) } };
            try testing.expect(w.spawn(.init(&x, IoSpawner.run)));
            try x.doing.reached(1);
            try testing.expect(x.right);
            try testing.expectEqual(0, r.live_bytes.load(.monotonic));
        }
    }

    /// Runs in a scope's task and passes the scope on in every way possible.
    const InScope = struct {
        tasks: W.Tasks,
        scope: *Scopes.Record,
        right: atomic.Value(u32) = .init(0),

        fn run(x: *InScope) void {
            x.look();
            x.tasks.blocking(.init(x, look));
            const g = x.tasks.group();
            defer g.drop();
            if (g.start(.init(x, look))) _ = g.wait();
            const other = (Scopes.find("example.tasks", "other") catch return).api();
            const entered = other.enter();
            _ = g.start(.init(x, inOther)) and g.wait();
            other.leave(entered);
            x.look();
        }

        fn look(x: *InScope) void {
            if (Scopes.currentOf("example.tasks") == x.scope) _ = x.right.fetchAdd(1, .acq_rel);
        }

        fn inOther(x: *InScope) void {
            const r = Scopes.currentOf("example.tasks") orelse return;
            if (std.mem.eql(u8, r.name, "other")) _ = x.right.fetchAdd(1, .acq_rel);
        }
    };

    test "a scope goes with what's started in it, on fibers or threads" {
        for ([_]bool{ true, false }) |on_fibers| {
            var h: Harness = undefined;
            try h.init(on_fibers);
            defer h.deinit();
            const w: W.Tasks = .from(&h.tasks);
            const scope = try Scopes.find("example.tasks", "scoped");
            var x: InScope = .{ .tasks = w, .scope = scope };
            const g = w.group();
            defer g.drop();
            const entered = scope.enter();
            try testing.expect(g.start(.init(&x, InScope.run)));
            scope.leave(entered);
            try testing.expect(g.wait());
            try testing.expectEqual(5, x.right.load(.acquire));
            // Nothing's left of it for the next on the same stack
            for (0..4) |_| try testing.expect(g.start(.init(&x, InScope.look)));
            try testing.expect(g.wait());
            try testing.expectEqual(5, x.right.load(.acquire));
        }
        try testing.expect((try usage.timing.find("example.tasks", .task, "scoped")).get().calls > 0);
    }
};

test {
    _ = tests;
}
