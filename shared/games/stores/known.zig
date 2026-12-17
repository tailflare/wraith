//! Games Wraith knows in any store, so their settings and plugins are shared. Has their files, Steam ids and launchers.

const std = @import("std");

pub const Game = struct {
    id: []const u8,
    label: []const u8,

    /// Its own launcher, if that isn't the game.
    boot: ?[]const u8 = null,

    /// The exe to attach to.
    hook: []const u8,

    steam_apps: []const []const u8 = &.{},
    installer: ?Installer = null,
    launchers: []const Launcher = &.{},
};

/// Its own installer's uninstall entry.
pub const Installer = struct {
    /// Under `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall`, 32-bit view.
    uninstall: []const u8,

    /// The game's folder is this many levels up from the entry's `DisplayIcon`.
    icon_depth: usize,
};

/// A third-party launcher that starts it. Its config being there means it's set up.
pub const Launcher = struct {
    name: []const u8,

    /// In Roaming AppData. JSON, with `GamePath` the game's folder.
    config: []const u8,

    /// In Local AppData.
    exe: []const u8,
};

pub const games = [_]Game{
    .{
        .id = "ffxiv",
        .label = "Final Fantasy XIV",
        .boot = "boot\\ffxivboot.exe",
        .hook = "game\\ffxiv_dx11.exe",
        // Retail, then the free trial
        .steam_apps = &.{ "39210", "312060" },
        // `DisplayIcon` is `<game>\boot\ffxivboot.exe`
        .installer = .{ .uninstall = "{2B41E132-07DF-4925-A3D3-F2D1765CCDFE}", .icon_depth = 2 },
        .launchers = &.{.{ .name = "XIVLauncher", .config = "XIVLauncher\\launcherConfigV3.json", .exe = "XIVLauncher\\current\\XIVLauncher.exe" }},
    },
};

pub fn ofSteam(app: []const u8) ?*const Game {
    for (&games) |*g| {
        for (g.steam_apps) |a| {
            if (std.mem.eql(u8, a, app)) return g;
        }
    }
    return null;
}
