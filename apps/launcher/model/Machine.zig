//! The daemon's settings: how Wraith looks, start with Windows, PATH and dev folders.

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

/// Dev plugins reload as they're rebuilt, once known.
reloads: ?bool = null,

/// Wraith updates to releases before everyone gets them, once known.
early_access: ?bool = null,

pub fn deinit(x: *Machine) void {
    x.startup.clear();
    x.cli.clear();
    x.folders.clear();
}

/// As the daemon has them now. Asked again each time they change.
pub fn load(x: *Machine) void {
    const d = x.m.daemon orelse return;
    x.m.calls.askQuietly(d.machine(), x, heard);
}

fn heard(x: *Machine, answer: ?C.Machine) void {
    const now = answer orelse return;
    x.showTheme(now.theme);
    x.showReduceMotion(now.reduceMotion);
    x.startup.set(x.m.a, x.m.unit, &.{now.startup});
    x.cli.set(x.m.a, x.m.unit, &.{now.cli});
    x.folders.set(x.m.a, x.m.unit, now.dev.slice());
    x.reloads = now.devReloads;
    x.early_access = now.earlyAccess;
    x.m.changed();
}

pub fn setReloads(x: *Machine, on: bool) void {
    const d = x.m.daemon orelse return;
    x.reloads = on;
    _ = x.m.calls.ask(d.setDevReloads(on), x, saved);
}

pub fn setEarlyAccess(x: *Machine, on: bool) void {
    const d = x.m.daemon orelse return;
    x.early_access = on;
    _ = x.m.calls.ask(d.setEarlyAccess(on), x, saved);
}

fn saved(x: *Machine, answer: ?void) void {
    if (answer == null) x.load();
}

pub fn setPluginReloads(x: *Machine, id: []const u8, on: bool) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.setDevPluginReloads(id, on), x, heardFolders);
}

/// Loads the installed or built-in copy of `id` in place of its dev build, or not.
pub fn useInstalled(x: *Machine, id: []const u8, on: bool) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.useInstalled(id, on), x, heardFolders);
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
    _ = x.m.calls.ask(d.setTheme(theme), x, savedLook);
}

fn showReduceMotion(x: *Machine, on: bool) void {
    if (x.m.prefs.saved.reduceMotion == on) return;
    x.m.prefs.set(.reduceMotion, on);
    x.m.changed();
}

/// Of every game too.
pub fn setReduceMotion(x: *Machine, on: bool) void {
    const d = x.m.daemon orelse return;
    x.showReduceMotion(on);
    _ = x.m.calls.ask(d.setReduceMotion(on), x, savedLook);
}

fn savedLook(_: *Machine, _: ?void) void {}

fn heardStartup(x: *Machine, answer: ?C.Startup) void {
    x.startup.set(x.m.a, x.m.unit, &.{answer orelse return});
    x.m.changed();
}

fn heardCli(x: *Machine, answer: ?C.Cli) void {
    x.cli.set(x.m.a, x.m.unit, &.{answer orelse return});
    x.m.changed();
}

fn heardFolders(x: *Machine, answer: ?Calls.Answer(@TypeOf(C.Daemon.devAdd(undefined, undefined)))) void {
    x.folders.set(x.m.a, x.m.unit, (answer orelse return));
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
    x.m.pick("A FOLDER OF PLUGINS", .{ .what = .folder, .tag = "dev plugins" }, x, pickedFolder);
}

fn pickedFolder(x: *Machine, folder: []const u8) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.devAdd(folder), x, heardFolders);
}

pub fn removeFolder(x: *Machine, folder: []const u8) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.devRemove(folder), x, heardFolders);
}

/// Loads the plugins in `folder`, or not.
pub fn setFolder(x: *Machine, folder: []const u8, on: bool) void {
    const d = x.m.daemon orelse return;
    _ = x.m.calls.ask(d.setDevFolder(folder, on), x, heardFolders);
}

/// How many plugins in the folders that are on can't load.
pub fn problems(x: *const Machine) usize {
    var n: usize = 0;
    for (x.folders.items) |f| {
        if (!f.on) continue;
        n += f.problems.slice().len;
        for (f.plugins.slice()) |one| n += @intFromBool(one.problem.optional() != null);
    }
    return n;
}
