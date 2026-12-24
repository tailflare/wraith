//! Picking a file, in a dialog as tools and the launcher have it.

const std = @import("std");
const kit = @import("lib_ui");
const Picker = @import("lib_picker").Picker;
const Ui = kit.Ui;

pub var what: Picker.What = .open;

var a: std.mem.Allocator = undefined;
var panel: ?*kit.Panel = null;
var picker: *Picker = undefined;

pub fn open(from: std.mem.Allocator) !void {
    a = from;
    picker = try .create(a, .{
        .what = what,
        .kinds = if (what == .folder) &.{} else &.{ .{ .name = "Plugins", .extensions = &.{"wrp"} }, .{ .name = "Programs", .extensions = &.{ "exe", "dll" } } },
        .start = if (what == .folder) "C:\\Windows" else "C:\\Windows\\example",
        .places = &.{.{ .name = "Game", .icon = "gamepad-2", .path = "C:\\Windows" }},
    }, .{ .ctx = undefined, .func = found });
    errdefer picker.destroy();
    panel = try .create(.{ .a = a, .build = .from(build), .wake = .{ .ctx = undefined, .func = woken } });
}

pub fn close() void {
    const p = panel orelse return;
    p.destroy();
    picker.destroy();
}

fn found(_: *anyopaque) void {
    if (panel) |p| p.changed();
}

fn woken(_: *anyopaque) void {}

pub fn draw(w: *kit.Widgets, r: kit.paint.Rect) void {
    // For what was found before there was a panel
    if (w.frame == 1) panel.?.changed();
    panel.?.run();
    panel.?.show(w, r);
}

fn build(ui: Ui.View) void {
    picker.build(ui.with(.{ .width = 860, .spacing = 14 }).dialog(Picker.titleOf(what), .none));
}
