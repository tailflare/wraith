//! Names in code, including their parents.

const std = @import("std");

/// The range of the name at `at`, or ending there, including its parents and dots.
pub fn around(text: []const u8, at: usize) [2]usize {
    var from = @min(at, text.len);
    var to = from;
    while (from > 0 and isOfName(text[from - 1])) from -= 1;
    while (to < text.len and isOfName(text[to])) to += 1;
    return .{ from, to };
}

fn isOfName(x: u8) bool {
    return std.ascii.isAlphanumeric(x) or x == '_' or x == '.' or x == ':' or x >= 0x80;
}

const tests = struct {
    const testing = std.testing;

    test around {
        try testing.expectEqual([2]usize{ 5, 13 }, around("call Game.Run, 4", 9));
        try testing.expectEqual([2]usize{ 5, 13 }, around("call Game.Run, 4", 13));
        try testing.expectEqual([2]usize{ 14, 14 }, around("call Game.Run, 4", 14));
        try testing.expectEqual([2]usize{ 0, 0 }, around("", 3));
    }
};

test {
    _ = tests;
}
