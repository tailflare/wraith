//! Lays a release out as repo.wraith.io has it, from the folders `zig build dist` makes: each of `parts` zipped.

const std = @import("std");
const files = @import("lib_files");
const current = @import("current.zig");
const keys = @import("keys.zig");
const releases = @import("releases.zig");
const Why = @import("Why.zig");
const W = @import("wraith").Wraith;

const setup_path = "install/Wraith.exe";
const setup_name = "wraith-setup.exe";

/// The folders in `dist`, each zipped as `<name>-<version>.zip`.
pub const parts = [_][]const u8{ "framework", "symbols", "docs", "sdk" };

/// What every framework must have.
pub const needed = [_][]const u8{
    setup_path,
    "install/bin/wraith.exe",
    "bin/wraith.exe",
    "bin/wraith-daemon.exe",
    "bin/wraith-launcher.exe",
    "bin/wraith_x64.dll",
    "bin/wraith_x86.dll",
};

/// `dist` as `version` into the folder `out`, signed with `secret`. `a` is an arena.
pub fn pack(a: std.mem.Allocator, io: std.Io, dist: []const u8, out: []const u8, version: []const u8, secret: []const u8, why: *Why) Why.Error!void {
    if (!current.isVersion(version)) return why.fail("{s} isn't a version like 1.2.3 or 1.2.3-alpha.1", .{version});
    var read: [parts.len][]const files.File = undefined;
    for (parts, &read) |part, *all| {
        const folder = try std.fs.path.join(a, &.{ dist, part });
        all.* = files.read(a, io, folder) catch |err| return why.fail("can't read {s}: {t}", .{ folder, err });
    }
    var setup: []const u8 = "";
    for (needed) |path| for (read[0]) |f| {
        if (!std.mem.eql(u8, f.path, path)) continue;
        if (std.mem.eql(u8, path, setup_path)) setup = f.data;
        break;
    } else return why.fail("{s}\\framework has no {s}", .{ dist, path });

    const p: Packing = .{ .a = a, .io = io, .out = out, .version = version, .why = why };
    var zipped: [parts.len]releases.File = undefined;
    for (parts, read, &zipped) |part, all, *z| z.* = try p.zip(try std.fmt.allocPrint(a, "{s}-{s}.zip", .{ part, version }), all);
    const builtins = try builtinsOf(a, read[0], why);
    const ids = try a.alloc([]const u8, builtins.len);
    for (builtins, ids) |b, *id| id.* = b.id;
    const release: releases.Release = .{ .version = version, .framework = zipped[0], .symbols = zipped[1], .docs = zipped[2], .sdk = zipped[3], .builtins = ids, .apiLevel = W.api_level };
    const said = try std.json.Stringify.valueAlloc(a, release, .{ .whitespace = .indent_2 });
    const signature = keys.sign(said, secret) catch return why.fail("the key to sign with isn't one", .{});
    try p.write(&.{ version, releases.release_name }, said);
    try p.write(&.{ version, releases.signature_name }, &signature);
    try p.write(&.{ version, setup_name }, setup);
    for (builtins) |b| try p.write(&.{ version, "plugins", try std.fmt.allocPrint(a, "{s}.json", .{b.id}) }, b.manifest);
    // Wraith's own, for the features it declares
    for (read[2]) |f| if (std.mem.eql(u8, f.path, wraith_path)) try p.write(&.{ version, "plugins", "wraith.json" }, f.data);

    // What points at the newest
    try p.write(&.{releases.latest_name}, try std.json.Stringify.valueAlloc(a, releases.Latest{ .version = version }, .{}));
    try p.write(&.{setup_name}, setup);
}

const plugins_path = "bin/plugins/";
const wraith_path = "plugins/wraith.json";

const Builtin = struct { id: []const u8, manifest: []const u8 };

/// Each `bin/plugins/<folder>/plugin.json`, by its id, sorted. They go beside `release.json`, for the site.
fn builtinsOf(a: std.mem.Allocator, framework: []const files.File, why: *Why) Why.Error![]const Builtin {
    var all: std.ArrayList(Builtin) = .empty;
    for (framework) |f| {
        if (!std.mem.startsWith(u8, f.path, plugins_path) or !std.mem.endsWith(u8, f.path, "/plugin.json")) continue;
        // Only a plugin's own, not one deeper in it
        if (std.mem.count(u8, f.path[plugins_path.len..], "/") != 1) continue;
        const said = std.json.parseFromSliceLeaky(struct { id: []const u8 }, a, f.data, .{ .ignore_unknown_fields = true }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("can't read {s}: {t}", .{ f.path, err });
        try all.append(a, .{ .id = said.id, .manifest = f.data });
    }
    std.mem.sort(Builtin, all.items, {}, lessThan);
    return all.items;
}

fn lessThan(_: void, x: Builtin, y: Builtin) bool {
    return std.mem.lessThan(u8, x.id, y.id);
}

const Packing = struct {
    a: std.mem.Allocator,
    io: std.Io,
    out: []const u8,
    version: []const u8,
    why: *Why,

    fn zip(p: Packing, name: []const u8, of: []const files.File) Why.Error!releases.File {
        const data = try files.zip.write(p.a, of, .deflated);
        try p.write(&.{ p.version, name }, data);
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &sha, .{});
        return .{ .name = name, .sha256 = try p.a.dupe(u8, &std.fmt.bytesToHex(sha, .lower)), .size = data.len };
    }

    fn write(p: Packing, path: []const []const u8, data: []const u8) Why.Error!void {
        const to = try std.fs.path.join(p.a, try std.mem.concat(p.a, []const u8, &.{ &.{p.out}, path }));
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(p.io, std.fs.path.dirname(to).?) catch {};
        cwd.writeFile(p.io, .{ .sub_path = to, .data = data }) catch |err| return p.why.fail("can't write {s}: {t}", .{ to, err });
    }
};
