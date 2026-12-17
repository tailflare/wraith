//! Third-party launchers for known games, like XIVLauncher. Found by exe and config, whose `GamePath` is the game's folder.

const std = @import("std");
const os = @import("lib_os");
const stores = @import("root.zig");
const files = @import("files.zig");
const known = @import("known.zig");

const SetUp = struct {
    known: *const known.Game,
    exe: []const u8,
    game_dir: []const u8,
};

fn setUp(arena: std.mem.Allocator, io: std.Io, places: stores.Places) stores.Error![]const SetUp {
    const roaming = places.roaming orelse return &.{};
    const local = places.local orelse return &.{};
    var out: std.ArrayList(SetUp) = .empty;
    for (&known.games) |*g| for (g.launchers) |l| {
        const exe = try std.fs.path.join(arena, &.{ local, l.exe });
        if (!files.exists(io, exe)) continue;
        const text = try files.read(arena, io, try std.fs.path.join(arena, &.{ roaming, l.config })) orelse continue;
        const config = std.json.parseFromSliceLeaky(struct { GamePath: ?[]const u8 = null }, arena, text, .{ .ignore_unknown_fields = true }) catch continue;
        const game_dir = files.trimDir(config.GamePath orelse continue);
        if (!std.fs.path.isAbsolute(game_dir)) continue;
        try out.append(arena, .{ .known = g, .exe = exe, .game_dir = game_dir });
    };
    return out.items;
}

/// The launcher set up to start this copy, if one is.
pub fn setUpFor(arena: std.mem.Allocator, io: std.Io, places: stores.Places, f: stores.Found) stores.Error!?[]const u8 {
    const k = f.known orelse return null;
    for (try setUp(arena, io, places)) |s| {
        if (s.known == k and os.path.same(s.game_dir, files.trimDir(f.dir))) return s.exe;
    }
    return null;
}

/// A copy only the launcher knows. A store's find of the same game wins, as it's listed first.
pub fn discover(arena: std.mem.Allocator, io: std.Io, places: stores.Places, into: *std.ArrayList(stores.Found)) stores.Error!void {
    for (try setUp(arena, io, places)) |s| {
        if (!files.exists(io, s.game_dir)) continue;
        try into.append(arena, .{ .store = .local, .key = s.known.id, .known = s.known, .dir = s.game_dir });
    }
}

pub fn identify(arena: std.mem.Allocator, io: std.Io, exe: []const u8, places: stores.Places) stores.Error!?stores.Found {
    for (try setUp(arena, io, places)) |s| {
        if (os.path.within(s.game_dir, exe)) return .{ .store = .local, .key = s.known.id, .known = s.known, .dir = s.game_dir };
    }
    return null;
}
