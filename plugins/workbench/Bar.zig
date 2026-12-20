//! The workbench's title bar, and its popups: project, new file, new component and search. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const danger = @import("danger.zig");
const modes = @import("modes.zig");
const Families = @import("Families.zig");
const Workbench = @import("Workbench.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;

const Bar = @This();

b: *Workbench,
arena: std.heap.ArenaAllocator,
families: Families,

/// Held while its button has the game muted.
muted: wraith.Skry.Owned = .none,

pub fn init(b: *Workbench, a: std.mem.Allocator) Bar {
    return .{ .b = b, .arena = .init(a), .families = .init(a, b.api) };
}

pub fn deinit(x: *Bar) void {
    if (x.muted.table != null) x.muted.drop();
    x.families.deinit();
    x.arena.deinit();
}

/// Each frame.
pub fn build(x: *Bar, ui: Ui.View) void {
    _ = x.arena.reset(.retain_capacity);
    x.describe(x.arena.allocator(), ui) catch |err| x.b.file.fail(err);
}

fn describe(x: *Bar, a: std.mem.Allocator, ui: Ui.View) !void {
    const b = x.b;
    const row = ui.with(.{ .spacing = 0 }).row();
    try b.file.commands(a, row.menu(.from("File")));
    b.tool.commands(row.menu(.from("Edit")));
    x.view(row.menu(.from("View")));
    try x.debug(a, row.menu(.from("Debug")));
    const window = row.menu(.from("Window"));
    window.command(.from("Reset layout"), .empty, .init(b, putBack));
    window.line();
    window.command(.from("Close"), .empty, .init(b, hide));
    danger.commands(b.api, row.with(.{ .tone = .danger }).menu(.from("Danger")));

    space(row, "before modes", 14);
    var labels: [modes.all.len]skry.String = undefined;
    for (&modes.all, &labels) |*mode, *to| to.* = .from(mode.label);
    row.tabs(.from(@as([]const skry.String, &labels)), b.tool.currentMode(), .init(b, setMode));

    row.with(.{ .key = .from("left"), .grow = 1 }).text(.empty);
    row.with(.{ .key = .from("anything"), .icon = .from("search"), .tip = .from(try lib_view.keys.listed(a, b.shared.keys.any.now.find.slice())) }).button(.from("Search everything"), .init(&b.finder, start));
    row.with(.{ .key = .from("right"), .grow = 1 }).text(.empty);
    try x.families.build(a, row.with(.{ .key = .from("families"), .spacing = 14 }).row());
    space(row, "before game", 14);
    const game = b.file.gameName();
    row.with(.{ .key = .from("game"), .tone = .soft, .tip = .from(game) }).text(.from(try short(a, game)));
    if (b.shared.project.unsaved()) row.with(.{ .key = .from("unsaved"), .tone = .warning, .tip = .from("Unsaved changes") }).text(.from(" *"));
    space(row, "after game", 10);
    x.mute(row);
    const settings = b.settings_panel;
    row.with(.{ .key = .from("settings"), .icon = .from("settings"), .tone = .quiet, .on = settings.table != null and settings.isSeen(), .tip = .from("Settings") }).button(.empty, .init(b, Workbench.toggleSettings));

    try b.file.build(a, ui);
    try b.panels.project.new.build(a, ui);
    try b.panels.scene.new.build(a, ui);
    b.finder.build(ui);
}

/// Characters of the game's name shown in the bar, the rest in its tip.
const name_most = 30;

fn short(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    var it = (std.unicode.Utf8View.init(name) catch return name).iterator();
    for (0..name_most) |_| _ = it.nextCodepointSlice() orelse return name;
    if (it.i == name.len) return name;
    return std.fmt.allocPrint(a, "{s}…", .{std.mem.trimEnd(u8, name[0..it.i], " -:")});
}

fn space(row: Ui.View, key: []const u8, wide: f32) void {
    row.with(.{ .key = .from(key), .width = wide }).text(.empty);
}

const start = @import("Finder.zig").start;

fn setMode(b: *Workbench, to: u32) void {
    b.tool.setMode(to);
}

fn putBack(b: *Workbench) void {
    b.tool.putBack();
}

fn hide(b: *Workbench) void {
    b.tool.setOpen(false);
}

fn view(x: *Bar, menu: Ui.View) void {
    const b = x.b;
    const keys = &b.shared.keys.any.now;
    menu.command(.from("Search everything"), keys.find, .init(&b.finder, start));
    menu.line();
    inline for (.{
        .{ "Hex view", "hex", .hex, false },
        .{ "Disassembly", "disassembly", .disassembly, false },
        .{ "New hex view", "newHex", .hex, true },
        .{ "New disassembly", "newDisassembly", .disassembly, true },
    }) |one| menu.command(.from(one[0]), @field(keys, one[1]), .init(b, struct {
        fn go(to: *Workbench) void {
            to.documents.goTo(&to.shared, one[2], one[3]);
        }
    }.go));
    menu.line();
    inline for (.{ "Workspace", "Explore", "Diagnostics" }, .{ "workspace", "explore", "diagnostics" }, 0..) |label, key, i| menu.with(.{ .key = .from(key), .on = b.tool.currentMode() == i }).command(.from(label), @field(keys, key), .init(b, struct {
        fn go(to: *Workbench) void {
            to.tool.setMode(i);
        }
    }.go));
    menu.line();
    b.tool.panels(menu);
}

/// Commands for the stopped thread, and for every breakpoint.
fn debug(x: *Bar, a: std.mem.Allocator, menu: Ui.View) !void {
    const d = &x.b.shared.debugging;
    try d.describe(a, menu, true);
    menu.line();
    menu.with(.{ .enabled = d.breakpoints.len > 0 }).command(.from("Delete all breakpoints"), d.keys.deleteBreakpoints, .init(d, @TypeOf(d.*).removeAll));
    menu.with(.{ .tip = .from("") }).command(.from("Show where it stopped"), .empty, .init(x.b, showStopped));
}

fn showStopped(b: *Workbench) void {
    b.shared.debugging.shows = .code;
    b.shared.raise = &b.panels.stopped.view.page;
}

/// Mutes the game, lit while it's muted by this or anything else.
fn mute(x: *Bar, row: Ui.View) void {
    const ours = x.muted.table != null;
    const on = x.b.api.audio().isMuted();
    const tip = if (ours) "Unmute" else if (on) "Muted by a key, a setting or a plugin. Click to keep it muted" else "Mute the game until you click again or the game closes";
    row.with(.{ .key = .from("mute"), .icon = .from(if (on) "volume-x" else "volume-2"), .tone = .quiet, .on = on, .tip = .from(tip) }).button(.empty, .init(x, toggleMute));
}

fn toggleMute(x: *Bar) void {
    if (x.muted.table != null) {
        x.muted.drop();
        x.muted = .none;
    } else x.muted = x.b.api.audio().mute();
}
