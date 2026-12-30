//! Steam: its libraries, and each app's manifest in them.

const std = @import("std");
const AntiCheat = @import("../detect/root.zig").rules.AntiCheat;
const stores = @import("root.zig");
const files = @import("files.zig");
const vdf = @import("vdf.zig");
const known = @import("known.zig");

const not_games = [_][]const u8{
    "228980", // Steamworks Common Redistributables
    "250820", // SteamVR
};

/// Anti-cheat that lives in Steam, or that the game's files don't show.
const anticheat = std.StaticStringMap(AntiCheat).initComptime(.{
    .{ "10", .vac }, // Counter-Strike
    .{ "20", .vac }, // Team Fortress Classic
    .{ "30", .vac }, // Day of Defeat
    .{ "40", .vac }, // Deathmatch Classic
    .{ "50", .vac }, // Half-Life: Opposing Force
    .{ "60", .vac }, // Ricochet
    .{ "70", .vac }, // Half-Life
    .{ "80", .vac }, // Counter-Strike: Condition Zero
    .{ "240", .vac }, // Counter-Strike: Source
    .{ "300", .vac }, // Day of Defeat: Source
    .{ "320", .vac }, // Half-Life 2: Deathmatch
    .{ "360", .vac }, // Half-Life Deathmatch: Source
    .{ "440", .vac }, // Team Fortress 2
    .{ "500", .vac }, // Left 4 Dead
    .{ "550", .vac }, // Left 4 Dead 2
    .{ "570", .vac }, // Dota 2
    .{ "730", .vac }, // Counter-Strike 2
    .{ "1422450", .vac }, // Deadlock
    .{ "4465480", .vac }, // Counter-Strike: Global Offensive (legacy)
    .{ "1808500", .denuvo }, // ARC Raiders
    .{ "2767030", .netease_security }, // Marvel Rivals
    .{ "1817230", .denuvo }, // Hi-Fi Rush
});

pub fn discover(arena: std.mem.Allocator, io: std.Io, places: stores.Places, into: *std.ArrayList(stores.Found)) stores.Error!void {
    const steam_dir = places.steam orelse return;
    for (try libraries(arena, io, steam_dir)) |library| {
        const steamapps = try std.fs.path.join(arena, &.{ library, "steamapps" });
        for (try files.list(arena, io, steamapps, "appmanifest_", ".acf")) |path| {
            const app = try manifest(arena, io, path) orelse continue;
            const id = app.string("appid") orelse continue;
            for (not_games) |tool| {
                if (std.mem.eql(u8, id, tool)) break;
            } else {
                const dir = try std.fs.path.join(arena, &.{ steamapps, "common", app.string("installdir") orelse continue });
                // Left by a game since uninstalled
                if (!files.exists(io, dir)) continue;
                var found = try foundOf(arena, app, id, dir);
                found.last_played = lastPlayed(app);
                try into.append(arena, found);
            }
        }
    }
}

/// Steam's folder, then each in `libraryfolders.vdf`, once.
fn libraries(arena: std.mem.Allocator, io: std.Io, steam_dir: []const u8) stores.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, steam_dir);
    const text = try files.read(arena, io, try std.fs.path.join(arena, &.{ steam_dir, "steamapps", "libraryfolders.vdf" })) orelse return out.items;
    const folders = vdf.parse(arena, text) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else return out.items;
    for ((folders.object("libraryfolders") orelse vdf.Object{}).fields) |field| {
        const library = switch (field.value) {
            .object => |o| o.string("path") orelse continue,
            .string => continue,
        };
        // Only absolute paths can be found again
        if (!std.fs.path.isAbsolute(library)) continue;
        for (out.items) |seen| {
            if (std.ascii.eqlIgnoreCase(files.trimDir(seen), files.trimDir(library))) break;
        } else try out.append(arena, library);
    }
    return out.items;
}

/// In `<library>\steamapps\common\<folder>`, by the manifest with that folder.
pub fn identify(arena: std.mem.Allocator, io: std.Io, exe: []const u8, _: stores.Places) stores.Error!?stores.Found {
    var dirs = @import("lib_os").path.ancestors(exe, std.math.maxInt(usize));
    while (dirs.next()) |dir| {
        const common = std.fs.path.dirname(dir) orelse return null;
        const steamapps = std.fs.path.dirname(common) orelse return null;
        if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(common), "common") or
            !std.ascii.eqlIgnoreCase(std.fs.path.basename(steamapps), "steamapps")) continue;
        for (try files.list(arena, io, steamapps, "appmanifest_", ".acf")) |path| {
            const app = try manifest(arena, io, path) orelse continue;
            if (!std.ascii.eqlIgnoreCase(app.string("installdir") orelse continue, std.fs.path.basename(dir))) continue;
            return try foundOf(arena, app, app.string("appid") orelse continue, dir);
        }
        return null;
    }
    return null;
}

fn manifest(arena: std.mem.Allocator, io: std.Io, path: []const u8) stores.Error!?vdf.Object {
    const text = try files.read(arena, io, path) orelse return null;
    const parsed = vdf.parse(arena, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return parsed.object("AppState");
}

fn foundOf(arena: std.mem.Allocator, app: vdf.Object, id: []const u8, dir: []const u8) stores.Error!stores.Found {
    return .{
        .store = .steam,
        .key = id,
        .name = app.string("name"),
        .dir = dir,
        .known = known.ofSteam(id),
        .anticheat = anticheat.get(id),
        .build = try buildOf(arena, app),
    };
}

/// Like `steam:18234455`.
fn buildOf(arena: std.mem.Allocator, app: vdf.Object) stores.Error!?[]const u8 {
    const id = app.string("buildid") orelse return null;
    if (id.len == 0 or std.mem.eql(u8, id, "0")) return null;
    return try std.fmt.allocPrint(arena, "steam:{s}", .{id});
}

/// "0" is never, so null.
fn lastPlayed(app: vdf.Object) ?i64 {
    const at = std.fmt.parseInt(i64, app.string("LastPlayed") orelse return null, 10) catch return null;
    return if (at > 0) at else null;
}

/// A tall picture for a tile, or a wide one for a banner.
pub const Shape = enum { tall, wide };

/// Steam's file names, best first, then the other shape as a fallback. Newer Steam often only has the 460x215 `library_header.jpg`.
const tall_names = [_][]const u8{ "library_600x900.jpg", "library_600x900_2x.jpg", "library_capsule.jpg", "header.jpg", "library_header.jpg", "library_hero.jpg" };
const wide_names = [_][]const u8{ "library_hero.jpg", "header.jpg", "library_header.jpg", "library_600x900.jpg", "library_capsule.jpg" };

/// The path of `appid`'s picture in Steam's library cache under `root`, either layout, or null.
pub fn art(arena: std.mem.Allocator, io: std.Io, root: []const u8, appid: []const u8, shape: Shape) stores.Error!?[]const u8 {
    if (appid.len == 0) return null;
    for (appid) |c| if (!std.ascii.isDigit(c)) return null;
    const cache = try std.fs.path.join(arena, &.{ root, "appcache", "librarycache" });
    const dir = try std.fs.path.join(arena, &.{ cache, appid });
    // Some sit a folder deeper, under a hash
    const deeper = try files.subdirs(arena, io, dir);
    const names: []const []const u8 = if (shape == .tall) &tall_names else &wide_names;
    for (names) |name| {
        const flat = try std.fmt.allocPrint(arena, "{s}\\{s}_{s}", .{ cache, appid, name });
        if (files.exists(io, flat)) return flat;
        const here = try std.fs.path.join(arena, &.{ dir, name });
        if (files.exists(io, here)) return here;
        for (deeper) |sub| {
            const below = try std.fs.path.join(arena, &.{ dir, sub, name });
            if (files.exists(io, below)) return below;
        }
    }
    return null;
}

const tests = struct {
    test "pictures from either library cache layout, the shape asked for first" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "appcache/librarycache/20");
        try tmp.dir.createDirPath(io, "appcache/librarycache/30/ab12");
        try tmp.dir.writeFile(io, .{ .sub_path = "appcache/librarycache/10_header.jpg", .data = "old" });
        try tmp.dir.writeFile(io, .{ .sub_path = "appcache/librarycache/20/header.jpg", .data = "new" });
        try tmp.dir.writeFile(io, .{ .sub_path = "appcache/librarycache/30/library_hero.jpg", .data = "hero" });
        try tmp.dir.writeFile(io, .{ .sub_path = "appcache/librarycache/30/ab12/library_600x900.jpg", .data = "hashed" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        const cases = [_]struct { id: []const u8, shape: Shape, want: []const u8 }{
            .{ .id = "10", .shape = .tall, .want = "10_header.jpg" },
            .{ .id = "20", .shape = .wide, .want = "header.jpg" },
            .{ .id = "30", .shape = .tall, .want = "library_600x900.jpg" },
            .{ .id = "30", .shape = .wide, .want = "library_hero.jpg" },
        };
        for (cases) |c| {
            const got = (try art(a, io, root, c.id, c.shape)).?;
            try std.testing.expectEqualStrings(c.want, std.fs.path.basename(got));
        }
        try std.testing.expectEqual(null, try art(a, io, root, "40", .wide));
        try std.testing.expectEqual(null, try art(a, io, root, "..\\x", .tall));
    }
};

test {
    _ = tests;
}
