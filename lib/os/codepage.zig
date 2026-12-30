//! Text in Windows' code pages, to and from UTF-8.

const std = @import("std");
const sys = @import("sys.zig");
const G = sys.Win32.Globalization;

/// `bytes` as UTF-8 in `a`. What isn't valid becomes the page's replacement. Null if there's no such page.
pub fn decode(a: std.mem.Allocator, bytes: []const u8, page: u32) error{OutOfMemory}!?[]u8 {
    if (bytes.len == 0) return try a.alloc(u8, 0);
    // A character is never more units than bytes
    const wide = try a.alloc(u16, bytes.len);
    defer a.free(wide);
    const n = G.MultiByteToWideChar(page, @bitCast(@as(u32, 0)), @ptrCast(bytes.ptr), @intCast(bytes.len), @ptrCast(wide.ptr), @intCast(wide.len));
    if (n <= 0) return null;
    return try std.unicode.wtf16LeToWtf8Alloc(a, wide[0..@intCast(n)]);
}

/// `text` in `page`, in `a`. Null if it can't write one of its characters.
pub fn encode(a: std.mem.Allocator, text: []const u8, page: u32) error{OutOfMemory}!?[]u8 {
    if (text.len == 0) return try a.alloc(u8, 0);
    const wide = try sys.wide(a, text) orelse return null;
    defer a.free(wide);
    const out = try a.alloc(u8, wide.len * 2);
    errdefer a.free(out);
    const no_best_fit = 0x400;
    var lost = sys.of(false);
    const n = G.WideCharToMultiByte(page, no_best_fit, @ptrCast(wide.ptr), @intCast(wide.len), @ptrCast(out.ptr), @intCast(out.len), null, @ptrCast(&lost));
    if (n <= 0 or sys.ok(lost)) {
        a.free(out);
        return null;
    }
    return try a.realloc(out, @intCast(n));
}

const tests = struct {
    test "Shift-JIS there and back, and what a page can't write" {
        const a = std.testing.allocator;
        const name = "\x83\x47\x83\x8A\x83\x49\x83\x62\x83\x67";
        const text = (try decode(a, name, 932)).?;
        defer a.free(text);
        try std.testing.expectEqualStrings("エリオット", text);
        const back = (try encode(a, text, 932)).?;
        defer a.free(back);
        try std.testing.expectEqualStrings(name, back);
        try std.testing.expectEqual(null, try encode(a, "é", 932));
        try std.testing.expectEqual(null, try decode(a, "a", 12));
    }
};

test {
    _ = tests;
}
