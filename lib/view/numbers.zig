//! Numbers as text.

const std = @import("std");

/// With a comma at every third digit.
pub fn commas(buf: *[26]u8, n: u64) []const u8 {
    var left = n;
    var at: usize = buf.len;
    var count: usize = 0;
    while (true) {
        if (count > 0 and count % 3 == 0) {
            at -= 1;
            buf[at] = ',';
        }
        at -= 1;
        buf[at] = '0' + @as(u8, @intCast(left % 10));
        left /= 10;
        count += 1;
        if (left == 0) return buf[at..];
    }
}

/// Of a file, like `1.5 GB`.
pub fn size(a: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    const n: f64 = @floatFromInt(bytes);
    if (bytes >= 1 << 30) return std.fmt.allocPrint(a, "{d:.1} GB", .{n / (1 << 30)});
    if (bytes >= 1 << 20) return std.fmt.allocPrint(a, "{d:.0} MB", .{n / (1 << 20)});
    return std.fmt.allocPrint(a, "{d:.0} KB", .{if (bytes == 0) 0 else @max(n / 1024, 1)});
}

/// An amount of memory, like `12.3 MB`.
pub const Memory = struct {
    bytes: u64,

    pub fn format(m: Memory, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const n: f64 = @floatFromInt(m.bytes);
        if (m.bytes < 1 << 10) return w.print("{d} B", .{m.bytes});
        if (m.bytes < 100 << 10) return w.print("{d:.1} KB", .{n / (1 << 10)});
        if (m.bytes < 1 << 30) return w.print("{d:.1} MB", .{n / (1 << 20)});
        if (m.bytes < 1 << 40) return w.print("{d:.1} GB", .{n / (1 << 30)});
        try w.print("{d:.1} TB", .{n / (1 << 40)});
    }
};

/// How long something's run, like `2h 0m 5s`.
pub const Up = struct {
    ms: u64,

    pub fn format(u: Up, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = u.ms / std.time.ms_per_s;
        if (s >= 3600) try w.print("{d}h ", .{s / 3600});
        if (s >= 60) try w.print("{d}m ", .{(s / 60) % 60});
        try w.print("{d}s", .{s % 60});
    }
};

const tests = struct {
    test Memory {
        var buf: [32]u8 = undefined;
        for ([_]u64{ 12, 1536, 5 << 20, 3 << 30, 128 << 40 }, [_][]const u8{ "12 B", "1.5 KB", "5.0 MB", "3.0 GB", "128.0 TB" }) |bytes, text| {
            try std.testing.expectEqualStrings(text, try std.fmt.bufPrint(&buf, "{f}", .{Memory{ .bytes = bytes }}));
        }
    }

    test Up {
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings("42s", try std.fmt.bufPrint(&buf, "{f}", .{Up{ .ms = 42_500 }}));
        try std.testing.expectEqualStrings("2h 0m 5s", try std.fmt.bufPrint(&buf, "{f}", .{Up{ .ms = 7_205_000 }}));
    }

    test commas {
        var buf: [26]u8 = undefined;
        try std.testing.expectEqualStrings("0", commas(&buf, 0));
        try std.testing.expectEqualStrings("999", commas(&buf, 999));
        try std.testing.expectEqualStrings("1,204,318", commas(&buf, 1204318));
        try std.testing.expectEqualStrings("18,446,744,073,709,551,615", commas(&buf, std.math.maxInt(u64)));
    }
};

test {
    _ = tests;
}
