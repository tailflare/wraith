//! A small tick box, for rows and toolbars.

const paint = @import("../draw/paint.zig");
const icon = @import("../draw/icon.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;

/// How wide and high it is.
pub const tick_w = 14;

pub const Ticked = enum {
    off,
    on,

    /// Off, but on for some of what it controls.
    part,

    pub fn of(on: bool) Ticked {
        return if (on) .on else .off;
    }
};

/// Centered at the left of `r`. True when it's clicked, which the owner handles.
pub fn tick(w: *Widgets, id: [*:0]const u8, r: Rect, now: Ticked) bool {
    const box: Rect = .{ .x = r.x, .y = r.y + @round((r.h - tick_w) / 2), .w = tick_w, .h = tick_w };
    const s = w.item(id, box, now == .on);
    paintTick(w, box, now, s.hover);
    return s.clicked;
}

pub fn paintTick(w: *const Widgets, box: Rect, now: Ticked, hover: f32) void {
    const t = &w.theme.colors;
    w.p.fill(box, if (now == .on) t.accent else t.well);
    w.p.outline(.rect(box), if (now != .off) t.accent else paint.mix(t.lineStrong, t.accent, hover), 1);
    switch (now) {
        .off => {},
        .on => w.icon(box, 11, t.bg, icon.named("check")),
        .part => w.p.fill(.{ .x = box.x + 4, .y = box.y + 4, .w = box.w - 8, .h = box.h - 8 }, t.accent),
    }
}
