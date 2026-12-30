//! A ring of arenas. Results stay valid for the next few turns, until their arena comes round again.

const std = @import("std");
const limit = @import("root.zig").answer_room;

/// How many turns something big is remembered for, at least. Many frames' worth.
const remembered = 1 << 14;

/// `n` of them. Each keeps `answer_room` for next time, or as much as any took lately.
pub fn Turns(comptime n: usize) type {
    return struct {
        const Self = @This();

        arenas: [n]std.heap.ArenaAllocator,
        last: usize = 0,

        /// The most a turn took, in this run of `remembered` and the one before.
        most: [2]usize = @splat(0),

        turns: usize = 0,

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .arenas = @splat(.init(a)) };
        }

        pub fn deinit(t: *Self) void {
            for (&t.arenas) |*arena| arena.deinit();
        }

        /// An arena for the next turn. Frees the oldest turn.
        pub fn next(t: *Self) std.mem.Allocator {
            t.last = (t.last + 1) % n;
            const arena = &t.arenas[t.last];
            t.empty(arena);
            t.turns += 1;
            if (t.turns == remembered) {
                t.most = .{ 0, t.most[0] };
                t.turns = 0;
            }
            return arena.allocator();
        }

        fn empty(t: *Self, arena: *std.heap.ArenaAllocator) void {
            t.most[0] = @max(t.most[0], used(arena));
            const room = @max(t.most[0], t.most[1]);
            const has = arena.queryCapacity();
            // With room to grow, unless that's more than twice what's needed
            _ = arena.reset(.{ .retain_with_limit = @max(limit, if (has <= room * 2) has else room) });
        }

        fn used(arena: *const std.heap.ArenaAllocator) usize {
            var sum: usize = 0;
            var it = arena.state.used_list;
            while (it) |node| : (it = node.next) sum += node.end_index;
            return sum;
        }

        /// Empties all of them, but keeps their memory.
        pub fn clear(t: *Self) void {
            for (&t.arenas) |*arena| t.empty(arena);
        }
    };
}

const tests = struct {
    const testing = std.testing;

    test "one's good while the next are made, and nothing's allocated once it's warm" {
        var counting: testing.FailingAllocator = .init(testing.allocator, .{});
        var t: Turns(3) = .init(counting.allocator());
        defer t.deinit();
        const a = try t.next().dupe(u8, "first");
        const b = try t.next().dupe(u8, "second");
        const c = try t.next().dupe(u8, "third");
        try testing.expectEqualStrings("first", a);
        try testing.expectEqualStrings("second", b);
        try testing.expectEqualStrings("third", c);
        const made = counting.allocations;
        for (0..10) |_| _ = try t.next().alloc(u8, 5);
        try testing.expectEqual(made, counting.allocations);
    }

    test "more than its room is allocated once if it's asked for now and then, and let go once it isn't" {
        var counting: testing.FailingAllocator = .init(testing.allocator, .{});
        var t: Turns(2) = .init(counting.allocator());
        defer t.deinit();
        // As a frame does: a big list among small answers, in either arena, then all of it emptied
        const frame = struct {
            fn run(x: *Turns(2), i: usize) !void {
                for (0..i % 2 + 1) |_| _ = try x.next().alloc(u8, 5);
                // A little more each time, like a list that grows
                _ = try x.next().alloc(u8, limit * 3 + i * 100);
                for (0..5) |_| _ = try x.next().alloc(u8, 5);
                x.clear();
            }
        }.run;
        for (0..6) |i| try frame(&t, i);
        const made = counting.allocations;
        for (6..40) |i| try frame(&t, i);
        try testing.expectEqual(made, counting.allocations);
        for (0..remembered * 2 + 2) |_| _ = try t.next().alloc(u8, 5);
        for (&t.arenas) |*arena| try testing.expect(arena.queryCapacity() <= limit);
    }
};

test {
    _ = tests;
}
