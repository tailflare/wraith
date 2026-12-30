//! The rows of a table that's a tree, in the order they're shown.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;

pub fn Tree(comptime Row: type) type {
    return struct {
        const Self = @This();

        a: std.mem.Allocator,
        rows: std.ArrayList(Row) = .empty,

        // Of each row
        keys: std.ArrayList(u64) = .empty,
        shapes: std.ArrayList(Ui.Shape) = .empty,

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .a = a };
        }

        pub fn deinit(t: *Self) void {
            t.rows.deinit(t.a);
            t.keys.deinit(t.a);
            t.shapes.deinit(t.a);
        }

        pub fn len(t: *const Self) usize {
            return t.rows.items.len;
        }

        pub fn add(t: *Self, row: Row, key: u64, shape: Ui.Shape) error{OutOfMemory}!void {
            try t.rows.ensureUnusedCapacity(t.a, 1);
            try t.keys.ensureUnusedCapacity(t.a, 1);
            try t.shapes.ensureUnusedCapacity(t.a, 1);
            t.rows.appendAssumeCapacity(row);
            t.keys.appendAssumeCapacity(key);
            t.shapes.appendAssumeCapacity(shape);
        }

        /// Leaves the first `n`.
        pub fn cut(t: *Self, n: usize) void {
            t.rows.shrinkRetainingCapacity(n);
            t.keys.shrinkRetainingCapacity(n);
            t.shapes.shrinkRetainingCapacity(n);
        }

        /// By its place, as a table asks for it.
        pub fn at(t: *const Self, i: u64) ?*const Row {
            return if (i < t.rows.items.len) &t.rows.items[@intCast(i)] else null;
        }

        /// Where `key`'s row is.
        pub fn placeOf(t: *const Self, key: u64) ?usize {
            return std.mem.findScalar(u64, t.keys.items, key);
        }

        pub fn find(t: *const Self, key: u64) ?*const Row {
            return &t.rows.items[t.placeOf(key) orelse return null];
        }

        /// Whether `key`'s row can be opened and closed.
        pub fn folds(t: *const Self, key: u64) bool {
            return t.shapes.items[t.placeOf(key) orelse return false].folds;
        }
    };
}

const tests = struct {
    test "found by key, until it's cut" {
        const testing = std.testing;
        var t: Tree(u8) = .init(testing.allocator);
        defer t.deinit();
        try t.add('a', 10, .{ .folds = true });
        try t.add('b', 20, .{ .depth = 1 });
        try testing.expectEqual('b', t.find(20).?.*);
        try testing.expect(t.folds(10) and !t.folds(20) and !t.folds(30));
        t.cut(1);
        try testing.expectEqual(null, t.placeOf(20));
        try testing.expect(t.at(1) == null and t.at(0).?.* == 'a');
    }
};

test {
    _ = tests;
}
