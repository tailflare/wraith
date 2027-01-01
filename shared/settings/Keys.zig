//! A plugin's keys, copied from its settings so they last while a panel is built.

const std = @import("std");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

/// `T` is one of the plugin's `Saved` structs, with only `[]const Chord` fields.
pub fn Keys(comptime T: type) type {
    return struct {
        const Self = @This();

        arena: std.heap.ArenaAllocator,
        now: T,

        pub fn init(a: std.mem.Allocator) Self {
            var none: T = undefined;
            inline for (@typeInfo(T).@"struct".field_names) |name| @field(none, name) = .empty;
            return .{ .arena = .init(a), .now = none };
        }

        pub fn deinit(k: *Self) void {
            k.arena.deinit();
        }

        /// Also frees the old ones.
        pub fn read(k: *Self, api: W.Api) void {
            const all = api.settings().of(T).get();
            _ = k.arena.reset(.retain_capacity);
            inline for (@typeInfo(T).@"struct".field_names) |name| @field(k.now, name) = .from(k.arena.allocator().dupe(Ui.Chord, @field(all, name).slice()) catch &.{});
        }
    };
}
