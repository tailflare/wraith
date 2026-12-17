//! The Settings window.

const std = @import("std");
const wraith = @import("wraith");
const Settings = @import("shared_settings");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const SettingsPage = @This();

pub const options: W.PanelOptions = .{ .key = .from("settings"), .title = .from("Settings"), .icon = .from("settings"), .size = .{ .width = 880, .height = 600 }, .least = .{ .width = 560, .height = 300 }, .order = 20 };

settings: Settings,

pub fn deinit(x: *SettingsPage) void {
    x.settings.deinit();
}

pub fn build(x: *SettingsPage, _: std.mem.Allocator, ui: Ui.View) !void {
    x.settings.build(ui);
}
