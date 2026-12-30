//! The ways to look for values of each kind.

const std = @import("std");
const kinds = @import("../../kinds.zig");
const isNumber = kinds.isNumber;
const hasOrder = kinds.hasOrder;
const W = @import("wraith").Wraith;

pub const Way = struct {
    is: W.SearchCompare,
    label: []const u8,

    /// How many values it's given.
    given: u2 = 0,

    /// It compares with the last value, so it can't be first.
    before: bool = false,
};

pub const all = [_]Way{
    .{ .is = .equal, .label = "equal to", .given = 1 },
    .{ .is = .notEqual, .label = "not", .given = 1 },
    .{ .is = .bigger, .label = "over", .given = 1 },
    .{ .is = .smaller, .label = "under", .given = 1 },
    .{ .is = .between, .label = "in range", .given = 2 },
    .{ .is = .unknown, .label = "unknown" },
    .{ .is = .changed, .label = "changed", .before = true },
    .{ .is = .unchanged, .label = "unchanged", .before = true },
    .{ .is = .increased, .label = "went up", .before = true },
    .{ .is = .decreased, .label = "went down", .before = true },
    .{ .is = .increasedBy, .label = "up by", .given = 1, .before = true },
    .{ .is = .decreasedBy, .label = "down by", .given = 1, .before = true },
};

pub fn wayOf(is: W.SearchCompare) *const Way {
    return for (&all) |*x| {
        if (x.is == is) break x;
    } else &all[0];
}

/// Whether values of `kind` can be looked for by it, first or once some are found.
pub fn fits(is: W.SearchCompare, kind: W.ValueKind, begun: bool) bool {
    const way = wayOf(is);
    if (if (begun) is == .unknown else way.before) return false;
    return isNumber(kind) or switch (is) {
        .equal, .changed, .unchanged => true,
        .notEqual => begun,
        else => false,
    };
}

/// Which of two values is bigger, each as its first 8 bytes.
pub fn order(o: *const W.SearchOptions, x: u64, y: u64) std.math.Order {
    const big = o.bigEndian and hasOrder(o.kind);
    const a = if (big) turned(o.kind, x) else x;
    const b = if (big) turned(o.kind, y) else y;
    return switch (o.kind) {
        .text, .utf16, .bytes => std.mem.order(u8, std.mem.asBytes(&a), std.mem.asBytes(&b)),
        .f32 => of(f32, a, b),
        .f64 => of(f64, a, b),
        .i8 => of(i8, a, b),
        .i16 => of(i16, a, b),
        .i32 => of(i32, a, b),
        .i64 => of(i64, a, b),
        else => std.math.order(a, b),
    };
}

fn turned(kind: W.ValueKind, x: u64) u64 {
    return @byteSwap(x) >> @intCast(64 - 8 * kinds.sizeOf(&.{ .kind = kind }));
}

fn of(comptime T: type, a: u64, b: u64) std.math.Order {
    const Bits = @Int(.unsigned, @bitSizeOf(T));
    const x: T = @bitCast(@as(Bits, @truncate(a)));
    const y: T = @bitCast(@as(Bits, @truncate(b)));
    if (@typeInfo(T) == .float) {
        // Any that aren't numbers go last
        if (x != x or y != y) return std.math.order(@intFromBool(x != x), @intFromBool(y != y));
    }
    return std.math.order(x, y);
}

const tests = struct {
    test fits {
        try std.testing.expect(fits(.unknown, .i32, false) and !fits(.unknown, .i32, true));
        try std.testing.expect(!fits(.changed, .i32, false) and fits(.changed, .text, true));
        try std.testing.expect(!fits(.unknown, .text, false) and !fits(.bigger, .bytes, true));
    }

    test order {
        try std.testing.expectEqual(.lt, order(&.{ .kind = .i8 }, 0xFF, 1));
        try std.testing.expectEqual(.gt, order(&.{ .kind = .u8 }, 0xFF, 1));
        try std.testing.expectEqual(.lt, order(&.{ .kind = .f32 }, @as(u32, @bitCast(@as(f32, -2))), @as(u32, @bitCast(@as(f32, 1)))));
        try std.testing.expectEqual(.gt, order(&.{ .kind = .f32 }, 0x7FC00000, 0));
        try std.testing.expectEqual(.lt, order(&.{ .kind = .u16, .bigEndian = true }, 0xFF00, 0x0001));
        try std.testing.expectEqual(.gt, order(&.{ .kind = .u16 }, 0xFF00, 0x0001));
    }
};

test {
    _ = tests;
}
