//! Wraith's ghost coming up in a bottom corner with a note, then going again. The mouse goes through it.

const std = @import("std");
const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const motion = @import("../draw/motion.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Rect = paint.Rect;

const Peek = @This();

/// In seconds.
const in = 0.6;
const stays = 8;
const out = 0.45;

const side = 190;

/// How much of the ghost stays under the edge.
const under = 26;

const note_w = 260;

/// From the corner to its note's.
const note_at: struct { x: f32, y: f32 } = .{ .x = 146, .y = 128 };

/// How far up from the corner nothing else should be.
pub const high = 240;

/// Both must outlive it. Keys and icons in `text` are drawn.
title: []const u8,
text: []const u8,

is_left: bool,

age: f32 = 0,

/// How long it's been going, and how far up it was.
going: ?struct { age: f32 = 0, from: f32 } = null,

pub fn leave(p: *Peek) void {
    if (p.going != null) return;
    const from = p.up();
    p.going = .{ .from = from };
}

pub fn isGone(p: *const Peek) bool {
    return if (p.going) |g| g.age >= out else false;
}

fn step(p: *Peek, seconds: f32) void {
    if (p.going) |*g| {
        g.age += seconds;
        return;
    }
    p.age += seconds;
    if (p.age >= in + stays) p.leave();
}

/// 0 is under the edge and 1 where it stays, a little past which it goes first.
fn up(p: *const Peek) f32 {
    if (p.going) |g| {
        const t = @min(1, g.age / out);
        return g.from * (1 - t * t);
    }
    const t = @min(1, p.age / in) - 1;
    const past = 1.3;
    return 1 + (past + 1) * t * t * t + past * t * t;
}

/// Call each frame, outside any window.
pub fn draw(p: *Peek, w: *Widgets, all: Rect) void {
    p.step(@min(w.step, 0.25));
    if (p.isGone()) return;
    const t = &w.theme.colors;
    const back = w.p;
    defer w.p = back;
    w.p = w.painter(c.ImGui_GetForegroundDrawListEx(c.ImGui_GetMainViewport()).?);
    const from = w.p.mark();
    const now = p.up();
    const down = if (motion.isReduced()) 0 else (1 - now) * high;
    const bottom = all.bottom() + down;

    var title = w.display(13, 1.5).in(t.text);
    title.caps = true;
    const text = w.marked(w.body(16).in(t.soft));
    const block: paint.Block = .{ .room = note_w - 32, .fit = .wrap };
    const text_h = @ceil(text.measure(block, p.text).y);
    const h = 14 + 20 + 5 + text_h + 16;
    const r: Rect = .{ .x = @round(if (p.is_left) all.x + note_at.x else all.right() - note_at.x - note_w), .y = @round(bottom - note_at.y - h), .w = note_w, .h = h };
    const shape: paint.Shape = .cut(r, 14, 14);
    w.p.glow(shape.slice(), paint.fade(t.accent, 0.45), 24);
    w.p.fillShape(shape, paint.fade(t.card, 0.98));
    w.p.outline(shape, t.lineOn, 1);
    w.p.textIn(title, .{ .x = r.x + 16, .y = r.y + 14, .w = r.w - 32, .h = 20 }, .left, p.title);
    _ = w.p.block(text, r.x + 16, r.y + 14 + 25, block, p.text);
    w.mascot(.{ .x = if (p.is_left) all.x + side / 2 else all.right() - side / 2, .y = bottom + under - side / 2 }, side, .{ .shadow = false });
    if (motion.isReduced()) w.p.dim(from, std.math.clamp(now, 0, 1));
}

const tests = struct {
    test "it comes up, stays, and goes from where it is" {
        var p: Peek = .{ .title = "", .text = "", .is_left = true };
        try std.testing.expectApproxEqAbs(0, p.up(), 0.001);
        p.step(in);
        try std.testing.expectEqual(1, p.up());
        p.step(stays - 0.1);
        try std.testing.expectEqual(null, p.going);
        p.step(0.2);
        try std.testing.expect(p.going != null and !p.isGone());
        p.step(out);
        try std.testing.expect(p.isGone());
        var early: Peek = .{ .title = "", .text = "", .is_left = true };
        early.step(in * 0.3);
        const was = early.up();
        early.leave();
        try std.testing.expectEqual(was, early.up());
    }
};

test {
    _ = tests;
}
