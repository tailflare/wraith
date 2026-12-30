//! Hooks on one method at several addresses, like a COM method, sharing a callback. State is static, one set per callback.

const std = @import("std");
const os = @import("lib_os");
const Hook = @import("Hook.zig");

/// Addresses one callback can be on.
pub const max = 16;

/// How often to try hooking one, as something else may be writing there.
const tries = 3;

/// `callback` is `fn (ctx: *C, original: *const F, args of F...)`, and gets `F`'s calls.
pub fn Method(comptime callback: anytype) type {
    const info = @typeInfo(@TypeOf(callback)).@"fn";
    const Context = info.param_types[0].?;
    const Original = info.param_types[1].?;
    const F = @typeInfo(Original).pointer.child;
    return Detours(Context, F, struct {
        fn call(ctx: Context, original: Original, args: ArgsTuple(F)) Returned(F) {
            return @call(.auto, callback, .{ ctx, original } ++ args);
        }
    }.call, max, "");
}

/// As `Method`, for only hearing of `F`'s calls. `heard` is `fn (ctx: Context, args: anytype, result: anytype) void`, after each.
/// `name` keeps ones apart that are otherwise the same.
pub fn Heard(comptime name: []const u8, comptime Context: type, comptime F: type, comptime heard: anytype) type {
    return Detours(Context, F, struct {
        fn call(ctx: Context, original: *const F, args: ArgsTuple(F)) Returned(F) {
            const result = @call(.auto, original, args);
            heard(ctx, args, result);
            return result;
        }
    }.call, max_heard, name);
}

/// As `Heard`, for what decides if and how `F` runs. `call` is `fn (ctx: Context, original: anytype, args: anytype)`, giving what `F` does.
pub fn Around(comptime name: []const u8, comptime Context: type, comptime F: type, comptime call: anytype) type {
    return Detours(Context, F, struct {
        fn run(ctx: Context, original: *const F, args: ArgsTuple(F)) Returned(F) {
            return call(ctx, original, args);
        }
    }.run, max_heard, name);
}

const ArgsTuple = std.meta.ArgsTuple;

/// Fewer, as there are many of these.
const max_heard = 8;

fn Returned(comptime F: type) type {
    return @typeInfo(F).@"fn".return_type.?;
}

fn Detours(comptime Context: type, comptime F: type, comptime call: fn (Context, *const F, ArgsTuple(F)) Returned(F), comptime most: usize, comptime name: []const u8) type {
    const Original = *const F;
    const of = @typeInfo(F).@"fn";
    const P = of.param_types;
    const R = of.return_type.?;
    const cc = of.attrs.@"callconv";

    return struct {
        pub const Fn = Original;

        /// Used, or two alike would be one type and share what follows.
        pub const called = name;

        var ctx: Context = undefined;
        var hooks: [most]*Hook = undefined;
        var addresses: [most]usize = undefined;
        var originals: [most]usize = undefined;
        var len: usize = 0;

        /// Hooks `address`, passing `context` to its calls. Does nothing if already hooked or full. One thread at a time.
        pub fn add(context: Context, address: usize, options: Hook.Options) !bool {
            if (covers(address) or len == most) return false;
            std.debug.assert(len == 0 or ctx == context);
            ctx = context;
            var o = options;
            o.original = &originals[len];
            var tried: u8 = 1;
            const detour = @intFromPtr(detours[len]);
            hooks[len] = while (true) : (tried += 1) {
                break Hook.createFn(address, detour, o) catch |err| {
                    if (err != error.TargetModified or tried == tries) return err;
                    os.thread.sleepMs(5);
                    continue;
                };
            };
            addresses[len] = address;
            len += 1;
            return true;
        }

        pub fn covers(address: usize) bool {
            return std.mem.indexOfScalar(usize, addresses[0..len], address) != null;
        }

        /// Where it's hooked.
        pub fn hooked() []const usize {
            return addresses[0..len];
        }

        pub fn count() usize {
            return len;
        }

        /// Takes them out, waiting for their calls. False if one never finished, so `ctx` has to stay.
        pub fn remove() bool {
            var clear = true;
            for (hooks[0..len]) |h| {
                if (!h.destroy()) clear = false;
            }
            len = 0;
            return clear;
        }

        const detours = blk: {
            var all: [most]Original = undefined;
            for (&all, 0..) |*d, i| d.* = detourOf(i);
            break :blk all;
        };

        fn detourOf(comptime i: usize) Original {
            return switch (P.len) {
                0 => &struct {
                    fn f() callconv(cc) R {
                        return call(ctx, next(i), .{});
                    }
                }.f,
                1 => &struct {
                    fn f(a: P[0].?) callconv(cc) R {
                        return call(ctx, next(i), .{a});
                    }
                }.f,
                2 => &struct {
                    fn f(a: P[0].?, b: P[1].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b });
                    }
                }.f,
                3 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c });
                    }
                }.f,
                4 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d });
                    }
                }.f,
                5 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e });
                    }
                }.f,
                6 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e, g });
                    }
                }.f,
                7 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?, h: P[6].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e, g, h });
                    }
                }.f,
                8 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?, h: P[6].?, j: P[7].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e, g, h, j });
                    }
                }.f,
                9 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?, h: P[6].?, j: P[7].?, k: P[8].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e, g, h, j, k });
                    }
                }.f,
                10 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?, h: P[6].?, j: P[7].?, k: P[8].?, m: P[9].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e, g, h, j, k, m });
                    }
                }.f,
                11 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?, h: P[6].?, j: P[7].?, k: P[8].?, m: P[9].?, n: P[10].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e, g, h, j, k, m, n });
                    }
                }.f,
                12 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?, h: P[6].?, j: P[7].?, k: P[8].?, m: P[9].?, n: P[10].?, o: P[11].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e, g, h, j, k, m, n, o });
                    }
                }.f,
                15 => &struct {
                    fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?, h: P[6].?, j: P[7].?, k: P[8].?, m: P[9].?, n: P[10].?, o: P[11].?, p: P[12].?, q: P[13].?, s: P[14].?) callconv(cc) R {
                        return call(ctx, next(i), .{ a, b, c, d, e, g, h, j, k, m, n, o, p, q, s });
                    }
                }.f,
                else => @compileError("add a case for that many parameters"),
            };
        }

        fn next(comptime i: usize) Original {
            return @ptrFromInt(originals[i]);
        }
    };
}

const tests = struct {
    const testing = std.testing;

    const Sum = fn (a: u32, b: u32) callconv(.c) u32;

    // `noinline`, or optimized builds skip the hook
    noinline fn sum(a: u32, b: u32) callconv(.c) u32 {
        return @as(*const volatile u32, &a).* +% @as(*const volatile u32, &b).*;
    }

    noinline fn product(a: u32, b: u32) callconv(.c) u32 {
        return @as(*const volatile u32, &a).* *% @as(*const volatile u32, &b).*;
    }

    const Counter = struct {
        calls: u32 = 0,

        fn called(c: *Counter, original: *const Sum, a: u32, b: u32) u32 {
            c.calls += 1;
            return original(a, b) + 100;
        }
    };

    const Listener = struct {
        last: u32 = 0,

        fn heard(l: *Listener, args: anytype, result: u32) void {
            l.last = args[0] * 1000 + result;
        }
    };

    test "one that only hears of calls leaves them as they are" {
        const M = Heard("sum", *Listener, Sum, Listener.heard);
        const f: *const volatile Sum = &sum;
        var l: Listener = .{};
        try testing.expect(try M.add(&l, @intFromPtr(&sum), .{}));
        try testing.expectEqual(7, f(3, 4));
        try testing.expectEqual(3007, l.last);
        try testing.expect(M.remove());
        try testing.expectEqual(9, f(4, 5));
        try testing.expectEqual(3007, l.last);
        try testing.expect(@import("registry.zig").deinit());
    }

    test "one callback on several addresses, each with its own original" {
        const M = Method(Counter.called);
        const fns: [2]*const volatile Sum = .{ &sum, &product };
        var c: Counter = .{};
        try testing.expect(try M.add(&c, @intFromPtr(&sum), .{}));
        try testing.expect(try M.add(&c, @intFromPtr(&product), .{}));
        try testing.expect(!try M.add(&c, @intFromPtr(&sum), .{}));
        try testing.expectEqual(2, M.count());
        try testing.expectEqual(107, fns[0](3, 4));
        try testing.expectEqual(112, fns[1](3, 4));
        try testing.expectEqual(2, c.calls);
        try testing.expect(M.remove());
        try testing.expectEqual(7, fns[0](3, 4));
        try testing.expectEqual(2, c.calls);
        try testing.expect(@import("registry.zig").deinit());
    }
};

test {
    _ = tests;
}
