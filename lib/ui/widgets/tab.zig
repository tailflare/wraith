//! Tabs of one thing.

const paint = @import("../draw/paint.zig");
const c = @import("lib_imgui").c;
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const fade = paint.fade;

/// Along the top of `r`, closer together where they don't fit, with the chosen one underlined. Returns a clicked one. One that's dragged off is put in `torn`, once a drag, if they can be.
pub fn tabs(w: *Widgets, id: [*:0]const u8, r: Rect, labels: []const [:0]const u8, picked: usize, torn: ?*?usize) ?usize {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    w.p.fill(.{ .x = r.x, .y = r.bottom() - 1, .w = r.w, .h = 1 }, w.theme.colors.line);
    const spacing = fit(w, labels, r.w);
    var left = r.x;
    var out: ?usize = null;
    for (labels, 0..) |one, i| {
        c.ImGui_PushIDInt(@intCast(i));
        defer c.ImGui_PopID();
        var clicked = false;
        const from = left;
        left = spaced(w, "tab", left, r.y, i == picked, one, &clicked, spacing);
        if (clicked) out = i;
        const to = torn orelse continue;
        if (w.torn or !c.ImGui_IsItemActive() or !isOff(.{ .x = from, .y = r.y, .w = left - from, .h = high })) continue;
        to.* = i;
        w.torn = true;
    }
    w.torn = w.torn and c.ImGui_GetIO().*.MouseDown[0];
    return out;
}

/// Whether the mouse is far enough from `r` to have dragged it off.
pub fn isOff(r: Rect) bool {
    const at = c.ImGui_GetIO().*.MousePos;
    return at.x < r.x - 24 or at.x > r.right() + 24 or at.y < r.y - 12 or at.y > r.bottom() + 12;
}

const high = 36;

pub fn tabsWidth(w: *const Widgets, labels: []const [:0]const u8) f32 {
    return widthOf(w, labels, .{});
}

/// Between a label's letters, and on either side of it.
const Spacing = struct { letters: f32 = 2, sides: f32 = 14 };

const least_sides = 5;

fn widthOf(w: *const Widgets, labels: []const [:0]const u8, spacing: Spacing) f32 {
    var sum: f32 = 0;
    for (labels) |one| sum += w.display(11, spacing.letters).width(one) + 2 * spacing.sides;
    return sum;
}

/// The widest that fits in `width`, taken from the sides first.
fn fit(w: *const Widgets, labels: []const [:0]const u8, width: f32) Spacing {
    const each = 2 * @as(f32, @floatFromInt(@max(labels.len, 1)));
    for ([_]f32{ 2, 1, 0 }) |letters| {
        const sides = @min((width - widthOf(w, labels, .{ .letters = letters, .sides = 0 })) / each, 14);
        if (sides >= least_sides) return .{ .letters = letters, .sides = sides };
    }
    return .{ .letters = 0, .sides = least_sides };
}

/// A single tab, for callers that lay tabs out themselves. Returns where the next goes.
pub fn tab(w: *Widgets, id: [*:0]const u8, x: f32, y: f32, on: bool, label: []const u8, clicked: *bool) f32 {
    return spaced(w, id, x, y, on, label, clicked, .{});
}

fn spaced(w: *Widgets, id: [*:0]const u8, x: f32, y: f32, on: bool, label: []const u8, clicked: *bool, spacing: Spacing) f32 {
    const t = &w.theme.colors;
    var text = w.display(11, spacing.letters);
    const r: Rect = .{ .x = x, .y = y, .w = text.width(label) + 2 * spacing.sides, .h = high };
    const s = w.item(id, r, on);
    clicked.* = s.clicked;
    const lit = @max(s.on, s.hover * 0.5);
    if (lit > 0) {
        w.p.down(r, &.{ .{ .at = 0, .color = fade(t.accent, 0) }, .{ .at = 1, .color = fade(t.accent, 0.18 * lit) } });
        w.p.fill(.{ .x = r.x, .y = r.bottom() - 2, .w = r.w, .h = 2 }, fade(t.accent, lit));
        text.glow = .{ .color = fade(t.accent, 0.8 * lit), .radius = 12 };
    }
    text.color = paint.mix(t.dim, t.text, lit);
    w.p.textIn(text, r, .center, label);
    return r.right();
}
