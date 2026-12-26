//! A plugin's small picture of a texture or of what a step left. The screen may use it for longer.

const std = @import("std");
const usage = @import("lib_usage");
const gpu = @import("lib_gpu");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Preview = @This();
const gpa = usage.heap.named("render");

thing: Things.Thing,
of: *gpu.Views.View,

pub fn create(things: *Things, source: gpu.Views.Source, side: u32) error{ OutOfMemory, Closing }!Ui.Picture {
    const of = try (try things.display.graphics.viewsOf()).view(source, side);
    errdefer of.release();
    const p = try gpa.create(Preview);
    errdefer gpa.destroy(p);
    p.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .of = of };
    of.dropped = .{ .ctx = p, .func = dropped };
    try things.add(&p.thing);
    return .from(of);
}

/// It's only drawn while a window shows it, so there's nothing to stop.
fn end(_: *Things.Thing) void {}

fn dropped(ctx: *anyopaque) void {
    const p: *Preview = @ptrCast(@alignCast(ctx));
    p.thing.drop();
}

fn destroy(t: *Things.Thing) void {
    const p = t.as(Preview);
    p.of.release();
    gpa.destroy(p);
}
