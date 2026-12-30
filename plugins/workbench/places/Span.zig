//! A scroll bar covering the megabyte around a memory view.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

const Span = @This();

const size: usize = 1 << 20;

pub const wide = 10;

start: usize = 0,

/// Along the right of `in`, for a view that shows `page` bytes from `top`. Where it's dragged to.
pub fn draw(s: *Span, d: Ui.Draw, in: Vec2f, top: usize, page: usize) ?usize {
    if (top < s.start or top - s.start >= s.len() - @min(page, s.len())) s.around(top);
    const at = d.scrollbar(0, .{ .x = in.x - wide, .y = 0 }, .{ .x = wide, .y = in.y }, @floatFromInt(top - s.start), @floatFromInt(@max(page, 1)), @floatFromInt(s.len())) orelse return null;
    return s.start + @as(usize, @trunc(at));
}

/// With `address` in its middle.
pub fn around(s: *Span, address: usize) void {
    s.start = std.mem.alignBackward(usize, address -| size / 2, 0x100);
}

fn len(s: *const Span) usize {
    return @min(size, std.math.maxInt(usize) - s.start);
}

/// Turns wheel notches or dragged pixels into whole rows, and saves the remainder.
pub const Rows = struct {
    part: f32 = 0,

    pub fn take(x: *Rows, by: f32) isize {
        x.part += by;
        const whole = @trunc(x.part);
        x.part -= whole;
        return @trunc(whole);
    }
};

/// How many rows a wheel notch scrolls.
pub const wheel_rows = 3;

const tests = struct {
    test "rows add up from parts of them" {
        var x: Rows = .{};
        try std.testing.expectEqual(0, x.take(0.6));
        try std.testing.expectEqual(1, x.take(0.6));
        try std.testing.expectEqual(-2, x.take(-2.3));
    }
};

test {
    _ = tests;
}
