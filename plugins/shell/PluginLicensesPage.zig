//! A plugin's licences, its own and those of what it uses. Opened from Plugins.

const std = @import("std");
const io = @import("shared_builtin").io;
const wraith = @import("wraith");
const copied = @import("lib_memory").copied;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Licenses = @import("lib_view").Licenses(W.PluginLicense);

const PluginLicensesPage = @This();

pub const options: W.PanelOptions = .{ .key = .from("plugin licenses"), .title = .from("Plugin licences"), .icon = .from("scale"), .size = .{ .width = 900, .height = 600 }, .least = .{ .width = 480, .height = 240 }, .order = 32, .whileOpen = true };

api: W.Api,
a: std.mem.Allocator,

/// For the rest, as Plugins gives them on its own task.
lock: std.Io.Mutex = .init,

/// What `list` has.
arena: std.heap.ArenaAllocator,

list: Licenses = .{ .all = &.{} },

pub fn init(a: std.mem.Allocator, api: W.Api) PluginLicensesPage {
    return .{ .api = api, .a = a, .arena = .init(a) };
}

pub fn deinit(x: *PluginLicensesPage) void {
    x.arena.deinit();
}

/// Has it show copies of `all`.
pub fn give(x: *PluginLicensesPage, all: []const W.PluginLicense) !void {
    var arena: std.heap.ArenaAllocator = .init(x.a);
    errdefer arena.deinit();
    const copies = try arena.allocator().alloc(W.PluginLicense, all.len);
    for (all, copies) |one, *to| to.* = try copied(arena.allocator(), one);
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.arena.deinit();
    x.arena = arena;
    x.list = .{ .all = copies };
}

pub fn build(x: *PluginLicensesPage, a: std.mem.Allocator, ui: Ui.View) !void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    try x.list.build(a, ui, .init(x, open));
}

fn open(x: *PluginLicensesPage, url: []const u8) void {
    x.api.openLink(url);
}
