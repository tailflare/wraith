//! Text in rows so many letters across, as each is as wide in a monospaced font.

const std = @import("std");

/// The length of the first row of `text`, broken at a space if there's one nearby, and where the next starts.
pub fn next(text: []const u8, room: usize) struct { len: usize, past: usize } {
    const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    const len = std.mem.trimEnd(u8, text[0..end], "\r").len;
    var letters: usize = 0;
    var space: ?usize = null;
    for (text[0..len], 0..) |byte, i| {
        // In the middle of a character
        if (byte & 0xC0 == 0x80) continue;
        if (letters == room) {
            if (byte == ' ') return .{ .len = i, .past = i + 1 };
            const at = space orelse return .{ .len = i, .past = i };
            return if (i - at > room / 2) .{ .len = i, .past = i } else .{ .len = at, .past = at + 1 };
        }
        if (byte == ' ') space = i;
        letters += 1;
    }
    return .{ .len = len, .past = @min(end + 1, text.len) };
}

/// How many letters it has.
pub fn count(text: []const u8) usize {
    var n: usize = 0;
    for (text) |byte| n += @intFromBool(byte & 0xC0 != 0x80);
    return n;
}

const tests = struct {
    test "as wide as it has letters, not bytes" {
        const testing = std.testing;
        try testing.expectEqual("öäüß".len, next("öäüß ö", 4).len);
        try testing.expectEqual(4, count("öäüß"));
    }
};

test {
    _ = tests;
}
