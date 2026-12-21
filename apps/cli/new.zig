//! `wraith new`: makes a plugin's project that builds and logs a line as it starts.

const std = @import("std");
const builtin = @import("builtin");
const build_info = @import("build_info");
const core = @import("shared_core");
const stores = @import("shared_games").stores;
const plugins = @import("shared_plugins");
const lib_files = @import("lib_files");
const Sdk = @import("sdk.zig");
const resources = @import("shared_resources");

/// `zig <Name> [<folder>] [--game <id>]`. False if it couldn't, having said why.
pub fn run(s: Sdk, args: []const []const u8) !bool {
    var positional: std.ArrayList([]const u8) = .empty;
    var game: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--game")) {
            i += 1;
            if (i == args.len) return error.Usage;
            game = args[i];
        } else try positional.append(s.a, args[i]);
    }
    if (positional.items.len < 2 or positional.items.len > 3) return error.Usage;
    if (!std.mem.eql(u8, positional.items[0], "zig")) {
        try s.wrong.print("Only Zig can be made so far, not {s}\n", .{positional.items[0]});
        return false;
    }
    const name = positional.items[1];
    const id = try std.ascii.allocLowerString(s.a, name);
    if (!plugins.isPublic(id) or !isName(name)) {
        try s.wrong.print("\"{s}\" isn't a valid name. Use one like ExampleTools\n", .{name});
        return false;
    }
    const module = id;
    const folder = try std.Io.Dir.cwd().realPathFileAlloc(s.io, ".", s.a);
    const to = if (positional.items.len == 3) positional.items[2] else id;
    const whole = if (std.fs.path.isAbsolute(to)) to else try std.fs.path.join(s.a, &.{ folder, to });
    if ((try lib_files.read(s.a, s.io, whole)).len > 0) {
        try s.wrong.print("{s} isn't empty\n", .{whole});
        return false;
    }
    const targets = if (game) |g| try targetsOf(s, g) orelse return false else "";

    var fingerprint: [4]u8 = undefined;
    s.io.random(&fingerprint);
    // Zig refuses 0 and all ones
    const random = std.math.clamp(std.mem.readInt(u32, &fingerprint, .little), 1, 0xfffffffe);
    const sdk = try s.installed() orelse return false;
    const from = try std.fs.path.join(s.a, &.{ sdk, "zig", "new" });
    const templates = try lib_files.read(s.a, s.io, from);
    if (templates.len == 0) {
        try s.wrong.print("{s} has no zig/new\n", .{sdk});
        return false;
    }
    const filled = [_][2][]const u8{
        .{ "$Name", name },
        .{ "$id", module },
        .{ "$wraith", build_info.version },
        .{ "$targets", targets },
        .{ "$fingerprint", try std.fmt.allocPrint(s.a, "0x{x}", .{(@as(u64, std.hash.Crc32.hash(module)) << 32) | random}) },
        .{ "$zig", builtin.zig_version_string },
    };
    var files: std.ArrayList(lib_files.File) = .empty;
    for (templates) |t| {
        var data = t.data;
        for (filled) |f| data = try std.mem.replaceOwned(u8, s.a, data, f[0], f[1]);
        try files.append(s.a, .{ .path = std.mem.cutSuffix(u8, t.path, ".tmpl") orelse t.path, .data = data });
    }
    try files.append(s.a, .{ .path = "LICENSE", .data = resources.agpl_txt });
    lib_files.write(s.a, s.io, whole, files.items) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ whole, err });
        return false;
    };
    lib_files.writeOne(s.a, s.io, try std.fs.path.join(s.a, &.{ whole, ".gitignore" }), "dist/\n.zig-cache/\nzig-out/\n") catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ whole, err });
        return false;
    };
    switch (try plugins.read(s.a, s.api, s.io, whole) orelse unreachable) {
        .ok => |d| return s.generate(whole, d),
        .bad => |p| {
            try s.wrong.print("{s}: {f}\n", .{ whole, p });
            return false;
        },
    }
}

/// A word starting with a letter, as a Skry name is.
fn isName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// A `targets` for the installed game `id`, as `wraith games` lists it.
fn targetsOf(s: Sdk, id: []const u8) !?[]const u8 {
    const roots = try core.Roots.ofUser(s.a);
    const all = stores.discover(s.a, s.io, try stores.Places.ofMachine(s.a, try roots.addedGames(s.a))) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try s.wrong.print("can't look for games: {t}\n", .{err});
        return null;
    };
    const g = for (all) |g| {
        if (std.mem.eql(u8, g.id.slice(), id)) break g;
    } else {
        try s.wrong.print("{s} isn't an installed game. wraith games lists them\n", .{id});
        return null;
    };
    const title = g.name.optional() orelse id;
    const exe = g.launch.gameExe.optional() orelse stores.exeOf(g.launch.start);
    const arch = if (g.arch.get()) |a| (if (a == .x86) "x86" else "x64") else "x64";
    var attributes: std.ArrayList(u8) = .empty;
    try attributes.print(s.a, "GameId(\"{f}\")", .{std.zig.fmtString(id)});
    if (exe) |e| try attributes.print(s.a, ", Exes(\"{f}\")", .{std.zig.fmtString(std.fs.path.basename(e))});
    return try std.fmt.allocPrint(s.a, "\ntargets Game {{\n    [{s}]\n    {s}: windows-{s},\n}}\n", .{ attributes.items, try nameOf(s.a, title), arch });
}

/// A Skry name from the title, with each word capitalized.
fn nameOf(a: std.mem.Allocator, title: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var starts = true;
    for (title) |letter| {
        defer starts = !std.ascii.isAlphanumeric(letter);
        if (!std.ascii.isAlphanumeric(letter)) continue;
        if (out.items.len == 0 and std.ascii.isDigit(letter)) try out.append(a, 'G');
        try out.append(a, if (starts) std.ascii.toUpper(letter) else letter);
    }
    return if (out.items.len > 0) out.items else "Mine";
}
