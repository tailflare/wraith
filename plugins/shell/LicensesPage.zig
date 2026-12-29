//! The Licences window: what Wraith uses, and whose it is. Opened from About.

const std = @import("std");
const licenses = @import("shared_licenses");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Licenses = @import("lib_view").Licenses(licenses.License);
const W = wraith.Wraith;
const String = wraith.skry.String;

const LicensesPage = @This();

pub const options: W.PanelOptions = .{ .key = .from("licenses"), .title = .from("Licences"), .icon = .from("scale"), .size = .{ .width = 900, .height = 600 }, .least = .{ .width = 480, .height = 240 }, .order = 31, .whileOpen = true };

api: W.Api,
list: Licenses = .{ .all = &licenses.all },

pub fn deinit(_: *LicensesPage) void {}

pub fn build(x: *LicensesPage, a: std.mem.Allocator, ui: Ui.View) !void {
    try x.list.build(a, ui, .init(x, open));
}

fn open(x: *LicensesPage, url: []const u8) void {
    x.api.openLink(url);
}
