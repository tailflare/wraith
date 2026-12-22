//! The site's catalog: `plugins-<API level>.json`, the plugins Wraith gets, and `games.json`, every game's pictures and every id
//! it goes by.
//! Each is signed by a `.sig` beside it. The last good copies are saved, so being offline doesn't stop anything.

const std = @import("std");
const build_info = @import("build_info");
const files = @import("lib_files");
const install = @import("shared_install");
const plugins = @import("shared_plugins");
const Api = @import("shared_units");
const games = @import("shared_games");
const W = @import("wraith").Wraith;

const Why = install.Why;

pub const essentials = @import("essentials.zig");
pub const installs = @import("installs.zig");

pub const Error = Why.Error;

pub const games_name = "games.json";
pub const plugins_name = plugins.Index.file_name;

/// Where it is, and who signs it.
pub const Source = struct {
    /// A folder works too, as tests use.
    url: []const u8 = build_info.catalog,

    /// Public.
    key: []const u8 = build_info.catalog_key,

    /// The site, for links to plugins' pages.
    site: []const u8 = build_info.site,
};

pub const Catalog = struct {
    plugins: W.PluginIndex,

    /// `games.json`, for `idsOf` and `pictureOf`.
    games: []const u8,

    /// Why the saved copy is used instead of the site's, if it is.
    offline: ?[]const u8 = null,

    /// `id` and every other id its game goes by.
    pub fn idsOf(c: Catalog, a: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]const []const u8 {
        return games.stores.catalog.idsOf(a, c.games, id);
    }

    /// Where install `id`'s picture of that shape is under the catalog, if it has one.
    pub fn pictureOf(c: Catalog, a: std.mem.Allocator, id: []const u8, shape: games.stores.catalog.Shape) error{OutOfMemory}!?[]const u8 {
        return games.stores.catalog.pictureOf(a, c.games, id, shape);
    }
};

/// The picture at `path` under the catalog, from `pictureOf`, saved in `folder` the first time. Each is named by its
/// SHA-256, which is checked, so the signed `games.json` vouches for it too.
pub fn picture(a: std.mem.Allocator, io: std.Io, source: Source, folder: []const u8, path: []const u8, why: *Why) Error![]const u8 {
    const saved = try std.fs.path.join(a, &.{ folder, path });
    if (install.fetch.text(a, io, saved, why)) |data| return data else |err| if (err == error.OutOfMemory) return err;
    const url = try std.mem.join(a, "/", &.{ source.url, path });
    const data = try install.fetch.text(a, io, url, why);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &sum, .{});
    const want = std.fs.path.stem(path);
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), want)) return why.fail("{s} isn't the picture games.json names", .{url});
    files.writeOne(a, io, saved, data) catch |err| return why.fail("can't write {s}: {t}", .{ saved, err });
    return data;
}

/// The copy saved in `folder` last, without asking the site.
pub fn getSaved(a: std.mem.Allocator, api: *const Api, io: std.Io, source: Source, folder: []const u8, why: *Why) Error!Catalog {
    return read(a, api, io, folder, source.key, why);
}

/// The site's, saved in `folder` once it's checked, or the copy saved there last if the site's can't be had.
/// `a` is an arena.
pub fn get(a: std.mem.Allocator, api: *const Api, io: std.Io, source: Source, folder: []const u8, why: *Why) Error!Catalog {
    if (fresh(a, api, io, source, folder, why)) |c| return c else |err| if (err == error.OutOfMemory) return err;
    const failed = why.text;
    var c = read(a, api, io, folder, source.key, why) catch |err| {
        if (err == error.Failed) why.text = failed;
        return err;
    };
    c.offline = failed;
    return c;
}

fn fresh(a: std.mem.Allocator, api: *const Api, io: std.Io, source: Source, folder: []const u8, why: *Why) Error!Catalog {
    var got: [2]Signed = undefined;
    for (&got, [_][]const u8{ plugins_name, games_name }) |*s, name| {
        const url = try std.mem.join(a, "/", &.{ source.url, name });
        s.* = .{ .name = name, .text = try install.fetch.text(a, io, url, why), .signature = try install.fetch.text(a, io, try sigOf(a, url), why) };
        install.keys.verify(s.text, s.signature, source.key) catch return why.fail("{s} isn't signed by the catalog's key", .{url});
    }
    const c = try parse(a, api, got[0].text, got[1].text, source.url, why);
    for (got) |s| {
        const path = try std.fs.path.join(a, &.{ folder, s.name });
        files.writeOne(a, io, path, s.text) catch |err| return why.fail("can't write {s}: {t}", .{ path, err });
        const sig = try sigOf(a, path);
        files.writeOne(a, io, sig, s.signature) catch |err| return why.fail("can't write {s}: {t}", .{ sig, err });
    }
    return c;
}

/// The copy saved in `folder`, checked again, as what's saved could have been changed.
fn read(a: std.mem.Allocator, api: *const Api, io: std.Io, folder: []const u8, key: []const u8, why: *Why) Error!Catalog {
    var texts: [2][]const u8 = undefined;
    for (&texts, [_][]const u8{ plugins_name, games_name }) |*t, name| {
        const path = try std.fs.path.join(a, &.{ folder, name });
        t.* = try install.fetch.text(a, io, path, why);
        install.keys.verify(t.*, try install.fetch.text(a, io, try sigOf(a, path), why), key) catch return why.fail("{s} isn't signed by the catalog's key", .{path});
    }
    return parse(a, api, texts[0], texts[1], folder, why);
}

const Signed = struct { name: []const u8, text: []const u8, signature: []const u8 };

fn parse(a: std.mem.Allocator, api: *const Api, plugins_text: []const u8, games_text: []const u8, from: []const u8, why: *Why) Error!Catalog {
    const index = try plugins.Index.read(a, api, plugins_text) orelse return why.fail("{s} has a {s} Wraith can't read", .{ from, plugins_name });
    return .{ .plugins = index, .games = games_text };
}

fn sigOf(a: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{s}.sig", .{path});
}

const testing = std.testing;

test {
    _ = essentials;
    _ = installs;
}

const plugins_json = std.fmt.comptimePrint(
    \\{{"plugins":[{{"id":"tools","essential":false,"releases":[{{"manifest":{{"id":"tools","name":"Tools","apiLevel":{d},"plugin":{{"title":"Tools","version":"1.0.0","summary":null,"author":null,"native":null,"dotnet":null}},"games":[],"files":[]}},"file":"https://example.com/tools-1.0.0.wrp","size":3,"sha256":"aa","date":"2026-12-18T00:00:00Z"}}]}}],"disabled":[],"pulled":[]}}
, .{W.api_level});
const games_json =
    \\{"games":{"example-game":{"wide":"pictures/2cea274d0bedc39ec4ab6ba9e59ec889e3ed6fb56a1cf088a64d9b383378dc97.jpg"}},
    \\"ids":{"steam.1":"example-game","example-game":"example-game","old-example":"example-game"}}
;

fn publish(io: std.Io, dir: std.Io.Dir, secret: []const u8, name: []const u8, text: []const u8) !void {
    var sig_name: [64]u8 = undefined;
    try dir.writeFile(io, .{ .sub_path = name, .data = text });
    try dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&sig_name, "{s}.sig", .{name}), .data = &try install.keys.sign(text, secret) });
}

test "the site's is checked and saved, the saved copy used when the site can't be had, and nothing that isn't signed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "site");
    var site = try tmp.dir.openDir(io, "site", .{});
    defer site.close(io);
    const pair = install.keys.generate(io);
    try publish(io, site, &pair.secret, plugins_name, plugins_json);
    try publish(io, site, &pair.secret, games_name, games_json);
    const source: Source = .{ .url = try std.fs.path.join(a, &.{ top, "site" }), .key = &pair.public };
    const saved = try std.fs.path.join(a, &.{ top, "saved" });
    var why: Why = .{ .a = a };
    const api = try Api.init(a);

    const c = try get(a, &api, io, source, saved, &why);
    try testing.expectEqual(null, c.offline);
    try testing.expectEqualStrings("1.0.0", plugins.Index.pick(plugins.Index.find(&c.plugins, "tools").?, null).?.manifest.plugin.version.slice());
    const ids = try c.idsOf(a, "steam.1");
    try testing.expectEqual(3, ids.len);

    // The site's gone
    const gone: Source = .{ .url = try std.fs.path.join(a, &.{ top, "nowhere" }), .key = &pair.public };
    const offline = try get(a, &api, io, gone, saved, &why);
    try testing.expect(offline.offline != null);
    try testing.expectEqualStrings(games_json, offline.games);

    // Signed by another key: the saved copy, which is still good, is used
    const other = install.keys.generate(io);
    try publish(io, site, &other.secret, games_name, "{}");
    const forged = try get(a, &api, io, source, saved, &why);
    try testing.expect(std.mem.indexOf(u8, forged.offline.?, "isn't signed") != null);
    try testing.expectEqualStrings(games_json, forged.games);

    // And with nothing good saved, it fails with why the site's wasn't used
    try testing.expectError(error.Failed, get(a, &api, io, source, try std.fs.path.join(a, &.{ top, "empty" }), &why));
    try testing.expect(std.mem.indexOf(u8, why.text, "isn't signed") != null);
}

test "a game's picture is checked and saved, then read from where it's saved" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const source: Source = .{ .url = try std.fs.path.join(a, &.{ top, "site" }), .key = "" };
    const c: Catalog = .{ .plugins = .{ .plugins = .empty, .disabled = .empty, .pulled = .empty }, .games = games_json };
    const path = (try c.pictureOf(a, "steam.1", .wide)).?;
    try testing.expectEqual(null, try c.pictureOf(a, "steam.1", .tall));
    // The SHA-256 of "picture"
    try tmp.dir.createDirPath(io, "site/pictures");
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ "site", path }), .data = "picture" });
    try tmp.dir.writeFile(io, .{ .sub_path = "site/pictures/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.jpg", .data = "other" });
    const folder = try std.fs.path.join(a, &.{ top, "saved" });
    var why: Why = .{ .a = a };

    try testing.expectEqualStrings("picture", try picture(a, io, source, folder, path, &why));
    try tmp.dir.deleteTree(io, "site");
    try testing.expectEqualStrings("picture", try picture(a, io, source, folder, path, &why));
    try testing.expectError(error.Failed, picture(a, io, source, folder, "pictures/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.jpg", &why));
}
