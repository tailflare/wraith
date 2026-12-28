//! A key that's set by pressing it, or typed with a Ctrl or Shift click.

const c = @import("lib_imgui").c;
const icon = @import("../draw/icon.zig");
const caps = @import("../draw/caps.zig");
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const keys = @import("lib_view").keys;
const Rect = paint.Rect;

const off_w = 24;
const caps_h = 18;

/// What one likes to have.
pub const chord_w = 150;

/// `now` is the current key, or empty. Returns the new one as text, valid for this frame. `tips` shows help on hover.
pub fn chord(w: *Widgets, id: [*:0]const u8, r: Rect, now: []const u8, tips: bool) ?[]const u8 {
    const me = c.ImGui_GetID(id);
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    if (w.isTyping(me)) return w.typingBox(r);
    const heard = if (w.chords) |from| from.take(w, me) else null;
    const listening = if (w.chords) |from| from.isListening(me) else false;
    const colors = &w.theme.colors;
    const has = now.len > 0;
    const key: Rect = .{ .x = r.x, .y = r.y, .w = @max(r.w - if (has) @as(f32, off_w) else 0, 1), .h = r.h };
    const s = w.item("key", key, listening);
    if (listening) w.p.fill(key, colors.selected);
    w.p.outline(.rect(key), if (listening) colors.accent else paint.mix(if (has) colors.lineStrong else colors.line, colors.accent, s.hover), 1);
    const drawn = if (has and !listening) keys.parse(now) else null;
    if (drawn) |one| {
        const wide = caps.width(&w.faces, one, caps_h);
        // One that's wider than the box starts at its left
        _ = caps.draw(w.p, &w.faces, .{ .x = key.x + @max((key.w - wide) / 2, 4), .y = key.y + (key.h - caps_h) / 2 }, one, caps_h, colors.text);
    } else {
        const style = if (listening) w.body(13).in(colors.accentLight) else w.mono(12).in(if (has) colors.text else paint.mix(colors.mute, colors.text, s.hover));
        w.p.textIn(style, key.inset(1), .center, if (listening) "Press a key..." else if (has) now else "No key");
    }
    if ((s.entered orelse 0) > 0.4 and tips) w.tipWith(if (listening) "[[key:Escape]] cancels" else "Press to record a key", true);
    if (s.clicked) {
        if (Widgets.typesInstead() or w.chords == null) w.typeOver(me, now) else w.chords.?.toggle(me);
    }
    if (!has) return heard;
    const off: Rect = .{ .x = key.right() + 2, .y = r.y, .w = off_w - 2, .h = r.h };
    const o = w.item("off", off, false);
    w.icon(off, 12, paint.mix(colors.mute, colors.accent, o.hover), icon.named("x"));
    if ((o.entered orelse 0) > 0.4) w.tip("No key");
    return if (o.clicked) "" else heard;
}

/// Whether `id`'s takes the next key pressed, which only one does.
pub fn takesKey(w: *const Widgets, id: [*:0]const u8) bool {
    return if (w.chords) |from| from.isListening(c.ImGui_GetID(id)) else false;
}

/// Starts taking a key, without a click.
pub fn takeKey(w: *const Widgets, id: [*:0]const u8) void {
    if (w.chords) |from| from.toggle(c.ImGui_GetID(id));
}
