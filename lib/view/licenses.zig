//! What's used and whose: each licence's name in a list, and the picked one's text beside it. The same in the overlay,
//! the launcher and setup.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const handlers = @import("handlers.zig");

/// Where a link in a licence opens.
pub const Opened = @typeInfo(@TypeOf(Ui.View.markdown)).@"fn".param_types[2].?;

/// For `License`s, each with a `name` and markdown `text`.
pub fn Licenses(comptime License: type) type {
    return struct {
        const Self = @This();

        all: []const License,
        picked: usize = 0,

        /// `a` lasts as long as the build.
        pub fn build(l: *Self, a: std.mem.Allocator, ui: Ui.View, opened: Opened) !void {
            if (l.all.len == 0) return;
            const both = ui.with(.{ .key = .from("licenses") }).sides(0.28);
            const names = both.with(.{ .key = .from("names") }).scroll(0).with(.{ .spacing = 2 }).column();
            for (l.all, 0..) |one, i| {
                names.with(.{ .key = .from(one.name), .size = .small, .on = i == l.picked }).button(.from(one.name), try handlers.press(a, pick, .{ l, i }));
            }
            both.with(.{ .key = .from("text"), .padding = 8 }).scroll(0).markdown(.from(l.all[@min(l.picked, l.all.len - 1)].text), opened);
        }

        fn pick(l: *Self, i: usize) void {
            l.picked = i;
        }
    };
}
