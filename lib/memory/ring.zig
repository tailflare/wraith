//! Keeps the newest items, up to a limit.

const std = @import("std");

/// Each has a number, how many came before it. Not for more than one thread at once.
pub fn Ring(comptime T: type) type {
    return struct {
        const Self = @This();

        /// By number, round and round.
        items: []T,

        /// How many there have ever been.
        count: u64 = 0,

        /// Room for the last `most`.
        pub fn init(a: std.mem.Allocator, most: usize) error{OutOfMemory}!Self {
            return .{ .items = try a.alloc(T, most) };
        }

        pub fn deinit(r: *Self, a: std.mem.Allocator) void {
            a.free(r.items);
        }

        /// In place of the oldest, once it's full.
        pub fn add(r: *Self, x: T) void {
            if (r.items.len == 0) return;
            r.items[@intCast(r.count % r.items.len)] = x;
            r.count += 1;
        }

        pub fn len(r: *const Self) usize {
            return @intCast(@min(r.count, r.items.len));
        }

        /// The number of the oldest one left.
        pub fn first(r: *const Self) u64 {
            return r.count - r.len();
        }

        /// Null if it's gone or doesn't exist yet.
        pub fn at(r: *const Self, number: u64) ?*T {
            return if (number >= r.first() and number < r.count) &r.items[@intCast(number % r.items.len)] else null;
        }

        /// The one that came `ago` before the last.
        pub fn newest(r: *const Self, ago: usize) ?*T {
            return if (ago < r.len()) r.at(r.count - 1 - ago) else null;
        }

        pub fn clear(r: *Self) void {
            r.count = 0;
        }
    };
}

const tests = struct {
    const testing = std.testing;

    test "the oldest go once it's full" {
        var r: Ring(u64) = try .init(testing.allocator, 3);
        defer r.deinit(testing.allocator);
        try testing.expectEqual(null, r.newest(0));
        for (0..5) |i| r.add(i);
        try testing.expectEqual(2, r.first());
        try testing.expectEqual(null, r.at(1));
        try testing.expectEqual(2, r.at(2).?.*);
        try testing.expectEqual(null, r.at(5));
        try testing.expectEqual(4, r.newest(0).?.*);
        try testing.expectEqual(null, r.newest(3));
        r.clear();
        try testing.expectEqual(0, r.len());
    }

    test "with no room it has none" {
        var r: Ring(u64) = .{ .items = &.{} };
        r.add(1);
        try testing.expectEqual(null, r.newest(0));
    }
};

test {
    _ = tests;
}
