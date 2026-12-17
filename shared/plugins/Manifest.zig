//! A package's `plugin.json`: a `Wraith.PluginManifest` made from the plugin's files.

const std = @import("std");
const dyn = @import("skry_dyn");
const Api = @import("shared_api");
const wraith = @import("wraith");
const File = @import("lib_files").File;
const plugins = @import("root.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const Allocator = std.mem.Allocator;

pub const file_name = "plugin.json";

/// Its text, for `d` with `files`. It's `a`'s, for an arena.
pub fn write(a: Allocator, d: *const plugins.Definition, files: []const File) error{ OutOfMemory, Failed }![]const u8 {
    const m = try of(a, d, files);
    var api = Api.init(a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    defer api.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    dyn.json.write(&out.writer, .at(&api.unit, api.variant, api.typeOf("Wraith.PluginManifest"), @ptrCast(@constCast(&m))), .{ .whitespace = .indent_2 }) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else error.Failed;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Parses `text`, or null if it's invalid. Allocated in `a`, an arena.
pub fn read(a: Allocator, text: []const u8) error{OutOfMemory}!?W.PluginManifest {
    var api = Api.init(a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer api.deinit();
    const value = dyn.json.read(a, &api.unit, api.variant, api.typeOf("Wraith.PluginManifest"), text, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return @as(*const W.PluginManifest, @ptrCast(@alignCast(value.ptr))).*;
}

fn of(a: Allocator, d: *const plugins.Definition, files: []const File) error{OutOfMemory}!W.PluginManifest {
    var games: std.ArrayList(W.PluginGame) = .empty;
    for (d.games) |family| for (family.tags) |tag| {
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
            .features = try texts(a, tag.listed.features),
            .without = try texts(a, tag.listed.without),
        });
    };
    var found: std.ArrayList(plugins.features.Feature) = .empty;
    for (files) |f| if (plugins.isSkry(f.path)) try plugins.features.declared(a, f.data, &found);
    const declares = try a.alloc(W.PluginFeature, found.items.len);
    for (found.items, declares) |from, *to| to.* = .{ .name = .from(from.name), .title = .from(from.title), .summary = .from(from.summary), .icon = .from(from.icon) };
    const listed = try a.alloc(W.PackedFile, files.len);
    for (files, listed) |f, *to| to.* = .{ .path = .from(f.path), .size = f.data.len, .sha256 = .from(try a.dupe(u8, &hashOf(f.data))) };
    return .{
        .id = .from(d.id),
        .name = .from(d.name),
        .version = .from(d.version),
        .apiLevel = W.api_level,
        .plugin = d.plugin.*,
        .games = .from(games.items),
        .features = try texts(a, d.listed.features),
        .without = try texts(a, d.listed.without),
        .declares = .from(declares),
        .files = .from(listed),
    };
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
