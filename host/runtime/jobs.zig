//! Runs slow calls as plugin tasks on threads that may block, with a promise for the result.

const std = @import("std");
const copied = @import("lib_memory").copied;
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Tasks = @import("Tasks.zig");
const Thing = @import("Things.zig").Thing;
const Skry = wraith.Skry;

const gpa = usage.heap.named("jobs");

/// Runs `work` with copies of `args` and an allocator for its result. `held` stays alive until it's done.
pub fn start(tasks: *Tasks, comptime R: type, held: ?*Thing, args: anytype, comptime work: anytype) Skry.Promise(R) {
    const Job = struct {
        tasks: *Tasks,
        resolver: rt.Resolver,
        held: ?*Thing,
        arena: std.heap.ArenaAllocator,
        args: @TypeOf(args),

        const Job = @This();

        fn run(j: *Job) void {
            j.tasks.fibers.runBlocking(j, blocking);
            j.free();
        }

        fn blocking(j: *Job) void {
            defer Tasks.letGo();
            const given: R = @call(.auto, work, j.args ++ .{rt.holding(&j.resolver)});
            // Not in use any more
            if (j.resolver.cancelled()) drop(R, given);
            rt.resolve(j.resolver, given);
        }

        fn free(j: *Job) void {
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
    if (!tasks.serve(j, Job.run)) {
        pair.resolver.fail(.gone);
        j.free();
    }
    return pair.promise;
}

/// What `given` has, if it's an object or a blob.
pub fn drop(comptime R: type, given: R) void {
    if (!@hasDecl(R, "get")) return;
    const value = given.get() catch return;
    const V = @TypeOf(value);
    if (V == Skry.Blob) return if (value.owner.table != null) value.owner.drop();
    if (@typeInfo(V) == .@"struct" and @hasDecl(V, "drop")) value.drop();
}
