//! Names down the left, each with its value.

const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Color = paint.Color;
const Rect = paint.Rect;

const Values = @This();

const line_h = 20;

w: *Widgets,

/// The space left.
r: Rect,

/// How wide the names are.
names: f32,

pub fn add(v: *Values, name: []const u8, color: Color, value: []const u8) void {
    const line: Rect = .{ .x = v.r.x, .y = v.r.y, .w = v.r.w, .h = line_h };
    v.r.y += line_h;
    v.r.h -= line_h;
    v.w.p.textIn(v.w.body(14).in(v.w.theme.colors.dim), .{ .x = line.x, .y = line.y, .w = v.names, .h = line.h }, .left, name);
    v.w.p.textIn(v.w.mono(12).in(color), .{ .x = line.x + v.names + 8, .y = line.y, .w = @max(line.w - v.names - 8, 0), .h = line.h }, .left, value);
}
