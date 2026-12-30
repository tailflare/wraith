//! Plugins for several games, whose tag picks each one's code.

const std = @import("std");
const sdk = @import("root.zig");
const W = @import("wraith").Wraith;

/// `Parts(tag)` of the game it's in, from the plugin's `start` to its `stop`. Its own `start` takes the `W.Api`.
pub fn InGame(comptime Tag: type, comptime Parts: fn (comptime tag: Tag) type) type {
    return struct {
        const Self = @This();

        parts: ?*anyopaque = null,
        end: *const fn (parts: *anyopaque) void = undefined,

        /// By the target `name` the game has. Does nothing in one without it.
        pub fn start(x: *Self, given: W.Api, name: []const u8) W.StartError.Error!void {
            const current = given.targets().current(name) orelse return;
            inline for (Tag.here) |tag| if (std.mem.eql(u8, current, @tagName(tag))) return x.startAs(tag, given);
        }

        fn startAs(x: *Self, comptime tag: Tag, given: W.Api) W.StartError.Error!void {
            const P = Parts(tag);
            // Hooks point to it, so it can't move
            const parts = sdk.allocator.create(P) catch return error.Failed;
            parts.* = .{};
            x.* = .{ .parts = parts, .end = struct {
                fn end(at: *anyopaque) void {
                    const its: *P = @ptrCast(@alignCast(at));
                    its.stop();
                    sdk.allocator.destroy(its);
                }
            }.end };
            parts.start(given);
        }

        pub fn stop(x: *Self) void {
            if (x.parts) |parts| x.end(parts);
            x.* = .{};
        }
    };
}
