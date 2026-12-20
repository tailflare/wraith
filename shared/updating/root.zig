//! How installing and updating Wraith look, for setup and the launcher: a neon floor, the ghost, and a progress bar.

const std = @import("std");
const kit = @import("lib_ui");
const gpu = @import("lib_gpu");

const paint = kit.paint;
const Rect = paint.Rect;
const Vec2f = @import("lib_math").Vec2f;
const fade = paint.fade;

/// What the whole screen says.
pub const Shown = struct {
    heading: []const u8,
    line: []const u8 = "",

    /// What's being done, under the bar.
    step: []const u8 = "",

    /// From 0 to 1, or null if it can't be told.
    done: ?f32 = null,
};

/// The whole of `r`, as the launcher shows an update.
pub fn draw(ui: *kit.Widgets, logo: *gpu.Image, r: Rect, s: Shown) void {
    backdrop(ui, r);
    const middle = r.x + r.w / 2;
    const side = @min(190, r.h * 0.32);
    const top = r.y + r.h * 0.12;
    mascot(ui, logo, .{ .x = middle, .y = top + side / 2 }, side);
    var y = top + side + 24;
    y = heading(ui, middle, y, s.heading);
    if (s.line.len > 0) y = line(ui, middle, y + 8, s.line);
    const w = @min(460, r.w - 80);
    progress(ui, .{ .x = middle - w / 2, .y = y + 26, .w = w, .h = 10 }, s.done, s.step);
}

/// A dark sky with a glow, and a grid floor running towards it.
pub fn backdrop(ui: *kit.Widgets, r: Rect) void {
    const t = &ui.theme.colors;
    const p = ui.p;
    p.fill(r, t.bg);
    p.clip(r);
    defer p.unclip();
    p.light(.{ .x = r.x + r.w / 2, .y = r.y + r.h * 0.35 }, r.w * 0.75, r.h * 0.65, fade(t.second, 0.3));

    const horizon = r.y + r.h * 0.6;
    const deep = r.bottom() - horizon;
    const middle = r.x + r.w / 2;
    const color = fade(t.second, 0.35);
    const from = p.mark();
    const cell = 44;
    // Each line meets the others far off, and spreads out towards us
    const across: i32 = @intFromFloat(@ceil(r.w / cell));
    var i: i32 = -across;
    while (i <= across) : (i += 1) {
        const x: f32 = @floatFromInt(i * cell);
        p.line(.{ .x = middle + x * 0.2, .y = horizon }, .{ .x = middle + x * 1.6, .y = r.bottom() }, color, 1);
    }
    // Rows coming nearer, nearer ones further apart
    const moved: f32 = @floatCast(@mod(ui.time / 2.4, 1));
    for (0..24) |n| {
        const far = @as(f32, @floatFromInt(n)) + 1 - moved;
        if (far <= 0) continue;
        const y = horizon + deep / far;
        if (y > r.bottom()) continue;
        p.line(.{ .x = r.x, .y = y }, .{ .x = r.right(), .y = y }, color, 1);
    }
    // Lost in the distance
    p.fadeOut(from, r.bottom(), horizon);
}

/// The ghost, floating at `at`, `side` across.
pub fn mascot(ui: *kit.Widgets, logo: *gpu.Image, at: Vec2f, side: f32) void {
    const t = &ui.theme.colors;
    const p = ui.p;
    const bob: f32 = @floatCast(@sin(@mod(ui.time / 3, 1) * std.math.tau));
    p.light(.{ .x = at.x, .y = at.y + side * 0.55 }, side * 0.45, side * 0.08 * (1.1 - 0.2 * bob), fade(t.accent, 0.25));
    const r: Rect = .{ .x = at.x - side / 2, .y = at.y - side / 2 - 4 * bob, .w = side, .h = side };
    ui.picture(p, .{ .image = logo }, paint.Shape.rect(r).slice(), r, 0xFFFFFFFF, false);
}

/// Big and glowing, centred on `middle`. Returns where it ends.
pub fn heading(ui: *kit.Widgets, middle: f32, y: f32, text: []const u8) f32 {
    var s = ui.display(28, 5);
    s.glow = .{ .color = fade(ui.theme.colors.second, 0.6), .radius = 16 };
    const w = 1200;
    ui.p.textIn(s, .{ .x = middle - w / 2, .y = y, .w = w, .h = 36 }, .center, text);
    return y + 36;
}

/// Under a heading, wrapping if it's long. Returns where it ends.
pub fn line(ui: *kit.Widgets, middle: f32, y: f32, text: []const u8) f32 {
    const s = ui.body(15).in(ui.theme.colors.soft);
    const w = 560;
    return y + ui.p.block(s, middle - w / 2, y, .{ .room = w, .fit = .wrap, .side = .center }, text).y;
}

/// How far it's got, with `step` and the percent under it. One that can't be told runs back and forth.
pub fn progress(ui: *kit.Widgets, r: Rect, done: ?f32, step: []const u8) void {
    const t = &ui.theme.colors;
    const p = ui.p;
    p.fill(r, t.well);
    p.outline(.rect(r), t.lineStrong, 1);
    const in = r.inset(1);
    const stops = [_]paint.Stop{ .{ .at = 0, .color = t.second }, .{ .at = 1, .color = t.accent } };
    const time: f32 = @floatCast(@mod(ui.time / 1.6, 1));
    if (done) |d| {
        const full: Rect = .{ .x = in.x, .y = in.y, .w = in.w * std.math.clamp(d, 0, 1), .h = in.h };
        p.across(full, &stops);
        // A sweep of light along it
        p.clip(full);
        const sweep = 60;
        const x = full.x - sweep + (full.w + sweep) * time;
        p.across(.{ .x = x, .y = full.y, .w = sweep, .h = full.h }, &.{ .{ .at = 0, .color = fade(0xFFFFFFFF, 0) }, .{ .at = 0.5, .color = fade(0xFFFFFFFF, 0.5) }, .{ .at = 1, .color = fade(0xFFFFFFFF, 0) } });
        p.unclip();
    } else {
        const w = in.w * 0.3;
        const swing = (1 - @cos(time * std.math.tau)) / 2;
        p.across(.{ .x = in.x + (in.w - w) * swing, .y = in.y, .w = w, .h = in.h }, &stops);
    }
    const small = ui.mono(13).in(t.dim);
    const under: Rect = .{ .x = r.x, .y = r.bottom() + 10, .w = r.w, .h = 18 };
    p.textIn(small, under, .left, step);
    if (done) |d| {
        var buf: [8]u8 = undefined;
        p.textIn(small, under, .right, std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(std.math.clamp(d, 0, 1) * 100)))}) catch "");
    }
}
