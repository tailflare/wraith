//! Games added by hand, by exe, with which of the site's games each is, saved as ZON.

const std = @import("std");
const os = @import("lib_os");
const files = @import("files.zig");

pub const Game = struct {
    exe: []const u8,

    /// The site's id for it, as the player picked.
    game: ?[]const u8 = null,
};

const Saved = struct {
    exes: []const []const u8 = &.{},

    /// Those of `exes` the player said the game of.
    links: []const Link = &.{},

    const Link = struct { exe: []const u8, game: []const u8 };
};

/// Empty if the file is missing or broken.
pub fn read(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}![]const Game {
    const text = try files.read(arena, io, path) orelse return &.{};
    const source = try arena.dupeSentinel(u8, text, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const saved = std.zon.parse.fromSlice(Saved, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = &diagnostics, .ignore_unknown_fields = true }) catch return &.{};
    const out = try arena.alloc(Game, saved.exes.len);
    for (out, saved.exes) |*o, exe| o.* = .{ .exe = exe, .game = for (saved.links) |l| {
        if (os.path.same(l.exe, exe)) break l.game;
    } else null };
    return out;
}

/// Nothing if it's there already.
pub fn add(arena: std.mem.Allocator, io: std.Io, path: []const u8, exe: []const u8) error{ OutOfMemory, Unexpected }!void {
    const games = try read(arena, io, path);
    for (games) |g| {
        if (os.path.same(g.exe, exe)) return;
    }
    try write(arena, io, path, try std.mem.concat(arena, Game, &.{ games, &.{.{ .exe = exe }} }));
}

pub fn write(arena: std.mem.Allocator, io: std.Io, path: []const u8, games: []const Game) error{ OutOfMemory, Unexpected }!void {
    const exes = try arena.alloc([]const u8, games.len);
    var links: std.ArrayList(Saved.Link) = .empty;
    for (exes, games) |*e, g| {
        e.* = g.exe;
        if (g.game) |game| try links.append(arena, .{ .exe = g.exe, .game = game });
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    std.zon.stringify.serialize(Saved{ .exes = exes, .links = links.items }, .{}, &out.writer) catch return error.OutOfMemory;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch return error.Unexpected;
    cwd.writeFile(io, .{ .sub_path = path, .data = out.written() }) catch return error.Unexpected;
}

const tests = struct {
    test "add, once, then write fewer" {
        const testing = std.testing;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "settings", "games.zon" });

        try testing.expectEqual(0, (try read(a, testing.io, path)).len);
        try add(a, testing.io, path, "C:\\Games\\Kai\\kai.exe");
        try add(a, testing.io, path, "c:/games/kai/KAI.exe");
        try add(a, testing.io, path, "D:\\Other\\other.exe");
        try testing.expectEqual(2, (try read(a, testing.io, path)).len);
        try write(a, testing.io, path, &.{.{ .exe = "C:\\Games\\Kai\\kai.exe", .game = "kai" }});
        const left = try read(a, testing.io, path);
        try testing.expectEqual(1, left.len);
        try testing.expectEqualStrings("C:\\Games\\Kai\\kai.exe", left[0].exe);
        try testing.expectEqualStrings("kai", left[0].game.?);
    }
};

test {
    _ = tests;
}
