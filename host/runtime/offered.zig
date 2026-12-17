//! Objects plugins offer to everyone. Calls are counted, so one can't unload during a call.

const std = @import("std");
const os = @import("lib_os");
const Fibers = @import("host_fibers").Fibers;
const skry_rt = @import("skry_rt");
const Problem = @import("game/Names.zig").Problem;

/// Counts running calls, for something that's freed when there are none.
pub const Calls = struct {
    /// A futex for `wait`.
    count: os.atomic.Value(u32) = .init(0),

    /// Under the lock that says it's still there.
    pub fn enter(x: *Calls) void {
        _ = x.count.fetchAdd(1, .acquire);
    }

    pub fn leave(x: *Calls, fibers: *Fibers) void {
        // It can go once this is 0, and the wake only uses its address
        const word = &x.count.raw;
        if (x.count.fetchSub(1, .acq_rel) == 1) fibers.futexWake(word, std.math.maxInt(u32));
    }

    /// Call once no more can enter.
    pub fn wait(x: *Calls, fibers: *Fibers) void {
        while (true) {
            const n = x.count.load(.acquire);
            if (n == 0) return;
            fibers.futexWait(&x.count.raw, n, false, null) catch unreachable;
        }
    }
};

/// The result of `T`'s `method`, without its error, an `E`.
pub fn Answer(comptime T: type, comptime E: type, comptime method: []const u8) type {
    const R = @typeInfo(@TypeOf(@field(T, method))).@"fn".return_type.?;
    return if (R == E) void else @FieldType(R, "value");
}

/// Calls `method` on `object`, on this thread's own stack. The result lasts until its next call. On errors, `why` has the reason.
pub fn ask(comptime E: type, fibers: *Fibers, object: anytype, comptime method: []const u8, args: anytype, why: *Problem) E.Error!Answer(@TypeOf(object), E, method) {
    const T = @TypeOf(object);
    const C = struct {
        object: T,
        args: @TypeOf(args),
        why: *Problem,
        result: E.Error!Answer(T, E, method) = error.Failed,

        fn run(c: *@This()) void {
            const given = @call(.auto, @field(T, method), .{c.object} ++ c.args);
            c.result = if (@TypeOf(given) == E) given.check() else given.get();
            // It's told this thread, not the task
            if (c.result) |_| {} else |err| c.why.set(skry_rt.explain.explanation(@errorName(err)));
        }
    };
    var c: C = .{ .object = object, .args = args, .why = why };
    fibers.runOffFiber(&c, C.run);
    return c.result;
}
