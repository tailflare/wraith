//! Which of the game's textures or shaders are listed.

const std = @import("std");
const lib_view = @import("lib_view");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;

pub const Scope = enum {
    /// All the game has, as they are now.
    loaded,

    frame,
    step,
    draw,

    /// What it has a count for, else all.
    pub fn usable(now: Scope, counts: [4]?usize) Scope {
        return if (counts[@backingInt(now)] == null) .loaded else now;
    }

    /// A button for each that has a count, which calls `set(ctx, scope)`.
    pub fn build(now: Scope, a: std.mem.Allocator, ui: Ui.View, counts: [4]?usize, ctx: anytype, comptime set: fn (@TypeOf(ctx), Scope) void) !void {
        for (std.enums.values(Scope), [_][]const u8{ "All", "This frame", "This step", "This draw" }, counts) |one, says, count| if (count) |n|
            ui.with(.{ .key = .from(@tagName(one)), .size = .small, .on = now == one }).button(units.say(a, "{s}  {s}", .{ says, units.count(a, n) }), try lib_view.handlers.press(a, set, .{ ctx, one }));
    }
};

const tests = struct {
    test "one without a count is all" {
        try std.testing.expectEqual(.loaded, Scope.step.usable(.{ 9, 4, null, null }));
        try std.testing.expectEqual(.frame, Scope.frame.usable(.{ 9, 0, null, null }));
    }
};

test {
    _ = tests;
}
