//! Settings the daemon keeps: the theme, starting with Windows, the `wraith` command on PATH and dev folders.

const std = @import("std");
const C = @import("shared_commands").Commands;
const W = @import("wraith").Wraith;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Machine = @This();

m: *Model,

// One each, once they're known
startup: Cached(C.Startup, "Wraith.Commands.Startup") = .{},
cli: Cached(C.Cli, "Wraith.Commands.Cli") = .{},
folders: Cached(C.DevFolder, "Wraith.Commands.DevFolder") = .{},

pub fn deinit(x: *Machine) void {
    x.startup.clear();
    x.cli.clear();
    x.folders.clear();
}

pub fn load(x: *Machine) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.theme(), x, heardTheme);
    _ = x.m.calls.ask(d.startup(), x, heardStartup);
    _ = x.m.calls.ask(d.cli(), x, heardCli);
    _ = x.m.calls.ask(d.devList(), x, heardFolders);
}

fn heardTheme(x: *Machine, answer: ?W.Theme) void {
    x.showTheme(answer orelse return);
}

fn showTheme(x: *Machine, theme: W.Theme) void {
    if (x.m.prefs.saved.theme == theme) return;
    x.m.prefs.set(.theme, theme);
    x.m.changed();
}

/// Of every game too.
pub fn setTheme(x: *Machine, theme: W.Theme) void {
    const d = x.m.daemon orelse return;
    x.showTheme(theme);
    _ = x.m.calls.ask(d.setTheme(theme), x, savedTheme);
}

fn savedTheme(_: *Machine, _: ?void) void {}

fn heardStartup(x: *Machine, answer: ?C.Startup) void {
    x.startup.set(x.m.a, x.m.unit, &.{answer orelse return});
    x.m.changed();
}

fn heardCli(x: *Machine, answer: ?C.Cli) void {
    x.cli.set(x.m.a, x.m.unit, &.{answer orelse return});
    x.m.changed();
}

fn heardFolders(x: *Machine, answer: ?Calls.Answer(@TypeOf(C.Daemon.devList(undefined)))) void {
    x.folders.set(x.m.a, x.m.unit, (answer orelse return).slice());
    x.m.changed();
}

pub fn setStartup(x: *Machine, on: bool) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.setStartup(on), x, heardStartup);
}

pub fn setCli(x: *Machine, on: bool) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.setCli(on), x, heardCli);
}

pub fn addFolder(x: *Machine) void {
    x.m.pick(.{ .title = "A folder of plugins to load from where they're built", .folder = true }, x, pickedFolder);
}

fn pickedFolder(x: *Machine, folder: []const u8) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.devAdd(.from(folder)), x, heardFolders);
}

pub fn removeFolder(x: *Machine, folder: []const u8) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.devRemove(.from(folder)), x, heardFolders);
}

/// How many plugins in the folders can't load.
pub fn problems(x: *const Machine) usize {
    var n: usize = 0;
    for (x.folders.items) |f| n += f.problems.slice().len;
    return n;
}
