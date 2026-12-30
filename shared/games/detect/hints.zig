//! Clues a process is a game, from its modules and path, and how they add up.

const std = @import("std");
const rules = @import("rules.zig");

pub const Hint = rules.Hint;
pub const Hints = std.EnumSet(Hint);

pub fn ofModule(name: []const u8) ?Hint {
    for (rules.module_hints) |m| {
        if (std.ascii.eqlIgnoreCase(name, m[0])) return m[1];
    }
    for (rules.middleware_prefixes) |p| {
        if (std.ascii.startsWithIgnoreCase(name, p)) return .middleware;
    }
    return null;
}

pub fn ofPath(path: []const u8) Hints {
    var hints: Hints = .empty;
    for (rules.path_hints) |p| {
        if (std.ascii.findIgnoreCase(path, p[0]) != null) hints.insert(p[1]);
    }
    for (rules.path_not_hints) |p| {
        if (std.ascii.findIgnoreCase(path, p[0]) != null) hints.remove(p[1]);
    }
    return hints;
}

pub const Clues = struct {
    hints: Hints = .empty,
    windowed: bool = false,

    /// Something only games are made with.
    engine: bool = false,

    anticheat: bool = false,
};

/// An engine `engine.zig` found counts if games are all it's for.
pub fn isGameEngine(id: []const u8) bool {
    const e = std.meta.stringToEnum(rules.Engine, id) orelse return false;
    return rules.isForGames(e);
}

/// Higher is likelier a game. Only the best graphics API counts.
pub fn score(c: Clues) i32 {
    var total: i32 = 0;
    if (c.windowed) total += rules.window_weight;
    if (c.engine) total += rules.engine_weight;
    if (c.anticheat) total += rules.anticheat_weight;
    var graphics: i32 = 0;
    var it = c.hints.iterator();
    while (it.next()) |h| {
        if (h.isGraphics()) graphics = @max(graphics, h.weight()) else total += h.weight();
    }
    return total + graphics;
}

/// Plenty that isn't a game draws with Direct3D and reads gamepads, so that alone isn't enough.
pub fn isLikely(c: Clues) bool {
    const telling: Hints = .initMany(&.{ .steam, .epic, .gog, .xbox, .middleware });
    return score(c) >= rules.likely_score and (c.engine or c.anticheat or c.hints.intersectWith(telling).count() != 0);
}

const tests = struct {
    const testing = std.testing;

    fn scoreOf(path: []const u8, modules: []const []const u8, engine: bool) i32 {
        var c: Clues = .{ .hints = ofPath(path), .windowed = true, .engine = engine };
        for (modules) |m| if (ofModule(m)) |h| c.hints.insert(h);
        return score(c);
    }

    test "ranking" {
        const game = scoreOf("D:\\SteamLibrary\\steamapps\\common\\Kai\\Kai.exe", &.{ "kernel32.dll", "UnityPlayer.dll", "d3d11.dll", "steam_api64.dll", "fmodstudio.dll" }, true);
        const unreal = scoreOf("C:\\Games\\Kai\\Binaries\\Win64\\Kai-Win64-Shipping.exe", &.{"d3d12.dll"}, true);
        const renders = scoreOf("C:\\Program Files\\Paint\\paint.exe", &.{ "d3d11.dll", "d3d12.dll" }, false);
        const browser = scoreOf("C:\\Program Files\\Browser\\browser.exe", &.{ "chrome_elf.dll", "d3d11.dll", "xinput1_4.dll" }, false);
        const plain = scoreOf("C:\\Windows\\notepad.exe", &.{"kernel32.dll"}, false);
        try testing.expect(game > unreal);
        try testing.expect(unreal > renders);
        try testing.expect(renders > plain);
        try testing.expect(plain > browser);
    }

    test isLikely {
        try testing.expect(!isLikely(.{ .windowed = true, .hints = .initMany(&.{ .d3d11, .d3d12, .gamepad }) }));
        try testing.expect(!isLikely(.{ .windowed = true, .hints = .initMany(&.{ .steam, .browser, .d3d11 }) }));
        try testing.expect(isLikely(.{ .windowed = true, .hints = .initMany(&.{.steam}) }));
        try testing.expect(isLikely(.{ .windowed = true, .engine = true }));
        try testing.expect(isLikely(.{ .windowed = true, .anticheat = true }));
    }

    test "Epic's launcher isn't a game" {
        try testing.expect(!ofPath("C:\\Program Files (x86)\\Epic Games\\Launcher\\Portal\\Binaries\\Win64\\EpicGamesLauncher.exe").contains(.epic));
        try testing.expect(ofPath("C:\\Program Files\\Epic Games\\Kai\\Kai.exe").contains(.epic));
    }
};

test {
    _ = tests;
}
