//! An asset's picture.

const std = @import("std");
const wraith = @import("wraith");
const Facts = @import("../../Facts.zig");
const Of = @import("views.zig").Of;
const Common = @import("../../Common.zig");
const Texture = @import("../Texture.zig");
const ids = @import("../ids.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;
const skry = wraith.skry;

const Pictured = @This();

common: *Common,
page: W.ToolPage,
number: u32,
item: u64,

/// The last one's, till its own's there.
texture: *Texture,

layers: []const skry.String,
layer: u32 = 0,

/// For its name and `layers`.
arena: std.heap.ArenaAllocator,

name: []const u8,

/// For what's built, and a frame's text.
built: std.heap.ArenaAllocator,

said: std.heap.ArenaAllocator,

/// For its details, which outlast a frame's text.
detailed: std.heap.ArenaAllocator,

pub fn has(of: Of) bool {
    return of.hasPicture();
}

pub fn open(v: *Pictured, of: Of) !void {
    const a = of.common.a;
    var arena: std.heap.ArenaAllocator = .init(a);
    errdefer arena.deinit();
    const text = arena.allocator();
    var layers: []const skry.String = &.{};
    if (of.item) |one| {
        const copy = try text.alloc(skry.String, one.layers.len);
        for (copy, one.layers.slice()) |*to, l| to.* = .from(try text.dupe(u8, l.slice()));
        layers = copy;
    }
    const name = try text.dupe(u8, if (of.item) |one| one.name.slice() else ids.nameOf(text, of.asset.ids.slice()));
    v.* = .{ .common = of.common, .page = of.page, .number = of.asset.number, .item = of.itemId(), .texture = try of.common.takeTexture(), .layers = layers, .arena = arena, .name = name, .built = .init(a), .said = .init(a), .detailed = .init(a) };
    v.show();
}

pub fn drop(v: *Pictured) void {
    v.common.giveTexture(v.texture);
    v.page.drop();
    v.arena.deinit();
    v.built.deinit();
    v.said.deinit();
    v.detailed.deinit();
    v.common.a.destroy(v);
}

fn show(v: *Pictured) void {
    _ = v.said.reset(.retain_capacity);
    const name = if (v.layers.len > 1) units.say(v.said.allocator(), "{s}_{s}", .{ v.name, v.layers[v.layer].slice() }) else v.name;
    v.texture.show(v.number, v.item, v.layer, name);
}

fn setLayer(v: *Pictured, to: u32) void {
    v.layer = to;
    v.show();
}

/// It doesn't say when it's there.
pub fn seen(v: *Pictured) void {
    v.page.changed();
}

pub fn build(v: *Pictured, ui: Ui.View, tools: Ui.View) void {
    _ = v.built.reset(.retain_capacity);
    if (v.layers.len > 1) tools.with(.{ .key = .from("layer"), .width = 110, .tip = .from("Which picture") }).choice("", v.layers, v.layer, .init(v, setLayer));
    v.texture.build(v.built.allocator(), ui, tools) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
    ui.with(.{ .key = .from("picture") }).canvas(0, .init(v, draw));
}

fn draw(v: *Pictured, d: Ui.Draw, all: Vec2f) void {
    _ = v.said.reset(.retain_capacity);
    _ = v.texture.draw(v.said.allocator(), d, all);
}

pub fn hasDetails(_: *Pictured) bool {
    return true;
}

pub fn details(v: *Pictured, ui: Ui.View) void {
    _ = v.detailed.reset(.retain_capacity);
    const a = v.detailed.allocator();
    const f: Facts = .init(ui, a, v.common, null);
    if (v.layers.len > 1) f.say("Layer", .plain, v.layers[v.layer].slice());
    v.texture.describe(a, f);
}
