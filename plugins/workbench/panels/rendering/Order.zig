//! Keeps things in the order they were first seen, as the game's own list has none.

const std = @import("std");

const Order = @This();

a: std.mem.Allocator,

/// By key.
places: std.hash_map.Auto(u64, u64) = .empty,
next: u64 = 0,

/// For sorting.
keyed: std.heap.ArenaAllocator,

pub fn init(a: std.mem.Allocator) Order {
    return .{ .a = a, .keyed = .init(a) };
}

pub fn deinit(o: *Order) void {
    o.places.deinit(o.a);
    o.keyed.deinit();
}

/// New ones go last. Those that aren't in `all` any more are forgotten.
pub fn sort(o: *Order, comptime T: type, all: []T, comptime keyOf: fn (*const T) u64) !void {
    defer _ = o.keyed.reset(.retain_capacity);
    const Keyed = struct { place: u64, key: u64, it: T };
    const keyed = try o.keyed.allocator().alloc(Keyed, all.len);
    for (all, keyed) |*x, *k| {
        const key = keyOf(x);
        const place = o.places.get(key) orelse new: {
            o.next += 1;
            break :new o.next;
        };
        k.* = .{ .place = place, .key = key, .it = x.* };
    }
    std.mem.sort(Keyed, keyed, {}, struct {
        fn less(_: void, x: Keyed, y: Keyed) bool {
            return x.place < y.place;
        }
    }.less);
    o.places.clearRetainingCapacity();
    for (keyed, all) |*k, *x| {
        x.* = k.it;
        try o.places.put(o.a, k.key, k.place);
    }
}

const tests = struct {
    fn itself(x: *const u64) u64 {
        return x.*;
    }

    test sort {
        const testing = std.testing;
        var o: Order = .init(testing.allocator);
        defer o.deinit();
        var first = [_]u64{ 5, 3, 9 };
        try o.sort(u64, &first, itself);
        try testing.expectEqualSlices(u64, &.{ 5, 3, 9 }, &first);
        var then = [_]u64{ 7, 9, 5 };
        try o.sort(u64, &then, itself);
        try testing.expectEqualSlices(u64, &.{ 5, 9, 7 }, &then);
        // One that went and came back is new
        var last = [_]u64{ 3, 7, 5 };
        try o.sort(u64, &last, itself);
        try testing.expectEqualSlices(u64, &.{ 5, 7, 3 }, &last);
    }
};

test {
    _ = tests;
}
