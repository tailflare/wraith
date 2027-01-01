//! What's used and whose: each licence's name in a list, and the picked one's text beside it.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;

/// Where a link in a licence opens.
pub const Opened = @typeInfo(@TypeOf(Ui.View.markdown)).@"fn".param_types[2].?;

fn slice(text: anytype) []const u8 {
    return if (@TypeOf(text) == []const u8) text else text.slice();
}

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
            const keys = try a.alloc(u64, l.all.len);
            for (keys, 0..) |*key, i| key.* = i;
            const names = both.with(.{ .key = .from("names") }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, keys), .init(l, row));
            names.picks(&[_]u64{l.picked});
            names.picked(.init(l, pick));
            both.with(.{ .key = .from("text"), .padding = 8 }).scroll(0).markdown(slice(l.all[@min(l.picked, l.all.len - 1)].text), opened);
        }

        fn row(l: *Self, ui: Ui.View, i: u64) void {
            if (i < l.all.len) ui.with(.{ .cut = true }).text(slice(l.all[@intCast(i)].name));
        }

        fn pick(l: *Self, keys: []const u64) void {
            if (keys.len > 0) l.picked = @intCast(keys[0]);
        }
    };
}
