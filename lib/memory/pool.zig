//! Reuses objects of one type. The last user says when one is free. Any thread.

const std = @import("std");
const SpinLock = @import("lib_atomic").SpinLock;

const Arena = std.heap.ArenaAllocator;

/// Memory for anything, for a `Pool` of them.
pub const Room = struct { arena: Arena };

/// A `T` with an `arena` gets it empty, but keeps its memory.
pub fn Pool(comptime T: type) type {
    return struct {
        const Self = @This();
        const has_arena = @typeInfo(T) == .@"struct" and @hasField(T, "arena");

        a: std.mem.Allocator,

        /// The most memory an arena keeps for reuse. Null for all of it.
        limit: ?usize = null,

        lock: SpinLock = .{},
        spare: std.ArrayList(*T) = .empty,
        is_over: bool = false,

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .a = a };
        }

        /// Ones in use are freed when they're given back, so this must stay in place until then.
        pub fn deinit(p: *Self) void {
            p.lock.lock();
            defer p.lock.unlock();
            p.is_over = true;
            for (p.spare.items) |x| p.free(x);
            p.spare.clearAndFree(p.a);
        }

        /// Frees the unused ones.
        pub fn clear(p: *Self) void {
            p.lock.lock();
            defer p.lock.unlock();
            for (p.spare.items) |x| p.free(x);
            p.spare.clearRetainingCapacity();
        }

        /// One to `give` back, with nothing set but its arena.
        pub fn take(p: *Self) error{OutOfMemory}!*T {
            return p.takeLike({}, struct {
                fn any(_: void, _: *const T) bool {
                    return true;
                }
            }.any);
        }

        /// Takes one that's `like` it if possible, as it's probably a similar size. Unchanged since it was returned, except its arena.
        pub fn takeLike(p: *Self, context: anytype, comptime like: fn (@TypeOf(context), *const T) bool) error{OutOfMemory}!*T {
            if (p.spareLike(context, like)) |x| return x;
            const x = try p.a.create(T);
            if (has_arena) x.arena = .init(p.a);
            return x;
        }

        fn spareLike(p: *Self, context: anytype, comptime like: fn (@TypeOf(context), *const T) bool) ?*T {
            p.lock.lock();
            defer p.lock.unlock();
            const all = p.spare.items;
            var i = all.len;
            while (i > 0) {
                i -= 1;
                if (like(context, all[i])) return p.spare.swapRemove(i);
            }
            return p.spare.pop();
        }

        /// Frees everything in its arena.
        pub fn give(p: *Self, x: *T) void {
            if (has_arena) {
                const mode: Arena.ResetMode = if (p.limit) |n| .{ .retain_with_limit = n } else .retain_capacity;
                _ = x.arena.reset(mode);
            }
            const fits = blk: {
                p.lock.lock();
                defer p.lock.unlock();
                if (p.is_over) break :blk false;
                p.spare.append(p.a, x) catch break :blk false;
                break :blk true;
            };
            if (!fits) p.free(x);
        }

        fn free(p: *Self, x: *T) void {
            if (has_arena) x.arena.deinit();
            p.a.destroy(x);
        }
    };
}

const tests = struct {
    const testing = std.testing;

    test "nothing's allocated once it's warm, and what's still taken goes after it" {
        var counting: testing.FailingAllocator = .init(testing.allocator, .{});
        var p: Pool(Room) = .init(counting.allocator());
        const one = try p.take();
        _ = try one.arena.allocator().alloc(u8, 10);
        for (0..2) |_| {
            const x = try p.take();
            _ = try x.arena.allocator().alloc(u8, 100);
            p.give(x);
        }
        const made = counting.allocations;
        for (0..10) |_| {
            const x = try p.take();
            _ = try x.arena.allocator().alloc(u8, 100);
            p.give(x);
        }
        try testing.expectEqual(made, counting.allocations);
        p.deinit();
        p.give(one);
    }

    test "one like what's asked for is taken first, and any is without it" {
        var p: Pool(u32) = .init(testing.allocator);
        defer p.deinit();
        const all = [_]*u32{ try p.take(), try p.take(), try p.take() };
        for (all, 0..) |x, i| x.* = @intCast(i);
        for (all) |x| p.give(x);
        const is = struct {
            fn is(n: u32, x: *const u32) bool {
                return x.* == n;
            }
        }.is;
        const first = try p.takeLike(@as(u32, 0), is);
        defer p.give(first);
        try testing.expectEqual(all[0], first);
        const other = try p.takeLike(@as(u32, 0), is);
        defer p.give(other);
        try testing.expect(other.* != 0);
    }

    test "one there's no room for goes, and so does an arena's room past the limit" {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
        var p: Pool(u32) = .init(failing.allocator());
        defer p.deinit();
        p.give(try p.take());
        try testing.expectEqual(0, p.spare.items.len);
        var rooms: Pool(Room) = .{ .a = testing.allocator, .limit = 1000 };
        defer rooms.deinit();
        const x = try rooms.take();
        _ = try x.arena.allocator().alloc(u8, 50000);
        rooms.give(x);
        try testing.expect(x.arena.queryCapacity() <= 1000);
    }
};

test {
    _ = tests;
}
