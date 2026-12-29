//! A `std.Io` whose tasks are fibers on a few workers. File and network calls run on blocking threads.
//! A `Place` is a queue another thread polls, like the render thread. `hop` moves a task there.

const Fibers = @This();

const std = @import("std");
const atomic = @import("lib_os").atomic;
const builtin = @import("builtin");
const os = @import("lib_os");
const timing = @import("lib_usage").timing;
const Ring = @import("lib_memory").Ring;

const Io = std.Io;
const Alignment = std.mem.Alignment;
const Atomic = atomic.Value;
const Mutex = os.sync.Mutex;
const Debug = os.sys.Win32.System.Diagnostics.Debug;
const log = std.log.scoped(.fibers);
pub const Context = Debug.CONTEXT;

gpa: std.mem.Allocator,
threaded: Io.Threaded,

/// The inner `Threaded`'s, for forwarded calls and parking normal threads.
inner: Io,

options: Options,
workers: []os.thread.Thread,
timers: Timers,
blocking: Blocking = .{},

/// Tasks ready for a worker.
ready: Fifo = .{},

ready_lock: Mutex = .{},

/// Bumped with each push, for idle workers to wait on.
ready_seq: Atomic(u32) = .init(0),

stopping: bool = false,

/// Parked tasks and threads, by address.
buckets: [bucket_count]Bucket = @splat(.{}),

/// Finished tasks for reuse. Up to `max_idle` keep their stacks, the rest don't.
idle: ?*Task = null,

idle_count: u32 = 0,
bare: ?*Task = null,

/// Each task's fiber holds its own task here, set as it starts.
running: os.fiber.Local(*Task),

/// Every task ever made, freed at `deinit`, so an old timer never points at freed memory.
all: ?*Task = null,

pool_lock: Mutex = .{},

/// How many there are, and how many have been started. Under `pool_lock`.
made: usize = 0,

last_id: u64 = 0,

/// Whoever starts work is to keep its code off fibers. Set by `disable`, for good.
disabled: Atomic(bool) = .init(false),

/// Hears that.
on_disabled: ?*Signal = null,

/// The last to finish. Under `pool_lock`.
done: Ring(Info),

/// Awaited futures for reuse, `64 << i` bytes each. Under `pool_lock`.
spare_futures: [future_sizes]?*Spare = @splat(null),

pub const Options = struct {
    /// Null for cores − 2, from 2 to 8: we're a guest in someone else's process.
    workers: ?u32 = null,

    /// Address space for each task's stack, committed as it's used. Blocking calls use their own threads' stacks.
    stack: usize = 256 << 10,

    /// Finished tasks that keep their stacks for the next.
    max_idle: u32 = 64,
};

const bucket_count = 64;

/// Starts the workers. `f` must not move.
pub fn init(f: *Fibers, gpa: std.mem.Allocator, options: Options) !void {
    var done: Ring(Info) = try .init(gpa, 64);
    errdefer done.deinit(gpa);
    f.* = .{ .gpa = gpa, .threaded = .init(gpa, .{}), .inner = undefined, .options = options, .workers = &.{}, .timers = .{}, .running = try .init(), .done = done };
    errdefer f.running.deinit();
    f.inner = f.threaded.io();
    errdefer f.threaded.deinit();
    const cores: u32 = @intCast(std.Thread.getCpuCount() catch 4);
    const count = options.workers orelse std.math.clamp(cores -| 2, 2, 8);
    f.workers = try gpa.alloc(os.thread.Thread, count);
    errdefer gpa.free(f.workers);
    f.timers.thread = try os.thread.spawn("Wraith timers", f, Timers.run);
    errdefer f.timers.stop(f);
    var started: usize = 0;
    errdefer f.stopWorkers(f.workers[0..started]);
    while (started < count) : (started += 1) f.workers[started] = try os.thread.spawn("Wraith worker", f, worker);
}

/// Once every future and group is waited for.
pub fn deinit(f: *Fibers) void {
    f.stopWorkers(f.workers);
    f.gpa.free(f.workers);
    f.blocking.stop(f);
    f.timers.stop(f);
    var it = f.all;
    while (it) |task| {
        it = task.all_next;
        if (task.has_fiber) task.fiber.deinit();
        f.gpa.free(task.room);
        f.gpa.destroy(task);
    }
    for (&f.spare_futures, 0..) |*first, i| while (first.*) |one| {
        first.* = one.next;
        const base: [*]align(@alignOf(Future)) u8 = @ptrCast(one);
        f.gpa.free(base[0 .. @as(usize, 64) << @intCast(i)]);
    };
    f.running.deinit();
    f.done.deinit(f.gpa);
    f.threaded.deinit();
}

fn stopWorkers(f: *Fibers, workers: []os.thread.Thread) void {
    f.ready_lock.lock();
    f.stopping = true;
    _ = f.ready_seq.fetchAdd(1, .release);
    f.ready_lock.unlock();
    f.inner.vtable.futexWake(f.inner.userdata, &f.ready_seq.raw, std.math.maxInt(u32));
    for (workers) |w| w.join();
}

pub fn io(f: *Fibers) Io {
    return .{ .userdata = f, .vtable = &vtable };
}

/// The `Fibers` behind `i`, if it has one.
pub fn behind(i: Io) ?*Fibers {
    return if (i.vtable == &vtable) @ptrCast(@alignCast(i.userdata)) else null;
}

/// Runs `function(ctx)` on a blocking thread while this task parks. From a thread, straight away.
pub fn runBlocking(f: *Fibers, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    const task = f.current() orelse return function(ctx);
    const C = struct {
        job: Job,
        ctx: @TypeOf(ctx),

        fn run(job: *Job) void {
            const self: *@This() = @alignCast(@fieldParentPtr("job", job));
            function(self.ctx);
        }
    };
    // On the task's stack, which stays put while it's parked
    var call: C = .{ .job = .{ .run = C.run, .task = task, .within = timing.here() }, .ctx = ctx };
    task.park(.{ .ctx = &call.job, .run = queueJob });
}

/// Runs `function(ctx)` as a task on this thread, which waits for it. Safe for things tied to a thread, like GL contexts.
pub fn runHere(f: *Fibers, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    if (f.current() != null) return function(ctx);
    const C = struct {
        work: Work = .{ .run = run },
        ctx: @TypeOf(ctx),
        f: *Fibers,

        /// Bit 0 is set when done, and it goes up by 2 each time it's queued. Nothing may touch this after the waiter wakes.
        state: Atomic(u32) = .init(0),

        fn run(w: *Work, _: *Task) void {
            const self: *@This() = @alignCast(@fieldParentPtr("work", w));
            function(self.ctx);
            const fibers = self.f;
            const word = &self.state.raw;
            _ = self.state.fetchOr(1, .release);
            fibers.inner.vtable.futexWake(fibers.inner.userdata, word, 1);
        }

        fn wake(ctx_: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_));
            _ = self.state.fetchAdd(2, .release);
            self.f.inner.vtable.futexWake(self.f.inner.userdata, &self.state.raw, 1);
        }
    };
    var call: C = .{ .ctx = ctx, .f = f };
    var place: Place = .{ .fibers = f, .waker = .{ .ctx = &call, .wake = C.wake } };
    const task = f.newTask(@intFromPtr(&function)) catch return function(ctx);
    task.work = &call.work;
    task.place = &place;
    task.here = true;
    place.push(task);
    while (true) {
        const seen = call.state.load(.acquire);
        if (seen & 1 != 0) return;
        if (place.poll() != 0) continue;
        f.inner.vtable.futexWaitUncancelable(f.inner.userdata, &call.state.raw, seen);
    }
}

/// Moves this task to `place`, or a worker if null. Fails inside `runHere`. Cancelled while waiting, it's on a worker.
pub fn hop(f: *Fibers, place: ?*Place) error{ NotInTask, Canceled }!void {
    const task = f.current() orelse return error.NotInTask;
    if (task.threaded or task.here) return error.NotInTask;
    try task.checkCancel();
    task.place = place;
    task.park(.{ .ctx = task, .run = scheduleAfter });
    if (!task.bounced) return;
    task.bounced = false;
    task.checkCancel() catch {};
    return error.Canceled;
}

/// Where this task runs: a place, or null on a worker.
pub fn placeOf(f: *Fibers) error{NotInTask}!?*Place {
    const task = f.current() orelse return error.NotInTask;
    return task.place;
}

/// Whether this is inside one of this `Fibers`' tasks.
pub fn inTask(f: *Fibers) bool {
    return f.current() != null;
}

/// A queue of tasks that the thread owning it runs with `poll`, like a game's render thread.
pub const Place = struct {
    fibers: *Fibers,
    queue: Fifo = .{},
    lock: Mutex = .{},

    /// Called on any thread once a task's queued, so a thread asleep can wake to poll.
    waker: ?Waker = null,

    pub const Waker = struct {
        ctx: *anyopaque,
        wake: *const fn (ctx: *anyopaque) void,
    };

    pub fn init(f: *Fibers) Place {
        return .{ .fibers = f };
    }

    /// Runs the tasks queued so far, each until it parks, hops or ends. Returns the count. Only from the place's thread.
    pub fn poll(p: *Place) u32 {
        const home = os.fiber.Home.enter() catch return 0;
        defer home.leave();
        p.lock.lock();
        var it = p.queue.take();
        var queued = it;
        while (queued) |t| : (queued = t.next) t.queued = null;
        p.lock.unlock();
        var n: u32 = 0;
        while (it) |task| : (n += 1) {
            it = task.next;
            task.next = null;
            p.fibers.step(task);
        }
        return n;
    }

    fn push(p: *Place, task: *Task) void {
        p.lock.lock();
        p.queue.push(task);
        task.queued = p;
        p.lock.unlock();
        if (p.waker) |w| w.wake(w.ctx);
    }
};

// Tasks

pub const State = enum(u8) {
    /// For a thread to run it.
    ready,

    running,

    /// Parked.
    waiting,

    done,
};

/// A task's details, for `list`.
pub const Info = struct {
    /// New for each.
    id: u64,

    /// Its `Meter`'s context, which says who owns it.
    meter: ?*anyopaque,

    /// The code that started it, or that it runs.
    from: usize,

    state: State,

    /// The one it's on, or 0.
    thread: u32,

    cancelled: bool,

    /// When it started, and when it entered this state, in `os.time.nanos`.
    started: u64,

    since: u64,
};

/// Running tasks, then finished ones, newest first. Replaces `out`.
pub fn list(f: *Fibers, a: std.mem.Allocator, out: *std.ArrayList(Info)) error{OutOfMemory}!void {
    while (true) {
        f.pool_lock.lock();
        const room = f.made + f.done.len();
        if (out.capacity < room) {
            f.pool_lock.unlock();
            try out.ensureTotalCapacity(a, room);
            continue;
        }
        defer f.pool_lock.unlock();
        out.clearRetainingCapacity();
        var it = f.all;
        while (it) |task| : (it = task.all_next) if (task.id.load(.monotonic) != 0) out.appendAssumeCapacity(task.info());
        for (0..f.done.len()) |i| out.appendAssumeCapacity(f.done.newest(i).?.*);
        return;
    }
}

/// Asks one of `list`'s to stop, if it's still there.
pub fn cancelOne(f: *Fibers, id: u64) void {
    f.pool_lock.lock();
    defer f.pool_lock.unlock();
    if (f.byId(id)) |task| f.requestCancel(task);
}

/// Calls `look(ctx, at)` with where a task is parked, keeping it there meanwhile. Does nothing if it's running.
pub fn lookAt(f: *Fibers, id: u64, ctx: anytype, comptime look: fn (ctx: @TypeOf(ctx), at: *const Context) void) void {
    const task = found: {
        f.pool_lock.lock();
        defer f.pool_lock.unlock();
        break :found f.byId(id) orelse return;
    };
    if (!task.stack.tryLock()) return;
    defer task.stack.unlock();
    // It can have gone, and be another by now
    if (task.id.load(.acquire) == id) look(ctx, task.parked orelse return);
}

/// Under `pool_lock`.
fn byId(f: *Fibers, id: u64) ?*Task {
    var it = f.all;
    while (it) |task| : (it = task.all_next) if (id != 0 and task.id.load(.monotonic) == id) return task;
    return null;
}

const Cancel = enum(u8) { none, requested, acknowledged };

/// Run by the home fiber once a task's off its stack.
const After = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) void,

    /// The task's still this thread's after it, so it's resumed straight away.
    stay: bool = false,
};

/// What a task runs: a future's or a group member's.
const Work = struct {
    run: *const fn (work: *Work, task: *Task) void,
};

pub const Task = struct {
    fiber: os.fiber.Fiber = undefined,
    has_fiber: bool = false,
    fibers: *Fibers,

    /// In the ready queue, a place's, or the idle list.
    next: ?*Task = null,

    all_next: ?*Task = null,

    /// Where it runs. Null is the workers.
    place: ?*Place = null,

    /// The queue it's in. Guarded by that place's lock.
    queued: ?*Place = null,

    /// Taken off a place's queue by a cancel, so its hop fails.
    bounced: bool = false,

    work: ?*Work = null,

    /// Its user's, set back as each use ends.
    local: ?*anyopaque = null,

    /// Where a group member's `Started` goes, reused by the next.
    room: []align(@alignOf(Started)) u8 = &.{},

    after: ?After = null,
    cancel: Atomic(Cancel) = .init(.none),
    protection: Io.CancelProtection = .unblocked,
    waiter: Waiter = .{},

    /// Where it's parked while a cancel could wake it. Guarded by that bucket's lock.
    bucket: Atomic(?*Bucket) = .init(null),

    /// Gets each of its runs' time. Tasks it starts get it too.
    meter: ?Meter = null,

    /// The timing it continues in. Null until its first run, which uses its thread's.
    within: ?*timing.Node = null,

    /// `meter`'s, for other threads.
    metered: Atomic(?*anyopaque) = .init(null),

    /// 0 while it's idle. Set under `pool_lock`.
    id: Atomic(u64) = .init(0),

    from: Atomic(usize) = .init(0),
    started: u64 = 0,
    state: Atomic(State) = .init(.ready),
    since: Atomic(u64) = .init(0),

    /// The one it's on, or 0.
    thread: Atomic(u32) = .init(0),

    /// Held as it runs on its fiber, and by `lookAt`.
    stack: Mutex = .{},

    /// Its saved context while parked, on its own stack. Null until it first parks.
    parked: ?*const Context = null,

    /// Running in `runHere`, with its thread waiting.
    here: bool = false,

    /// Running on its own thread in `runOnThread`, where parking blocks the thread.
    threaded: bool = false,

    /// Set when it's scheduled while `threaded`, as a futex.
    resumed: Atomic(u32) = .init(0),

    /// When its thread last ran on.
    ran_at: u64 = 0,

    /// From inside it: off its stack, then `after` runs. Back once something schedules it.
    fn park(task: *Task, after: After) void {
        if (task.threaded) return task.block(after);
        var at: Context align(16) = std.mem.zeroes(Context);
        Debug.RtlCaptureContext(&at);
        task.parked = &at;
        task.after = after;
        task.fiber.yield();
    }

    fn block(task: *Task, after: After) void {
        if (after.stay) return after.run(after.ctx);
        task.count();
        task.turn(.waiting);
        after.run(after.ctx);
        const inner = task.fibers.inner;
        while (task.resumed.swap(0, .acquire) == 0) inner.vtable.futexWaitUncancelable(inner.userdata, &task.resumed.raw, 0);
        task.turn(.running);
        task.ran_at = os.time.nanos();
    }

    fn turn(task: *Task, state: State) void {
        task.since.store(os.time.nanos(), .monotonic);
        task.state.store(state, .release);
    }

    fn setMeter(task: *Task, meter: ?Meter) void {
        task.meter = meter;
        task.metered.store(if (meter) |m| m.ctx else null, .release);
    }

    fn info(task: *const Task) Info {
        return .{
            .id = task.id.load(.monotonic),
            .meter = task.metered.load(.acquire),
            .from = task.from.load(.monotonic),
            .state = task.state.load(.acquire),
            .thread = task.thread.load(.monotonic),
            .cancelled = task.cancel.load(.monotonic) != .none,
            .started = task.started,
            .since = task.since.load(.monotonic),
        };
    }

    /// Adds the thread's time since the last count to its meter. Only for a task on its own thread.
    fn count(task: *Task) void {
        const m = task.meter orelse return;
        const within = timing.here();
        defer timing.set(within);
        timing.set(&timing.background);
        m.add(m.ctx, os.time.nanos() -| task.ran_at);
    }

    /// Counts its last run. Call before saying it's done, as whoever's waiting may then free what the meter adds to.
    fn countLast(task: *Task) void {
        task.count();
        task.meter = null;
    }

    fn checkCancel(task: *Task) Io.Cancelable!void {
        if (task.protection == .blocked) return;
        if (task.cancel.cmpxchgStrong(.requested, .acknowledged, .acq_rel, .acquire) == null) return error.Canceled;
    }

    fn main(fiber: *os.fiber.Fiber) void {
        const task: *Task = @alignCast(@fieldParentPtr("fiber", fiber));
        task.fibers.running.set(task);
        const work = task.work.?;
        work.run(work, task);
    }
};

/// The task running here: fiber-local, so it's right whichever thread the task's on.
pub fn current(f: *Fibers) ?*Task {
    return f.running.get();
}

/// `from` is as in `Info`.
fn newTask(f: *Fibers, from: usize) !*Task {
    f.pool_lock.lock();
    const reused = f.idle orelse f.bare;
    if (f.idle) |t| {
        f.idle = t.next;
        f.idle_count -= 1;
    } else if (f.bare) |t| f.bare = t.next;
    f.pool_lock.unlock();
    const task = reused orelse made: {
        const t = try f.gpa.create(Task);
        t.* = .{ .fibers = f };
        f.pool_lock.lock();
        t.all_next = f.all;
        f.all = t;
        f.made += 1;
        f.pool_lock.unlock();
        break :made t;
    };
    task.next = null;
    task.here = false;
    task.setMeter(if (f.current()) |c| c.meter else null);
    if (!task.has_fiber) {
        task.fiber.init(Task.main, .{ .reserve = f.options.stack }) catch {
            f.release(task);
            return error.OutOfMemory;
        };
        task.has_fiber = true;
    }
    task.parked = null;
    task.within = null;
    task.from.store(from, .monotonic);
    task.turn(.ready);
    f.pool_lock.lock();
    defer f.pool_lock.unlock();
    task.started = task.since.load(.monotonic);
    f.last_id += 1;
    task.id.store(f.last_id, .release);
    return task;
}

/// Back to the idle list, once its work's returned.
fn release(f: *Fibers, task: *Task) void {
    f.pool_lock.lock();
    defer f.pool_lock.unlock();
    if (task.id.load(.monotonic) != 0 and !task.here) {
        var one = task.info();
        one.state = .done;
        one.thread = 0;
        one.since = os.time.nanos();
        f.done.add(one);
    }
    task.id.store(0, .release);
    task.work = null;
    task.place = null;
    task.queued = null;
    task.bounced = false;
    task.after = null;
    task.cancel.store(.none, .monotonic);
    task.protection = .unblocked;
    if (task.has_fiber and task.fiber.finished) task.fiber.reuse(Task.main);
    if (task.has_fiber and f.idle_count < f.options.max_idle) {
        task.next = f.idle;
        f.idle = task;
        f.idle_count += 1;
        return;
    }
    if (task.has_fiber) task.fiber.deinit();
    task.has_fiber = false;
    task.next = f.bare;
    f.bare = task;
}

/// To where it runs next.
fn schedule(f: *Fibers, task: *Task) void {
    task.turn(.ready);
    if (task.threaded) {
        task.resumed.store(1, .release);
        return f.inner.vtable.futexWake(f.inner.userdata, &task.resumed.raw, 1);
    }
    if (task.place) |p| return p.push(task);
    f.ready_lock.lock();
    f.ready.push(task);
    _ = f.ready_seq.fetchAdd(1, .release);
    f.ready_lock.unlock();
    f.inner.vtable.futexWake(f.inner.userdata, &f.ready_seq.raw, 1);
}

fn scheduleAfter(ctx: *anyopaque) void {
    const task: *Task = @ptrCast(@alignCast(ctx));
    task.fibers.schedule(task);
}

/// Receives a task's run time: `add` gets each run's nanoseconds, from the worker.
pub const Meter = struct {
    ctx: *anyopaque,
    add: *const fn (ctx: *anyopaque, ns: u64) void,
};

/// Reports this task's runs, and those of tasks it starts later, to `meter`. Does nothing outside a task.
pub fn setMeter(f: *Fibers, meter: ?Meter) void {
    if (f.current()) |task| task.setMeter(meter);
}

/// Sets this task's `Info.from`.
pub fn setFrom(f: *Fibers, from: usize) void {
    if (f.current()) |task| task.from.store(from, .monotonic);
}

/// Runs `task`, claimed by this thread, until it parks or ends.
fn step(f: *Fibers, task: *Task) void {
    task.stack.lock();
    task.thread.store(os.thread.currentId(), .monotonic);
    task.turn(.running);
    const outer = timing.here();
    while (true) {
        timing.set(task.within orelse outer);
        task.ran_at = os.time.nanos();
        task.fiber.resumeHere();
        const after = task.after;
        task.after = null;
        if (after) |a| if (a.stay) a.run(a.ctx);
        task.within = timing.here();
        // Its run's in what the thread was in
        timing.set(outer);
        // Read after, so a run that sets it counts
        if (task.meter) |m| m.add(m.ctx, os.time.nanos() -| task.ran_at);
        if (task.fiber.finished) {
            task.thread.store(0, .monotonic);
            f.release(task);
            return task.stack.unlock();
        }
        // After this another thread may already be running it
        if (after.?.stay) continue;
        task.thread.store(0, .monotonic);
        // First, so `lookAt` can find any that's listed as waiting
        task.stack.unlock();
        task.turn(.waiting);
        return after.?.run(after.?.ctx);
    }
}

/// Runs `function(ctx)` on this thread's own stack, for code that can't run on a fiber, like .NET.
pub fn runOffFiber(f: *Fibers, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    const task = f.current() orelse return function(ctx);
    const C = struct {
        ctx: @TypeOf(ctx),

        fn run(p: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(p));
            function(self.ctx);
        }
    };
    var call: C = .{ .ctx = ctx };
    task.park(.{ .ctx = &call, .run = C.run, .stay = true });
}

/// False if it was already.
pub fn disable(f: *Fibers) bool {
    if (f.disabled.swap(true, .acq_rel)) return false;
    if (f.on_disabled) |s| s.set();
    return true;
}

/// Runs `function(ctx)` as this task on its own thread while the fiber parks. Falls back to this thread's stack.
pub fn runOnThread(f: *Fibers, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    const task = f.current() orelse return function(ctx);
    if (task.threaded) return function(ctx);
    const C = struct {
        ctx: @TypeOf(ctx),
        task: *Task,
        thread: ?os.thread.Thread = null,

        /// A futex, set to 1 once `thread` is ready. The fiber continues as soon as the thread is done.
        go: Atomic(u32) = .init(0),

        /// Once the fiber's off its stack, which holds this.
        fn spawn(p: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(p));
            const t = self.task;
            const inner = t.fibers.inner;
            t.threaded = true;
            self.thread = os.thread.spawn("Wraith task", self, run) catch {
                t.threaded = false;
                function(self.ctx);
                return t.fibers.schedule(t);
            };
            const word = &self.go.raw;
            self.go.store(1, .release);
            inner.vtable.futexWake(inner.userdata, word, 1);
        }

        fn run(self: *@This()) void {
            const t = self.task;
            const fibers = t.fibers;
            while (self.go.load(.acquire) == 0) fibers.inner.vtable.futexWaitUncancelable(fibers.inner.userdata, &self.go.raw, 0);
            fibers.running.set(t);
            t.thread.store(os.thread.currentId(), .monotonic);
            t.turn(.running);
            t.ran_at = os.time.nanos();
            const outer = timing.here();
            timing.set(t.within orelse outer);
            function(self.ctx);
            t.within = timing.here();
            timing.set(outer);
            t.count();
            t.thread.store(0, .monotonic);
            fibers.running.set(null);
            t.threaded = false;
            fibers.schedule(t);
        }
    };
    var call: C = .{ .ctx = ctx, .task = task };
    task.park(.{ .ctx = &call, .run = C.spawn });
    if (call.thread) |thread| f.runBlocking(thread, os.thread.Thread.join);
}

/// The `Fibers` this worker thread belongs to.
threadlocal var worker_of: ?*Fibers = null;

/// The task this thread's work is for, whose cancel it sees.
threadlocal var working_for: ?*Task = null;

/// Sets the task this thread works for, and gives the last.
pub fn workFor(task: ?*Task) ?*Task {
    const was = working_for;
    working_for = task;
    return was;
}

/// The running task, or the one this thread works for.
fn cancelsHere(f: *Fibers) ?*Task {
    if (f.current()) |task| return task;
    const task = working_for orelse return null;
    return if (task.fibers == f) task else null;
}

/// Whether this is one of its workers, in a task or not, like off-fiber work on one.
pub fn onWorker(f: *Fibers) bool {
    return worker_of == f;
}

fn worker(f: *Fibers) void {
    const home = os.fiber.Home.enter() catch return;
    defer home.leave();
    worker_of = f;
    defer worker_of = null;
    while (f.next()) |task| f.step(task);
}

/// The next ready task, waiting for one. Null once stopping.
fn next(f: *Fibers) ?*Task {
    while (true) {
        f.ready_lock.lock();
        if (f.ready.pop()) |task| {
            f.ready_lock.unlock();
            return task;
        }
        if (f.stopping) {
            f.ready_lock.unlock();
            return null;
        }
        const seq = f.ready_seq.load(.acquire);
        f.ready_lock.unlock();
        f.inner.vtable.futexWaitUncancelable(f.inner.userdata, &f.ready_seq.raw, seq);
    }
}

const Fifo = struct {
    head: ?*Task = null,
    tail: ?*Task = null,

    fn push(q: *Fifo, task: *Task) void {
        task.next = null;
        if (q.tail) |t| t.next = task else q.head = task;
        q.tail = task;
    }

    fn pop(q: *Fifo) ?*Task {
        const task = q.head orelse return null;
        q.head = task.next;
        if (q.head == null) q.tail = null;
        task.next = null;
        return task;
    }

    /// False if it isn't queued.
    fn remove(q: *Fifo, task: *Task) bool {
        var prev: ?*Task = null;
        var it = q.head;
        while (it) |t| : ({
            prev = t;
            it = t.next;
        }) {
            if (t != task) continue;
            if (prev) |pr| pr.next = t.next else q.head = t.next;
            if (q.tail == t) q.tail = prev;
            t.next = null;
            return true;
        }
        return false;
    }

    /// All of it, linked by `next`.
    fn take(q: *Fifo) ?*Task {
        const head = q.head;
        q.* = .{};
        return head;
    }
};

// Parking

const Bucket = struct {
    lock: Mutex = .{},
    head: ?*Waiter = null,
    tail: ?*Waiter = null,

    fn append(b: *Bucket, w: *Waiter) void {
        w.next = null;
        w.prev = b.tail;
        if (b.tail) |t| t.next = w else b.head = w;
        b.tail = w;
        w.linked = true;
    }

    fn unlink(b: *Bucket, w: *Waiter) void {
        if (w.prev) |p| p.next = w.next else b.head = w.next;
        if (w.next) |n| n.prev = w.prev else b.tail = w.prev;
        w.next = null;
        w.prev = null;
        w.linked = false;
    }
};

const Woke = enum { woken, timeout, canceled };

/// A task's, or on a parked thread's stack.
const Waiter = struct {
    addr: usize = 0,
    next: ?*Waiter = null,
    prev: ?*Waiter = null,
    linked: bool = false,

    /// Null for a thread, which waits for `word` to be 1.
    task: ?*Task = null,

    word: Atomic(u32) = .init(0),
    woke: Woke = .woken,

    /// Bumped each park, so a stale timer doesn't wake a later one.
    gen: Atomic(u32) = .init(0),
};

fn bucketOf(f: *Fibers, addr: usize) *Bucket {
    return &f.buckets[(addr >> 2) % bucket_count];
}

fn unlockAfter(ctx: *anyopaque) void {
    const b: *Bucket = @ptrCast(@alignCast(ctx));
    b.lock.unlock();
}

/// Takes `w` out under `b`'s lock, and wakes it.
fn wakeWaiter(f: *Fibers, b: *Bucket, w: *Waiter, woke: Woke) void {
    b.unlink(w);
    w.woke = woke;
    if (w.task) |task| {
        task.bucket.store(null, .monotonic);
        f.schedule(task);
    } else {
        w.word.store(1, .release);
        f.inner.vtable.futexWake(f.inner.userdata, &w.word.raw, 1);
    }
}

/// Waits while `ptr.*` is `expected`, until woken, cancelled or `ns` pass. Null waits forever. Can wake early.
pub fn futexWait(f: *Fibers, ptr: *const u32, expected: u32, cancelable: bool, ns: ?u64) Io.Cancelable!void {
    return f.wait(ptr, expected, cancelable, if (ns) |n| f.now() + n else null);
}

pub fn futexWake(f: *Fibers, ptr: *const u32, most: u32) void {
    f.wake(ptr, most);
}

/// Waits while `ptr.*` is `expected`, until woken, cancelled or `deadline`. Can wake early.
fn wait(f: *Fibers, ptr: *const u32, expected: u32, cancelable: bool, deadline: ?i96) Io.Cancelable!void {
    if (f.current()) |task| return f.waitTask(task, ptr, expected, cancelable, deadline);
    f.waitThread(ptr, expected, deadline);
}

fn waitTask(f: *Fibers, task: *Task, ptr: *const u32, expected: u32, cancelable: bool, deadline: ?i96) Io.Cancelable!void {
    const can_cancel = cancelable and task.protection == .unblocked;
    if (can_cancel) try task.checkCancel();
    if (deadline) |d| if (f.now() >= d) return;
    const b = f.bucketOf(@intFromPtr(ptr));
    b.lock.lock();
    if (@atomicLoad(u32, ptr, .monotonic) != expected) {
        b.lock.unlock();
        return;
    }
    const w = &task.waiter;
    const gen = w.gen.load(.monotonic) +% 1;
    w.gen.store(gen, .monotonic);
    w.addr = @intFromPtr(ptr);
    w.task = task;
    w.woke = .woken;
    b.append(w);
    if (can_cancel) {
        // Paired with `requestCancel`, which stores the request then loads this
        task.bucket.store(b, .seq_cst);
        if (task.cancel.load(.seq_cst) == .requested) {
            b.unlink(w);
            task.bucket.store(null, .monotonic);
            b.lock.unlock();
            task.cancel.store(.acknowledged, .monotonic);
            return error.Canceled;
        }
    }
    if (deadline) |d| f.timers.add(f, .{ .deadline = d, .of = .{ .task = .{ .task = task, .gen = gen, .bucket = b } } }) catch {
        // No timer, so it wakes now, as a futex may
        b.unlink(w);
        task.bucket.store(null, .monotonic);
        b.lock.unlock();
        return;
    };
    task.park(.{ .ctx = b, .run = unlockAfter });
    if (w.woke == .canceled) {
        task.cancel.store(.acknowledged, .monotonic);
        return error.Canceled;
    }
}

fn waitThread(f: *Fibers, ptr: *const u32, expected: u32, deadline: ?i96) void {
    const b = f.bucketOf(@intFromPtr(ptr));
    b.lock.lock();
    if (@atomicLoad(u32, ptr, .monotonic) != expected) {
        b.lock.unlock();
        return;
    }
    var w: Waiter = .{ .addr = @intFromPtr(ptr) };
    b.append(&w);
    b.lock.unlock();
    while (w.word.load(.acquire) == 0) {
        const timeout: Io.Timeout = if (deadline) |d| left: {
            const left = d - f.now();
            if (left <= 0) break;
            break :left .{ .duration = .{ .raw = .fromNanoseconds(left), .clock = .awake } };
        } else .none;
        f.inner.vtable.futexWait(f.inner.userdata, &w.word.raw, 0, timeout) catch {};
    }
    if (w.word.load(.acquire) == 1) return;
    // Timed out: out of the bucket, unless a wake got there first
    b.lock.lock();
    if (w.linked) b.unlink(&w);
    b.lock.unlock();
}

fn wake(f: *Fibers, ptr: *const u32, max: u32) void {
    const addr = @intFromPtr(ptr);
    const b = f.bucketOf(addr);
    b.lock.lock();
    defer b.lock.unlock();
    var woken: u32 = 0;
    var it = b.head;
    while (it) |w| {
        if (woken == max) break;
        it = w.next;
        if (w.addr != addr) continue;
        f.wakeWaiter(b, w, .woken);
        woken += 1;
    }
}

/// Its next cancel point fails with `Canceled`, and a cancelable wait ends now.
fn requestCancel(f: *Fibers, task: *Task) void {
    _ = task.cancel.cmpxchgStrong(.none, .requested, .seq_cst, .seq_cst);
    if (task.cancel.load(.seq_cst) != .requested) return;
    // One in `runHere` stays, as its thread is waiting for it
    if (task.protection != .blocked and !task.here) if (task.place) |p| {
        // It's waiting for a thread that may never poll again, so give it back to the workers
        p.lock.lock();
        const taken = task.queued == p and p.queue.remove(task);
        if (taken) {
            task.queued = null;
            task.bounced = true;
            task.place = null;
        }
        p.lock.unlock();
        if (taken) return f.schedule(task);
    };
    const b = task.bucket.load(.seq_cst) orelse return;
    b.lock.lock();
    defer b.lock.unlock();
    // Parked somewhere else since, it saw the request as it parked
    if (task.bucket.load(.monotonic) == b and task.waiter.linked) f.wakeWaiter(b, &task.waiter, .canceled);
}

fn now(f: *Fibers) i96 {
    return f.inner.vtable.now(f.inner.userdata, .awake).nanoseconds;
}

fn deadlineOf(f: *Fibers, timeout: Io.Timeout) ?i96 {
    const d = timeout.toDurationFromNow(f.inner) orelse return null;
    return f.now() + d.raw.nanoseconds;
}

/// Rings once at its time, on our own thread, so handlers must be quick.
pub const Alarm = struct {
    /// It can free the alarm.
    ring: *const fn (a: *Alarm) void,
};

/// Rings `a` in `ns`. Don't move it until it rings or is cancelled.
pub fn setAlarm(f: *Fibers, a: *Alarm, ns: u64) error{OutOfMemory}!void {
    return f.timers.add(f, .{ .deadline = f.now() + ns, .of = .{ .alarm = a } });
}

/// True if it won't ring now. False if it has, or is.
pub fn takeAlarm(f: *Fibers, a: *Alarm) bool {
    const t = &f.timers;
    t.lock.lock();
    defer t.lock.unlock();
    for (t.heap.items, 0..) |e, i| if (e.of == .alarm and e.of.alarm == a) {
        _ = t.take(i);
        return true;
    };
    return false;
}

/// Wakes tasks whose waits time out, and rings alarms. Normal threads time their own waits.
const Timers = struct {
    lock: Mutex = .{},
    heap: std.ArrayList(Entry) = .empty,
    seq: Atomic(u32) = .init(0),
    stopping: bool = false,
    thread: os.thread.Thread = undefined,

    const Entry = struct {
        deadline: i96,
        of: union(enum) {
            task: Wait,
            alarm: *Alarm,
        },
    };

    const Wait = struct {
        task: *Task,
        gen: u32,
        bucket: *Bucket,
    };

    /// A task's is added under its bucket's lock.
    fn add(t: *Timers, f: *Fibers, e: Entry) error{OutOfMemory}!void {
        t.lock.lock();
        t.heap.append(f.gpa, e) catch |err| {
            t.lock.unlock();
            return err;
        };
        const soonest = t.up(t.heap.items.len - 1) == 0;
        if (soonest) _ = t.seq.fetchAdd(1, .release);
        t.lock.unlock();
        if (soonest) f.inner.vtable.futexWake(f.inner.userdata, &t.seq.raw, 1);
    }

    /// Moves a timer up to its place. Returns the new index.
    fn up(t: *Timers, from: usize) usize {
        var i = from;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (t.heap.items[parent].deadline <= t.heap.items[i].deadline) break;
            std.mem.swap(Entry, &t.heap.items[parent], &t.heap.items[i]);
            i = parent;
        }
        return i;
    }

    fn take(t: *Timers, at: usize) Entry {
        const items = t.heap.items;
        const taken = items[at];
        items[at] = items[items.len - 1];
        t.heap.items.len -= 1;
        if (at == t.heap.items.len) return taken;
        var i = t.up(at);
        while (true) {
            const l = 2 * i + 1;
            const r = l + 1;
            var least = i;
            if (l < t.heap.items.len and t.heap.items[l].deadline < t.heap.items[least].deadline) least = l;
            if (r < t.heap.items.len and t.heap.items[r].deadline < t.heap.items[least].deadline) least = r;
            if (least == i) break;
            std.mem.swap(Entry, &t.heap.items[i], &t.heap.items[least]);
            i = least;
        }
        return taken;
    }

    fn run(f: *Fibers) void {
        const t = &f.timers;
        while (true) {
            t.lock.lock();
            if (t.stopping) return t.lock.unlock();
            var timeout: Io.Timeout = .none;
            if (t.heap.items.len > 0) {
                const left = t.heap.items[0].deadline - f.now();
                if (left <= 0) {
                    const e = t.take(0);
                    t.lock.unlock();
                    switch (e.of) {
                        .task => |w| expire(f, w),
                        .alarm => |a| a.ring(a),
                    }
                    continue;
                }
                timeout = .{ .duration = .{ .raw = .fromNanoseconds(left), .clock = .awake } };
            }
            const seq = t.seq.load(.acquire);
            t.lock.unlock();
            f.inner.vtable.futexWait(f.inner.userdata, &t.seq.raw, seq, timeout) catch {};
        }
    }

    fn expire(f: *Fibers, e: Wait) void {
        e.bucket.lock.lock();
        defer e.bucket.lock.unlock();
        const w = &e.task.waiter;
        if (w.gen.load(.monotonic) == e.gen and w.linked) f.wakeWaiter(e.bucket, w, .timeout);
    }

    fn stop(t: *Timers, f: *Fibers) void {
        t.lock.lock();
        t.stopping = true;
        _ = t.seq.fetchAdd(1, .release);
        t.lock.unlock();
        f.inner.vtable.futexWake(f.inner.userdata, &t.seq.raw, 1);
        t.thread.join();
        t.heap.deinit(f.gpa);
    }
};

// Futures

/// Spare future sizes, 64 bytes to 1 MB.
const future_sizes = 15;

/// A freed future, to reuse.
const Spare = struct { next: ?*Spare };

const Future = struct {
    work: Work = .{ .run = run },
    lock: Mutex = .{},

    /// Running it, under `lock`, so cancelling reaches it. Null once done.
    task: ?*Task,

    /// 1 once done, as a futex.
    done: Atomic(u32) = .init(0),

    /// Its task acknowledged a cancel, so it's not the awaiter's to pass on.
    acked: bool = false,

    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    context_offset: usize,
    result_offset: usize,
    alloc_len: usize,

    fn create(f: *Fibers, result_len: usize, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque, *anyopaque) void) !*Future {
        const needed = @sizeOf(Future) + context_alignment.toByteUnits() + context.len + result_alignment.toByteUnits() + result_len;
        const size = sizeOf(needed);
        const len = if (size) |i| @as(usize, 64) << i else needed;
        const reused: ?*Spare = if (size) |i| blk: {
            f.pool_lock.lock();
            defer f.pool_lock.unlock();
            const one = f.spare_futures[i] orelse break :blk null;
            f.spare_futures[i] = one.next;
            break :blk one;
        } else null;
        const bytes: []align(@alignOf(Future)) u8 = if (reused) |one| @as([*]align(@alignOf(Future)) u8, @ptrCast(one))[0..len] else try f.gpa.alignedAlloc(u8, .of(Future), len);
        const base = @intFromPtr(bytes.ptr);
        const context_at = context_alignment.forward(base + @sizeOf(Future));
        const result_at = result_alignment.forward(context_at + context.len);
        const fut: *Future = @ptrCast(bytes.ptr);
        fut.* = .{ .task = null, .start = start, .context_offset = context_at - base, .result_offset = result_at - base, .alloc_len = len };
        @memcpy(bytes[fut.context_offset..][0..context.len], context);
        return fut;
    }

    /// To the spares, if it's their size.
    fn destroy(fut: *Future, f: *Fibers) void {
        const len = fut.alloc_len;
        if (sizeOf(len)) |i| if (@as(usize, 64) << i == len) {
            const one: *Spare = @ptrCast(@alignCast(fut));
            f.pool_lock.lock();
            defer f.pool_lock.unlock();
            one.next = f.spare_futures[i];
            f.spare_futures[i] = one;
            return;
        };
        const base: [*]align(@alignOf(Future)) u8 = @ptrCast(fut);
        f.gpa.free(base[0..len]);
    }

    /// The spare size that fits `len`.
    fn sizeOf(len: usize) ?u5 {
        const bits = std.math.log2_int_ceil(usize, @max(len, 64)) - 6;
        return if (bits < future_sizes) @intCast(bits) else null;
    }

    fn memory(fut: *Future) [*]u8 {
        return @ptrCast(fut);
    }

    fn run(work: *Work, task: *Task) void {
        const fut: *Future = @fieldParentPtr("work", work);
        const f = task.fibers;
        fut.start(fut.memory() + fut.context_offset, fut.memory() + fut.result_offset);
        task.countLast();
        fut.lock.lock();
        fut.task = null;
        fut.acked = task.cancel.load(.acquire) == .acknowledged;
        fut.lock.unlock();
        fut.done.store(1, .release);
        // The awaiter may free it now. Waking only uses the address
        f.wake(&fut.done.raw, 1);
    }

    fn requestCancel(fut: *Future, f: *Fibers) void {
        fut.lock.lock();
        defer fut.lock.unlock();
        if (fut.task) |task| f.requestCancel(task);
    }
};

fn spawnFuture(f: *Fibers, from: usize, result_len: usize, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque, *anyopaque) void) !*Future {
    const fut = try Future.create(f, result_len, result_alignment, context, context_alignment, start);
    errdefer fut.destroy(f);
    const task = try f.newTask(from);
    task.work = &fut.work;
    fut.task = task;
    f.schedule(task);
    return fut;
}

/// Waits for `fut` to be done. Cancelling the waiter cancels it, and is passed back if it didn't take.
fn awaitDone(f: *Fibers, fut: *Future) void {
    while (fut.done.load(.acquire) == 0) {
        f.wait(&fut.done.raw, 0, true, null) catch {
            fut.requestCancel(f);
            while (fut.done.load(.acquire) == 0) f.wait(&fut.done.raw, 0, false, null) catch unreachable;
            if (!fut.acked) if (f.current()) |task| task.cancel.store(.requested, .monotonic);
            return;
        };
    }
}

// Groups

/// Tasks that are waited for and cancelled together. Reusable. Don't move it while any run. Also used for `Io.Group`.
pub const Group = struct {
    lock: Mutex = .{},
    running: u32 = 0,
    canceled: bool = false,
    members: ?*Member = null,

    /// Bumped once no more than `wake_at` run, as a futex.
    done: Atomic(u32) = .init(0),

    wake_at: u32 = 0,

    /// Runs once the last member's left, after `cancelOthers`. It can free the group.
    emptied: ?Emptied = null,

    pub const Emptied = struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque) void };

    /// Runs `function(ctx)` as a task in the group, on a worker.
    pub fn start(g: *Group, f: *Fibers, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) error{OutOfMemory}!void {
        return g.startAs(f, .{ .from = @intFromPtr(&function) }, ctx, function);
    }

    /// What a task's known by.
    pub const As = struct {
        /// As in `Info`.
        from: usize,

        /// Null for the one this task has.
        meter: ?Meter = null,
    };

    pub fn startAs(g: *Group, f: *Fibers, as: As, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) error{OutOfMemory}!void {
        const C = @TypeOf(ctx);
        return f.spawnMember(g, as, std.mem.asBytes(&ctx), .of(C), struct {
            fn run(context: *const anyopaque) void {
                const c: *const C = @ptrCast(@alignCast(context));
                function(c.*);
            }
        }.run);
    }

    /// Like `Fibers.runHere`, with the task in the group. Runs directly if called from a task.
    pub fn runHere(g: *Group, f: *Fibers, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
        if (f.current() != null) return function(ctx);
        const C = struct { group: *Group, fibers: *Fibers, ctx: @TypeOf(ctx) };
        f.runHere(C{ .group = g, .fibers = f, .ctx = ctx }, struct {
            fn run(c: C) void {
                const task = c.fibers.current() orelse return function(c.ctx);
                var m: Member = .{ .group = c.group, .task = task };
                m.join();
                function(c.ctx);
                m.leave();
            }
        }.run);
    }

    /// Parks until the group is empty, even if this task is cancelled.
    pub fn wait(g: *Group, f: *Fibers) void {
        f.waitGroup(g, false) catch unreachable;
    }

    /// As `wait`, ending early if this task's cancelled.
    pub fn waitCancelable(g: *Group, f: *Fibers) Io.Cancelable!void {
        return f.waitGroup(g, true);
    }

    /// Asks every task in the group to stop, including new ones, until `renew` or the end of a `cancel`.
    pub fn requestCancel(g: *Group, f: *Fibers) void {
        f.cancelMembers(g);
    }

    /// Lets new tasks run again after `requestCancel`.
    pub fn renew(g: *Group) void {
        g.lock.lock();
        defer g.lock.unlock();
        g.canceled = false;
    }

    /// Whether the running task is one of its members.
    pub fn hasCurrent(g: *Group, f: *Fibers) bool {
        const task = f.current() orelse return false;
        g.lock.lock();
        defer g.lock.unlock();
        var it = g.members;
        while (it) |m| : (it = m.next) if (m.task == task) return true;
        return false;
    }

    /// From one of its members: cancels everything and parks till only this task's left. Then `emptied` runs as it leaves.
    pub fn cancelOthers(g: *Group, f: *Fibers, emptied: Emptied) void {
        const self = f.current();
        {
            g.lock.lock();
            defer g.lock.unlock();
            g.emptied = emptied;
            g.wake_at = 1;
            g.canceled = true;
            var it = g.members;
            while (it) |m| : (it = m.next) if (m.task != self) f.requestCancel(m.task);
        }
        while (true) {
            g.lock.lock();
            if (g.running <= 1) return g.lock.unlock();
            const seq = g.done.load(.acquire);
            g.lock.unlock();
            f.wait(&g.done.raw, seq, false, null) catch unreachable;
        }
    }

    /// Cancels everything and parks until it's done. The group can then be reused.
    pub fn cancel(g: *Group, f: *Fibers) void {
        f.cancelMembers(g);
        g.wait(f);
        g.lock.lock();
        defer g.lock.unlock();
        if (g.running == 0) g.canceled = false;
    }
};

/// Asks one task to stop, from anywhere, while it's between `enter` and `leave`.
pub const Stop = struct {
    lock: Mutex = .{},
    task: ?*Task = null,
    asked: bool = false,

    /// Call in the task. Stops right away if already asked to.
    pub fn enter(s: *Stop, f: *Fibers) void {
        s.lock.lock();
        defer s.lock.unlock();
        s.task = f.current();
        if (s.asked) if (s.task) |t| f.requestCancel(t);
    }

    pub fn leave(s: *Stop) void {
        s.lock.lock();
        defer s.lock.unlock();
        s.task = null;
    }

    pub fn ask(s: *Stop, f: *Fibers) void {
        s.lock.lock();
        defer s.lock.unlock();
        s.asked = true;
        if (s.task) |t| f.requestCancel(t);
    }

    pub fn isAsked(s: *Stop) bool {
        s.lock.lock();
        defer s.lock.unlock();
        return s.asked;
    }
};

/// Set from any thread, for one waiter. Each set lets one `wait` through, and extra sets don't add up.
pub const Signal = struct {
    fibers: *Fibers,
    state: Atomic(u32) = .init(0),

    pub fn set(s: *Signal) void {
        // It can go once the waiter sees the swap, and the wake only uses its address
        const f = s.fibers;
        if (s.state.swap(1, .release) == 0) f.wake(&s.state.raw, 1);
    }

    /// Parks a task, blocks a thread.
    pub fn wait(s: *Signal) void {
        while (s.state.cmpxchgStrong(1, 0, .acquire, .monotonic) != null) s.fibers.wait(&s.state.raw, 0, false, null) catch unreachable;
    }
};

/// A task in a group.
const Member = struct {
    group: *Group,
    task: *Task,
    next: ?*Member = null,
    prev: ?*Member = null,

    fn join(m: *Member) void {
        const g = m.group;
        g.lock.lock();
        defer g.lock.unlock();
        g.running += 1;
        m.next = g.members;
        if (g.members) |first| first.prev = m;
        g.members = m;
        if (g.canceled) m.task.cancel.store(.requested, .monotonic);
    }

    /// The group may go once it has.
    fn leave(m: *Member) void {
        m.task.countLast();
        const g = m.group;
        const f = m.task.fibers;
        g.lock.lock();
        if (m.prev) |p| p.next = m.next else g.members = m.next;
        if (m.next) |n| n.prev = m.prev;
        g.running -= 1;
        const last = g.running == 0;
        const wakes = g.running <= g.wake_at;
        if (wakes) _ = g.done.fetchAdd(1, .release);
        const emptied = if (last) g.emptied else null;
        g.lock.unlock();
        if (wakes) f.wake(&g.done.raw, std.math.maxInt(u32));
        // Last, as it can free the group, and the wake only used its address
        if (emptied) |e| e.call(e.ctx);
    }
};

/// A future with its own task, followed by its context.
const Started = struct {
    work: Work = .{ .run = run },
    member: Member,
    start: *const fn (context: *const anyopaque) void,
    context_offset: usize,

    fn run(work: *Work, _: *Task) void {
        const s: *Started = @fieldParentPtr("work", work);
        s.start(@as([*]u8, @ptrCast(s)) + s.context_offset);
        s.member.leave();
    }
};

fn groupOf(f: *Fibers, group: *Io.Group) !*Group {
    if (group.token.load(.acquire)) |t| return @ptrCast(@alignCast(t));
    const s = try f.gpa.create(Group);
    s.* = .{};
    if (group.token.cmpxchgStrong(null, s, .acq_rel, .acquire)) |other| {
        f.gpa.destroy(s);
        return @ptrCast(@alignCast(other.?));
    }
    return s;
}

fn spawnMember(f: *Fibers, g: *Group, as: Group.As, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque) void) error{OutOfMemory}!void {
    const len = @sizeOf(Started) + context_alignment.toByteUnits() + context.len;
    const task = try f.newTask(as.from);
    if (task.room.len < len) {
        const room = f.gpa.alignedAlloc(u8, .of(Started), len) catch |err| {
            f.release(task);
            return err;
        };
        f.gpa.free(task.room);
        task.room = room;
    }
    if (as.meter) |m| task.setMeter(m);
    const bytes = task.room;
    const base = @intFromPtr(bytes.ptr);
    const s: *Started = @ptrCast(bytes.ptr);
    s.* = .{ .member = .{ .group = g, .task = task }, .start = start, .context_offset = context_alignment.forward(base + @sizeOf(Started)) - base };
    @memcpy(bytes[s.context_offset..][0..context.len], context);
    task.work = &s.work;
    s.member.join();
    f.schedule(task);
}

fn cancelMembers(f: *Fibers, g: *Group) void {
    g.lock.lock();
    defer g.lock.unlock();
    g.canceled = true;
    var it = g.members;
    while (it) |m| : (it = m.next) f.requestCancel(m.task);
}

/// Waits until the group is empty. Fails if this task was cancelled.
fn waitGroup(f: *Fibers, g: *Group, cancelable: bool) Io.Cancelable!void {
    while (true) {
        g.lock.lock();
        if (g.running == 0) return g.lock.unlock();
        const seq = g.done.load(.acquire);
        g.lock.unlock();
        try f.wait(&g.done.raw, seq, cancelable, null);
    }
}

fn freeGroup(f: *Fibers, group: *Io.Group, g: *Group) void {
    group.token.store(null, .release);
    f.gpa.destroy(g);
}

// The vtable: our own for concurrency, the inner `Threaded`'s for the rest

const Calls = struct {
    fn of(userdata: ?*anyopaque) *Fibers {
        return @ptrCast(@alignCast(userdata));
    }

    pub fn async(userdata: ?*anyopaque, result: []u8, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque, *anyopaque) void) ?*Io.AnyFuture {
        const fut = of(userdata).spawnFuture(@returnAddress(), result.len, result_alignment, context, context_alignment, start) catch {
            start(context.ptr, result.ptr);
            return null;
        };
        return @ptrCast(fut);
    }

    pub fn concurrent(userdata: ?*anyopaque, result_len: usize, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
        const fut = of(userdata).spawnFuture(@returnAddress(), result_len, result_alignment, context, context_alignment, start) catch return error.ConcurrencyUnavailable;
        return @ptrCast(fut);
    }

    pub fn await(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, _: Alignment) void {
        const f = of(userdata);
        const fut: *Future = @ptrCast(@alignCast(any_future));
        f.awaitDone(fut);
        @memcpy(result, (fut.memory() + fut.result_offset)[0..result.len]);
        fut.destroy(f);
    }

    pub fn cancel(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, _: Alignment) void {
        const f = of(userdata);
        const fut: *Future = @ptrCast(@alignCast(any_future));
        fut.requestCancel(f);
        while (fut.done.load(.acquire) == 0) f.wait(&fut.done.raw, 0, false, null) catch unreachable;
        @memcpy(result, (fut.memory() + fut.result_offset)[0..result.len]);
        fut.destroy(f);
    }

    pub fn groupAsync(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque) void) void {
        const f = of(userdata);
        const g = f.groupOf(group) catch return start(context.ptr);
        f.spawnMember(g, .{ .from = @returnAddress() }, context, context_alignment, start) catch start(context.ptr);
    }

    pub fn groupConcurrent(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
        const f = of(userdata);
        const g = f.groupOf(group) catch return error.ConcurrencyUnavailable;
        f.spawnMember(g, .{ .from = @returnAddress() }, context, context_alignment, start) catch return error.ConcurrencyUnavailable;
    }

    pub fn groupAwait(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
        const f = of(userdata);
        const g: *Group = @ptrCast(@alignCast(token));
        defer f.freeGroup(group, g);
        f.waitGroup(g, true) catch |err| {
            f.cancelMembers(g);
            f.waitGroup(g, false) catch unreachable;
            return err;
        };
    }

    pub fn groupCancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
        const f = of(userdata);
        const g: *Group = @ptrCast(@alignCast(token));
        f.cancelMembers(g);
        f.waitGroup(g, false) catch unreachable;
        f.freeGroup(group, g);
    }

    pub fn recancel(userdata: ?*anyopaque) void {
        const task = of(userdata).cancelsHere() orelse return;
        _ = task.cancel.cmpxchgStrong(.acknowledged, .requested, .acq_rel, .monotonic);
    }

    pub fn swapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
        const task = of(userdata).current() orelse return .unblocked;
        const old = task.protection;
        task.protection = new;
        return old;
    }

    pub fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
        const task = of(userdata).cancelsHere() orelse return;
        return task.checkCancel();
    }

    pub fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
        const f = of(userdata);
        return f.wait(ptr, expected, true, f.deadlineOf(timeout));
    }

    pub fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        of(userdata).wait(ptr, expected, false, null) catch unreachable;
    }

    pub fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
        of(userdata).wake(ptr, max_waiters);
    }

    pub fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        const f = of(userdata);
        if (f.current() == null) return f.inner.vtable.sleep(f.inner.userdata, timeout);
        const deadline = f.deadlineOf(timeout);
        // Nothing wakes this, so only the deadline or a cancel ends it
        var never: u32 = 0;
        while (deadline == null or f.now() < deadline.?) try f.wait(&never, 0, true, deadline);
    }
};

const vtable: Io.VTable = built: {
    var v: Io.VTable = undefined;
    for (@typeInfo(Io.VTable).@"struct".field_names) |name| {
        @field(v, name) = if (@hasDecl(Calls, name)) &@field(Calls, name) else forward(name);
    }
    break :built v;
};

/// Quick calls that run directly even in a task, and the stderr lock, which belongs to its thread.
fn isDirect(comptime name: []const u8) bool {
    const direct = [_][]const u8{ "crashHandler", "now", "clockResolution", "random", "randomSecure", "lockStderr", "tryLockStderr", "unlockStderr", "processReplace" };
    for (direct) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}

/// The inner `Threaded`'s `name`: from a task, on a blocking thread while it parks.
fn forward(comptime name: []const u8) @FieldType(Io.VTable, name) {
    const F = @typeInfo(@FieldType(Io.VTable, name)).pointer.child;
    const info = @typeInfo(F).@"fn";
    const R = info.return_type.?;
    const P = info.param_types;
    const S = switch (P.len) {
        1 => struct {
            fn call(u: ?*anyopaque) R {
                const f = Calls.of(u);
                return relay(name, f, .{f.inner.userdata});
            }
        },
        2 => struct {
            fn call(u: ?*anyopaque, a: P[1].?) R {
                const f = Calls.of(u);
                return relay(name, f, .{ f.inner.userdata, a });
            }
        },
        3 => struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?) R {
                const f = Calls.of(u);
                return relay(name, f, .{ f.inner.userdata, a, b });
            }
        },
        4 => struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?) R {
                const f = Calls.of(u);
                return relay(name, f, .{ f.inner.userdata, a, b, c });
            }
        },
        5 => struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?) R {
                const f = Calls.of(u);
                return relay(name, f, .{ f.inner.userdata, a, b, c, d });
            }
        },
        6 => struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?, e: P[5].?) R {
                const f = Calls.of(u);
                return relay(name, f, .{ f.inner.userdata, a, b, c, d, e });
            }
        },
        7 => struct {
            fn call(u: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?, e: P[5].?, g: P[6].?) R {
                const f = Calls.of(u);
                return relay(name, f, .{ f.inner.userdata, a, b, c, d, e, g });
            }
        },
        else => @compileError("forwarding " ++ name ++ " needs another arity"),
    };
    return &S.call;
}

fn ReturnOf(comptime name: []const u8) type {
    return @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn".return_type.?;
}

fn relay(comptime name: []const u8, f: *Fibers, args: anytype) ReturnOf(name) {
    const function = @field(f.inner.vtable, name);
    if (comptime isDirect(name)) return @call(.auto, function, args);
    const task = f.current() orelse return @call(.auto, function, args);
    // On the task's stack, which stays put while it's parked
    const C = Call(@TypeOf(function), @TypeOf(args));
    var call: C = .{ .job = .{ .run = C.run, .task = task, .within = timing.here() }, .function = function, .args = args };
    task.park(.{ .ctx = &call.job, .run = queueJob });
    return call.result;
}

/// A call for a blocking thread, and the task waiting on it.
const Job = struct {
    run: *const fn (job: *Job) void,
    task: *Task,

    /// The timing its task runs in.
    within: *timing.Node,

    next: ?*Job = null,

    fn do(job: *Job) void {
        const outer = timing.here();
        timing.set(job.within);
        const was = workFor(job.task);
        job.run(job);
        _ = workFor(was);
        timing.set(outer);
    }
};

fn Call(comptime Function: type, comptime Args: type) type {
    return struct {
        job: Job,
        function: Function,
        args: Args,
        result: @typeInfo(@typeInfo(Function).pointer.child).@"fn".return_type.? = undefined,

        fn run(job: *Job) void {
            const self: *@This() = @alignCast(@fieldParentPtr("job", job));
            self.result = @call(.auto, self.function, self.args);
        }
    };
}

fn queueJob(ctx: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(ctx));
    job.task.fibers.blocking.push(job.task.fibers, job);
}

/// Threads for blocking calls. Made when all are busy, and closed after `idle_ms` idle.
const Blocking = struct {
    lock: Mutex = .{},
    head: ?*Job = null,
    tail: ?*Job = null,
    queued: u32 = 0,
    idle: u32 = 0,

    /// Threads that are still starting, which can be slow. Each takes a job or goes idle.
    starting: u32 = 0,

    /// Bumped with each push, for idle threads to wait on.
    seq: Atomic(u32) = .init(0),

    stopping: bool = false,

    /// Every blocking thread. No limit, as a few stuck calls would block everyone.
    slots: ?*Slot = null,

    const idle_ms = 5000;

    /// With this many, each more is warned of.
    const many = 32;

    const Slot = struct {
        fibers: *Fibers,
        next: ?*Slot,
        state: enum { free, running, exited } = .running,

        /// Set once spawned. An exited one is joined before its slot's used again.
        thread: ?os.thread.Thread = null,
    };

    fn push(b: *Blocking, f: *Fibers, job: *Job) void {
        // It can be gone once it's pushed
        const asker = job.task.id.load(.monotonic);
        b.lock.lock();
        job.next = null;
        if (b.tail) |t| t.next = job else b.head = job;
        b.tail = job;
        b.queued += 1;
        _ = b.seq.fetchAdd(1, .release);
        const more = b.queued > b.idle + b.starting;
        const slot = if (more) b.claimSlot(f) else null;
        if (slot != null) b.starting += 1;
        const running = if (more) b.countRunning() else 0;
        b.lock.unlock();
        f.inner.vtable.futexWake(f.inner.userdata, &b.seq.raw, 1);
        if (!more) return;
        const thread = if (slot) |s| os.thread.spawn("Wraith blocking", s, run) catch null else null;
        b.lock.lock();
        if (thread) |t| {
            slot.?.thread = t;
            b.lock.unlock();
            if (running >= many) log.warn("{d} threads for blocking calls, the newest for task {d}", .{ running, asker });
            return;
        }
        if (slot) |s| {
            s.state = .free;
            b.starting -= 1;
        }
        // A running thread will get to them, or else they run here on the home fiber's stack
        var it = if (b.countRunning() != 0) null else b.takeAll();
        b.lock.unlock();
        while (it) |j| {
            it = j.next;
            const task = j.task;
            j.do();
            f.schedule(task);
        }
    }

    /// Under `lock`: a slot for a new thread, marked running. Null with no memory for one.
    fn claimSlot(b: *Blocking, f: *Fibers) ?*Slot {
        var at = b.slots;
        while (at) |s| : (at = s.next) {
            if (s.state == .exited and s.thread != null) {
                s.thread.?.join();
                s.thread = null;
                s.state = .free;
            }
            if (s.state != .free) continue;
            s.state = .running;
            return s;
        }
        const s = f.gpa.create(Slot) catch return null;
        s.* = .{ .fibers = f, .next = b.slots };
        b.slots = s;
        return s;
    }

    fn countRunning(b: *const Blocking) u32 {
        var n: u32 = 0;
        var at = b.slots;
        while (at) |s| : (at = s.next) n += @intFromBool(s.state == .running);
        return n;
    }

    fn takeAll(b: *Blocking) ?*Job {
        const head = b.head;
        b.head = null;
        b.tail = null;
        b.queued = 0;
        return head;
    }

    fn run(slot: *Slot) void {
        const f = slot.fibers;
        const b = &f.blocking;
        var idle_since: ?i96 = null;
        b.lock.lock();
        b.starting -= 1;
        while (true) {
            if (b.head) |job| {
                b.head = job.next;
                if (b.head == null) b.tail = null;
                b.queued -= 1;
                b.lock.unlock();
                const task = job.task;
                job.do();
                f.schedule(task);
                idle_since = null;
                b.lock.lock();
                continue;
            }
            if (b.stopping) break;
            const t = f.now();
            const since = idle_since orelse t;
            idle_since = since;
            const left = since + idle_ms * 1_000_000 - t;
            if (left <= 0) break;
            b.idle += 1;
            const seq = b.seq.load(.acquire);
            b.lock.unlock();
            f.inner.vtable.futexWait(f.inner.userdata, &b.seq.raw, seq, .{ .duration = .{ .raw = .fromNanoseconds(left), .clock = .awake } }) catch {};
            b.lock.lock();
            b.idle -= 1;
        }
        slot.state = .exited;
        b.lock.unlock();
    }

    /// Once nothing's queued: every thread ends and is joined.
    fn stop(b: *Blocking, f: *Fibers) void {
        b.lock.lock();
        b.stopping = true;
        _ = b.seq.fetchAdd(1, .release);
        b.lock.unlock();
        f.inner.vtable.futexWake(f.inner.userdata, &b.seq.raw, std.math.maxInt(u32));
        while (b.slots) |s| {
            b.slots = s.next;
            if (s.thread) |t| t.join();
            f.gpa.destroy(s);
        }
    }
};

test {
    _ = @import("tests.zig");
}
