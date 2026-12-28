//! Which of wraith.io's games one added by hand is.

const std = @import("std");
const C = @import("shared_commands").Commands;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Linking = @This();

m: *Model,

/// The game it's asked of, or empty.
id: std.ArrayList(u8) = .empty,

list: Cached(C.SiteGame, "Wraith.Commands.SiteGame") = .{},

/// The search, as typed.
find: std.ArrayList(u8) = .empty,

/// The one picked, or empty.
chosen: std.ArrayList(u8) = .empty,

pub fn deinit(l: *Linking) void {
    l.id.deinit(l.m.a);
    l.find.deinit(l.m.a);
    l.chosen.deinit(l.m.a);
    l.list.clear();
}

/// Asks which game `id` is.
pub fn show(l: *Linking, id: []const u8) void {
    const d = l.m.daemon orelse return;
    const g = l.m.gameOf(id) orelse return;
    l.m.write(&l.id, id);
    l.m.write(&l.chosen, g.game.optional() orelse "");
    l.find.clearRetainingCapacity();
    _ = l.m.calls.ask(d.siteGames(), l, heard);
    l.m.changed();
}

pub fn close(l: *Linking) void {
    l.id.clearRetainingCapacity();
    l.m.changed();
}

fn heard(l: *Linking, answer: ?Calls.Answer(@TypeOf(C.Daemon.siteGames(undefined)))) void {
    // Why there's none is said already
    if (answer) |list| l.list.set(l.m.a, l.m.unit, list) else if (!l.list.heard) l.close();
    l.m.changed();
}

pub fn setFind(l: *Linking, text: []const u8) void {
    l.m.write(&l.find, text);
    l.m.changed();
}

pub fn choose(l: *Linking, id: []const u8) void {
    l.m.write(&l.chosen, id);
    l.m.changed();
}

pub fn use(l: *Linking) void {
    if (l.chosen.items.len > 0) l.link(l.chosen.items);
}

/// It's none of them.
pub fn unlink(l: *Linking) void {
    l.link(null);
}

/// The games are asked for again as the daemon says they've changed.
fn link(l: *Linking, game: ?[]const u8) void {
    const d = l.m.daemon orelse return;
    _ = l.m.calls.ask(d.linkGame(l.id.items, game), l, linked);
    l.close();
}

fn linked(_: *Linking, _: ?void) void {}
