//! A ring of arenas. Results stay valid for the next few turns, until their arena comes round again.

const std = @import("std");
const limit = @import("root.zig").answer_room;

/// `n` of them. Each has at most `answer_room` left for next time.
pub fn Turns(comptime n: usize) type {
    return struct {
        const Self = @This();

        arenas: [n]std.heap.ArenaAllocator,
        last: usize = 0,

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
            _ = arena.reset(.{ .retain_with_limit = limit });
            return arena.allocator();
        }

        /// Empties all of them, but keeps their memory.
        pub fn clear(t: *Self) void {
            for (&t.arenas) |*arena| _ = arena.reset(.{ .retain_with_limit = limit });
        }
    };
}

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
