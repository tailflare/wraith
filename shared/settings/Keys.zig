//! A plugin's keys, copied from its settings, so they're good while a panel's built with them.

const std = @import("std");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

/// `T` is one of its `Saved` structs, of nothing but `[]const Chord`.
pub fn Keys(comptime T: type) type {
    return struct {
        const Self = @This();

        arena: std.heap.ArenaAllocator,
        now: T,

        /// Empty until they're read.
        pub fn init(a: std.mem.Allocator) Self {
            var none: T = undefined;
            inline for (@typeInfo(T).@"struct".field_names) |name| @field(none, name) = .empty;
            return .{ .arena = .init(a), .now = none };
        }

        pub fn deinit(k: *Self) void {
            k.arena.deinit();
        }

        /// Reads the current ones into `now`, whose old contents go.
        pub fn read(k: *Self, api: W.Api) void {
            const all = api.settings().of(T).get();
            _ = k.arena.reset(.retain_capacity);
            inline for (@typeInfo(T).@"struct".field_names) |name| @field(k.now, name) = .from(k.arena.allocator().dupe(Ui.Chord, @field(all, name).slice()) catch &.{});
        }
    };
}
