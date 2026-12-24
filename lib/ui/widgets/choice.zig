//! Chooses one of several from a list, or by typing with a Ctrl or Shift click if allowed.

const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const List = @import("List.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const fade = paint.fade;

/// What one likes to have.
pub const choice_w = 200;

pub const Choice = struct {
    /// What it is, which can be none of them.
    label: []const u8,

    list: List,

    /// What typing over it starts from, if it can be typed.
    typed: ?[]const u8 = null,

    /// As a `filter`, lit while it's `on`.
    small: bool = false,
    on: bool = false,
};

pub const Chosen = union(enum) {
    one: usize,

    /// Good for this frame.
    typed: []const u8,

    /// Its list has just opened.
    opened,
};

/// Whether `id`'s list is open. Its options aren't needed until then.
pub fn isChoosing(id: [*:0]const u8) bool {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    return c.ImGui_IsPopupOpen("list", 0);
}

pub fn choice(w: *Widgets, id: [*:0]const u8, r: Rect, o: Choice) ?Chosen {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    const me = c.ImGui_GetID("typed");
    if (w.isTyping(me)) return .{ .typed = w.typingBox(r) orelse return null };
    const open = c.ImGui_IsPopupOpen("list", 0);
    if (if (o.small) w.filter("box", r, o.on or open, true, o.label) else box(w, r, open, o.label)) {
        if (o.typed) |from| if (Widgets.typesInstead()) {
            w.typeOver(me, from);
            return null;
        };
        List.open(w, "list");
        return .opened;
    }
    // Clear of its edges
    return switch (o.list.show(w, "list", .{ .x = r.x, .y = r.y - 4, .w = r.w, .h = r.h + 8 }) orelse return null) {
        .one => |i| .{ .one = i },
        .typed => |text| .{ .typed = text },
    };
}

fn box(w: *Widgets, r: Rect, open: bool, label: []const u8) bool {
    const t = &w.theme.colors;
    const s = w.item("box", r, open);
    const lit = @max(s.hover, s.on);
    w.p.fill(r, t.side);
    if (lit > 0) w.p.glowInside(.rect(r), fade(t.accent, 0.5 * lit), 14);
    w.p.outline(.rect(r), paint.mix(t.lineStrong, t.accent, lit), 1);
    w.p.textWithin(w.mono(13), r.x + 12, r.y + (r.h - w.mono(13).height()) / 2, r.w - 44, label);
    const x = r.right() - 18;
    const y = r.y + r.h / 2;
    w.p.path(&.{ .{ .x = x - 5, .y = y - 2 }, .{ .x = x, .y = y + 3 }, .{ .x = x + 5, .y = y - 2 } }, paint.mix(t.second, t.accent, lit), 2, false);
    return s.clicked;
}
