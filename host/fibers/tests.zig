const std = @import("std");
const atomic = @import("lib_os").atomic;
const os = @import("lib_os");
const Fibers = @import("Fibers.zig");

const timing = @import("lib_usage").timing;
const testing = std.testing;
const Io = std.Io;
const Atomic = atomic.Value;
const F = os.sys.Win32.Foundation;

fn threadId() u32 {
    return os.thread.currentId();
}

fn start(f: *Fibers, workers: u32) !void {
    try f.init(testing.allocator, .{ .workers = workers });
}

fn double(x: u32) u32 {
    return x * 2;
}

fn onWhichThread() u32 {
    return threadId();
}

test "async runs on a worker, and await gives its result" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var a = io.async(double, .{21});
    try testing.expectEqual(42, a.await(io));
    var b = io.async(onWhichThread, .{});
    try testing.expect(b.await(io) != threadId());
}

test "awaited futures are reused, so nothing's allocated once it's warm" {
    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    var f: Fibers = undefined;
    try f.init(counting.allocator(), .{ .workers = 2 });
    defer f.deinit();
    const io = f.io();
    // So a task's spare while the last finishes
    for (0..3) |_| {
        var all: [4]Io.Future(u32) = undefined;
        for (&all, 0..) |*a, i| a.* = io.async(double, .{@as(u32, @intCast(i))});
        for (&all) |*a| _ = a.await(io);
    }
    const made = counting.allocations;
    for (0..100) |i| {
        var a = io.async(double, .{@as(u32, @intCast(i))});
        try testing.expectEqual(i * 2, a.await(io));
    }
    try testing.expectEqual(made, counting.allocations);
}

const Counting = struct {
    mutex: Io.Mutex = .init,
    count: u32 = 0,
    // Read and written under the mutex, with a sleep between, so losing the lock would lose counts
    fn add(c: *Counting, io: Io, times: u32) Io.Cancelable!void {
        for (0..times) |_| {
            try c.mutex.lock(io);
            defer c.mutex.unlock(io);
            const was = c.count;
            if (was % 7 == 0) try io.sleep(.fromMicroseconds(50), .awake);
            c.count = was + 1;
        }
    }
};

test "tasks in a group take turns on a mutex, parking while they wait" {
    var f: Fibers = undefined;
    try start(&f, 3);
    defer f.deinit();
    const io = f.io();
    var c: Counting = .{};
    var group: Io.Group = .init;
    for (0..20) |_| group.async(io, Counting.add, .{ &c, io, 50 });
    try group.await(io);
    try testing.expectEqual(1000, c.count);
}

fn nap(io: Io, ms: i64, done: *Atomic(u32)) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
    _ = done.fetchAdd(1, .acq_rel);
}

test "sleeping tasks don't hold their workers" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var done: Atomic(u32) = .init(0);
    const began = Io.Clock.awake.now(io);
    var group: Io.Group = .init;
    for (0..20) |_| group.async(io, nap, .{ io, 100, &done });
    try group.await(io);
    const took = began.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expectEqual(20, done.load(.acquire));
    // On 2 workers, 20 naps of 100 ms one after another would take 1 s
    try testing.expect(took < 600);
}

const Forever = struct {
    cleaned: Atomic(bool) = .init(false),
    fn run(s: *Forever, io: Io) Io.Cancelable!void {
        defer s.cleaned.store(true, .release);
        try io.sleep(.fromSeconds(3600), .awake);
    }
};

test "cancelling a future ends its wait, and its defers run" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var s: Forever = .{};
    var fut = io.async(Forever.run, .{ &s, io });
    try io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, fut.cancel(io));
    try testing.expect(s.cleaned.load(.acquire));
}

const Spinning = struct {
    f: *Fibers,
    io: Io,
    stopped: Atomic(bool) = .init(false),

    // Till its task's cancelled
    fn spin(s: *Spinning) void {
        while (true) {
            s.io.checkCancel() catch break;
            os.thread.sleepMs(1);
        }
        s.stopped.store(true, .release);
    }

    fn run(s: *Spinning) Io.Cancelable!void {
        s.f.runBlocking(s, spin);
        if (s.stopped.load(.acquire)) return error.Canceled;
    }
};

test "work a task waits on off fibers sees its cancel" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var s: Spinning = .{ .f = &f, .io = io };
    var fut = io.async(Spinning.run, .{&s});
    try io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, fut.cancel(io));
    try testing.expect(s.stopped.load(.acquire));
}

test "cancelling a group cancels its members, even ones not started" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var s: [10]Forever = @splat(.{});
    var group: Io.Group = .init;
    for (&s) |*one| group.async(io, Forever.run, .{ one, io });
    group.cancel(io);
    for (s) |one| try testing.expect(one.cleaned.load(.acquire));
}

const Outer = struct {
    inner: Forever = .{},
    fn run(o: *Outer, io: Io) Io.Cancelable!void {
        var fut = io.async(Forever.run, .{ &o.inner, io });
        // Cancelling this await passes it on to the future
        return fut.await(io);
    }
};

test "cancelling a task awaiting a future cancels the future" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var o: Outer = .{};
    var fut = io.async(Outer.run, .{ &o, io });
    try io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, fut.cancel(io));
    try testing.expect(o.inner.cleaned.load(.acquire));
}

const Protected = struct {
    slept: bool = false,
    fn run(p: *Protected, io: Io) Io.Cancelable!void {
        const was = io.swapCancelProtection(.blocked);
        // Not a cancel point while protected
        io.sleep(.fromMilliseconds(50), .awake) catch unreachable;
        p.slept = true;
        _ = io.swapCancelProtection(was);
        try io.checkCancel();
    }
};

test "protection holds a cancel till it's lifted" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var p: Protected = .{};
    var fut = io.async(Protected.run, .{ &p, io });
    try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectError(error.Canceled, fut.cancel(io));
    try testing.expect(p.slept);
}

test "a futex wait times out" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    const Waits = struct {
        fn run(i: Io) !i64 {
            var word: u32 = 0;
            const began = Io.Clock.awake.now(i);
            try i.futexWaitTimeout(u32, &word, 0, .{ .duration = .{ .raw = .fromMilliseconds(30), .clock = .awake } });
            return began.durationTo(Io.Clock.awake.now(i)).toMilliseconds();
        }
    };
    var fut = io.async(Waits.run, .{io});
    const took = try fut.await(io);
    try testing.expect(took >= 25);
    try testing.expect(took < 500);
}

const Hopper = struct {
    threads: [4]u32 = @splat(0),
    done: Atomic(bool) = .init(false),
    fn run(h: *Hopper, f: *Fibers, place: *Fibers.Place) !void {
        defer h.done.store(true, .release);
        h.threads[0] = threadId();
        try f.hop(place);
        h.threads[1] = threadId();
        try f.hop(null);
        h.threads[2] = threadId();
        try f.hop(place);
        h.threads[3] = threadId();
    }
};

test "a task hops to a place, run by the thread that polls it, and back" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var place: Fibers.Place = .init(&f);
    var h: Hopper = .{};
    var fut = io.async(Hopper.run, .{ &h, &f, &place });
    while (!h.done.load(.acquire)) {
        _ = place.poll();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try fut.await(io);
    const me = threadId();
    try testing.expect(h.threads[0] != me);
    try testing.expectEqual(me, h.threads[1]);
    try testing.expect(h.threads[2] != me);
    try testing.expectEqual(me, h.threads[3]);
    try testing.expect(!os.fiber.inFiber());
    try testing.expectError(error.NotInTask, f.hop(null));
}

fn hopForGood(f: *Fibers, place: *Fibers.Place, where: *?*Fibers.Place) !void {
    defer where.* = f.placeOf() catch null;
    try f.hop(place);
}

test "a task waiting on a place nothing polls is cancelled back to a worker" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var place: Fibers.Place = .init(&f);
    var where: ?*Fibers.Place = &place;
    var fut = io.async(hopForGood, .{ &f, &place, &where });
    try io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, fut.cancel(io));
    try testing.expectEqual(null, where);
    try testing.expectEqual(0, place.poll());
    try testing.expectError(error.NotInTask, f.placeOf());
}

fn setLater(io: Io, event: *Io.Event) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(20), .awake);
    event.set(io);
}

test "a thread that isn't a task waits on what a task sets" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var event: Io.Event = .unset;
    var fut = io.async(setLater, .{ io, &event });
    try event.wait(io);
    try fut.await(io);
    try testing.expect(event.isSet());
}

fn writeAndRead(io: Io, dir: Io.Dir) ![]const u8 {
    try dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello" });
    var buf: [16]u8 = undefined;
    const got = try dir.readFile(io, "hello.txt", &buf);
    return if (std.mem.eql(u8, got, "hello")) "ok" else "different";
}

test "files go through the inner Threaded" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fut = io.async(writeAndRead, .{ io, tmp.dir });
    try testing.expectEqualStrings("ok", try fut.await(io));
}

fn readPipe(io: Io, file: Io.File, out: *[5]u8) !void {
    var got: usize = 0;
    while (got < out.len) {
        var bufs = [_][]u8{out[got..]};
        got += try file.readStreaming(io, &bufs);
    }
}

fn writePipe(io: Io, file: Io.File) !void {
    try io.sleep(.fromMilliseconds(20), .awake);
    try file.writeStreamingAll(io, "hello");
}

/// Unblocks the pipe if the test's stuck, so it fails rather than hangs.
fn watchdog(write: F.HANDLE, done: *Atomic(bool)) void {
    for (0..500) |_| {
        if (done.load(.acquire)) return;
        os.thread.sleepMs(10);
    }
    _ = os.sys.Win32.Storage.FileSystem.WriteFile(write, @constCast(&"stuck"[0]), 5, null, null);
}

test "a call that blocks holds a blocking thread, not the only worker" {
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    const io = f.io();
    var read: F.HANDLE = undefined;
    var write: F.HANDLE = undefined;
    try testing.expect(os.sys.ok(os.sys.Win32.System.Pipes.CreatePipe(&read, &write, null, 0)));
    defer _ = F.CloseHandle(read);
    defer _ = F.CloseHandle(write);
    const reader: Io.File = .{ .handle = @ptrFromInt(@as(usize, @bitCast(@backingInt(read)))), .flags = .{ .nonblocking = false } };
    const writer: Io.File = .{ .handle = @ptrFromInt(@as(usize, @bitCast(@backingInt(write)))), .flags = .{ .nonblocking = false } };
    var done: Atomic(bool) = .init(false);
    const dog = try std.Thread.spawn(.{}, watchdog, .{ write, &done });
    defer dog.join();
    defer done.store(true, .release);
    var out: [5]u8 = undefined;
    var r = io.async(readPipe, .{ io, reader, &out });
    var w = io.async(writePipe, .{ io, writer });
    try w.await(io);
    try r.await(io);
    try testing.expectEqualStrings("hello", &out);
}

const Keeper = struct {
    local: os.fiber.Local(*u32),
    value: u32,
    seen: [2]u32 = .{ 0, 0 },
    threads: [2]u32 = .{ 0, 0 },

    fn run(k: *Keeper, f: *Fibers, io: Io, place: *Fibers.Place) !void {
        k.local.set(&k.value);
        // The other task runs on this worker in between, setting its own
        try io.sleep(.fromMilliseconds(20), .awake);
        k.seen[0] = k.local.get().?.*;
        k.threads[0] = threadId();
        try f.hop(place);
        k.seen[1] = k.local.get().?.*;
        k.threads[1] = threadId();
    }
};

test "task-local values are each task's, on a shared thread and after a hop" {
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    const io = f.io();
    const local: os.fiber.Local(*u32) = try .init();
    defer local.deinit();
    var place: Fibers.Place = .init(&f);
    var a: Keeper = .{ .local = local, .value = 1 };
    var b: Keeper = .{ .local = local, .value = 2 };
    var fa = io.async(Keeper.run, .{ &a, &f, io, &place });
    var fb = io.async(Keeper.run, .{ &b, &f, io, &place });
    while (a.seen[1] == 0 or b.seen[1] == 0) {
        _ = place.poll();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try fa.await(io);
    try fb.await(io);
    try testing.expectEqual(a.threads[0], b.threads[0]);
    try testing.expectEqualSlices(u32, &.{ 1, 1 }, &a.seen);
    try testing.expectEqualSlices(u32, &.{ 2, 2 }, &b.seen);
    try testing.expectEqual(threadId(), a.threads[1]);
}

fn bump(n: *Atomic(u32)) void {
    _ = n.fetchAdd(1, .monotonic);
}

test "thousands of tasks, reusing fibers" {
    var f: Fibers = undefined;
    try f.init(testing.allocator, .{ .workers = 4, .max_idle = 8 });
    defer f.deinit();
    const io = f.io();
    var n: Atomic(u32) = .init(0);
    for (0..10) |_| {
        var group: Io.Group = .init;
        for (0..500) |_| group.async(io, bump, .{&n});
        try group.await(io);
    }
    try testing.expectEqual(5000, n.load(.acquire));

    // First enough at once to go past the number it keeps, then one at a time, each on the last one's stack
    var gate: Io.Event = .unset;
    var held: Io.Group = .init;
    for (0..20) |_| held.async(io, waitFor, .{ io, &gate, &n });
    while (n.load(.acquire) < 5020) std.atomic.spinLoopHint();
    gate.set(io);
    try held.await(io);
    // Any can be going back still, and the last to is on top
    while (!areAllBack(&f)) std.atomic.spinLoopHint();
    try testing.expectEqual(8, f.idle_count);
    const fiber = f.idle.?.fiber.handle;
    for (0..3) |_| {
        f.runHere(&n, bump);
        try testing.expectEqual(8, f.idle_count);
        try testing.expectEqual(fiber, f.idle.?.fiber.handle);
    }
}

fn waitFor(io: Io, gate: *Io.Event, n: *Atomic(u32)) void {
    _ = n.fetchAdd(1, .release);
    gate.waitUncancelable(io);
}

/// Every task there is has gone back.
fn areAllBack(f: *Fibers) bool {
    f.pool_lock.lock();
    defer f.pool_lock.unlock();
    var back: usize = f.idle_count;
    var it = f.bare;
    while (it) |t| : (it = t.next) back += 1;
    return back == f.made;
}

const Blocked = struct {
    task: u32 = 0,
    ran: u32 = 0,

    fn note(b: *Blocked) void {
        b.ran = threadId();
    }

    fn run(b: *Blocked, f: *Fibers) void {
        b.task = threadId();
        f.runBlocking(b, note);
    }
};

test "blocking work runs off the task's worker, which it parks; a thread runs it itself" {
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    const io = f.io();
    try testing.expectEqual(&f, Fibers.behind(io).?);
    try testing.expectEqual(null, Fibers.behind(testing.io));
    var b: Blocked = .{};
    var fut = io.async(Blocked.run, .{ &b, &f });
    fut.await(io);
    try testing.expect(b.ran != 0 and b.ran != b.task);
    f.runBlocking(&b, Blocked.note);
    try testing.expectEqual(threadId(), b.ran);
}

test "one task's calls that block, one after another, don't make a thread each" {
    const Calls = struct {
        done: u32 = 0,

        fn run(x: *@This(), f: *Fibers) void {
            for (0..500) |_| f.runBlocking(x, count);
        }

        fn count(x: *@This()) void {
            x.done += 1;
        }
    };
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    const io = f.io();
    var calls: Calls = .{};
    var fut = io.async(Calls.run, .{ &calls, &f });
    fut.await(io);
    try testing.expectEqual(500, calls.done);
    f.blocking.lock.lock();
    defer f.blocking.lock.unlock();
    var made: u32 = 0;
    var at = f.blocking.slots;
    while (at) |s| : (at = s.next) made += 1;
    // One can still be going back to wait as the next call comes, with another starting
    try testing.expect(made <= 4);
}

test "blocking work is in what its task is" {
    const Asks = struct {
        seen: ?*timing.Node = null,
        within: ?*timing.Node = null,

        fn run(x: *@This(), f: *Fibers) void {
            const span = timing.begin(timing.find("example.blocks", .scope, "asks") catch unreachable);
            x.within = timing.here();
            f.runBlocking(x, note);
            _ = span.end();
        }

        fn note(x: *@This()) void {
            x.seen = timing.here();
        }
    };
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    const io = f.io();
    var x: Asks = .{};
    var fut = io.async(Asks.run, .{ &x, &f });
    fut.await(io);
    try testing.expect(x.seen != null and x.seen != &timing.background);
    try testing.expectEqual(x.within, x.seen);
}

const OffFiber = struct {
    f: *Fibers,
    task: u32 = 0,
    runs: u32 = 0,
    in_task: bool = false,
    other_thread: bool = false,

    fn note(o: *OffFiber) void {
        o.runs += 1;
        if (o.f.inTask() or !o.f.onWorker()) o.in_task = true;
        if (threadId() != o.task) o.other_thread = true;
    }

    fn run(o: *OffFiber) void {
        o.task = threadId();
        // Each comes back without the home stack growing
        for (0..1000) |_| o.f.runOffFiber(o, note);
    }
};

test "off-fiber work runs on the task's own thread, outside any task" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    var o: OffFiber = .{ .f = &f };
    var fut = f.io().async(OffFiber.run, .{&o});
    fut.await(f.io());
    try testing.expectEqual(1000, o.runs);
    try testing.expect(!o.in_task);
    try testing.expect(!o.other_thread);
    // A thread runs it itself, and isn't a worker
    try testing.expect(!f.onWorker());
    o.task = threadId();
    o.in_task = false;
    f.runOffFiber(&o, OffFiber.note);
    try testing.expectEqual(1001, o.runs);
    try testing.expect(o.in_task);
}

const Here = struct {
    f: *Fibers,
    threads: [3]u32 = @splat(0),
    in_task: bool = false,
    nested: bool = false,

    fn run(h: *Here) void {
        h.in_task = h.f.inTask();
        h.threads[0] = threadId();
        // Sleeping parks it, and it comes back to this thread
        h.f.io().sleep(.fromMilliseconds(2), .awake) catch {};
        h.threads[1] = threadId();
        // Blocking work moves to another thread, then this comes back
        h.f.runBlocking(h, mark);
        h.f.runHere(h, inner);
    }

    fn mark(h: *Here) void {
        h.threads[2] = threadId();
    }

    // Already a task, so straight away
    fn inner(h: *Here) void {
        h.nested = h.f.inTask() and threadId() == h.threads[0];
    }
};

test "runHere runs a task on this thread, which waits through its parks" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    var h: Here = .{ .f = &f };
    f.runHere(&h, Here.run);
    try testing.expect(h.in_task);
    try testing.expectEqual(threadId(), h.threads[0]);
    try testing.expectEqual(threadId(), h.threads[1]);
    try testing.expect(h.threads[2] != 0 and h.threads[2] != threadId());
    try testing.expect(h.nested);
    try testing.expect(!f.inTask());
    try testing.expect(!os.fiber.inFiber());
}

const Metered = struct {
    runs: Atomic(u32) = .init(0),

    /// Slow, so one that's told of after its task is done is missed.
    fn add(ctx: *anyopaque, _: u64) void {
        const m: *Metered = @ptrCast(@alignCast(ctx));
        os.thread.sleepMs(5);
        _ = m.runs.fetchAdd(1, .monotonic);
    }

    /// Four runs at least, either side of three sleeps.
    fn child(io: Io) void {
        for (0..3) |_| io.sleep(.fromMilliseconds(1), .awake) catch {};
    }

    /// Two runs at least, as it waits for the child.
    fn parent(f: *Fibers, m: *Metered) void {
        f.setMeter(.{ .ctx = m, .add = add });
        const io = f.io();
        var c = io.async(child, .{io});
        c.await(io);
    }
};

test "a meter gets each run of its task, and of tasks it starts" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    var m: Metered = .{};
    const io = f.io();
    var p = io.async(Metered.parent, .{ &f, &m });
    p.await(io);
    try testing.expect(m.runs.load(.monotonic) >= 6);
}

const Listed = struct {
    f: *Fibers,
    go: Fibers.Signal,
    looked: bool = false,

    fn run(l: *Listed) void {
        l.go.wait();
    }

    fn find(l: *Listed, all: *std.ArrayList(Fibers.Info), state: Fibers.State) !Fibers.Info {
        for (0..500) |_| {
            try l.f.list(testing.allocator, all);
            for (all.items) |one| if (one.from == @intFromPtr(&run) and one.state == state) return one;
            os.thread.sleepMs(1);
        }
        return error.TimedOut;
    }

    /// Its stack is still valid, and so is its timing.
    fn look(l: *Listed, at: *const Fibers.Context) void {
        const sp: usize = @intCast(if (@hasField(Fibers.Context, "Rsp")) at.Rsp else at.Esp);
        const ip: usize = @intCast(if (@hasField(Fibers.Context, "Rip")) at.Rip else at.Eip);
        const here = @intFromPtr(at);
        // On x86 it's the stack of `park`'s caller, so just above it
        l.looked = os.memory.isExecutable(ip) and @max(here, sp) - @min(here, sp) < 0x10000;
    }
};

test "tasks are listed as they wait, with where, then among the last done" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    var all: std.ArrayList(Fibers.Info) = .empty;
    defer all.deinit(testing.allocator);
    var l: Listed = .{ .f = &f, .go = .{ .fibers = &f } };
    var m: Metered = .{};
    var group: Fibers.Group = .{};
    try group.startAs(&f, .{ .from = @intFromPtr(&Listed.run), .meter = .{ .ctx = &m, .add = Metered.add } }, &l, Listed.run);
    const waiting = try l.find(&all, .waiting);
    try testing.expectEqual(@as(?*anyopaque, &m), waiting.meter);
    try testing.expectEqual(0, waiting.thread);
    f.lookAt(waiting.id, &l, Listed.look);
    try testing.expect(l.looked);
    l.looked = false;
    l.go.set();
    group.wait(&f);
    const done = try l.find(&all, .done);
    try testing.expectEqual(waiting.id, done.id);
    try testing.expect(done.since >= waiting.since);
    f.lookAt(waiting.id, &l, Listed.look);
    try testing.expect(!l.looked);
}

test "one of them's cancelled by its id" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    var all: std.ArrayList(Fibers.Info) = .empty;
    defer all.deinit(testing.allocator);
    var o: Grouped = .{ .f = &f };
    try o.group.start(&f, &o, Grouped.forever);
    const id = found: for (0..500) |_| {
        try f.list(testing.allocator, &all);
        for (all.items) |one| if (one.state == .waiting) break :found one.id;
        os.thread.sleepMs(1);
    } else return error.TimedOut;
    f.cancelOne(id);
    o.group.wait(&f);
    try testing.expectEqual(1, o.cancelled.load(.acquire));
}

const Grouped = struct {
    f: *Fibers,
    group: Fibers.Group = .{},
    ran: Atomic(u32) = .init(0),
    cancelled: Atomic(u32) = .init(0),

    fn one(o: *Grouped) void {
        _ = o.ran.fetchAdd(1, .acq_rel);
    }

    fn forever(o: *Grouped) void {
        o.f.io().sleep(.fromSeconds(1000), .awake) catch {
            _ = o.cancelled.fetchAdd(1, .acq_rel);
        };
    }

    fn waiter(o: *Grouped) void {
        o.group.wait(o.f);
        o.one();
    }
};

test "a group of our own is waited for by several, cancelled, and used again" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    var o: Grouped = .{ .f = &f };
    for (0..50) |_| try o.group.start(&f, &o, Grouped.one);
    o.group.wait(&f);
    try testing.expectEqual(50, o.ran.load(.acquire));

    for (0..5) |_| try o.group.start(&f, &o, Grouped.forever);
    var waiters: Fibers.Group = .{};
    for (0..3) |_| try waiters.start(&f, &o, Grouped.waiter);
    o.group.cancel(&f);
    waiters.wait(&f);
    try testing.expectEqual(5, o.cancelled.load(.acquire));
    try testing.expectEqual(53, o.ran.load(.acquire));

    // No longer cancelled
    try o.group.start(&f, &o, Grouped.one);
    o.group.wait(&f);
    try testing.expectEqual(54, o.ran.load(.acquire));
}

test "a task a thread runs in a group is cancelled and waited for with it" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    var o: Grouped = .{ .f = &f };
    const thread = try os.thread.spawn("test", &o, struct {
        fn run(x: *Grouped) void {
            x.group.runHere(x.f, x, told);
        }

        fn told(x: *Grouped) void {
            x.one();
            x.forever();
        }
    }.run);
    while (o.ran.load(.acquire) == 0) os.thread.sleepMs(1);
    o.group.cancel(&f);
    try testing.expectEqual(1, o.cancelled.load(.acquire));
    thread.join();
}

const Woken = struct {
    f: *Fibers,
    group: Fibers.Group = .{},
    go: Fibers.Signal,
    waiting: Atomic(bool) = .init(false),
    stayed: bool = false,

    fn run(x: *Woken) void {
        x.group.runHere(x.f, x, wait);
    }

    fn wait(x: *Woken) void {
        const thread = threadId();
        x.waiting.store(true, .release);
        x.go.wait();
        x.stayed = threadId() == thread;
    }
};

test "a task a thread runs stays on it, cancelled just as it's woken" {
    var f: Fibers = undefined;
    try start(&f, 2);
    defer f.deinit();
    for (0..20) |_| {
        var x: Woken = .{ .f = &f, .go = .{ .fibers = &f } };
        const thread = try os.thread.spawn("test", &x, Woken.run);
        while (!x.waiting.load(.acquire)) os.thread.sleepMs(1);
        os.thread.sleepMs(1);
        // Queued for its thread, which is likely still to get to it
        x.go.set();
        x.group.cancel(&f);
        thread.join();
        try testing.expect(x.stayed);
    }
}

const Pair = struct {
    ping: Fibers.Signal,
    pong: Fibers.Signal,
    rounds: u32 = 0,

    fn run(p: *Pair) void {
        for (0..1000) |_| {
            p.ping.wait();
            p.rounds += 1;
            p.pong.set();
        }
    }
};

test "a signal lets one wait through a set, task and thread alike" {
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    var p: Pair = .{ .ping = .{ .fibers = &f }, .pong = .{ .fibers = &f } };
    var group: Fibers.Group = .{};
    try group.start(&f, &p, Pair.run);
    for (0..1000) |_| {
        p.ping.set();
        p.pong.wait();
    }
    group.wait(&f);
    try testing.expectEqual(1000, p.rounds);
}

const Threaded = struct {
    f: *Fibers,
    threads: [3]u32 = @splat(0),
    in_fiber: bool = true,
    in_task: bool = false,
    cancelled: bool = false,
    runs: u32 = 0,

    fn run(t: *Threaded) void {
        t.threads[0] = threadId();
        t.f.runOnThread(t, body);
        // Still cancelled only once
        t.f.io().checkCancel() catch return;
        t.threads[2] = threadId();
    }

    fn body(t: *Threaded) void {
        t.threads[1] = threadId();
        t.in_fiber = os.fiber.inFiber();
        t.in_task = t.f.inTask();
        const io = t.f.io();
        io.sleep(.fromMilliseconds(5), .awake) catch return;
        t.f.runBlocking(t, note);
        io.sleep(.fromSeconds(1000), .awake) catch {
            t.cancelled = true;
        };
        // Only cancelled once, so it can still wait while ending
        io.sleep(.fromMilliseconds(1), .awake) catch return;
        t.runs += 1;
    }

    fn note(t: *Threaded) void {
        @atomicStore(u32, &t.runs, 1, .release);
    }
};

test "a task on a thread of its own waits and is cancelled like any" {
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    var t: Threaded = .{ .f = &f };
    var group: Fibers.Group = .{};
    try group.start(&f, &t, Threaded.run);
    while (@atomicLoad(u32, &t.runs, .acquire) == 0) os.thread.sleepMs(1);
    group.cancel(&f);
    try testing.expect(t.threads[1] != 0 and t.threads[1] != t.threads[0]);
    try testing.expectEqual(t.threads[0], t.threads[2]);
    try testing.expect(!t.in_fiber and t.in_task and t.cancelled);
    try testing.expectEqual(2, t.runs);
}

const Ringer = struct {
    alarm: Fibers.Alarm = .{ .ring = ring },
    at: usize,
    rung: *[8]Atomic(u32),
    count: *Atomic(u32),

    fn ring(a: *Fibers.Alarm) void {
        const r: *Ringer = @fieldParentPtr("alarm", a);
        r.rung[r.at].store(r.count.fetchAdd(1, .acq_rel) + 1, .release);
    }
};

test "alarms ring in turn, and not once taken back" {
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    var rung: [8]Atomic(u32) = @splat(.init(0));
    var count: Atomic(u32) = .init(0);
    var ringers: [8]Ringer = undefined;
    for (&ringers, 0..) |*r, i| r.* = .{ .at = i, .rung = &rung, .count = &count };
    // Out of order, the fourth and last taken back
    for ([_]u64{ 60, 20, 80, 1000, 40, 120, 100, 5000 }, &ringers) |ms, *r| try f.setAlarm(&r.alarm, ms * std.time.ns_per_ms);
    try testing.expect(f.takeAlarm(&ringers[3].alarm));
    try testing.expect(f.takeAlarm(&ringers[7].alarm));
    try testing.expect(!f.takeAlarm(&ringers[3].alarm));
    for (0..500) |_| {
        if (count.load(.acquire) == 6) break;
        os.thread.sleepMs(10);
    }
    for ([_]u32{ 3, 1, 4, 0, 2, 6, 5, 0 }, &rung) |nth, *r| try testing.expectEqual(nth, r.load(.acquire));
    try testing.expect(!f.takeAlarm(&ringers[0].alarm));
}

const Crowd = struct {
    f: *Fibers,
    inside: Atomic(u32) = .init(0),

    fn run(c: *Crowd) void {
        c.f.runBlocking(c, meet);
    }

    /// Holds its thread until all of them arrive.
    fn meet(c: *Crowd) void {
        _ = c.inside.fetchAdd(1, .acq_rel);
        for (0..500) |_| {
            if (c.inside.load(.acquire) == 40) return;
            os.thread.sleepMs(10);
        }
    }
};

test "as many calls block at once as there are" {
    const saved = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved;
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    var c: Crowd = .{ .f = &f };
    var group: Fibers.Group = .{};
    const before = os.time.nanos();
    for (0..40) |_| try group.start(&f, &c, Crowd.run);
    group.wait(&f);
    try testing.expect(os.time.nanos() - before < 4 * std.time.ns_per_s);
}

const Stopped = struct {
    f: *Fibers,
    stop: Fibers.Stop = .{},
    in: Atomic(u32) = .init(0),
    cancelled: Atomic(u32) = .init(0),

    fn run(s: *Stopped) void {
        s.stop.enter(s.f);
        defer s.stop.leave();
        s.in.store(1, .release);
        s.f.io().sleep(.fromSeconds(60), .awake) catch s.cancelled.store(1, .release);
    }
};

test "one task's asked to stop, before it starts or as it goes" {
    var f: Fibers = undefined;
    try start(&f, 1);
    defer f.deinit();
    for ([_]bool{ false, true }) |early| {
        var s: Stopped = .{ .f = &f };
        var group: Fibers.Group = .{};
        if (early) s.stop.ask(&f);
        try group.start(&f, &s, Stopped.run);
        if (!early) {
            while (s.in.load(.acquire) == 0) os.thread.sleepMs(1);
            s.stop.ask(&f);
        }
        group.wait(&f);
        try testing.expect(s.cancelled.load(.acquire) == 1 and s.stop.isAsked());
        // With nothing to stop
        s.stop.ask(&f);
    }
}
