//! One of the game's textures in a tab of its own, to look at and export.

const std = @import("std");
const names = @import("names.zig");
const Facts = @import("plugins_shared").Facts;
const Opened = @import("../../Opened.zig");
const Shared = @import("../../Shared.zig");
const Texture = @import("plugins_shared").Texture;
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const Picture = @This();

pub const subject = "wraith.workbench.texture";
pub const label = "Picture";
pub const icon = "image";

pub const To = W.SeenTexture;

in: *Opened,
shared: *Shared,
what: W.SeenTexture,
texture: Texture,

/// Reset before each use.
said: std.heap.ArenaAllocator,

/// Only the workbench knows which texture to open, so `to` is required.
pub fn open(p: *Picture, in: *Opened, to: ?To) !void {
    const shared = in.shared;
    p.* = .{ .in = in, .shared = shared, .what = to orelse return error.NotFound, .texture = .init(&shared.common), .said = .init(shared.a) };
    p.show(p.what);
}

pub fn close(p: *Picture) void {
    p.texture.deinit();
    p.said.deinit();
}

pub fn shows(p: *const Picture, what: W.SeenTexture) bool {
    return p.what.handle == what.handle;
}

fn show(p: *Picture, what: W.SeenTexture) void {
    const a = p.said.allocator();
    // The handle tells identical textures apart
    const name = units.say(a, "{s} {X}", .{ names.titleOf(a, &what), what.handle });
    // A render target's alpha is often 0
    p.texture.showTexture(&what, !what.target, p.shared.common.flips_textures, name);
}

pub fn build(p: *Picture, a: std.mem.Allocator, ui: Ui.View, tools: Ui.View) !void {
    try p.texture.build(a, ui, tools);
    ui.with(.{ .key = .from("picture") }).canvas(0, .init(p, draw));
}

pub fn seen(p: *Picture) void {
    // It doesn't say when it's ready
    p.in.changed();
}

fn draw(p: *Picture, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    _ = p.texture.draw(p.said.allocator(), d, all);
}

pub fn details(p: *Picture, a: std.mem.Allocator, ui: Ui.View) !void {
    const f: Facts = .init(ui, a, &p.shared.common, null);
    _ = f.heading("A texture of the game's", names.titleOf(a, &p.what));
    // As it was when opened, so leave out the counts that change
    var what = p.what;
    what.draws = .none;
    what.uses = 0;
    what.writes = 0;
    try names.texture(f, &what);
    p.texture.describe(a, f);
}
