//! GOG: its list in the registry, and `goggame-<id>.info` beside each game.

const std = @import("std");
const os = @import("lib_os");
const stores = @import("root.zig");
const files = @import("files.zig");

const games_key = "SOFTWARE\\GOG.com\\Games";

pub fn discover(arena: std.mem.Allocator, io: std.Io, places: stores.Places, into: *std.ArrayList(stores.Found)) stores.Error!void {
    if (!places.registry) return;
    const names = os.registry.subkeysAlloc(arena, .machine, .x86, games_key) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else {};
    for (names) |name| {
        const key = try std.fmt.allocPrint(arena, "{s}\\{s}", .{ games_key, name });
        // DLC
        if (try value(arena, key, "dependsOn")) |depends| if (depends.len > 0) continue;
        const dir = try value(arena, key, "path") orelse continue;
        if (!files.exists(io, dir)) continue;
        try into.append(arena, .{
            .store = .gog,
            .key = try value(arena, key, "gameID") orelse name,
            .name = try value(arena, key, "gameName"),
            .dir = files.trimDir(dir),
            .exe = try value(arena, key, "exe"),
        });
    }
}

fn value(arena: std.mem.Allocator, key: []const u8, name: []const u8) stores.Error!?[]const u8 {
    return os.registry.stringAlloc(arena, .machine, .x86, key, name) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

/// The game's own info, else a DLC's, which has the game's id but not its name.
pub fn identify(arena: std.mem.Allocator, io: std.Io, exe: []const u8, _: stores.Places) stores.Error!?stores.Found {
    var dirs = os.path.ancestors(exe, files.max_depth);
    while (dirs.next()) |dir| {
        var dlc: ?stores.Found = null;
        for (try files.list(arena, io, dir, "goggame-", ".info")) |path| {
            const text = try files.read(arena, io, path) orelse continue;
            const info = std.json.parseFromSliceLeaky(Info, arena, text, .{ .ignore_unknown_fields = true }) catch continue;
            const id = try idText(arena, info.gameId) orelse continue;
            const root = try idText(arena, info.rootGameId) orelse id;
            if (std.mem.eql(u8, id, root)) return .{ .store = .gog, .key = root, .name = info.name, .dir = dir };
            if (dlc == null) dlc = .{ .store = .gog, .key = root, .dir = dir };
        }
        if (dlc) |found| return found;
    }
    return null;
}

const Info = struct {
    gameId: std.json.Value = .null,
    rootGameId: std.json.Value = .null,
    name: ?[]const u8 = null,
};

fn idText(arena: std.mem.Allocator, v: std.json.Value) stores.Error!?[]const u8 {
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        .integer => |i| try std.fmt.allocPrint(arena, "{d}", .{i}),
        .number_string => |s| s,
        else => null,
    };
}
