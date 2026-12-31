//! A selection in a view of bytes, from one address to another.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const Ui = @import("wraith_ui").Wraith.Ui;

const Picked = @This();

/// Where it was started, or null for nothing.
from: ?usize = null,

/// Where it's got to, which the keyboard moves.
at: usize = 0,

pub fn first(p: Picked) ?usize {
    return @min(p.from orelse return null, p.at);
}

pub fn last(p: Picked) ?usize {
    return @max(p.from orelse return null, p.at);
}

pub fn has(p: Picked, address: usize) bool {
    return address >= (p.first() orelse return false) and address <= p.last().?;
}

/// To `address`: just that, or all from where it was started with `more`.
pub fn to(p: *Picked, address: usize, more: bool) void {
    if (p.from == null or !more) p.from = address;
    p.at = address;
}

/// Moves the selection with the arrow keys and others, or extends it with Shift, up to `most`. The view has `rows` of `per`. Returns whether it moved.
pub fn step(p: *Picked, d: Ui.Draw, per: usize, rows: usize, most: usize) bool {
    const row: isize = @intCast(per);
    const in_row: isize = @intCast(p.at % per);
    const page = @as(isize, @intCast(@max(rows -| 1, 1))) * row;
    const by = [_]isize{ -1, 1, -row, row, -page, page, -in_row, row - 1 - in_row };
    var any = false;
    inline for (.{ "Left", "Right", "Up", "Down", "PageUp", "PageDown", "Home", "End" }, by) |key, n| {
        const more = d.pressed(fixed("Shift+" ++ key).slice());
        if (more or d.pressed(fixed(key).slice())) {
            p.to(moved(p.at, n, most), more);
            any = true;
        }
    }
    return any;
}

/// The first address shown, so that where it's got to is in sight.
pub fn reveal(p: Picked, top: usize, per: usize, rows: usize) usize {
    const row = std.mem.alignBackward(usize, p.at, per);
    if (row < top) return row;
    return if (row - top >= rows * per) row - (rows - 1) * per else top;
}

pub fn moved(from: usize, by: isize, most: usize) usize {
    return @intCast(std.math.clamp(@as(i128, from) + by, 0, @as(i128, most)));
}

const tests = struct {
    test "moved as far as there are addresses, and kept in sight" {
        const testing = std.testing;
        try testing.expectEqual(0, moved(0x10, -0x20, std.math.maxInt(usize)));
        try testing.expectEqual(0x100, moved(0xF8, 0x10, 0x100));
        try testing.expectEqual(0xE8, moved(0xF8, -0x10, 0x100));
        const p: Picked = .{ .from = 0x45, .at = 0x45 };
        for ([_]usize{ 0x40, 0x40, 0x20 }, [_]usize{ 0x40, 0x80, 0x00 }) |expected, top| try testing.expectEqual(expected, p.reveal(top, 16, 3));
    }

    test "from either end, and more or just one" {
        const testing = std.testing;
        var p: Picked = .{};
        try testing.expect(p.first() == null and !p.has(0));
        p.to(20, true);
        p.to(10, true);
        try testing.expectEqual(.{ 10, 20 }, .{ p.first().?, p.last().? });
        try testing.expect(p.has(20) and !p.has(21));
        p.to(15, false);
        try testing.expectEqual(.{ 15, 15 }, .{ p.first().?, p.last().? });
    }
};

test {
    _ = tests;
}
