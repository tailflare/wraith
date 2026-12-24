//! Tabs of one thing.

const paint = @import("../draw/paint.zig");
const c = @import("lib_imgui").c;
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const fade = paint.fade;

/// Along the top of `r`, with the chosen one underlined. Returns a clicked one.
pub fn tabs(w: *Widgets, id: [*:0]const u8, r: Rect, labels: []const [:0]const u8, picked: usize) ?usize {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    w.p.fill(.{ .x = r.x, .y = r.bottom() - 1, .w = r.w, .h = 1 }, w.theme.colors.line);
    var left = r.x;
    var out: ?usize = null;
    for (labels, 0..) |one, i| {
        c.ImGui_PushIDInt(@intCast(i));
        defer c.ImGui_PopID();
        var clicked = false;
        left = tab(w, "tab", left, r.y, i == picked, one, &clicked);
        if (clicked) out = i;
    }
    return out;
}

pub fn tabsWidth(w: *const Widgets, labels: []const [:0]const u8) f32 {
    var sum: f32 = 0;
    for (labels) |one| sum += w.display(11, 2).width(one) + 28;
    return sum;
}

/// A single tab, for callers that lay tabs out themselves. Returns where the next goes.
pub fn tab(w: *Widgets, id: [*:0]const u8, x: f32, y: f32, on: bool, label: []const u8, clicked: *bool) f32 {
    const t = &w.theme.colors;
    var text = w.display(11, 2);
    const r: Rect = .{ .x = x, .y = y, .w = text.width(label) + 28, .h = 36 };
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
