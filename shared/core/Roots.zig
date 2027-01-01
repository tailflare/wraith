//! The folders Wraith uses. Roaming has settings that follow the player, local has data for this PC. Each has `wraith` and `plugins\<id>`, with per-game files in `games`.

const std = @import("std");
const os = @import("lib_os");

const Roots = @This();

roaming: []const u8,
local: []const u8,

const Error = error{OutOfMemory};

/// Also used by dev builds, for the player's games and plugins. Their daemon has its own pipe, so both can run.
const name = "Wraith";

/// `%APPDATA%\Wraith` and `%LOCALAPPDATA%\Wraith`.
pub fn ofUser(arena: std.mem.Allocator) error{ OutOfMemory, Unexpected }!Roots {
    return .{ .roaming = try under(arena, "APPDATA"), .local = try under(arena, "LOCALAPPDATA") };
}

/// For tests.
pub fn in(dir: []const u8) Roots {
    return .{ .roaming = dir, .local = dir };
}

fn under(arena: std.mem.Allocator, variable: []const u8) error{ OutOfMemory, Unexpected }![]const u8 {
    return std.fs.path.join(arena, &.{ try os.process.envAlloc(arena, variable) orelse return error.Unexpected, name });
}

/// Roaming: the player's settings for all of Wraith. Only the daemon writes it.
pub fn settings(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.roaming, "settings", "wraith", "global.json" });
}

/// Roaming: the player's settings for one game.
pub fn gameSettings(r: Roots, a: std.mem.Allocator, install: []const u8) Error![]u8 {
    return ofGame(a, r.roaming, "settings", install, ".json");
}

/// Roaming: the player's choices for every game or for `install`, like settings and tweaks. Only the game writes it.
pub fn chosen(r: Roots, a: std.mem.Allocator, install: ?[]const u8) Error![]u8 {
    return ofGame(a, r.roaming, "chosen", install orelse return std.fs.path.join(a, &.{ r.roaming, "chosen", "wraith", "global.json" }), ".json");
}

/// Roaming: what Wraith remembers of one game.
pub fn gameData(r: Roots, a: std.mem.Allocator, install: []const u8) Error![]u8 {
    return ofGame(a, r.roaming, "data", install, ".json");
}

/// Roaming: names found for one game's assets.
pub fn gameNames(r: Roots, a: std.mem.Allocator, install: []const u8) Error![]u8 {
    return ofGame(a, r.roaming, "data", install, ".names");
}

pub fn shaders(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "cache", "wraith", "shaders" });
}

/// Local: the SDKs `wraith sdk` downloaded, by version.
pub fn sdks(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "cache", "wraith", "sdk" });
}

/// Local: plugins `wraith sdk` downloaded, each in `<version>\<id>`.
pub fn dependencies(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "cache", "wraith", "dependencies" });
}

/// Local: the site's catalog as last saved, and plugins downloaded from it.
pub fn catalog(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "cache", "wraith", "catalog" });
}

/// Local: the signed-in player's picture, named as on the site.
pub fn account(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "cache", "wraith", "account" });
}

/// Local: copies of plugins and the runtime for games to load, a folder per daemon run.
pub fn loaded(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "cache", "wraith", "loaded" });
}

/// Local: where sigs were found in one game.
pub fn gameSigs(r: Roots, a: std.mem.Allocator, install: []const u8) Error![]u8 {
    return ofGame(a, r.local, "cache", install, ".sigs");
}

fn ofGame(a: std.mem.Allocator, root: []const u8, kind: []const u8, install: []const u8, extension: []const u8) Error![]u8 {
    const file = try std.mem.concat(a, u8, &.{ install, extension });
    defer a.free(file);
    return std.fs.path.join(a, &.{ root, kind, "wraith", "games", file });
}

/// Roaming: the plugin the player is making for one game, as last saved.
pub fn project(r: Roots, a: std.mem.Allocator, install: []const u8) Error![]u8 {
    return std.fs.path.join(a, &.{ r.roaming, "projects", install });
}

/// Roaming: the player's installed plugins, each in a folder named by its id.
pub fn plugins(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.roaming, "plugins" });
}

/// Roaming: what plugin `id` saves, for every game or `install`.
pub fn pluginData(r: Roots, a: std.mem.Allocator, id: []const u8, install: ?[]const u8) Error![]u8 {
    return std.fs.path.join(a, if (install) |i| &.{ r.roaming, "data", "plugins", id, "games", i } else &.{ r.roaming, "data", "plugins", id });
}

/// Local: plugin `id`'s cache, which is safe to delete.
pub fn pluginCache(r: Roots, a: std.mem.Allocator, id: []const u8) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "cache", "plugins", id });
}

/// Local: a folder of crash reports for each game's exe.
pub fn gameCrashes(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "crashes" });
}

/// Local: crash reports for games with this exe name, without the extension.
pub fn crashes(r: Roots, a: std.mem.Allocator, exe: []const u8) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "crashes", exe });
}

/// Local: a folder of logs for each game's exe.
pub fn gameLogs(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "logs", "games" });
}

/// Local: logs of games with this exe name, without the extension. Null for Wraith's own programs.
pub fn logs(r: Roots, a: std.mem.Allocator, exe: ?[]const u8) Error![]u8 {
    return std.fs.path.join(a, if (exe) |e| &.{ r.local, "logs", "games", e } else &.{ r.local, "logs", "wraith" });
}

/// Local: the results of open searches.
pub fn searches(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "searches" });
}

/// Local: games added by hand.
pub fn addedGames(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "machine", "games.zon" });
}

/// Local: the folders files were last picked from.
pub fn pickedFolders(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "machine", "folders.json" });
}

/// Local: folders of plugins in development.
pub fn devPlugins(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "machine", "dev_plugins.zon" });
}

/// Local: exes with a temporary proxy to remove.
pub fn temporaryProxies(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "machine", "proxies.json" });
}

/// Local: the launcher's settings.
pub fn launcher(r: Roots, a: std.mem.Allocator) Error![]u8 {
    return std.fs.path.join(a, &.{ r.local, "launcher" });
}

const tests = struct {
    test Roots {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r: Roots = .{ .roaming = "R:", .local = "L:" };
        try std.testing.expectEqualStrings("R:\\settings\\wraith\\games\\steam.1.json", try r.gameSettings(a, "steam.1"));
        try std.testing.expectEqualStrings("R:\\chosen\\wraith\\global.json", try r.chosen(a, null));
        try std.testing.expectEqualStrings("R:\\chosen\\wraith\\games\\steam.1.json", try r.chosen(a, "steam.1"));
        try std.testing.expectEqualStrings("R:\\data\\wraith\\games\\steam.1.json", try r.gameData(a, "steam.1"));
        try std.testing.expectEqualStrings("R:\\data\\wraith\\games\\steam.1.names", try r.gameNames(a, "steam.1"));
        try std.testing.expectEqualStrings("L:\\cache\\wraith\\games\\steam.1.sigs", try r.gameSigs(a, "steam.1"));
        try std.testing.expectEqualStrings("R:\\projects\\steam.1", try r.project(a, "steam.1"));
        try std.testing.expectEqualStrings("R:\\plugins", try r.plugins(a));
        try std.testing.expectEqualStrings("L:\\cache\\wraith\\catalog", try r.catalog(a));
        try std.testing.expectEqualStrings("L:\\cache\\wraith\\loaded", try r.loaded(a));
        try std.testing.expectEqualStrings("L:\\crashes\\example", try r.crashes(a, "example"));
        try std.testing.expectEqualStrings("L:\\logs\\games\\example", try r.logs(a, "example"));
        try std.testing.expectEqualStrings("L:\\logs\\wraith", try r.logs(a, null));
        try std.testing.expectEqualStrings("L:\\searches", try r.searches(a));
        try std.testing.expectEqualStrings("L:\\machine\\games.zon", try r.addedGames(a));
        try std.testing.expectEqualStrings("L:\\machine\\folders.json", try r.pickedFolders(a));
        const user: Roots = try .ofUser(a);
        try std.testing.expect(!std.mem.eql(u8, user.roaming, user.local));
    }
};

test {
    _ = tests;
}
