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

test commas {
    var buf: [26]u8 = undefined;
    try std.testing.expectEqualStrings("0", commas(&buf, 0));
    try std.testing.expectEqualStrings("999", commas(&buf, 999));
    try std.testing.expectEqualStrings("1,204,318", commas(&buf, 1204318));
    try std.testing.expectEqualStrings("18,446,744,073,709,551,615", commas(&buf, std.math.maxInt(u64)));
}
