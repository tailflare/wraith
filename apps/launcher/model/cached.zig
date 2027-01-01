//! A copy of the daemon's last answer.

const std = @import("std");
const Unit = @import("shared_units");

/// Copies of the last list of `T`s. `name` is their Skry name.
pub fn Cached(comptime T: type, comptime name: []const u8) type {
    return struct {
        arena: ?std.heap.ArenaAllocator = null,
        items: []const T = &.{},

        /// An answer has arrived.
        heard: bool = false,

        /// Copies `list`. Keeps the old one if out of memory.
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
