//! A copy of the daemon's last answer.

const std = @import("std");
const Unit = @import("shared_units");

/// The last list of `T`s, declared as `name`, with all they point at.
pub fn Cached(comptime T: type, comptime name: []const u8) type {
    return struct {
        arena: ?std.heap.ArenaAllocator = null,
        items: []const T = &.{},

        /// Whether there's been an answer.
        heard: bool = false,

        /// Replaces it with copies of `list`. Keeps the old one if out of memory.
        pub fn set(k: *@This(), a: std.mem.Allocator, unit: *const Unit, list: []const T) void {
            var arena: std.heap.ArenaAllocator = .init(a);
            const items = unit.copiesOf(name, T, list, arena.allocator()) catch return arena.deinit();
            k.clear();
            k.* = .{ .arena = arena, .items = items, .heard = true };
        }

        pub fn clear(k: *@This()) void {
            if (k.arena) |*a| a.deinit();
            k.* = .{};
        }
    };
}
