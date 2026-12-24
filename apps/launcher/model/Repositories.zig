//! Where plugins come from: wraith.io, and what the player adds.

const std = @import("std");
const C = @import("shared_commands").Commands;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Repositories = @This();

m: *Model,

/// The player's looking at them.
is_open: bool = false,

list: Cached(C.Repository, "Wraith.Commands.Repository") = .{},

/// The address being typed.
typed: std.ArrayList(u8) = .empty,

adding: bool = false,

pub fn deinit(r: *Repositories) void {
    r.list.clear();
    r.typed.deinit(r.m.a);
}

pub fn show(r: *Repositories) void {
    r.is_open = true;
    r.load();
    r.m.changed();
}

pub fn close(r: *Repositories) void {
    r.is_open = false;
    r.typed.clearRetainingCapacity();
    r.m.changed();
}

/// Again, if they're shown.
pub fn load(r: *Repositories) void {
    const d = r.m.daemon orelse return;
    if (r.is_open) r.m.calls.askQuietly(d.repositories(), r, heard);
}

fn heard(r: *Repositories, answer: ?Calls.Answer(@TypeOf(C.Daemon.repositories(undefined)))) void {
    r.list.set(r.m.a, r.m.unit, answer orelse return);
    r.m.changed();
}

pub fn setTyped(r: *Repositories, text: []const u8) void {
    r.m.write(&r.typed, text);
    r.m.changed();
}

pub fn addTyped(r: *Repositories) void {
    r.add(r.typed.items);
}

pub fn entered(r: *Repositories, _: []const u8) void {
    r.addTyped();
}

pub fn addFolder(r: *Repositories) void {
    r.m.pick("A FOLDER WITH A REPOSITORY", .{ .what = .folder, .tag = "repositories" }, r, add);
}

fn add(r: *Repositories, address: []const u8) void {
    const d = r.m.daemon orelse return;
    if (r.adding or address.len == 0) return;
    r.adding = true;
    r.m.changed();
    _ = r.m.calls.ask(d.addRepository(address), r, added);
}

fn added(r: *Repositories, answer: ?C.Repository) void {
    r.adding = false;
    // What was typed stays, to be put right
    if (answer != null) r.typed.clearRetainingCapacity();
    r.load();
    r.m.changed();
}

pub fn remove(r: *Repositories, address: []const u8) void {
    const d = r.m.daemon orelse return;
    _ = r.m.calls.ask(d.removeRepository(address), r, removed);
}

fn removed(r: *Repositories, _: ?void) void {
    r.load();
}
