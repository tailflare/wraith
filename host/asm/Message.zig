//! A readable error message of any length.

const std = @import("std");

const Message = @This();

a: std.mem.Allocator,
text: []const u8 = "",

pub fn init(a: std.mem.Allocator) Message {
    return .{ .a = a };
}

pub fn deinit(m: *Message) void {
    m.a.free(m.text);
    m.* = undefined;
}

/// Replaces the message. Leaves it empty if out of memory.
pub fn print(m: *Message, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(m.a, fmt, args) catch "";
    m.a.free(m.text);
    m.text = text;
}

pub fn set(m: *Message, text: []const u8) void {
    m.print("{s}", .{text});
}

pub fn message(m: *const Message) []const u8 {
    return m.text;
}

const tests = struct {
    test "all of it, however long, and of itself" {
        var m: Message = .init(std.testing.allocator);
        defer m.deinit();
        try std.testing.expectEqualStrings("", m.message());
        const long: [5000]u8 = @splat('x');
        m.set(&long);
        m.print("y{s}", .{m.message()});
        try std.testing.expectEqualStrings("y" ++ long, m.message());
    }
};

test {
    _ = tests;
}
