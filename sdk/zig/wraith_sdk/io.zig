//! `Wraith.Tasks` as a `std.Io`, so `std.Io.Mutex` and the rest suspend a task instead of blocking its thread.
//! Files, processes and the net run in `Tasks.blocking`.
//!
//!     p.io = .{ .tasks = api.tasks() };
//!     p.lock.lockUncancelable(p.io.io());

const std = @import("std");
const W = @import("wraith").Wraith;

const VTable = std.Io.VTable;

/// Don't move it while its `std.Io` is in use. Its public functions are what it does instead of Zig's own.
pub const Io = struct {
    tasks: W.Tasks,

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

    /// Negative for none.
    fn nanos(timeout: std.Io.Timeout) i64 {
        const d = timeout.toDurationFromNow(zig) orelse return -1;
        return @intCast(std.math.clamp(d.raw.nanoseconds, 0, std.math.maxInt(i64)));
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

/// Quick, or Zig's own tasks.
fn isDirect(comptime name: []const u8) bool {
    const direct = [_][]const u8{ "crashHandler", "async", "concurrent", "await", "cancel", "groupAsync", "groupConcurrent", "groupAwait", "groupCancel", "batchCancel", "now", "clockResolution", "random", "randomSecure", "lockStderr", "tryLockStderr", "unlockStderr", "processReplace" };
    for (direct) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}
