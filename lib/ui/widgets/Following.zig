//! Keeps a scrolled view at its newest row as more arrive, unless the player scrolls back.

const std = @import("std");
const c = @import("lib_imgui").c;
const icon = @import("../draw/icon.zig");
const paint = @import("../draw/paint.zig");
const Tools = @import("Tools.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

const Following = @This();

on: bool = true,

/// How high it was, as a change of that isn't the player scrolling.
high: f32 = 0,

/// Rows that went from the start since it was last drawn.
gone: usize = 0,

/// How far down it's scrolled.
at: f32 = 0,

/// Call once the area at `r` is open.
pub fn begin(f: *Following, r: Rect) void {
    f.at = c.ImGui_GetScrollY();
    if (r.h == f.high) f.on = f.at >= c.ImGui_GetScrollMaxY() - 1;
    f.high = r.h;
}

/// As the mouse is held past an edge, which scrolls it `by`.
pub fn drag(f: *Following, by: f32) void {
    if (by == 0) return;
    c.ImGui_SetScrollY(@max(f.at + by, 0));
    f.on = false;
}

/// To the newest, whatever it's scrolled to.
pub fn jump(f: *Following) void {
    f.on = true;
    // Otherwise the next frame uses the old scroll
    f.high = 0;
}

/// Call after its `rows`, before closing it. Adds a button back to the newest. Returns the total height.
pub fn end(f: *Following, w: *Widgets, r: Rect, rows: usize, row_h: f32) f32 {
    if (!f.on) f.newest(w, r);
    const all = @as(f32, @floatFromInt(rows)) * row_h;
    if (f.on) c.ImGui_SetScrollY(all) else if (f.gone > 0) c.ImGui_SetScrollY(@max(f.at - @as(f32, @floatFromInt(f.gone)) * row_h, 0));
    f.gone = 0;
    return all;
}

fn newest(f: *Following, w: *Widgets, r: Rect) void {
    var t: Tools = .within(w, .{ .x = r.x, .y = r.bottom() - 32, .w = r.w - Widgets.scroll_w - 8, .h = 24 });
    t.end();
    if (t.button("Newest", .{ .icon = icon.named("arrow-down"), .tip = "Go to the newest and follow [[key:End]]", .marked = true })) f.on = true;
}
