//! A game's engine, like Unity or Unreal, from the files beside its exe.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;
const rules = @import("rules.zig");
const Folder = @import("Folder.zig");

/// From the exe's folder. For Unreal, the exe can sit in its project's `Binaries` too.
pub fn ofGame(arena: std.mem.Allocator, io: std.Io, exe: []const u8) error{OutOfMemory}!?W.EngineInfo {
    if (Folder.isWindows(exe)) return null;
    const dir = std.fs.path.dirname(exe) orelse return null;
    if (try ofFolder(arena, io, try .list(arena, io, dir))) |f| return f;
    return ofUnrealBinaries(arena, io, dir, std.fs.path.basename(exe));
}

/// Checks the install folder, then its subfolders, as some games' exes are a level down.
pub fn ofInstall(arena: std.mem.Allocator, io: std.Io, dir: []const u8) error{OutOfMemory}!?W.EngineInfo {
    const top: Folder = try .list(arena, io, dir);
    if (try ofFolder(arena, io, top)) |f| return f;
    for (top.entries) |e| {
        if (e.kind != .directory or Folder.isRedist(e.name)) continue;
        if (try ofFolder(arena, io, try top.sub(arena, io, e.name))) |f| return f;
    }
    return null;
}

/// The first of `rules.engine_checks` that matches.
pub fn ofFolder(arena: std.mem.Allocator, io: std.Io, f: Folder) error{OutOfMemory}!?W.EngineInfo {
    for (rules.engine_checks) |check| {
        const file: []const u8 = switch (check.how) {
            .file => |name| f.file(name),
            .dir => |name| f.dir(name),
            .path => |path| if (try f.has(arena, io, path)) path else null,
            .affix => |a| f.affix(a[0], a[1]),
            .unity => return (try unity(arena, io, f)) orelse continue,
            .godot => godotPack(f),
            .rgss => return (try rgss(arena, io, f)) orelse continue,
        } orelse continue;
        return detected(check.engine, check.variant, null, file);
    }
    return null;
}

fn detected(engine: rules.Engine, variant: ?[]const u8, version: ?[]const u8, file: []const u8) W.EngineInfo {
    return .{ .id = .from(@tagName(engine)), .label = .from(rules.labelOf(engine)), .variant = .from(variant), .version = .from(version), .file = .from(file) };
}

/// IL2CPP has `GameAssembly.dll`, Mono has `Managed`. No `UnityPlayer.dll` before 2017.2.
fn unity(arena: std.mem.Allocator, io: std.Io, f: Folder) error{OutOfMemory}!?W.EngineInfo {
    var data: ?[]const u8 = null;
    var managed = false;
    var il2cpp_data = false;
    for (f.entries) |e| {
        if (e.kind != .directory or !std.ascii.endsWithIgnoreCase(e.name, "_Data")) continue;
        managed = try f.has(arena, io, try std.fs.path.join(arena, &.{ e.name, "Managed" }));
        il2cpp_data = try f.has(arena, io, try std.fs.path.join(arena, &.{ e.name, "il2cpp_data" }));
        if (managed or il2cpp_data) {
            data = e.name;
            break;
        }
    }
    const player = f.file("UnityPlayer.dll");
    const file = player orelse data orelse return null;
    const variant: ?[]const u8 = if (f.file("GameAssembly.dll") != null or il2cpp_data) "IL2CPP" else if (managed) "Mono" else null;
    var version: ?[]const u8 = null;
    if (player) |p| if (try os.version.ofFile(arena, try std.fs.path.join(arena, &.{ f.path, p }))) |v| {
        version = try std.fmt.allocPrint(arena, "{d}.{d}.{d}", .{ v.file.major, v.file.minor, v.file.patch });
    };
    return detected(.unity, variant, version, file);
}

fn godotPack(f: Folder) ?[]const u8 {
    for (f.entries) |pck| {
        if (pck.kind == .directory or !std.ascii.endsWithIgnoreCase(pck.name, ".pck")) continue;
        const stem = pck.name[0 .. pck.name.len - 4];
        for (f.entries) |exe| {
            if (exe.name.len == stem.len + 4 and std.ascii.endsWithIgnoreCase(exe.name, ".exe") and
                std.ascii.startsWithIgnoreCase(exe.name, stem)) return pck.name;
        }
    }
    return null;
}

fn rgss(arena: std.mem.Allocator, io: std.Io, f: Folder) error{OutOfMemory}!?W.EngineInfo {
    const file = if (f.affix("RGSS", ".dll")) |dll| dll else if (f.dir("System")) |system| blk: {
        const dll = (try f.sub(arena, io, system)).affix("RGSS", ".dll") orelse return null;
        break :blk try std.fs.path.join(arena, &.{ system, dll });
    } else return null;
    const name = std.fs.path.basename(file);
    const n = if (name.len > 4) std.fmt.charToDigit(name[4], 10) catch 0 else 0;
    return detected(.rpg_maker, if (n >= 1 and n <= rules.rgss_variants.len) rules.rgss_variants[n - 1] else null, null, file);
}

/// `<Project>\Binaries\Win64\<Name>-Win64-Shipping.exe`, with the content beside `Binaries`.
fn ofUnrealBinaries(arena: std.mem.Allocator, io: std.Io, dir: []const u8, exe_name: []const u8) error{OutOfMemory}!?W.EngineInfo {
    const binaries = std.fs.path.dirname(dir) orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(binaries), "Binaries")) return null;
    if (!std.ascii.startsWithIgnoreCase(std.fs.path.basename(dir), "Win")) return null;
    const project = std.fs.path.dirname(binaries) orelse return null;
    if (try (try Folder.list(arena, io, project)).has(arena, io, "Content\\Paks")) return detected(.unreal, null, null, "Content\\Paks");
    if (std.ascii.endsWithIgnoreCase(exe_name, "-shipping.exe")) return detected(.unreal, null, null, exe_name);
    return null;
}

/// An Unreal game's `-Shipping.exe`, preferring the project named as `starter`.
pub fn unrealExe(arena: std.mem.Allocator, io: std.Io, dir: []const u8, starter: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const stem = if (starter) |s| std.fs.path.stem(s) else "";
    var first: ?[]const u8 = null;
    // Some studios rename theirs
    var renamed: ?[]const u8 = null;
    for (try exes.list(arena, io, dir, null)) |e| {
        const path = e.path.slice();
        const binaries = std.fs.path.dirname(std.fs.path.dirname(path) orelse continue) orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(binaries), "Binaries")) continue;
        const folder = std.fs.path.dirname(binaries) orelse continue;
        if (!std.ascii.endsWithIgnoreCase(path, "-shipping.exe")) {
            if (renamed == null and try (try Folder.list(arena, io, folder)).has(arena, io, "Content\\Paks")) renamed = path;
            continue;
        }
        const project = std.fs.path.basename(folder);
        if (stem.len > 0 and std.ascii.eqlIgnoreCase(project, stem)) return path;
        if (first == null) first = path;
    }
    return first orelse renamed;
}

const exes = @import("exes.zig");

const tests = struct {
    const testing = std.testing;
    const Tree = @import("tests.zig").Tree;

    fn ofTree(tree: *Tree, exe: []const u8) !?W.EngineInfo {
        return ofGame(tree.arena(), testing.io, tree.path(exe));
    }

    test "Unity, IL2CPP or Mono" {
        var il2cpp: Tree = try .init(&.{ "Kai.exe", "UnityPlayer.dll", "GameAssembly.dll", "Kai_Data\\il2cpp_data\\Metadata\\global-metadata.dat" });
        defer il2cpp.deinit();
        const a = (try ofTree(&il2cpp, "Kai.exe")).?;
        try testing.expectEqualStrings("unity", a.id.slice());
        try testing.expectEqualStrings("IL2CPP", a.variant.optional().?);

        // Old Unity, with the engine in the exe
        var mono: Tree = try .init(&.{ "Old.exe", "Old_Data\\Managed\\Assembly-CSharp.dll" });
        defer mono.deinit();
        const b = (try ofTree(&mono, "Old.exe")).?;
        try testing.expectEqualStrings("unity", b.id.slice());
        try testing.expectEqualStrings("Mono", b.variant.optional().?);
        try testing.expectEqualStrings("Old_Data", b.file.optional().?);
    }

    test "Unreal, from Binaries or the install" {
        var tree: Tree = try .init(&.{ "Kai.exe", "Engine\\Binaries\\ThirdParty\\", "Kai\\Binaries\\Win64\\Kai-Win64-Shipping.exe", "Kai\\Content\\Paks\\Kai.pak" });
        defer tree.deinit();
        try testing.expectEqualStrings("unreal", (try ofTree(&tree, "Kai\\Binaries\\Win64\\Kai-Win64-Shipping.exe")).?.id.slice());
        try testing.expectEqualStrings("unreal", (try ofTree(&tree, "Kai.exe")).?.id.slice());
        try testing.expectEqualStrings("unreal", (try ofInstall(tree.arena(), testing.io, tree.root)).?.id.slice());
    }

    test "an Unreal game's Shipping exe, not the one that starts it" {
        var tree: Tree = try .init(&.{ "Kai.exe", "Engine\\Binaries\\ThirdParty\\", "Kai\\Binaries\\Win64\\Kai-Win64-Shipping.exe", "Tool\\Binaries\\Win64\\Tool-Win64-Shipping.exe", "Kai\\Content\\Paks\\Kai.pak" });
        defer tree.deinit();
        const shipping = (try unrealExe(tree.arena(), testing.io, tree.root, tree.path("Kai.exe"))).?;
        try testing.expect(std.ascii.endsWithIgnoreCase(shipping, "Kai\\Binaries\\Win64\\Kai-Win64-Shipping.exe"));
        try testing.expect(try unrealExe(tree.arena(), testing.io, tree.root, null) != null);

        var renamed: Tree = try .init(&.{ "kai.exe", "Engine\\Binaries\\Win64\\Tool.exe", "End\\Binaries\\Win64\\kai_.exe", "End\\Content\\Paks\\Kai.pak" });
        defer renamed.deinit();
        const found = (try unrealExe(renamed.arena(), testing.io, renamed.root, renamed.path("kai.exe"))).?;
        try testing.expect(std.ascii.endsWithIgnoreCase(found, "End\\Binaries\\Win64\\kai_.exe"));

        var none: Tree = try .init(&.{ "Kai.exe", "Engine\\Binaries\\ThirdParty\\" });
        defer none.deinit();
        try testing.expectEqual(null, try unrealExe(none.arena(), testing.io, none.root, null));
    }

    test "the engine beats what it runs in" {
        var tree: Tree = try .init(&.{ "Game.exe", "nw.dll", "www\\js\\rpg_core.js" });
        defer tree.deinit();
        const f = (try ofTree(&tree, "Game.exe")).?;
        try testing.expectEqualStrings("rpg_maker", f.id.slice());
        try testing.expectEqualStrings("MV", f.variant.optional().?);
    }

    test "the rest, by their files" {
        const cases = [_]struct { []const []const u8, []const u8, ?[]const u8 }{
            .{ &.{ "Kai.exe", "Kai.pck" }, "godot", null },
            .{ &.{ "Kai.exe", "data.win" }, "gamemaker", null },
            .{ &.{ "Game.exe", "System\\RGSS301.dll" }, "rpg_maker", "VX Ace" },
            .{ &.{ "Game.exe", "RGSS104E.dll" }, "rpg_maker", "XP" },
            .{ &.{ "Kai.exe", "renpy\\" }, "renpy", null },
            .{ &.{ "hl2.exe", "bin\\engine.dll" }, "source", null },
            .{ &.{ "cs2.exe", "engine2.dll" }, "source2", null },
            .{ &.{ "re4.exe", "re_chunk_000.pak" }, "re_engine", null },
            .{ &.{ "Kai.exe", "FNA.dll" }, "fna", null },
            .{ &.{ "Kai.exe", "Microsoft.Xna.Framework.Game.dll" }, "xna", null },
            .{ &.{ "Kai.exe", "resources\\app.asar" }, "electron", null },
        };
        for (cases) |case| {
            var tree: Tree = try .init(case[0]);
            defer tree.deinit();
            const f = (try ofTree(&tree, case[0][0])) orelse {
                std.debug.print("missing {s}\n", .{case[1]});
                return error.TestMissing;
            };
            try testing.expectEqualStrings(case[1], f.id.slice());
            if (case[2]) |v| try testing.expectEqualStrings(v, f.variant.optional().?);
        }
    }

    test "not an engine" {
        // A Wwise bank isn't Godot's pack, and an Engine folder needs Binaries in it
        var tree: Tree = try .init(&.{ "Kai.exe", "Init.pck", "Engine\\Config\\", "readme.txt" });
        defer tree.deinit();
        try testing.expectEqual(null, try ofTree(&tree, "Kai.exe"));
    }
};

test {
    _ = tests;
}
