//! Text in columns of characters, as hex and disassembly are drawn.
const Ui = @import("wraith_ui").Wraith.Ui;

const Code = @This();

d: Ui.Draw,

/// How wide a character is, and how tall a line.
char: f32,
high: f32,

const size = 12;

pub fn of(d: Ui.Draw) Code {
    const one = d.measure("0", .{ .font = .code, .size = size });
    return .{ .d = d, .char = one.x, .high = one.y };
}

/// Centered in a row `row_h` tall at `y`. Returns where it ends.
pub fn say(c: Code, x: f32, y: f32, row_h: f32, color: u32, text: []const u8) f32 {
    if (text.len == 0) return x;
    return x + c.d.text(.{ .x = x, .y = y + (row_h - c.high) / 2 }, text, .{ .font = .code, .size = size, .color = color }).x;
}

/// As `say`, cut short past `room`.
pub fn sayIn(c: Code, x: f32, y: f32, row_h: f32, room: f32, color: u32, text: []const u8) f32 {
    if (text.len == 0) return x;
    return x + c.d.text(.{ .x = x, .y = y + (row_h - c.high) / 2 }, text, .{ .font = .code, .size = size, .color = color, .room = room, .fit = .cut }).x;
}

/// `by` from 0 for none of it to 1 for all.
pub fn faded(color: u32, by: f32) u32 {
    const alpha: u32 = @round(@as(f32, @floatFromInt(color & 0xFF)) * by);
    return (color & 0xFFFFFF00) | alpha;
}

const tests = struct {
    const std = @import("std");

    test faded {
        try std.testing.expectEqual(0x12345666, faded(0x123456FF, 0.4));
    }
};

test {
    _ = tests;
}
