//! An asset's sound.

const std = @import("std");
const wraith = @import("wraith");
const Facts = @import("../../Facts.zig");
const Of = @import("views.zig").Of;
const Common = @import("../../Common.zig");
const Sound = @import("../Sound.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;

const Heard = @This();

common: *Common,
page: W.ToolPage,
sound: Sound,

/// For what's built, and a frame's text.
built: std.heap.ArenaAllocator,

said: std.heap.ArenaAllocator,

/// For its details, which outlast a frame's text.
detailed: std.heap.ArenaAllocator,

pub fn has(of: Of) bool {
    return of.hasSound();
}

pub fn open(v: *Heard, of: Of) !void {
    const s = of.common;
    v.* = .{ .common = s, .page = of.page, .sound = .init(s), .built = .init(s.a), .said = .init(s.a), .detailed = .init(s.a) };
    v.sound.show(of.asset.number, of.itemId(), Sound.nameOf(v.said.allocator(), of.asset.ids.slice(), if (of.item) |one| one.name.slice() else ""));
}

pub fn drop(v: *Heard) void {
    v.sound.deinit();
    v.page.drop();
    v.built.deinit();
    v.said.deinit();
    v.detailed.deinit();
    v.common.a.destroy(v);
}

/// It's opened and played by tasks.
pub fn seen(v: *Heard) void {
    v.page.changed();
}

pub fn build(v: *Heard, ui: Ui.View, tools: Ui.View) void {
    _ = v.built.reset(.retain_capacity);
    v.sound.build(v.built.allocator(), ui, tools) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
    ui.with(.{ .key = .from("sound") }).canvas(0, .init(v, draw));
}

fn draw(v: *Heard, d: Ui.Draw, all: Vec2f) void {
    _ = v.said.reset(.retain_capacity);
    v.sound.draw(v.said.allocator(), d, all);
}

pub fn hasDetails(_: *Heard) bool {
    return true;
}

pub fn details(v: *Heard, ui: Ui.View) void {
    _ = v.detailed.reset(.retain_capacity);
    const a = v.detailed.allocator();
    v.sound.describe(a, .init(ui, a, v.common, null));
}
