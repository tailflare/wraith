//! Finds the bytes of a struct that have no field, and what they could be.

const std = @import("std");
const units = @import("plugins_shared").units;

pub const Gap = struct {
    at: u32,
    len: u32,

    /// What of it there is from `from` to the next 8 bytes' start.
    pub fn piece(g: Gap, from: u32) Gap {
        return .{ .at = from, .len = @min(std.mem.alignForward(u32, from + 1, 8), g.at + g.len) - from };
    }
};

/// Finds each gap up to `size`. Fields must come in memory order.
pub const Finder = struct {
    size: u32,

    /// How far it's covered.
    to: u32 = 0,

    /// The gap before a field of `len` bytes at `at`, or before the end with a field there.
    pub fn before(f: *Finder, at: u32, len: u32) ?Gap {
        const end = @min(at, f.size);
        defer f.to = @max(f.to, at +| len);
        return if (f.to < end) .{ .at = f.to, .len = end - f.to } else null;
    }
};

fn isLikelyFloat(x: f32) bool {
    return std.math.isFinite(x) and @abs(x) > 0.0001 and @abs(x) < 1e7;
}

/// What a field there is likely to be.
pub fn typeOf(bytes: []const u8, names: anytype) []const u8 {
    if (bytes.len >= @sizeOf(usize) and names.has(std.mem.readInt(usize, bytes[0..@sizeOf(usize)], .little))) return "usize";
    if (bytes.len < 4) return if (bytes.len >= 2) "u16" else "u8";
    const x: f32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
    return if (isLikelyFloat(x) and @round(x) != x) "f32" else "i32";
}

pub fn hex(a: std.mem.Allocator, bytes: []const u8) []const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (bytes, 0..) |b, i| out.writer.print("{s}{X:0>2}", .{ if (i > 0) " " else "", b }) catch return "";
    return out.written();
}

/// As a number, and as a float if it looks like one.
pub fn say(a: std.mem.Allocator, bytes: []const u8) []const u8 {
    if (bytes.len < 4) return units.say(a, "{d}", .{if (bytes.len >= 2) std.mem.readInt(u16, bytes[0..2], .little) else if (bytes.len == 1) bytes[0] else return ""});
    const x = std.mem.readInt(i32, bytes[0..4], .little);
    const f: f32 = @bitCast(x);
    return if (isLikelyFloat(f)) units.say(a, "{d}  {d:.3}f", .{ x, f }) else units.say(a, "{d}", .{x});
}

const tests = struct {
    const testing = std.testing;

    test "gaps are what's between fields, in pieces to each 8 bytes" {
        var f: Finder = .{ .size = 0x20 };
        try testing.expectEqual(null, f.before(0, 4));
        try testing.expectEqual(Gap{ .at = 4, .len = 5 }, f.before(9, 3));
        // Over another
        try testing.expectEqual(null, f.before(8, 1));
        const last = f.before(0x20, 0).?;
        try testing.expectEqual(Gap{ .at = 12, .len = 20 }, last);
        try testing.expectEqual(null, f.before(0x20, 0));
        try testing.expectEqual(Gap{ .at = 12, .len = 4 }, last.piece(12));
        try testing.expectEqual(Gap{ .at = 16, .len = 8 }, last.piece(16));
        var past: Finder = .{ .size = 4 };
        try testing.expectEqual(Gap{ .at = 0, .len = 4 }, past.before(8, 4));
        try testing.expectEqual(null, past.before(4, 0));
    }

    test "what bytes could be" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const Names = struct {
            fn has(_: @This(), at: usize) bool {
                return at == 0x1122;
            }
        };
        for ([_]struct { []const u8, []const u8, []const u8 }{
            .{ &.{ 0, 0, 0xC0, 0x3F }, "f32", "1069547520  1.500f" },
            .{ &.{ 5, 0, 0, 0 }, "i32", "5" },
            .{ &.{ 5, 1 }, "u16", "261" },
            .{ &.{5}, "u8", "5" },
            .{ &.{ 0x22, 0x11, 0, 0, 0, 0, 0, 0 }, "usize", "4386" },
        }) |x| {
            try testing.expectEqualStrings(x[1], typeOf(x[0], Names{}));
            try testing.expectEqualStrings(x[2], say(a, x[0]));
        }
        try testing.expectEqualStrings("05 AB", hex(a, &.{ 5, 0xAB }));
    }
};

test {
    _ = tests;
}
