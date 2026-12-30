//! Bytes as hex text, and back.

const std = @import("std");

/// Like `48 8B 05`.
pub fn write(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    for (bytes, 0..) |one, i| try w.print("{s}{X:0>2}", .{ if (i == 0) "" else " ", one });
}

/// As `write`, in `a`'s memory.
pub fn say(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    errdefer w.deinit();
    write(&w.writer, bytes) catch return error.OutOfMemory;
    return w.toOwnedSlice();
}

/// `48 8B 05` or `488B05`, with spaces, commas and `0x` between bytes too.
pub fn parse(a: std.mem.Allocator, text: []const u8) error{ OutOfMemory, NotHex, HalfAByte }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var high: ?u8 = null;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const x = text[i];
        if (high == null and std.ascii.startsWithIgnoreCase(text[i..], "0x")) {
            i += 1;
            continue;
        }
        if (std.ascii.isWhitespace(x) or x == ',') {
            if (high != null) return error.HalfAByte;
            continue;
        }
        const digit = std.fmt.charToDigit(x, 16) catch return error.NotHex;
        if (high) |h| try out.append(a, (h << 4) | digit);
        high = if (high == null) digit else null;
    }
    if (high != null) return error.HalfAByte;
    return out.toOwnedSlice(a);
}

const tests = struct {
    const testing = std.testing;

    test parse {
        for ([_][]const u8{ "48 8B 05", "0x48,0x8b, 0x05", "488b05\n" }) |text| {
            const got = try parse(testing.allocator, text);
            defer testing.allocator.free(got);
            try testing.expectEqualSlices(u8, &.{ 0x48, 0x8B, 0x05 }, got);
        }
        try testing.expectError(error.HalfAByte, parse(testing.allocator, "48 4 8"));
        try testing.expectError(error.HalfAByte, parse(testing.allocator, "48 4"));
        try testing.expectError(error.NotHex, parse(testing.allocator, "48 zz"));
    }

    test say {
        const some = try say(testing.allocator, &.{ 1, 0xAB, 0, 4 });
        defer testing.allocator.free(some);
        try testing.expectEqualStrings("01 AB 00 04", some);
        const none = try say(testing.allocator, &.{});
        defer testing.allocator.free(none);
        try testing.expectEqualStrings("", none);
    }
};

test {
    _ = tests;
}
