//! Win32 fibers: stacks that can continue on any thread, one at a time. Switching also moves the stack bounds, SEH chain and fiber-local storage, so exceptions, stack probes and `Local` work.

const std = @import("std");
const sys = @import("sys.zig");
const Threading = sys.Win32.System.Threading;
const Kernel = sys.Win32.System.Kernel;

const float_switch = sys.Win32.System.WindowsProgramming.FIBER_FLAG_FLOAT_SWITCH;

/// Whether this thread is a fiber now: inside one, under a `Home`, or converted by the game.
pub fn inFiber() bool {
    return sys.ok(Threading.IsThreadAFiber());
}

/// The running fiber, from the TIB at the TEB's start. Only when `inFiber`.
fn current() *anyopaque {
    const tib: *Kernel.NT_TIB = @ptrCast(@alignCast(std.os.windows.teb()));
    return tib.Anonymous.FiberData.?;
}

pub const Fiber = struct {
    handle: ?*anyopaque = null,

    /// Where `yield` returns to. Set by `resumeHere`.
    caller: ?*anyopaque = null,

    entry: *const fn (fiber: *Fiber) void,

    /// Its entry has returned. `reuse` gives it another.
    finished: bool = false,

    pub const Options = struct {
        /// Address space it can grow into.
        reserve: usize = 1 << 20,

        /// Committed up front. 0 is the exe's default.
        commit: usize = 0,
    };

    /// `entry` runs on the first `resumeHere`. `self` must not move.
    pub fn init(self: *Fiber, entry: *const fn (fiber: *Fiber) void, options: Options) error{FiberFailed}!void {
        self.* = .{ .entry = entry };
        self.handle = Threading.CreateFiberEx(options.commit, options.reserve, float_switch, start, self) orelse return error.FiberFailed;
    }

    /// Not while it's running. One that never finished has its stack dropped, with no `defer`s run.
    pub fn deinit(self: *Fiber) void {
        if (self.handle) |h| Threading.DeleteFiber(h);
        self.handle = null;
    }

    /// Once finished: `entry` runs on the same stack at the next `resumeHere`.
    pub fn reuse(self: *Fiber, entry: *const fn (fiber: *Fiber) void) void {
        std.debug.assert(self.finished);
        self.entry = entry;
        self.finished = false;
    }

    /// Runs it on this thread until it yields or finishes. Makes the thread a fiber while it runs, if needed.
    pub fn resumeHere(self: *Fiber) void {
        std.debug.assert(!self.finished);
        const home = Home.enter() catch return;
        defer home.leave();
        self.caller = current();
        Threading.SwitchToFiber(self.handle.?);
    }

    /// Call from inside it. Returns to whoever resumed it, until it's resumed again, maybe on another thread.
    pub fn yield(self: *Fiber) void {
        Threading.SwitchToFiber(self.caller.?);
    }

    fn start(param: *anyopaque) callconv(.winapi) void {
        const self: *Fiber = @ptrCast(@alignCast(param));
        // Returning would end the thread, so it waits for `reuse`
        while (true) {
            self.entry(self);
            self.finished = true;
            Threading.SwitchToFiber(self.caller.?);
        }
    }
};

/// Makes this thread a fiber until `leave`, so resuming fibers on it doesn't convert it each time.
pub const Home = struct {
    /// False when it already was one, so `leave` leaves it be.
    converted: bool,

    pub fn enter() error{FiberFailed}!Home {
        if (inFiber()) return .{ .converted = false };
        _ = Threading.ConvertThreadToFiberEx(null, float_switch) orelse return error.FiberFailed;
        return .{ .converted = true };
    }

    pub fn leave(home: Home) void {
        if (home.converted) _ = Threading.ConvertFiberToThread();
    }
};

/// A pointer for each fiber, and for each thread outside one. Follows a fiber between threads.
pub fn Local(comptime T: type) type {
    return struct {
        const Self = @This();

        index: u32,

        pub fn init() error{OutOfSlots}!Self {
            const index = Threading.FlsAlloc(null);
            if (index == Threading.FLS_OUT_OF_INDEXES) return error.OutOfSlots;
            return .{ .index = index };
        }

        pub fn deinit(self: Self) void {
            _ = Threading.FlsFree(self.index);
        }

        pub fn get(self: Self) ?T {
            return @ptrCast(@alignCast(Threading.FlsGetValue(self.index)));
        }

        pub fn set(self: Self, value: ?T) void {
            _ = Threading.FlsSetValue(self.index, @ptrCast(@constCast(value)));
        }
    };
}

const tests = struct {
    const testing = std.testing;
    const thread = @import("thread.zig");

    const Counter = struct {
        fiber: Fiber = undefined,
        steps: u32 = 0,
        threads: [3]u32 = @splat(0),
        in_fiber: bool = false,

        fn run(f: *Fiber) void {
            const self: *Counter = @alignCast(@fieldParentPtr("fiber", f));
            for (0..3) |i| {
                self.threads[i] = thread.currentId();
                self.in_fiber = inFiber();
                self.steps += 1;
                f.yield();
            }
        }
    };

    fn resumeOn(f: *Fiber) void {
        f.resumeHere();
    }

    test "yields and resumes, leaving the thread as it was" {
        var c: Counter = .{};
        try c.fiber.init(Counter.run, .{});
        defer c.fiber.deinit();
        c.fiber.resumeHere();
        try testing.expectEqual(1, c.steps);
        try testing.expect(c.in_fiber);
        try testing.expect(!inFiber());
        c.fiber.resumeHere();
        c.fiber.resumeHere();
        try testing.expectEqual(3, c.steps);
        try testing.expect(!c.fiber.finished);
        c.fiber.resumeHere();
        try testing.expect(c.fiber.finished);
    }

    test "moves between threads" {
        var c: Counter = .{};
        try c.fiber.init(Counter.run, .{});
        defer c.fiber.deinit();
        c.fiber.resumeHere();
        const t = try std.Thread.spawn(.{}, resumeOn, .{&c.fiber});
        t.join();
        c.fiber.resumeHere();
        try testing.expectEqual(thread.currentId(), c.threads[0]);
        try testing.expect(c.threads[1] != c.threads[0]);
        try testing.expectEqual(c.threads[0], c.threads[2]);
    }

    test "a finished fiber runs another entry on its stack" {
        var c: Counter = .{};
        try c.fiber.init(Counter.run, .{});
        defer c.fiber.deinit();
        for (0..4) |_| c.fiber.resumeHere();
        try testing.expect(c.fiber.finished);
        const handle = c.fiber.handle;
        c.steps = 0;
        c.fiber.reuse(Counter.run);
        c.fiber.resumeHere();
        try testing.expectEqual(1, c.steps);
        try testing.expectEqual(handle, c.fiber.handle);
    }

    test "a home keeps the thread a fiber till it leaves" {
        const home = try Home.enter();
        try testing.expect(home.converted);
        try testing.expect(inFiber());
        var c: Counter = .{};
        try c.fiber.init(Counter.run, .{});
        defer c.fiber.deinit();
        c.fiber.resumeHere();
        try testing.expect(inFiber());
        // Already one, so this one leaves it be
        const inner = try Home.enter();
        try testing.expect(!inner.converted);
        inner.leave();
        try testing.expect(inFiber());
        home.leave();
        try testing.expect(!inFiber());
    }

    const Holder = struct {
        fiber: Fiber = undefined,
        local: Local(*u32),
        mine: u32 = 7,
        seen: [3]?*u32 = @splat(null),

        fn run(f: *Fiber) void {
            const self: *Holder = @alignCast(@fieldParentPtr("fiber", f));
            self.seen[0] = self.local.get();
            self.local.set(&self.mine);
            f.yield();
            self.seen[1] = self.local.get();
            f.yield();
            self.seen[2] = self.local.get();
        }
    };

    test "a fiber-local value is the fiber's, and goes with it to other threads" {
        const local: Local(*u32) = try .init();
        defer local.deinit();
        var thread_value: u32 = 1;
        local.set(&thread_value);
        var h: Holder = .{ .local = local };
        try h.fiber.init(Holder.run, .{});
        defer h.fiber.deinit();
        h.fiber.resumeHere();
        try testing.expectEqual(null, h.seen[0]);
        try testing.expectEqual(&thread_value, local.get().?);
        const t = try std.Thread.spawn(.{}, resumeOn, .{&h.fiber});
        t.join();
        h.fiber.resumeHere();
        try testing.expect(h.fiber.finished);
        try testing.expectEqual(&h.mine, h.seen[1].?);
        try testing.expectEqual(&h.mine, h.seen[2].?);
        try testing.expectEqual(&thread_value, local.get().?);
    }

    const Deep = struct {
        fiber: Fiber = undefined,
        sum: u64 = 0,

        // Past the first committed pages, so stack probes have to grow it
        noinline fn use(self: *Deep) void {
            var big: [256 * 1024]u8 = undefined;
            for (&big, 0..) |*b, i| b.* = @truncate(i);
            std.mem.doNotOptimizeAway(&big);
            for (big) |b| self.sum += b;
        }

        fn run(f: *Fiber) void {
            const self: *Deep = @alignCast(@fieldParentPtr("fiber", f));
            self.use();
        }
    };

    test "stacks grow" {
        var d: Deep = .{};
        try d.fiber.init(Deep.run, .{});
        defer d.fiber.deinit();
        d.fiber.resumeHere();
        try testing.expect(d.fiber.finished);
        try testing.expect(d.sum > 0);
    }

    test "resumed inside another fiber" {
        const Outer = struct {
            fiber: Fiber = undefined,
            inner: Counter = .{},

            fn run(f: *Fiber) void {
                const self: *@This() = @alignCast(@fieldParentPtr("fiber", f));
                self.inner.fiber.resumeHere();
                f.yield();
                self.inner.fiber.resumeHere();
            }
        };
        var o: Outer = .{};
        try o.fiber.init(Outer.run, .{});
        defer o.fiber.deinit();
        try o.inner.fiber.init(Counter.run, .{});
        defer o.inner.fiber.deinit();
        o.fiber.resumeHere();
        try testing.expectEqual(1, o.inner.steps);
        o.fiber.resumeHere();
        try testing.expect(o.fiber.finished);
        try testing.expectEqual(2, o.inner.steps);
    }
};

test {
    _ = tests;
}
