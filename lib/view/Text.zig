//! Text typed into a field, of any length.

const std = @import("std");

const Text = @This();

/// Null terminated past its end, once it has any.
bytes: std.ArrayList(u8) = .empty,

/// Whoever first set it or drew it gave it, as its owner's may be another.
a: ?std.mem.Allocator = null,

pub fn deinit(t: *Text) void {
    if (t.a) |a| t.bytes.deinit(a);
}

pub fn get(t: *const Text) []const u8 {
    return t.bytes.items;
}

/// `a` gives it memory if it has none yet.
pub fn set(t: *Text, a: std.mem.Allocator, to: []const u8) error{OutOfMemory}!void {
    if (t.a == null) t.a = a;
    try t.bytes.ensureTotalCapacity(t.a.?, to.len + 1);
    t.bytes.items.len = to.len;
    @memcpy(t.bytes.items, to);
    t.bytes.allocatedSlice()[to.len] = 0;
}

pub fn clear(t: *Text) void {
    if (t.bytes.items.len == 0) return;
    t.bytes.items.len = 0;
    t.bytes.allocatedSlice()[0] = 0;
}

const tests = struct {
    test "it has what it was last given" {
        var t: Text = .{};
        defer t.deinit();
        try std.testing.expectEqualStrings("", t.get());
        try t.set(std.testing.allocator, "one");
        try t.set(std.testing.allocator, "other");
        try std.testing.expectEqualStrings("other", t.get());
        t.clear();
        try std.testing.expectEqualStrings("", t.get());
    }
};

test {
    _ = tests;
}
