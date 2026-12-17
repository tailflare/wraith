//! A dropdown's closed box, showing the current choice. The caller opens the list.

const paint = @import("../draw/paint.zig");
const icon = @import("../draw/icon.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

pub fn dropdown(w: *Widgets, id: [*:0]const u8, r: Rect, label: []const u8) Widgets.State {
    const t = &w.theme.colors;
    const s = w.item(id, r, false);
    w.p.fill(r, t.well);
    w.p.outline(.rect(r), paint.mix(t.line, t.accent, s.hover), 1);
    w.p.textIn(w.mono(12), .{ .x = r.x + 8, .y = r.y, .w = r.w - 30, .h = r.h }, .left, label);
    w.icon(.{ .x = r.right() - 20, .y = r.y, .w = 12, .h = r.h }, 12, t.dim, icon.named("chevron-down"));
    return s;
}
