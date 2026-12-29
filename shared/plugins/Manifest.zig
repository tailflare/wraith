//! A package's `plugin.json`: a `Wraith.PluginManifest` made from the plugin's files.

const std = @import("std");
const dyn = @import("skry_dyn");
const Api = @import("shared_units");
const wraith = @import("wraith");
const File = @import("lib_files").File;
const plugins = @import("root.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const Allocator = std.mem.Allocator;

pub const file_name = "plugin.json";

/// Its text, for `d` with `files`. It's `a`'s, for an arena.
pub fn write(a: Allocator, api: *const Api, d: *const plugins.Definition, files: []const File) error{ OutOfMemory, Failed }![]const u8 {
    const m = try of(a, d, files);
    var out: std.Io.Writer.Allocating = .init(a);
    dyn.json.write(&out.writer, .at(&api.unit, api.variant, api.typeOf("Wraith.PluginManifest"), @ptrCast(@constCast(&m))), .{ .whitespace = .indent_2 }) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else error.Failed;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Parses `text`, or null if it's invalid. Ignores fields it doesn't know. Allocated in `a`, an arena.
pub fn read(a: Allocator, api: *const Api, text: []const u8) error{OutOfMemory}!?W.PluginManifest {
    const x = dyn.fill.make(a, &api.unit, api.variant, api.typeOf("Wraith.PluginManifest")) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const tree = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    dyn.json.readKnown(a, x, tree, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return @as(*const W.PluginManifest, @ptrCast(@alignCast(x.ptr))).*;
}

/// What `d` says, with `files`, pointing into both.
pub fn of(a: Allocator, d: *const plugins.Definition, files: []const File) error{OutOfMemory}!W.PluginManifest {
    const listed = try a.alloc(W.PackedFile, files.len);
    for (files, listed) |f, *to| to.* = .{ .path = .from(f.path), .size = f.data.len, .sha256 = .from(try a.dupe(u8, &hashOf(f.data))) };
    var plugin = d.plugin.*;
    plugin.version = .from(d.version);
    return .{
        .id = .from(d.id),
        .name = .from(d.name),
        .apiLevel = W.api_level,
        .plugin = plugin,
        .games = .from(try gamesOf(a, d.games)),
        .files = .from(listed),
    };
}

/// What `sets` say, pointing into them.
pub fn gamesOf(a: Allocator, sets: []const plugins.games.Set) error{OutOfMemory}![]W.PluginGame {
    var games: std.ArrayList(W.PluginGame) = .empty;
    for (sets) |family| for (family.tags) |tag| {
        var platforms: std.ArrayList([]const u8) = .empty;
        var it = tag.platforms.iterator();
        if (!tag.platforms.eql(.full)) while (it.next()) |p| {
            const name = try a.dupe(u8, @tagName(p));
            std.mem.replaceScalar(u8, name, '_', '-');
            try platforms.append(a, name);
        };
        try games.append(a, .{
            .family = .from(family.name),
            .name = .from(tag.name),
            .platforms = try texts(a, platforms.items),
            .exes = try texts(a, tag.exes),
            .ids = try texts(a, tag.ids),
            .engine = .from(tag.engine),
            .depends = .from(try a.dupe(W.Dependency, tag.depends)),
            .features = try texts(a, tag.features),
            .without = try texts(a, tag.without),
            .packedUntil = .from(tag.packed_until),
            .startWithProxy = tag.start_with_proxy,
        });
    };
    return games.items;
}

fn texts(a: Allocator, all: []const []const u8) error{OutOfMemory}!skry.Slice(skry.String) {
    const out = try a.alloc(skry.String, all.len);
    for (all, out) |from, *to| to.* = .from(from);
    return .from(out);
}

pub fn hashOf(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
