//! Controls in a window's title bar: menu names, tabs and icons, as tall as the bar.

const c = @import("lib_imgui").c;
const icon = @import("../draw/icon.zig");
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Rect = paint.Rect;
const fade = paint.fade;
const mix = paint.mix;

/// Their height, in a bar that's `frame.high`.
pub const header_h = 33;

pub fn menuNameWidth(w: *const Widgets, label: []const u8) f32 {
    return @ceil(w.strong(15).width(label)) + 18;
}

/// The name of a menu, which can be `open`. Returns true when the mouse goes down on it.
pub fn menuName(w: *Widgets, id: [*:0]const u8, r: Rect, label: []const u8, tone: Ui.Tone, open: bool) bool {
    const t = &w.theme.colors;
    const s = item(w, id, r, false);
    const pressed = c.ImGui_IsItemActivated();
    w.p.fill(r, if (open) t.selected else fade(t.second, 0.2 * s.hover));
    const color = switch (tone) {
        .danger => t.dangerLight,
        .warning => t.warn,
        else => t.soft,
    };
    w.p.textIn(w.strong(15).in(if (open) t.text else mix(color, t.text, s.hover)), r, .center, label);
    return pressed;
}

/// A clickable icon, lit while it's `on`.
pub fn headerButton(w: *Widgets, id: [*:0]const u8, r: Rect, mark: []const u8, on: bool) bool {
    const t = &w.theme.colors;
    const s = item(w, id, r, on);
    w.p.fill(r, fade(t.second, 0.35 * s.hover));
    w.p.textIn(w.body(15).in(if (on) t.accent else mix(t.dim, t.text, s.hover)), r, .center, mark);
    return s.clicked;
}

fn tabStyle(w: *const Widgets) paint.Style {
    return w.display(11, 1.2);
}

fn tabWidth(w: *const Widgets, label: []const u8) f32 {
    return @ceil(tabStyle(w).width(label)) + 26;
}

pub fn headerTabsWidth(w: *const Widgets, labels: []const [:0]const u8) f32 {
    var sum: f32 = 0;
    for (labels) |one| sum += tabWidth(w, one);
    return sum;
}

/// Returns a clicked one.
pub fn headerTabs(w: *Widgets, id: [*:0]const u8, r: Rect, labels: []const [:0]const u8, picked: usize) ?usize {
    const t = &w.theme.colors;
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    var x = r.x;
    var out: ?usize = null;
    for (labels, 0..) |label, i| {
        c.ImGui_PushIDInt(@intCast(i));
        defer c.ImGui_PopID();
        const at: Rect = .{ .x = x, .y = r.y, .w = tabWidth(w, label), .h = r.h };
        x = at.right();
        const s = item(w, "tab", at, i == picked);
        if (s.clicked) out = i;
        if (s.on > 0) {
            w.p.down(at, &.{ .{ .at = 0, .color = fade(t.accent, 0.03 * s.on) }, .{ .at = 1, .color = fade(t.accent, 0.22 * s.on) } });
            w.p.fill(.{ .x = at.x, .y = at.bottom() - 2, .w = at.w, .h = 2 }, fade(t.accent, s.on));
        }
        w.p.textIn(tabStyle(w).in(mix(t.dim, t.text, @max(s.on, s.hover))), at, .center, label);
    }
    return out;
}

/// The space around it drags the window, so the cursor looks the same on both
fn item(w: *Widgets, id: [*:0]const u8, r: Rect, on: bool) Widgets.State {
    const s = w.item(id, r, on);
    if (s.entered != null) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Arrow);
    return s;
}
