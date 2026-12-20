//! Objects plugins offer to everyone, each with a `Gate`, so one can't unload during a call.

const std = @import("std");
const os = @import("lib_os");
const Fibers = @import("host_fibers").Fibers;
const skry_rt = @import("skry_rt");
const Problem = @import("game/Names.zig").Problem;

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
