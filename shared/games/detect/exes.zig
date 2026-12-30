//! Exes a game might start from, minus installers, crash reporters, anti-cheat and the like.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;
const rules = @import("rules.zig");
const anticheat = @import("anticheat.zig");
const Folder = @import("Folder.zig");

/// Unreal puts them in `<Project>\Binaries\Win64`.
const max_depth = 6;

/// More than this and it's not a game's folder.
const max_exes = 200;

/// The store's first, if it's among them, then biggest first.
pub fn list(arena: std.mem.Allocator, io: std.Io, dir: []const u8, store_exe: ?[]const u8) error{OutOfMemory}![]W.Exe {
    var found: std.ArrayList(W.Exe) = .empty;
    try walk(arena, io, dir, 0, &found);
    if (store_exe) |s| for (found.items) |*e| {
        e.store = os.path.same(s, e.path.slice());
    };
    std.mem.sort(W.Exe, found.items, {}, storeThenBiggest);
    return found.items;
}

fn walk(arena: std.mem.Allocator, io: std.Io, path: []const u8, depth: usize, found: *std.ArrayList(W.Exe)) error{OutOfMemory}!void {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return) |e| {
        if (found.items.len == max_exes) return;
        switch (e.kind) {
            .directory => if (depth < max_depth and !isJunkFolder(e.name)) {
                try walk(arena, io, try std.fs.path.join(arena, &.{ path, e.name }), depth + 1, found);
            },
            .file => if (std.ascii.endsWithIgnoreCase(e.name, ".exe") and !isJunkExe(e.name)) {
                const stat = dir.statFile(io, e.name, .{}) catch continue;
                try found.append(arena, .{ .path = .from(try std.fs.path.join(arena, &.{ path, e.name })), .size = stat.size, .store = false });
            },
            else => {},
        }
    }
}

/// Whether `exe` is one `list` has for `dir`, without looking there.
pub fn isIn(dir: []const u8, exe: []const u8) bool {
    if (!os.path.within(dir, exe)) return false;
    var folders = std.mem.tokenizeAny(u8, exe[std.mem.trimEnd(u8, dir, "\\/").len..], "\\/");
    var depth: usize = 0;
    while (folders.next()) |name| : (depth += 1) {
        if (folders.peek() == null) return std.ascii.endsWithIgnoreCase(name, ".exe") and !isJunkExe(name);
        if (depth == max_depth or isJunkFolder(name)) return false;
    }
    return false;
}

fn storeThenBiggest(_: void, a: W.Exe, b: W.Exe) bool {
    if (a.store != b.store) return a.store;
    return a.size > b.size;
}

fn isJunkFolder(name: []const u8) bool {
    if (Folder.isRedist(name) or anticheat.of(name) != null) return true;
    for (rules.junk_folders) |j| {
        if (std.ascii.eqlIgnoreCase(name, j)) return true;
    }
    return false;
}

fn isJunkExe(name: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(name, "unins") or anticheat.of(name) != null) return true;
    for (rules.junk_exes) |j| {
        if (std.ascii.findIgnoreCase(name, j) != null) return true;
    }
    return false;
}

const tests = struct {
    test list {
        const testing = std.testing;
        const Tree = @import("tests.zig").Tree;
        var tree: Tree = try .init(&.{});
        defer tree.deinit();
        const files = [_]struct { []const u8, usize }{
            .{ "Launcher\\GameLauncher.exe", 10 },
            .{ "bin\\game.exe", 300 },
            .{ "bin\\game_dx11.exe", 200 },
            .{ "bin\\UnityCrashHandler64.exe", 400 },
            .{ "bin\\start_protected_game.exe", 400 },
            .{ "unins000.exe", 400 },
            .{ "_CommonRedist\\vcredist\\setup.exe", 400 },
            .{ "EasyAntiCheat\\EasyAntiCheat_EOS_Setup.exe", 400 },
            .{ "readme.txt", 400 },
        };
        for (files) |f| try tree.write(f[0], try tree.arena().alloc(u8, f[1]));

        const launcher = tree.path("Launcher\\GameLauncher.exe");
        const exes = try list(tree.arena(), testing.io, tree.root, launcher);
        try testing.expectEqual(3, exes.len);
        try testing.expectEqualStrings(launcher, exes[0].path.slice());
        try testing.expect(exes[0].store);
        try testing.expect(std.mem.endsWith(u8, exes[1].path.slice(), "game.exe"));
        try testing.expect(std.mem.endsWith(u8, exes[2].path.slice(), "game_dx11.exe"));
        for (files) |f| {
            const path = tree.path(f[0]);
            const listed = for (exes) |e| {
                if (std.mem.eql(u8, e.path.slice(), path)) break true;
            } else false;
            try testing.expectEqual(listed, isIn(tree.root, path));
        }
    }
};

test {
    _ = tests;
}
