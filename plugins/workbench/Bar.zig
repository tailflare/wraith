//! The workbench's title bar, and its popups: project, new file, new component and search. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const danger = @import("danger.zig");
const modes = @import("modes.zig");
const Workbench = @import("Workbench.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;

const Bar = @This();

b: *Workbench,
arena: std.heap.ArenaAllocator,

/// Held while its button has the game muted.
muted: wraith.Skry.Owned = .none,

pub fn init(b: *Workbench, a: std.mem.Allocator) Bar {
    return .{ .b = b, .arena = .init(a) };
}

pub fn deinit(x: *Bar) void {
    x.muted.drop();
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
    try b.file.commands(a, row.menu("File"));
    b.tool.commands(row.menu("Edit"));
    x.view(row.menu("View"));
    try x.debug(a, row.menu("Debug"));
    const window = row.menu("Window");
    window.command("Reset layout", &.{}, .init(b, putBack));
    window.line();
    window.command("Close", &.{}, .init(b, hide));
    danger.commands(b.api, row.with(.{ .tone = .danger }).menu("Danger"));

    space(row, "before modes", 14);
    var labels: [modes.all.len]skry.String = undefined;
    var n: usize = 0;
    var now: u32 = 0;
    for (&modes.all, 0..) |*mode, i| if (b.hasMode(i)) {
        if (i == b.tool.currentMode()) now = @intCast(n);
        labels[n] = .from(mode.label);
        n += 1;
    };
    row.tabs(@as([]const skry.String, labels[0..n]), now, .init(b, setMode));
    if (b.tool.currentMode() == modes.rendering) {
        space(row, "after modes", 10);
        row.with(.{ .key = .from("experimental"), .tone = .danger, .tip = .from("Rendering isn't finished") }).text("Experimental");
    }

    row.with(.{ .key = .from("left"), .grow = 1 }).text("");
    row.with(.{ .key = .from("anything"), .cut = true, .icon = .from("search"), .tip = .from(try lib_view.keys.listed(a, b.shared.keys.any.now.find.slice())) }).button("Search everything", .init(&b.finder, start));
    row.with(.{ .key = .from("right"), .grow = 1 }).text("");
    x.mute(row);
    const settings = b.settings_panel;
    row.with(.{ .key = .from("settings"), .icon = .from("settings"), .tone = .quiet, .on = settings.table != null and settings.isSeen(), .tip = .from("Settings") }).button("", .init(b, Workbench.toggleSettings));

    try b.file.build(a, ui);
    try b.panels.project.new.build(a, ui);
    try b.panels.scene.new.build(a, ui);
    b.finder.build(ui);
}

fn space(row: Ui.View, key: []const u8, wide: f32) void {
    row.with(.{ .key = .from(key), .width = wide }).text("");
}

const start = @import("Finder.zig").start;

/// To the one with the `to`th tab.
fn setMode(b: *Workbench, to: u32) void {
    var n: u32 = 0;
    for (0..modes.all.len) |i| if (b.hasMode(i)) {
        if (n == to) return b.tool.setMode(@intCast(i));
        n += 1;
    };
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
    menu.command("Search everything", keys.find.slice(), .init(&b.finder, start));
    menu.line();
    inline for (.{
        .{ "Hex view", "hex", .hex, false },
        .{ "Disassembly", "disassembly", .disassembly, false },
        .{ "New hex view", "newHex", .hex, true },
        .{ "New disassembly", "newDisassembly", .disassembly, true },
    }) |one| menu.command(one[0], @field(keys, one[1]).slice(), .init(b, struct {
        fn go(to: *Workbench) void {
            to.documents.goTo(&to.shared, one[2], one[3]);
        }
    }.go));
    menu.line();
    inline for (.{ "Workspace", "Explore", "Rendering", "Diagnostics" }, .{ "workspace", "explore", "rendering", "diagnostics" }, 0..) |label, key, i| if (b.hasMode(i)) menu.with(.{ .key = .from(key), .on = b.tool.currentMode() == i }).command(label, @field(keys, key).slice(), .init(b, struct {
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
    menu.with(.{ .enabled = d.breakpoints.len > 0 }).command("Delete all breakpoints", d.keys.deleteBreakpoints.slice(), .init(d, @TypeOf(d.*).removeAll));
    menu.with(.{ .tip = .from("") }).command("Show where it stopped", &.{}, .init(x.b, showStopped));
}

fn showStopped(b: *Workbench) void {
    b.shared.debugging.shows = .code;
    b.shared.raise = &b.panels.stopped.view.page;
}

/// Mutes or unmutes the game, lit while anything has it muted.
fn mute(x: *Bar, row: Ui.View) void {
    const on = x.b.api.audio().isMuted();
    const tip = if (on) "Unmute the game" else "Mute the game until you click again or the game closes";
    row.with(.{ .key = .from("mute"), .icon = .from(if (on) "volume-x" else "volume-2"), .tone = .quiet, .on = on, .tip = .from(tip) }).button("", .init(x, toggleMute));
}

fn toggleMute(x: *Bar) void {
    const audio = x.b.api.audio();
    const was_muted = audio.isMuted();
    x.muted.drop();
    x.muted = .none;
    if (was_muted) audio.unmute() else x.muted = audio.mute();
}
