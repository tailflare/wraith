//! Stores each distinct string once, until the pool is freed. For names and other repeated text with limited variety. Not thread safe.

const std = @import("std");

const StringPool = @This();

arena: std.heap.ArenaAllocator,
set: std.array_hash_map.String(void) = .empty,

pub fn init(a: std.mem.Allocator) StringPool {
    return .{ .arena = .init(a) };
}

pub fn deinit(p: *StringPool) void {
    p.set.deinit(p.arena.child_allocator);
    p.arena.deinit();
}

/// The pool's copy of `text`, so two that are the same have the same address.
pub fn intern(p: *StringPool, text: []const u8) error{OutOfMemory}![]const u8 {
    return p.at(try p.number(text));
}

/// A permanent number for `text`, counting from 0, to save space.
pub fn number(p: *StringPool, text: []const u8) error{OutOfMemory}!u32 {
    if (p.find(text)) |i| return i;
    try p.set.ensureUnusedCapacity(p.arena.child_allocator, 1);
    p.set.putAssumeCapacity(try p.arena.allocator().dupe(u8, text), {});
    return @intCast(p.set.count() - 1);
}

/// `text`'s number, if it's here.
pub fn find(p: *const StringPool, text: []const u8) ?u32 {
    return if (p.set.getIndex(text)) |i| @intCast(i) else null;
}

/// The one with number `i`.
pub fn at(p: *const StringPool, i: u32) []const u8 {
    return p.set.keys()[i];
}

const tests = struct {
    const testing = std.testing;

    test "each string once, outliving what it was copied from" {
        var pool: StringPool = .init(testing.allocator);
        defer pool.deinit();
        var buf = "head".*;
        const a = try pool.intern(&buf);
        buf[0] = 'd';
        try testing.expectEqualStrings("head", a);
        try testing.expectEqual(a.ptr, (try pool.intern("head")).ptr);
        try testing.expect(a.ptr != (try pool.intern("dead")).ptr);
        try testing.expectEqual(2, pool.set.count());
        try testing.expectEqual(1, try pool.number("dead"));
        try testing.expectEqualStrings("dead", pool.at(1));
        try testing.expectEqual(null, pool.find("tail"));
    }
};

test {
    _ = tests;
}
