//! Lays out a hex row: address, bytes in groups of eight, then text.

const std = @import("std");

const Grid = @This();

/// How wide a character is.
char: f32,

/// Bytes in a row: 8, 16 or 32.
per: usize,

pub const pad = 10;
const digits = if (@sizeOf(usize) == 8) 12 else 8;

/// With as many in a row as `wide` has room for.
pub fn of(char: f32, wide: f32) Grid {
    var g: Grid = .{ .char = char, .per = 32 };
    while (g.per > 8 and g.width() > wide) g.per /= 2;
    return g;
}

pub fn width(g: Grid) f32 {
    return g.textX(g.per) + pad;
}

pub fn hexX(g: Grid, i: usize) f32 {
    return pad + g.char * @as(f32, @floatFromInt(digits + 2 + 3 * i + i / 8));
}

pub fn textX(g: Grid, i: usize) f32 {
    return g.hexX(g.per) + g.char * @as(f32, @floatFromInt(i));
}

pub fn onText(g: Grid, x: f32) bool {
    return x >= g.textX(0) - g.char / 2;
}

/// The one nearest to `x` from a row's left.
pub fn byteAt(g: Grid, x: f32) usize {
    if (g.onText(x)) return @min(@as(usize, @trunc(@max(x - g.textX(0), 0) / g.char)), g.per - 1);
    var i = g.per - 1;
    while (i > 0 and x < g.hexX(i) - g.char / 2) i -= 1;
    return i;
}

/// An address as rows start with it.
pub fn address(a: std.mem.Allocator, at: usize) []const u8 {
    return std.fmt.allocPrint(a, "{X:0>[1]}", .{ at, digits }) catch "";
}

pub fn writeAddress(w: *std.Io.Writer, at: usize) std.Io.Writer.Error!void {
    try w.print("{X:0>[1]}", .{ at, digits });
}

const tests = struct {
    test "each byte's found where it is, on either side" {
        const testing = std.testing;
        for ([_]f32{ 100, 600, 1200 }, [_]usize{ 8, 16, 32 }) |wide, per| {
            const g: Grid = .of(7, wide);
            try testing.expectEqual(per, g.per);
            for (0..per) |i| {
                try testing.expectEqual(i, g.byteAt(g.hexX(i) + 7));
                try testing.expect(!g.onText(g.hexX(i) + 7));
                try testing.expectEqual(i, g.byteAt(g.textX(i) + 3));
                try testing.expect(g.onText(g.textX(i) + 3));
            }
            try testing.expectEqual(0, g.byteAt(-50));
            try testing.expectEqual(per - 1, g.byteAt(5000));
        }
    }
};

test {
    _ = tests;
}
