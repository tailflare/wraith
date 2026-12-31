//! An asset's animation or skeleton, with its bones.

const std = @import("std");
const wraith = @import("wraith");
const Animation = @import("../Animation.zig");
const Of = @import("views.zig").Of;
const Common = @import("../../Common.zig");
const ids = @import("../ids.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;

const Animated = @This();

common: *Common,
page: W.ToolPage,
animation: Animation,

/// Its title says it's a skeleton.
is_skeleton: bool = false,

/// For what's built, and a frame's text.
built: std.heap.ArenaAllocator,

said: std.heap.ArenaAllocator,

/// For its details, which outlast a frame's text.
detailed: std.heap.ArenaAllocator,

pub fn has(of: Of) bool {
    return of.hasAnimation();
}

pub fn open(v: *Animated, of: Of) !void {
    const s = of.common;
    v.* = .{ .common = s, .page = of.page, .animation = .init(s), .built = .init(s.a), .said = .init(s.a), .detailed = .init(s.a) };
    v.animation.show(of.asset.number, of.itemId(), if (of.item) |one| one.name.slice() else ids.nameOf(v.said.allocator(), of.asset.ids.slice()));
}

pub fn drop(v: *Animated) void {
    v.animation.deinit();
    v.page.drop();
    v.built.deinit();
    v.said.deinit();
    v.detailed.deinit();
    v.common.a.destroy(v);
}

pub fn seen(v: *Animated) void {
    v.animation.follow();
    if (!v.is_skeleton and v.animation.isSkeleton()) {
        v.is_skeleton = true;
        v.page.setTitle("Skeleton");
    }
    v.page.changed();
}

pub fn build(v: *Animated, ui: Ui.View, tools: Ui.View) void {
    _ = v.built.reset(.retain_capacity);
    v.animation.build(v.built.allocator(), ui, tools) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
    const parts = ui.with(.{ .key = .from("with bones") }).sides(0.75);
    parts.with(.{ .key = .from("animation") }).column().canvas(0, .init(v, draw));
    v.animation.bones.build(parts.with(.{ .key = .from("tree"), .spacing = 4 }).column());
}

fn draw(v: *Animated, d: Ui.Draw, all: Vec2f) void {
    _ = v.said.reset(.retain_capacity);
    v.animation.draw(v.said.allocator(), d, all);
}

pub fn hasDetails(_: *Animated) bool {
    return true;
}

pub fn details(v: *Animated, ui: Ui.View) void {
    _ = v.detailed.reset(.retain_capacity);
    const a = v.detailed.allocator();
    v.animation.describe(a, .init(ui, a, v.common, null));
}
