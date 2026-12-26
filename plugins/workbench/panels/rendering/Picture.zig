//! One of the game's textures, opened: as it is now, to look at and export.

const std = @import("std");
const lib_view = @import("lib_view");
const names = @import("names.zig");
const Described = @import("../../Described.zig").Described;
const Facts = @import("../../places/Facts.zig");
const Shared = @import("../../Shared.zig");
const Texture = @import("../assets/Texture.zig");
const units = @import("../../units.zig");
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const Picture = @This();

view: Described(Picture),
shared: *Shared,
what: W.SeenTexture = undefined,
texture: Texture,
title: Text = .{},

/// For a frame's text.
said: std.heap.ArenaAllocator,

pub fn open(p: *Picture, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .texture = .init(shared), .said = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("game texture"), .title = .from("Texture"), .icon = .from("image"), .document = true });
}

pub fn close(p: *Picture) void {
    p.view.close();
    p.texture.deinit();
    p.title.deinit();
    p.said.deinit();
}

pub fn shows(p: *const Picture, what: W.SeenTexture) bool {
    return p.what.handle == what.handle;
}

pub fn show(p: *Picture, what: W.SeenTexture) void {
    p.what = what;
    _ = p.said.reset(.retain_capacity);
    const a = p.said.allocator();
    p.title.set(p.shared.a, names.titleOf(a, &what)) catch return;
    p.view.page.entitle(p.title.get());
    // Its handle keeps those just like it apart
    const name = units.say(a, "{s} {X}", .{ names.titleOf(a, &what), what.handle });
    // The alpha of one that's drawn into is often 0
    p.texture.showView(p.shared.api.graphics().view(what.handle), .{ .texture = what.handle }, !what.target, p.shared.flips_textures, name);
}

pub fn used(p: *Picture) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

pub fn build(p: *Picture, a: std.mem.Allocator, in: Ui.View) !void {
    const ui = in.with(.{ .spacing = 0 }).column();
    const tools = ui.with(.{ .key = .from("tools"), .spacing = 6, .padding = 5 }).flow();
    try p.texture.build(a, ui, tools);
    ui.with(.{ .key = .from("picture") }).canvas(0, .init(p, draw));
}

pub fn seen(p: *Picture) void {
    // It doesn't say when it's there
    p.view.changed();
}

fn draw(p: *Picture, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    _ = p.texture.draw(p.said.allocator(), d, all);
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Picture = @ptrCast(@alignCast(ctx));
    const f: Facts = .init(ui, a, p.shared, null);
    _ = f.heading("A texture of the game's", names.titleOf(a, &p.what));
    // As it was when it was opened, so without what's changed since
    var what = p.what;
    what.draws = .none;
    what.uses = 0;
    what.writes = 0;
    try names.texture(f, &what);
    p.texture.inspect(a, f);
}
