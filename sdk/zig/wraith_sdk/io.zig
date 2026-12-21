//! `Wraith.Tasks` as a `std.Io`, so `std.Io.Mutex` and the rest suspend a task instead of blocking its thread.
//! `async` and `concurrent` are tasks. Files, processes and the net run in `Tasks.blocking`.
//!
//!     p.io = .{ .tasks = api.tasks(), .heap = api.heap() };
//!     p.lock.lockUncancelable(p.io.io());

const std = @import("std");
const W = @import("wraith").Wraith;

const VTable = std.Io.VTable;
const Alignment = std.mem.Alignment;
const AnyFuture = std.Io.AnyFuture;

/// Don't move it while its `std.Io` is in use. Its public functions are what it does instead of Zig's own.
pub const Io = struct {
    tasks: W.Tasks,

    /// Holds what tasks are given.
    heap: W.Heap,

    pub fn io(x: *Io) std.Io {
        return .{ .userdata = x, .vtable = &vtable };
    }

    fn of(userdata: ?*anyopaque) W.Tasks {
        return @as(*Io, @ptrCast(@alignCast(userdata))).tasks;
    }

    pub fn checkCancel(userdata: ?*anyopaque) std.Io.Cancelable!void {
        if (of(userdata).checkCancel()) return error.Canceled;
    }

    pub fn recancel(userdata: ?*anyopaque) void {
        of(userdata).recancel();
    }

    pub fn swapCancelProtection(userdata: ?*anyopaque, to: std.Io.CancelProtection) std.Io.CancelProtection {
        return if (of(userdata).protect(to == .blocked)) .blocked else .unblocked;
    }

    pub fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        if (!of(userdata).futexWait(@constCast(ptr), expected, nanos(timeout), true)) return error.Canceled;
    }

    pub fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        _ = of(userdata).futexWait(@constCast(ptr), expected, -1, false);
    }

    pub fn futexWake(userdata: ?*anyopaque, ptr: *const u32, most: u32) void {
        of(userdata).futexWake(@constCast(ptr), most);
    }

    pub fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        if (!of(userdata).sleep(nanos(timeout))) return error.Canceled;
    }

    pub fn concurrent(userdata: ?*anyopaque, result_len: usize, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque, *anyopaque) void) std.Io.ConcurrentError!*AnyFuture {
        const x: *Io = @ptrCast(@alignCast(userdata));
        const group = x.tasks.group();
        if (group.table == null) return error.ConcurrencyUnavailable;
        const f = Task.make(x.heap, context, context_alignment, result_len, result_alignment) orelse {
            group.drop();
            return error.ConcurrencyUnavailable;
        };
        f.group = group;
        f.start = .{ .future = start };
        if (!group.start(.init(f, Task.run))) {
            f.end();
            return error.ConcurrencyUnavailable;
        }
        return @ptrCast(f);
    }

    /// Runs it here if it can't be a task.
    pub fn async(userdata: ?*anyopaque, result: []u8, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque, *anyopaque) void) ?*AnyFuture {
        return concurrent(userdata, result.len, result_alignment, context, context_alignment, start) catch {
            start(context.ptr, result.ptr);
            return null;
        };
    }

    /// Not cancelled by this task's cancel, as Zig's isn't.
    pub fn await(userdata: ?*anyopaque, any: *AnyFuture, result: []u8, _: Alignment) void {
        const f: *Task = @ptrCast(@alignCast(any));
        const tasks = of(userdata);
        const was = tasks.protect(true);
        _ = f.group.wait();
        _ = tasks.protect(was);
        f.finish(result);
    }

    pub fn cancel(_: ?*anyopaque, any: *AnyFuture, result: []u8, _: Alignment) void {
        const f: *Task = @ptrCast(@alignCast(any));
        f.group.cancel();
        f.finish(result);
    }

    pub fn groupConcurrent(userdata: ?*anyopaque, g: *std.Io.Group, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque) void) std.Io.ConcurrentError!void {
        const x: *Io = @ptrCast(@alignCast(userdata));
        const group = x.groupOf(g) orelse return error.ConcurrencyUnavailable;
        const t = Task.make(x.heap, context, context_alignment, 0, .@"1") orelse return error.ConcurrencyUnavailable;
        t.start = .{ .member = start };
        if (!group.start(.init(t, Task.runMember))) {
            t.free();
            return error.ConcurrencyUnavailable;
        }
    }

    /// Runs it here if it can't be a task.
    pub fn groupAsync(userdata: ?*anyopaque, g: *std.Io.Group, context: []const u8, context_alignment: Alignment, start: *const fn (*const anyopaque) void) void {
        groupConcurrent(userdata, g, context, context_alignment, start) catch start(context.ptr);
    }

    pub fn groupAwait(_: ?*anyopaque, g: *std.Io.Group, token: *anyopaque) std.Io.Cancelable!void {
        const m: *Members = @ptrCast(@alignCast(token));
        const done = m.group.wait();
        m.end(g);
        if (!done) return error.Canceled;
    }

    pub fn groupCancel(_: ?*anyopaque, g: *std.Io.Group, token: *anyopaque) void {
        const m: *Members = @ptrCast(@alignCast(token));
        m.group.cancel();
        m.end(g);
    }

    /// The `TaskGroup` behind `g`, made by whichever task spawns first.
    fn groupOf(x: *Io, g: *std.Io.Group) ?W.TaskGroup {
        if (@atomicLoad(?*anyopaque, &g.token.raw, .acquire)) |token| return @as(*Members, @ptrCast(@alignCast(token))).group;
        const group = x.tasks.group();
        if (group.table == null) return null;
        const m: *Members = @ptrCast(@alignCast(x.heap.alloc(@sizeOf(Members), @alignOf(Members), @returnAddress()) orelse {
            group.drop();
            return null;
        }));
        m.* = .{ .heap = x.heap, .group = group };
        const other = @cmpxchgStrong(?*anyopaque, &g.token.raw, null, m, .acq_rel, .acquire) orelse return group;
        m.end(null);
        return @as(*Members, @ptrCast(@alignCast(other.?))).group;
    }

    /// Negative for none.
    fn nanos(timeout: std.Io.Timeout) i64 {
        const d = timeout.toDurationFromNow(zig) orelse return -1;
        return @intCast(std.math.clamp(d.raw.nanoseconds, 0, std.math.maxInt(i64)));
    }
};

/// A spawned function, with its context and result after it in the same memory.
const Task = struct {
    heap: W.Heap,
    size: usize,
    alignment: Alignment,
    context_at: usize,
    result_at: usize,
    result_len: usize,

    /// A future's, which `end` drops.
    group: W.TaskGroup = .none,
    start: union {
        future: *const fn (*const anyopaque, *anyopaque) void,
        member: *const fn (*const anyopaque) void,
    } = undefined,

    fn make(heap: W.Heap, context: []const u8, context_alignment: Alignment, result_len: usize, result_alignment: Alignment) ?*Task {
        const context_at = context_alignment.forward(@sizeOf(Task));
        const result_at = result_alignment.forward(context_at + context.len);
        const alignment = Alignment.of(Task).max(context_alignment).max(result_alignment);
        const size = result_at + result_len;
        const memory: [*]u8 = @ptrCast(heap.alloc(size, alignment.toByteUnits(), @returnAddress()) orelse return null);
        const t: *Task = @ptrCast(@alignCast(memory));
        t.* = .{ .heap = heap, .size = size, .alignment = alignment, .context_at = context_at, .result_at = result_at, .result_len = result_len };
        @memcpy(memory[context_at..][0..context.len], context);
        return t;
    }

    fn bytes(t: *Task) [*]u8 {
        return @ptrCast(t);
    }

    fn run(t: *Task) void {
        t.start.future(t.bytes() + t.context_at, t.bytes() + t.result_at);
    }

    /// A group's member frees itself, as Zig's do.
    fn runMember(t: *Task) void {
        t.start.member(t.bytes() + t.context_at);
        t.free();
    }

    /// Gives the result once it's done, and ends it.
    fn finish(t: *Task, result: []u8) void {
        @memcpy(result, (t.bytes() + t.result_at)[0..t.result_len]);
        t.end();
    }

    fn end(t: *Task) void {
        t.group.drop();
        t.free();
    }

    fn free(t: *Task) void {
        t.heap.free(t, t.size, t.alignment.toByteUnits(), @returnAddress());
    }
};

/// A `std.Io.Group`'s tasks.
const Members = struct {
    heap: W.Heap,
    group: W.TaskGroup,

    /// Clears `g`'s token if given.
    fn end(m: *Members, g: ?*std.Io.Group) void {
        if (g) |group| @atomicStore(?*anyopaque, &group.token.raw, null, .release);
        m.group.drop();
        m.heap.free(m, @sizeOf(Members), @alignOf(Members), @returnAddress());
    }
};

/// What isn't Wraith's.
const zig = std.Io.Threaded.global_single_threaded.io();

const vtable: VTable = blk: {
    var v: VTable = undefined;
    for (@typeInfo(VTable).@"struct".field_names) |name| @field(v, name) = if (@hasDecl(Io, name)) &@field(Io, name) else &Forward(name).call;
    break :blk v;
};

comptime {
    if (vtable.futexWait != &Io.futexWait or vtable.futexWaitUncancelable != &Io.futexWaitUncancelable) @compileError("Wraith's Io forwards its own waits");
}

/// Zig's own, in `Tasks.blocking` unless it's direct.
fn Forward(comptime name: []const u8) type {
    const F = @typeInfo(@typeInfo(@FieldType(VTable, name)).pointer.child).@"fn";
    const R = F.return_type.?;
    const P = struct {
        fn at(comptime i: usize) type {
            return F.param_types[i].?;
        }
    };
    const inner = @field(zig.vtable, name);
    const run = struct {
        fn run(u: ?*anyopaque, args: anytype) R {
            const all = .{zig.userdata} ++ args;
            if (comptime isDirect(name)) return @call(.auto, inner, all);
            const Call = struct {
                args: @TypeOf(all),
                result: R = undefined,

                fn go(c: *@This()) void {
                    c.result = @call(.auto, inner, c.args);
                }
            };
            var c: Call = .{ .args = all };
            Io.of(u).blocking(.init(&c, Call.go));
            return c.result;
        }
    }.run;
    return switch (F.param_types.len) {
        1 => struct {
            fn call(u: ?*anyopaque) R {
                return run(u, .{});
            }
        },
        2 => struct {
            fn call(u: ?*anyopaque, a: P.at(1)) R {
                return run(u, .{a});
            }
        },
        3 => struct {
            fn call(u: ?*anyopaque, a: P.at(1), b: P.at(2)) R {
                return run(u, .{ a, b });
            }
        },
        4 => struct {
            fn call(u: ?*anyopaque, a: P.at(1), b: P.at(2), c: P.at(3)) R {
                return run(u, .{ a, b, c });
            }
        },
        5 => struct {
            fn call(u: ?*anyopaque, a: P.at(1), b: P.at(2), c: P.at(3), d: P.at(4)) R {
                return run(u, .{ a, b, c, d });
            }
        },
        6 => struct {
            fn call(u: ?*anyopaque, a: P.at(1), b: P.at(2), c: P.at(3), d: P.at(4), e: P.at(5)) R {
                return run(u, .{ a, b, c, d, e });
            }
        },
        7 => struct {
            fn call(u: ?*anyopaque, a: P.at(1), b: P.at(2), c: P.at(3), d: P.at(4), e: P.at(5), g: P.at(6)) R {
                return run(u, .{ a, b, c, d, e, g });
            }
        },
        8 => struct {
            fn call(u: ?*anyopaque, a: P.at(1), b: P.at(2), c: P.at(3), d: P.at(4), e: P.at(5), g: P.at(6), h: P.at(7)) R {
                return run(u, .{ a, b, c, d, e, g, h });
            }
        },
        else => @compileError("std.Io." ++ name ++ " takes more than Wraith's Io forwards"),
    };
}

/// Quick, so not in `Tasks.blocking`.
fn isDirect(comptime name: []const u8) bool {
    const direct = [_][]const u8{ "crashHandler", "batchCancel", "now", "clockResolution", "random", "randomSecure", "lockStderr", "tryLockStderr", "unlockStderr", "processReplace" };
    for (direct) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}
