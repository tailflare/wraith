//! A plugin's `Wraith.TextureView`, one of its `Things`. The screen may use its picture for longer.

const std = @import("std");
const usage = @import("lib_usage");
const gpu = @import("lib_gpu");
const math = @import("lib_math");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Space = @import("../scene/Space.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const TextureView = @This();
const Views = gpu.Views;
const gpa = usage.heap.named("render");

thing: Things.Thing,

/// Only the first, unless it's a whole cube.
of: [6]?*Views.View,

pub fn create(things: *Things, source: Views.Source) error{ OutOfMemory, Closing }!W.TextureView {
    return createOf(things, &.{source});
}

/// Of one or six, which are its from here, even if it fails.
pub fn createWith(things: *Things, views: []const *Views.View) error{ OutOfMemory, Closing }!W.TextureView {
    var of: [6]?*Views.View = @splat(null);
    for (views, of[0..views.len]) |x, *to| to.* = x;
    errdefer for (views) |x| x.release();
    const v = try gpa.create(TextureView);
    errdefer gpa.destroy(v);
    v.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .of = of };
    try things.add(&v.thing);
    return .from(v);
}

pub fn createCube(things: *Things, handle: u64, layer: u32) error{ OutOfMemory, Closing }!W.TextureView {
    var sources: [6]Views.Source = undefined;
    for (&sources, 0..) |*to, i| to.* = .{ .texture = .{ .handle = handle, .layer = layer +| @as(u32, @intCast(i)) } };
    return createOf(things, &sources);
}

fn createOf(things: *Things, sources: []const Views.Source) error{ OutOfMemory, Closing }!W.TextureView {
    const views = try things.display.graphics.viewsOf();
    var of: [6]*Views.View = undefined;
    for (sources, of[0..sources.len], 0..) |source, *to, i| to.* = views.view(source, 0) catch |err| {
        for (of[0..i]) |x| x.release();
        return err;
    };
    return createWith(things, of[0..sources.len]);
}

fn first(v: *const TextureView) *Views.View {
    return v.of[0].?;
}

/// Null if it isn't a whole cube.
fn sides(v: *const TextureView) ?[6]*Views.View {
    var out: [6]*Views.View = undefined;
    for (v.of, &out) |of, *to| to.* = of orelse return null;
    return out;
}

/// It's only drawn while a window shows it, so there's nothing to stop.
fn end(_: *Things.Thing) void {}

fn destroy(t: *Things.Thing) void {
    const v = t.as(TextureView);
    for (v.of) |of| if (of) |x| x.release();
    gpa.destroy(v);
}

// `Wraith.TextureView`

pub fn drop(v: *TextureView) void {
    v.thing.drop();
}

pub fn info(v: *TextureView) skry.Opt(W.ViewInfo) {
    const of = v.first();
    var all = true;
    for (v.of) |one| if (one) |side| {
        if (side.take()) |x| x.release() else {
            side.ask();
            all = false;
        }
    };
    const x = if (all) of.take() orelse return .none else return .none;
    defer x.release();
    const w = &x.of;
    return .from(W.ViewInfo{ .size = .{ .width = w.full[0], .height = w.full[1] }, .levels = if (of.source == .copy) 1 else w.levels, .format = if (w.format) |f| .from(f) else .none, .data = w.isData() });
}

pub fn draw(v: *TextureView, on: Ui.Draw, at: math.Vec2f, size: math.Vec2f, look: W.ImageEdit, sharp: bool) void {
    var shown: Views.Shown = .{ .of = v.first(), .look = lookOf(look) };
    on.picture(.from(&shown), at, size, 0xFFFFFFFF, sharp);
}

pub fn drawCube(v: *TextureView, on: Ui.Draw, at: math.Vec2f, size: math.Vec2f, look: W.ImageEdit, how: W.CubeLook, sharp: bool) void {
    if (!(size.x > 0 and size.y > 0)) return;
    var shown: Views.ShownCube = .{ .sides = v.sides() orelse return, .look = lookOf(look), .how = cubeOf(&how, size, look.isFlipped), .sharp = sharp };
    // It's drawn as big as it is there
    on.picture(.from(&shown), at, size, 0xFFFFFFFF, true);
}

fn lookOf(look: W.ImageEdit) Views.Look {
    return .{
        .level = look.level.get() orelse 0,
        .channels = .{ look.red, look.green, look.blue, look.alpha },
        .exposure = look.exposure,
        .flip = look.isFlipped,
        .stretch = look.isStretched,
        .clip = look.isClipped,
    };
}

fn cubeOf(how: *const W.CubeLook, size: math.Vec2f, flip: bool) gpu.Cube {
    const up = Space.axis(how.up);
    var c: gpu.Cube = .{ .shape = switch (how.shape) {
        .ball => .ball,
        .unfolded => .unfolded,
        else => .inside,
    }, .yaw = how.yaw, .pitch = how.pitch, .field = how.fieldOfView, .up = .{ @floatCast(up.x), @floatCast(up.y), @floatCast(up.z) }, .flip = flip };
    c.at = if (how.whole.x > 0 and how.whole.y > 0)
        .{ .from = .{ how.from.x / size.x, how.from.y / size.y }, .whole = .{ how.whole.x / size.x, how.whole.y / size.y } }
    else
        gpu.Cube.fitted(c.shape, .{ size.x, size.y });
    return c;
}

pub fn range(v: *TextureView) skry.Opt(W.ViewRange) {
    var least: [4]f32 = @splat(std.math.inf(f32));
    var most: [4]f32 = @splat(-std.math.inf(f32));
    var all = true;
    // Each is asked for
    for (v.of) |of| {
        const r = (of orelse break).getTold(.range).range orelse {
            all = false;
            continue;
        };
        for (&least, &most, r.least, r.most) |*l, *m, a, b| {
            l.* = @min(l.*, a);
            m.* = @max(m.*, b);
        }
    }
    return if (all) .from(W.ViewRange{ .least = vec(least), .most = vec(most) }) else .none;
}

pub fn pixel(v: *TextureView, x: u32, y: u32) skry.Opt(math.Vec4f) {
    return .from(vec((v.first().getTold(.{ .at = .{ x, y } }).pixel orelse return .none).is));
}

pub fn cubePixel(v: *TextureView, at: math.Vec2f, size: math.Vec2f, look: W.ImageEdit, how: W.CubeLook) skry.Opt(W.CubePixel) {
    const views = v.sides() orelse return .none;
    const side = side: {
        const x = views[0].take() orelse return .none;
        defer x.release();
        break :side x.of.size[0];
    };
    const around = cubeOf(&how, size, look.isFlipped).around(.{ size.x, size.y }, @floatFromInt(side));
    const spot = gpu.Cube.spotAt(&around, .{ at.x, at.y }) orelse return .none;
    const p = spot.pixel(side);
    const told = views[spot.side].getTold(.{ .at = p }).pixel;
    return .from(W.CubePixel{ .side = spot.side, .x = p[0], .y = p[1], .value = if (told) |t| (if (std.meta.eql(t.at, p)) .from(vec(t.is)) else .none) else .none });
}

pub fn problem(v: *TextureView) []const u8 {
    const why = for (v.of) |of| {
        if ((of orelse return "").why()) |x| break x;
    } else return "";
    return switch (why) {
        error.Unsupported => "This kind of texture can't be shown.",
        error.OutOfMemory => "Out of memory.",
        error.DeviceLost => "The game's graphics device is lost.",
        error.OtherGpu => if (v.first().source == .image) "Direct3D can't show this picture." else "The game uses a different GPU than Wraith.",
        error.Gone => "The game has freed it.",
        error.Failed => "It couldn't be drawn.",
    };
}

fn vec(c: [4]f32) math.Vec4f {
    return .{ .x = c[0], .y = c[1], .z = c[2], .w = c[3] };
}
