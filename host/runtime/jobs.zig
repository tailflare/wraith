//! Runs slow calls as plugin tasks on threads that may block, with a promise for the result.

const std = @import("std");
const atomic = @import("lib_atomic");
const Fibers = @import("host_fibers").Fibers;
const copied = @import("lib_memory").copied;
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Tasks = @import("Tasks.zig");
const Thing = @import("Things.zig").Thing;
const Skry = wraith.Skry;

const gpa = usage.heap.named("jobs");

/// A promise answered at once with what `work` gives for `ctx` and an allocator for the result.
pub fn now(runtime: rt.Runtime, comptime R: type, ctx: anytype, comptime work: anytype) Skry.Promise(R) {
    const pair = rt.make(runtime, Skry.Promise(R)) catch return .none;
    if (work(ctx, rt.holding(&pair.resolver))) |given| rt.resolve(pair.resolver, given) else |_| pair.resolver.fail(.internal);
    return pair.promise;
}

/// Runs `work` with copies of `args` and an allocator for its result. `held` stays alive until it's done.
pub fn start(tasks: *Tasks, comptime R: type, held: ?*Thing, args: anytype, comptime work: anytype) Skry.Promise(R) {
    return startOn(.blocking, tasks, R, held, args, work);
}

/// As `start`, for long work that ends early once nobody wants its result: it's also given the promise's resolver, to ask if it's `cancelled`.
pub fn checked(tasks: *Tasks, comptime R: type, held: ?*Thing, args: anytype, comptime work: anytype) Skry.Promise(R) {
    return startOn(.checked, tasks, R, held, args, work);
}

/// As `start`, but on the task itself, for what waits on other calls and doesn't block.
pub fn later(tasks: *Tasks, comptime R: type, held: ?*Thing, args: anytype, comptime work: anytype) Skry.Promise(R) {
    return startOn(.task, tasks, R, held, args, work);
}

/// As `later`, but cancelling the promise cancels what `work` waits for.
pub fn stoppable(tasks: *Tasks, comptime R: type, held: ?*Thing, args: anytype, comptime work: anytype) Skry.Promise(R) {
    return startOn(.stoppable, tasks, R, held, args, work);
}

fn startOn(comptime on: enum { blocking, checked, task, stoppable }, tasks: *Tasks, comptime R: type, held: ?*Thing, args: anytype, comptime work: anytype) Skry.Promise(R) {
    const Job = struct {
        tasks: *Tasks,
        resolver: rt.Resolver,
        held: ?*Thing,
        arena: std.heap.ArenaAllocator,
        args: @TypeOf(args),
        stop: Fibers.Stop = .{},

        /// Its own, and that of what hears of a cancel.
        refs: atomic.Value(u32) = .init(1),

        const Job = @This();

        fn run(j: *Job) void {
            switch (on) {
                .blocking, .checked => j.tasks.fibers.runBlocking(j, elsewhere),
                .task => j.call(),
                .stoppable => {
                    j.stop.enter(j.tasks.fibers);
                    defer j.stop.leave();
                    j.call();
                },
            }
            j.free();
        }

        fn elsewhere(j: *Job) void {
            defer Tasks.letGo();
            j.call();
        }

        fn call(j: *Job) void {
            const given: R = @call(.auto, work, j.args ++ (if (on == .checked) .{&j.resolver} else .{}) ++ .{rt.holding(&j.resolver)});
            // Nobody will take it
            if (j.resolver.cancelled()) drop(R, given);
            rt.resolve(j.resolver, given);
        }

        fn cancelled(j: *Job) void {
            j.stop.ask(j.tasks.fibers);
        }

        fn free(j: *Job) void {
            if (j.refs.fetchSub(1, .acq_rel) != 1) return;
            if (j.held) |t| t.unref();
            j.arena.deinit();
            gpa.destroy(j);
        }
    };
    const pair = rt.make(tasks.runtime, Skry.Promise(R)) catch return .none;
    pair.resolver.carry_on(tasks.queue());
    const j = gpa.create(Job) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    j.* = .{ .tasks = tasks, .resolver = pair.resolver, .held = held, .arena = .init(gpa), .args = undefined };
    if (held) |t| t.ref();
    j.args = copied(j.arena.allocator(), args) catch {
        pair.resolver.fail(.internal);
        j.free();
        return pair.promise;
    };
    if (on == .stoppable) {
        _ = j.refs.fetchAdd(1, .monotonic);
        j.resolver.on_cancel(.owned(j, Job.cancelled, Job.free));
    }
    if (!tasks.serve(j, Job.run)) {
        pair.resolver.fail(.gone);
        j.free();
    }
    return pair.promise;
}

/// Waits for a call from `start`, giving its own errors, or `Failed` if it was cancelled or couldn't run.
pub fn wait(tasks: *Tasks, comptime E: type, p: anytype) E!@typeInfo(rt.Awaited(@TypeOf(p), E)).error_union.payload {
    return rt.await(tasks.fibers.io(), p) catch |err| {
        // For whatever the task waits on next
        if (err == error.Canceled) tasks.recancel();
        if (!rt.isFailure(err)) return @errorCast(err);
        return switch (err) {
            error.Canceled => rt.explain(tasks.runtime, error.Failed, "cancelled", .{}),
            error.gone => rt.explain(tasks.runtime, error.Failed, "the plugin's unloading", .{}),
            else => rt.explain(tasks.runtime, error.Failed, "{t}", .{err}),
        };
    };
}

/// What `given` has, if it's an object or a blob.
pub fn drop(comptime R: type, given: R) void {
    if (!@hasDecl(R, "get")) return;
    const value = given.get() catch return;
    const V = @TypeOf(value);
    if (V == Skry.Blob) return value.owner.drop();
    if (@typeInfo(V) == .@"struct" and @hasDecl(V, "drop")) value.drop();
}

const tests = struct {
    const testing = std.testing;

    test "what waits for a call hears of its cancel, and its next wait does too" {
        const Harness = @import("Harness.zig");
        const sleepMs = @import("lib_os").thread.sleepMs;
        const W = wraith.Wraith;
        const Waiting = struct {
            tasks: *Tasks,
            began: atomic.Value(bool) = .init(false),
            go: atomic.Value(bool) = .init(false),
            result: W.FilesError.Error!void = {},
            told_again: bool = false,

            fn run(x: *@This()) void {
                x.result = wait(x.tasks, W.FilesError.Error, start(x.tasks, W.FilesError, null, .{x}, slow));
                x.told_again = x.tasks.checkCancel();
            }

            fn slow(x: *@This(), _: std.mem.Allocator) W.FilesError {
                x.began.store(true, .release);
                while (!x.go.load(.acquire)) sleepMs(1);
                return @fromBackingInt(0);
            }
        };
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var x: Waiting = .{ .tasks = &h.plugins[0].tasks };
        defer x.go.store(true, .release);
        const g = @as(W.Tasks, .from(x.tasks)).group();
        defer g.drop();
        try testing.expect(g.start(.init(&x, Waiting.run)));
        for (0..5000) |_| {
            if (x.began.load(.acquire)) break;
            sleepMs(1);
        } else return error.TestUnexpectedResult;
        g.cancel();
        try testing.expectError(error.Failed, x.result);
        try testing.expect(x.told_again);
    }
};

test {
    _ = tests;
}
