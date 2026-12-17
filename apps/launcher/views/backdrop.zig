//! The background: a grid lit from above, fading out towards the bottom.

const kit = @import("lib_ui");
const paint = kit.paint;

/// Over the ground of `r`. It stays where it is as the page scrolls.
pub fn draw(ui: *kit.Widgets, r: paint.Rect) void {
    const p = ui.p;
    const t = &ui.theme.colors;
    const from = p.mark();
    p.clip(r);
    defer p.unclip();
    const top: paint.Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = 340 };
    p.grid(top, paint.fade(t.second, 0.13), 34);
    p.light(.{ .x = r.x + 0.15 * r.w, .y = r.y - 80 }, 800, 320, paint.fade(t.accent, 0.16));
    p.light(.{ .x = r.x + 0.85 * r.w, .y = r.y - 60 }, 700, 300, paint.fade(t.hot, 0.22));
    p.fadeOut(from, top.y, top.bottom());
}
