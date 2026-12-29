//! Async versions of `[Parks]` methods. Runs the method as a task, starting when it's awaited.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const Tasks = @import("Tasks.zig");
const Skry = wraith.Skry;

/// Runs `function` later and returns its result. What `args` points to must last until then.
pub fn later(tasks: *Tasks, comptime function: anytype, args: anytype) Promise(Given(function)) {
    const L = Later(function, @TypeOf(args));
    const l = tasks.a.create(L) catch return .none;
    l.* = .{ .a = tasks.a, .tasks = tasks, .args = args };
    return .from(l);
}

/// What a promise of `function`'s result holds: Skry's optional for Zig's.
fn Given(comptime function: anytype) type {
    const R = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    return if (@typeInfo(R) == .optional) wraith.skry.Opt(@typeInfo(R).optional.child) else R;
}

fn Promise(comptime T: type) type {
    return if (T == void) Skry.Done else Skry.Promise(T);
}

fn Later(comptime function: anytype, comptime Args: type) type {
    const T = Given(function);
    return struct {
        /// What it's freed with, as it can outlive `tasks`.
        a: std.mem.Allocator,

        tasks: *Tasks,
        args: Args,
        result: T = undefined,

        /// Null once there's a result.
        failure: ?Skry.Failure = null,

        waiter: Tasks.Work = .none,
        where: Skry.Queue = .none,
        done: atomic.Value(bool) = .init(false),

        /// Whoever sets it owns `waiter`: the finished task, or its holder giving up.
        claimed: atomic.Value(bool) = .init(false),

        /// Its holder's, and the task's.
        refs: atomic.Value(u32) = .init(1),

        const Self = @This();

        fn unref(l: *Self) void {
            if (l.refs.fetchSub(1, .acq_rel) == 1) l.a.destroy(l);
        }

        fn run(l: *Self) void {
            l.result = wraith.skry.abi(T, @call(.auto, function, l.args));
            l.settle();
        }

        fn settle(l: *Self) void {
            defer l.unref();
            l.done.store(true, .release);
            if (l.claimed.swap(true, .acq_rel)) return;
            const waiter = l.waiter;
            if (l.where.table != null and l.where.post(waiter)) return;
            // Here, wherever it's got to
            if (l.tasks.usesFibers()) call(waiter) else l.tasks.runOffFiber(waiter, call);
        }

        fn call(waiter: Tasks.Work) void {
            waiter.call(.{});
            waiter.drop();
        }

        // `Skry.Promise` or `Skry.Done`

        pub fn settled(l: *Self) bool {
            return l.done.load(.acquire);
        }

        pub const take = if (T == void) takeNothing else takeResult;

        fn takeNothing(l: *Self) Skry.Failure {
            if (!l.settled()) return .invalid;
            return l.failure orelse @fromBackingInt(0);
        }

        fn takeResult(l: *Self, out: *T) Skry.Failure {
            if (!l.settled()) return .invalid;
            if (l.failure) |f| return f;
            out.* = l.result;
            return @fromBackingInt(0);
        }

        /// It begins now, so it can't be done before its waiter's there.
        pub fn then(l: *Self, task: Tasks.Work, where: Skry.Queue) void {
            l.waiter = task;
            l.where = where;
            _ = l.refs.fetchAdd(1, .monotonic);
            if (l.tasks.serve(l, run)) return;
            l.failure = .gone;
            l.settle();
        }

        /// The task runs on, with nobody to hear.
        pub fn cancel(l: *Self) bool {
            defer l.unref();
            if (l.waiter.table == null) return false;
            if (l.claimed.swap(true, .acq_rel)) return true;
            l.waiter.drop();
            return false;
        }

        pub fn drop(l: *Self) void {
            l.unref();
        }
    };
}
