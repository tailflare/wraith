//! A plugin's `Wraith.TextureView`, one of its `Things`. The screen may use its picture for longer.

const std = @import("std");
const usage = @import("lib_usage");
const gpu = @import("lib_gpu");
const math = @import("lib_math");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const TextureView = @This();
const Views = gpu.Views;
const gpa = usage.heap.named("render");

thing: Things.Thing,
of: *Views.View,

pub fn create(things: *Things, source: Views.Source) error{ OutOfMemory, Closing }!W.TextureView {
    const of = try (try things.display.graphics.viewsOf()).view(source, 0);
    errdefer of.release();
    const v = try gpa.create(TextureView);
    errdefer gpa.destroy(v);
    v.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .of = of };
    try things.add(&v.thing);
    return .from(v);
}

/// It's only drawn while a window shows it, so there's nothing to stop.
fn end(_: *Things.Thing) void {}

fn destroy(t: *Things.Thing) void {
    const v = t.as(TextureView);
    v.of.release();
    gpa.destroy(v);
}

// `Wraith.TextureView`

pub fn drop(v: *TextureView) void {
    v.thing.drop();
}

pub fn info(v: *TextureView) skry.Opt(W.ViewInfo) {
    const x = v.of.take() orelse {
        v.of.ask();
        return .none;
    };
    defer x.release();
    const w = &x.of;
    return .from(W.ViewInfo{ .size = .{ .width = w.full[0], .height = w.full[1] }, .levels = if (v.of.source == .copy) 1 else w.levels, .format = if (w.format) |f| .from(f) else .none, .data = w.isData() });
}

pub fn draw(v: *TextureView, on: Ui.Draw, at: math.Vec2f, size: math.Vec2f, look: W.ImageEdit, sharp: bool) void {
    var looked: Views.Shown = .{ .of = v.of, .look = .{
        .level = look.level.get() orelse 0,
        .channels = .{ look.red, look.green, look.blue, look.alpha },
        .exposure = look.exposure,
        .flip = look.isFlipped,
        .stretch = look.isStretched,
        .clip = look.isClipped,
    } };
    on.picture(.from(&looked), at, size, 0xFFFFFFFF, sharp);
}

pub fn range(v: *TextureView) skry.Opt(W.ViewRange) {
    const r = v.of.getTold(.range).range orelse return .none;
    return .from(W.ViewRange{ .least = vec(r.least), .most = vec(r.most) });
}

pub fn pixel(v: *TextureView, x: u32, y: u32) skry.Opt(math.Vec4f) {
    return .from(vec((v.of.getTold(.{ .at = .{ x, y } }).pixel orelse return .none).is));
}

pub fn problem(v: *TextureView) []const u8 {
    return switch (v.of.why() orelse return "") {
        error.Unsupported => "This kind of texture can't be shown.",
        error.OutOfMemory => "Out of memory.",
        error.DeviceLost => "The game's graphics device is lost.",
        error.OtherGpu => "The game uses a different GPU than Wraith.",
        error.Failed => "It couldn't be drawn. The game may have freed it.",
    };
}

fn vec(c: [4]f32) math.Vec4f {
    return .{ .x = c[0], .y = c[1], .z = c[2], .w = c[3] };
}
