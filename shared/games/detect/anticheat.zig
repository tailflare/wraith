//! Anti-cheat, so the player can be warned. Wraith doesn't refuse.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;
const rules = @import("rules.zig");
const Folder = @import("Folder.zig");

const AntiCheat = rules.AntiCheat;

/// A file, folder, process, module or driver's name.
pub fn of(name: []const u8) ?AntiCheat {
    for (rules.anticheat_names) |e| {
        if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
    }
    for (rules.anticheat_within) |w| {
        if (std.ascii.findIgnoreCase(name, w[0]) != null) return w[1];
    }
    return null;
}

/// For drivers known by their file's path. NetEase's loads from a temp folder as `NEP<random>.sys`.
pub fn ofDriverPath(path: []const u8) ?AntiCheat {
    const file = path[(std.mem.lastIndexOfAny(u8, path, "\\/") orelse return null) + 1 ..];
    const dir = path[0 .. path.len - file.len - 1];
    const parent = dir[if (std.mem.lastIndexOfAny(u8, dir, "\\/")) |i| i + 1 else 0..];
    if (std.ascii.eqlIgnoreCase(parent, "temp") and std.ascii.startsWithIgnoreCase(file, "nep")) return .netease_security;
    return null;
}

/// Each product once, with the first file that gave it away.
pub const List = struct {
    items: std.ArrayList(W.AntiCheat) = .empty,

    pub fn check(l: *List, arena: std.mem.Allocator, name: []const u8) error{OutOfMemory}!void {
        try l.add(arena, of(name) orelse return, name);
    }

    pub fn add(l: *List, arena: std.mem.Allocator, a: AntiCheat, file: []const u8) error{OutOfMemory}!void {
        for (l.items.items) |d| {
            if (std.mem.eql(u8, d.id.slice(), @tagName(a))) return;
        }
        try l.items.append(arena, .{ .id = .from(@tagName(a)), .label = .from(a.label()), .file = .from(try arena.dupe(u8, file)) });
    }

    pub fn checkFolder(l: *List, arena: std.mem.Allocator, f: Folder) error{OutOfMemory}!void {
        for (f.entries) |e| try l.check(arena, e.name);
    }
};

/// The exe's folder. For Unreal games, the project's folder and the one above too.
pub fn ofGame(arena: std.mem.Allocator, io: std.Io, exe: []const u8, into: *List) error{OutOfMemory}!void {
    if (Folder.isWindows(exe)) return;
    var dir = std.fs.path.dirname(exe) orelse return;
    try into.checkFolder(arena, try .list(arena, io, dir));
    const binaries = std.ascii.findIgnoreCase(dir, "\\binaries\\win") orelse return;
    dir = dir[0..binaries];
    try into.checkFolder(arena, try .list(arena, io, dir));
    if (std.fs.path.dirname(dir)) |above| try into.checkFolder(arena, try .list(arena, io, above));
}

const install_depth = 3;
const install_entries = 20_000;

/// An install, a few folders down, past redists and anti-cheat's own folders.
pub fn ofInstall(arena: std.mem.Allocator, io: std.Io, dir: []const u8, into: *List) error{OutOfMemory}!void {
    var budget: usize = install_entries;
    try walk(arena, io, dir, 0, &budget, into);
}

fn walk(arena: std.mem.Allocator, io: std.Io, path: []const u8, depth: usize, budget: *usize, into: *List) error{OutOfMemory}!void {
    const f: Folder = try .list(arena, io, path);
    for (f.entries) |e| {
        if (budget.* == 0) return;
        budget.* -= 1;
        if (of(e.name)) |a| {
            try into.add(arena, a, e.name);
            continue;
        }
        if (e.kind != .directory or depth == install_depth or Folder.isRedist(e.name)) continue;
        try walk(arena, io, try std.fs.path.join(arena, &.{ path, e.name }), depth + 1, budget, into);
    }
}

/// What `pid` has loaded.
pub fn ofModules(arena: std.mem.Allocator, pid: u32, into: *List) error{OutOfMemory}!void {
    var modules = os.process.Modules.init(pid) catch return;
    defer modules.deinit();
    while (modules.next()) |name| try into.check(arena, name);
}

/// Running anywhere on the machine: processes and drivers, rather than with one game.
pub fn system(arena: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]const W.AntiCheat {
    var list: List = .{};
    var processes: os.process.Processes = try .init();
    defer processes.deinit();
    while (processes.next()) |p| try list.check(arena, p.name);
    // Some drivers only give themselves away by where their file is
    for (try os.drivers.runningAlloc(arena)) |name| {
        try list.check(arena, name);
        try list.check(arena, try std.mem.concat(arena, u8, &.{ name, ".sys" }));
        const key = try std.mem.concat(arena, u8, &.{ "SYSTEM\\CurrentControlSet\\Services\\", name });
        const path = try os.registry.stringAlloc(arena, .machine, .native, key, "ImagePath") orelse continue;
        if (ofDriverPath(path)) |a| try list.add(arena, a, path);
    }
    return list.items.items;
}

const testing = std.testing;
const Tree = @import("tests.zig").Tree;

test "known by name" {
    try testing.expectEqual(.battleye, of("BEClient_x64.dll"));
    try testing.expectEqual(.battleye, of("BattlEye_Launcher.exe"));
    try testing.expectEqual(.easy_anti_cheat, of("EasyAntiCheat_EOS.sys"));
    try testing.expectEqual(.hoyoverse, of("mhyprot2.sys"));
    try testing.expectEqual(.hoyoverse, of("HoYoKProtect.sys"));
    try testing.expectEqual(.ea_anticheat, of("EAAntiCheat.GameServiceLauncher.dll"));
    try testing.expectEqual(.vanguard, of("vgk.sys"));
    try testing.expectEqual(null, of("d3d11.dll"));
    try testing.expectEqual(null, of("BEClient_x64.dll.bak"));
}

test "NetEase's driver" {
    try testing.expectEqual(.netease_security, ofDriverPath("\\??\\C:\\Users\\kai\\AppData\\Local\\Temp\\NEP2A1F.sys"));
    try testing.expectEqual(.netease_security, ofDriverPath("C:\\Windows\\TEMP\\nep3.sys"));
    try testing.expectEqual(null, ofDriverPath("\\SystemRoot\\System32\\drivers\\NEP.sys"));
    try testing.expectEqual(null, ofDriverPath("C:\\Temp\\other.sys"));
    try testing.expectEqual(null, ofDriverPath("NEP.sys"));
}

test "a game's folder, and its Unreal project's" {
    var tree: Tree = try .init(&.{ "EasyAntiCheat\\", "Kai\\Binaries\\Win64\\HoYoKProtect.sys" });
    defer tree.deinit();
    var list: List = .{};
    try ofGame(tree.arena(), testing.io, tree.path("Kai\\Binaries\\Win64\\Kai-Win64-Shipping.exe"), &list);
    try testing.expectEqual(2, list.items.items.len);
    try testing.expectEqualStrings("hoyoverse", list.items.items[0].id.slice());
    try testing.expectEqualStrings("easy_anti_cheat", list.items.items[1].id.slice());
}

test "an install, not too deep or in redists" {
    var tree: Tree = try .init(&.{ "Game\\EasyAntiCheat\\", "Proj\\Binaries\\Win64\\BattlEye\\", "a\\b\\c\\d\\EasyAntiCheat_EOS\\", "_CommonRedist\\vgc.exe" });
    defer tree.deinit();
    var list: List = .{};
    try ofInstall(tree.arena(), testing.io, tree.root, &list);
    try testing.expectEqual(2, list.items.items.len);
    for (list.items.items) |d| try testing.expect(std.mem.eql(u8, d.id.slice(), "easy_anti_cheat") or std.mem.eql(u8, d.id.slice(), "battleye"));
}

test "the system's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try system(arena.allocator());
}
