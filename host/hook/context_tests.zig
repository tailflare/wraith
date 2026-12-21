//! Tests detours that take a context first.

const std = @import("std");
const builtin = @import("builtin");
const Hook = @import("Hook.zig");
const tests = @import("tests.zig");
const context = @import("context.zig");
const testing = std.testing;

const x86 = builtin.cpu.arch == .x86;
const std_cc: std.builtin.CallingConvention = if (x86) .{ .x86_stdcall = .{} } else .c;
const this_cc: std.builtin.CallingConvention = if (x86) .{ .x86_thiscall = .{} } else .c;
const fast_cc: std.builtin.CallingConvention = if (x86) .{ .x86_fastcall = .{} } else .c;

const int4: context.Value = .{ .kind = .int, .size = 4 };
const int8: context.Value = .{ .kind = .int, .size = 8 };
const float4: context.Value = .{ .kind = .float, .size = 4 };
const float8: context.Value = .{ .kind = .float, .size = 8 };

inline fn opaqueOf(v: anytype) @TypeOf(v) {
    var x = v;
    asm volatile (""
        : [x] "+r" (x),
    );
    return x;
}

// Six, so some are on the stack on x64 too
noinline fn mixed(a: u32, b: f64, c: u64, d: f32, e: u32, f: f64) callconv(.c) f64 {
    return @as(f64, @floatFromInt(opaqueOf(a))) + b * 10 + @as(f64, @floatFromInt(c)) * 100 + d * 1000 + @as(f64, @floatFromInt(e)) * 10000 + f * 100000;
}

const Big = extern struct { a: u64, b: u64, c: u64 };

noinline fn big(a: u32, b: u32) callconv(.c) Big {
    return .{ .a = opaqueOf(a), .b = b, .c = @as(u64, a) + b };
}

noinline fn standard(a: u32, b: u64, c: u32) callconv(std_cc) u32 {
    return opaqueOf(a) + @as(u32, @truncate(b)) * 10 + c * 100;
}

const Thing = struct { base: u32 };

noinline fn method(this: *const Thing, a: u32, b: f64) callconv(this_cc) u32 {
    return opaqueOf(this.base) + a * 10 + @as(u32, @intFromFloat(b)) * 100;
}

noinline fn fast(a: u32, b: f64, c: u32, d: u32) callconv(fast_cc) u32 {
    return opaqueOf(a) + @as(u32, @intFromFloat(b)) * 10 + c * 100 + d * 1000;
}

/// Adds its own to what the original gives.
const Seen = struct {
    add: u32,
    var original: usize = 0;

    fn of(comptime F: type) *const F {
        return @ptrFromInt(original);
    }

    fn mixed_(s: *Seen, a: u32, b: f64, c: u64, d: f32, e: u32, f: f64) callconv(.c) f64 {
        return @as(f64, @floatFromInt(s.add)) + of(@TypeOf(mixed))(a, b, c, d, e, f);
    }

    fn big_(s: *Seen, a: u32, b: u32) callconv(.c) Big {
        var r = of(@TypeOf(big))(a, b);
        r.c += s.add;
        return r;
    }

    fn standard_(s: *Seen, a: u32, b: u64, c: u32) callconv(std_cc) u32 {
        return s.add + of(@TypeOf(standard))(a, b, c);
    }

    fn method_(s: *Seen, this: *const Thing, a: u32, b: f64) callconv(this_cc) u32 {
        return s.add + of(@TypeOf(method))(this, a, b);
    }

    fn fast_(s: *Seen, a: u32, b: f64, c: u32, d: u32) callconv(fast_cc) u32 {
        return s.add + of(@TypeOf(fast))(a, b, c, d);
    }
};

fn hooked(target: anytype, detour: anytype, seen: *Seen, shape: context.Shape) !*Hook {
    return Hook.createFn(@intFromPtr(target), @intFromPtr(detour), .{ .original = &Seen.original, .context = try .init(@intFromPtr(seen), shape), .direct = true });
}

/// Through a pointer, so calls aren't folded.
fn call(comptime f: anytype, args: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const at: *const volatile *const @TypeOf(f) = &struct {
        var p: *const @TypeOf(f) = &f;
    }.p;
    return @call(.auto, at.*, args);
}

test "a detour with a context gets it first, then each argument where it belongs" {
    defer tests.finish();
    var seen: Seen = .{ .add = 7 };
    const args = .{ 1, 2.0, 3, 4.0, 5, 6.0 };
    const plain = call(mixed, args);
    const h = try hooked(&mixed, &Seen.mixed_, &seen, .{ .params = &.{ int4, float8, int8, float4, int4, float8 }, .result = float8 });
    try testing.expectEqual(plain + 7, call(mixed, args));
    tests.gone(h);
    try testing.expectEqual(plain, call(mixed, args));
}

test "a context goes after a hidden result's pointer" {
    defer tests.finish();
    var seen: Seen = .{ .add = 7 };
    const h = try hooked(&big, &Seen.big_, &seen, .{ .params = &.{ int4, int4 }, .result = .{ .kind = .aggregate, .size = @sizeOf(Big) } });
    defer tests.gone(h);
    const r = call(big, .{ 3, 4 });
    try testing.expect(r.a == 3 and r.b == 4 and r.c == 14);
}

test "a context in stdcall, thiscall and fastcall, with what each takes off the stack" {
    if (!x86) return error.SkipZigTest;
    defer tests.finish();
    var seen: Seen = .{ .add = 7 };
    {
        const h = try hooked(&standard, &Seen.standard_, &seen, .{ .convention = .stdcall, .params = &.{ int4, int8, int4 }, .result = int4 });
        defer tests.gone(h);
        try testing.expectEqual(1 + 20 + 300 + 7, call(standard, .{ 1, 2, 3 }));
    }
    {
        const thing: Thing = .{ .base = 1 };
        const h = try hooked(&method, &Seen.method_, &seen, .{ .convention = .thiscall, .params = &.{ int4, int4, float8 }, .result = int4 });
        defer tests.gone(h);
        try testing.expectEqual(1 + 20 + 300 + 7, call(method, .{ &thing, 2, 3.0 }));
    }
    {
        const h = try hooked(&fast, &Seen.fast_, &seen, .{ .convention = .fastcall, .params = &.{ int4, float8, int4, int4 }, .result = int4 });
        defer tests.gone(h);
        try testing.expectEqual(1 + 20 + 300 + 4000 + 7, call(fast, .{ 1, 2.0, 3, 4 }));
    }
}

test "a hook made off passes calls through until it's enabled" {
    defer tests.finish();
    var seen: Seen = .{ .add = 7 };
    const h = try Hook.createFn(@intFromPtr(&big), @intFromPtr(&Seen.big_), .{ .original = &Seen.original, .context = try .init(@intFromPtr(&seen), .{ .params = &.{ int4, int4 }, .result = .{ .kind = .aggregate, .size = @sizeOf(Big) } }), .enabled = false });
    defer tests.gone(h);
    try testing.expectEqual(7, call(big, .{ 3, 4 }).c);
    h.setEnabled(true);
    try testing.expectEqual(14, call(big, .{ 3, 4 }).c);
}
