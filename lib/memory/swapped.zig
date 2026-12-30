//! A list posted to from any thread and taken whole by one.

const std = @import("std");
const SpinLock = @import("lib_atomic").SpinLock;

/// Two lists that swap when taken, so both keep their memory. Past `most` waiting, the oldest are dropped.
pub fn Swapped(comptime T: type, comptime most: usize) type {
    return struct {
        const Self = @This();

        a: std.mem.Allocator,
        lock: SpinLock = .{},
        waiting: std.ArrayList(T) = .empty,

        /// Where the oldest waiting is, once there are `most`.
        oldest: usize = 0,

        taken: std.ArrayList(T) = .empty,

        pub fn deinit(s: *Self) void {
            s.waiting.deinit(s.a);
            s.taken.deinit(s.a);
        }

        /// Out of memory, it's dropped.
        pub fn post(s: *Self, value: T) void {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.waiting.items.len < most) return s.waiting.append(s.a, value) catch {};
            s.waiting.items[s.oldest] = value;
            s.oldest = (s.oldest + 1) % most;
        }

        /// Everything waiting, in order. Valid until the next call. Use from one thread.
        pub fn take(s: *Self) []T {
            s.taken.clearRetainingCapacity();
            s.lock.lock();
            std.mem.swap(std.ArrayList(T), &s.waiting, &s.taken);
            const oldest = s.oldest;
            s.oldest = 0;
            s.lock.unlock();
            std.mem.rotate(T, s.taken.items, oldest);
            return s.taken.items;
        }
    };
}

const tests = struct {
    const testing = std.testing;

    test "they come out in order, the oldest go once there's no room, and both lists are used again" {
        var counting: testing.FailingAllocator = .init(testing.allocator, .{});
        var s: Swapped(usize, 100) = .{ .a = counting.allocator() };
        defer s.deinit();
        for ([_]usize{ 2, 103, 0, 100, 100 }) |n| {
            for (0..n) |i| s.post(i);
            const got = s.take();
            try testing.expectEqual(@min(n, 100), got.len);
            for (got, n - got.len..) |value, i| try testing.expectEqual(i, value);
        }
        const made = counting.allocations;
        for (0..4) |_| {
            for (0..100) |i| s.post(i);
            _ = s.take();
        }
        try testing.expectEqual(made, counting.allocations);
    }
};

test {
    _ = tests;
}
