//! How bytes are drawn in a `Grid`, whatever they're of.

const std = @import("std");
const Code = @import("../../places/Code.zig");
const Picked = @import("../../places/Picked.zig");
const units = @import("../../units.zig");
const Grid = @import("Grid.zig");

pub const row_h = 18;
pub const head_h = 20;

/// What each byte's address ends in, along the top.
pub fn heads(code: Code, a: std.mem.Allocator, wide: f32, g: Grid) void {
    const colors = code.d.colors();
    code.d.ground(.{}, .{ .x = wide, .y = head_h }, colors.side);
    for (0..g.per) |i| {
        _ = code.say(g.hexX(i), 0, head_h, colors.dim, units.say(a, "{X:0>2}", .{i}));
        _ = code.say(g.textX(i), 0, head_h, colors.dim, units.say(a, "{X}", .{i % 16}));
    }
}

/// The background of cell `i` at `at`, if it's selected. `as_text` if the text side is in use.
pub fn behind(code: Code, g: Grid, y: f32, i: usize, at: usize, picked: Picked, as_text: bool) void {
    if (!picked.has(at)) return;
    const d = code.d;
    const colors = d.colors();
    const hex = g.hexX(i);
    const side = g.textX(i);
    // Up to the next one, if that's selected too
    const on = i + 1 < g.per and picked.has(at +| 1);
    d.rect(.{ .x = hex - 2, .y = y }, .{ .x = if (on) g.hexX(i + 1) - hex else 2 * g.char + 4, .y = row_h }, colors.selected, 0, 0);
    d.rect(.{ .x = side, .y = y }, .{ .x = g.char, .y = row_h }, colors.selected, 0, 0);
    if (at != picked.at) return;
    const off = Code.faded(colors.accent, 0.4);
    d.rect(.{ .x = hex - 2, .y = y + row_h - 2 }, .{ .x = 2 * g.char + 4, .y = 2 }, if (as_text) off else colors.accent, 0, 0);
    d.rect(.{ .x = side, .y = y + row_h - 2 }, .{ .x = g.char, .y = 2 }, if (as_text) colors.accent else off, 0, 0);
}

/// Draws it on both sides, in `color`, or `marked` if it has its own.
pub fn byte(code: Code, a: std.mem.Allocator, g: Grid, y: f32, i: usize, is: u8, color: u32, marked: ?u32) void {
    const mute = code.d.colors().mute;
    _ = code.say(g.hexX(i), y, row_h, marked orelse if (is == 0) mute else color, units.say(a, "{X:0>2}", .{is}));
    const print = std.ascii.isPrint(is);
    _ = code.say(g.textX(i), y, row_h, marked orelse if (!print or is == 0) mute else color, if (print) &.{is} else ".");
}
