//! The site's catalog: its plugins, games, and names for engines, features and tags, each signed by a `.sig`. The last good copies are saved, so being offline doesn't stop anything.

const std = @import("std");
const build_info = @import("build_info");
const files = @import("lib_files");
const install = @import("shared_install");
const plugins = @import("shared_plugins");
const Api = @import("shared_units");
const games = @import("shared_games");
const W = @import("wraith").Wraith;

const Why = install.Why;

const log = std.log.scoped(.catalog);

pub const essentials = @import("essentials.zig");
pub const installs = @import("installs.zig");
pub const Repository = @import("Repository.zig");

pub const Error = Why.Error;

pub const games_name = "games.json";
pub const plugins_name = plugins.Index.file_name;

/// The first `needed` are what a catalog can't do without.
const names = [_][]const u8{ plugins_name, games_name, "engines.json", "features.json", "tags.json" };
const needed = 2;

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

    /// `engines.json`, `features.json` and `tags.json`, each empty if there's none.
    engines: []const u8 = "",
    features: []const u8 = "",
    tags: []const u8 = "",

    /// Why the saved copy is used instead of the site's, if it is.
    offline: ?[]const u8 = null,

    /// Why there's nothing of the site's, not even saved.
    missing: ?[]const u8 = null,

    /// Those the player added.
    others: []const Repository = &.{},

    /// With nothing in it.
    pub const none: Catalog = .{ .plugins = .{ .plugins = .empty, .disabled = .empty, .pulled = .empty }, .games = "" };

    /// A repository's plugins.
    pub const Stock = struct { address: []const u8, plugins: *const W.PluginIndex };

    /// Every repository's, the one at `first` before the rest and the site's before others'.
    pub fn stocks(c: *const Catalog, a: std.mem.Allocator, first: []const u8) error{OutOfMemory}![]const Stock {
        const out = try a.alloc(Stock, c.others.len + 1);
        out[0] = .{ .address = Repository.site, .plugins = &c.plugins };
        for (c.others, out[1..]) |*o, *to| to.* = .{ .address = o.added.address, .plugins = &o.plugins };
        for (out, 0..) |s, i| if (Repository.same(s.address, first)) {
            std.mem.copyBackwards(Stock, out[1 .. i + 1], out[0..i]);
            out[0] = s;
            break;
        };
        return out;
    }

    /// The plugins of the one at `address`, or null if it isn't the player's.
    pub fn stockOf(c: *const Catalog, address: []const u8) ?*const W.PluginIndex {
        if (std.mem.eql(u8, address, Repository.site)) return &c.plugins;
        for (c.others) |*o| if (Repository.same(o.added.address, address)) return &o.plugins;
        return null;
    }

    /// Why the one at `address` couldn't be read, if it couldn't.
    pub fn problemOf(c: *const Catalog, address: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, address, Repository.site)) return c.missing orelse c.offline;
        for (c.others) |*o| if (Repository.same(o.added.address, address)) return o.problem;
        return null;
    }

    /// `id` and every other id its game goes by.
    pub fn idsOf(c: Catalog, a: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]const []const u8 {
        return games.stores.catalog.idsOf(a, c.games, id);
    }

    /// Where install `id`'s picture of that shape is under the catalog, if it has one.
    pub fn pictureOf(c: Catalog, a: std.mem.Allocator, id: []const u8, shape: games.stores.catalog.Shape) error{OutOfMemory}!?[]const u8 {
        return games.stores.catalog.pictureOf(a, c.games, id, shape);
    }
};

/// The picture at `path` under the catalog, from `pictureOf`, saved in `folder` the first time. It's named by its SHA-256, which is checked, so the signed `games.json` vouches for it.
pub fn picture(a: std.mem.Allocator, io: std.Io, source: Source, folder: []const u8, path: []const u8, why: *Why) Error![]const u8 {
    const saved = try std.fs.path.join(a, &.{ folder, path });
    if (install.fetch.text(a, io, saved, why)) |data| return data else |err| if (err == error.OutOfMemory) return err;
    const url = try std.mem.join(a, "/", &.{ source.url, path });
    const data = try install.fetch.text(a, io, url, why);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &sum, .{});
    const want = std.fs.path.stem(path);
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), want)) return why.fail("{s} isn't the picture games.json names", .{url});
    files.writeOne(io, saved, data) catch |err| return why.fail("can't write {s}: {t}", .{ saved, err });
    return data;
}

/// The picture at `url` whose MD5 is `md5`, in hex, saved in `folder` the first time.
pub fn storePicture(a: std.mem.Allocator, io: std.Io, folder: []const u8, url: []const u8, md5: []const u8, why: *Why) Error![]const u8 {
    const saved = try std.fs.path.join(a, &.{ folder, "stores", md5 });
    if (install.fetch.text(a, io, saved, why)) |data| return data else |err| if (err == error.OutOfMemory) return err;
    const data = try install.fetch.text(a, io, url, why);
    var sum: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &sum, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), md5)) return why.fail("{s} isn't the picture its store names", .{url});
    files.writeOne(io, saved, data) catch |err| return why.fail("can't write {s}: {t}", .{ saved, err });
    return data;
}

/// The copy saved in `folder` last, without asking the site.
pub fn getSaved(a: std.mem.Allocator, api: *const Api, io: std.Io, source: Source, folder: []const u8, why: *Why) Error!Catalog {
    return read(a, api, io, folder, source.key, why);
}

/// The site's, saved in `folder` once it's checked, or the last copy saved there if the site's can't be had. `a` is an arena.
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
    // All at once, as it's mostly waiting
    var got: [names.len]Got = undefined;
    var group: std.Io.Group = .init;
    for (&got, names) |*g, name| {
        g.* = .{ .why = .{ .a = a } };
        group.async(io, Got.get, .{ g, a, io, source.url, name, source.key });
    }
    group.await(io) catch return why.fail("stopped before {s} was read", .{source.url});
    var texts: [names.len][]const u8 = undefined;
    for (&got, &texts, names, 0..) |*g, *t, name, i| {
        const file = g.file catch |err| {
            if (err == error.OutOfMemory) return err;
            if (i < needed) {
                why.text = g.why.text;
                return err;
            }
            log.info("using the {s} saved last, as {s}", .{ name, g.why.text });
            t.* = try savedText(a, io, folder, name, source.key);
            continue;
        };
        t.* = file.text;
    }
    const c = try parse(a, api, texts, source.url, why);
    for (got, names) |g, name| {
        const file = g.file catch continue;
        try save(a, io, folder, name, file, why);
    }
    return c;
}

pub fn save(a: std.mem.Allocator, io: std.Io, folder: []const u8, name: []const u8, file: Signed, why: *Why) Error!void {
    const path = try std.fs.path.join(a, &.{ folder, name });
    files.writeOne(io, path, file.text) catch |err| return why.fail("can't write {s}: {t}", .{ path, err });
    const sig = try sigOf(a, path);
    files.writeOne(io, sig, file.signature orelse return) catch |err| return why.fail("can't write {s}: {t}", .{ sig, err });
}

/// The copy saved in `folder`, checked again, as what's saved could have been changed.
fn read(a: std.mem.Allocator, api: *const Api, io: std.Io, folder: []const u8, key: []const u8, why: *Why) Error!Catalog {
    var texts: [names.len][]const u8 = undefined;
    for (&texts, names, 0..) |*t, name, i| t.* = if (i < needed) (try signed(a, io, folder, name, key, why)).text else try savedText(a, io, folder, name, key);
    return parse(a, api, texts, folder, why);
}

/// `name` as it's saved in `folder`, or empty if it isn't.
fn savedText(a: std.mem.Allocator, io: std.Io, folder: []const u8, name: []const u8, key: []const u8) error{OutOfMemory}![]const u8 {
    var why: Why = .{ .a = a };
    return if (signed(a, io, folder, name, key, &why)) |s| s.text else |err| if (err == error.OutOfMemory) error.OutOfMemory else "";
}

/// A file, and its signature if it has to be signed.
pub const Signed = struct { text: []const u8, signature: ?[]const u8 };

pub const Got = struct {
    why: Why,
    file: Error!Signed = error.Failed,

    pub fn get(g: *Got, a: std.mem.Allocator, io: std.Io, from: []const u8, name: []const u8, key: ?[]const u8) void {
        g.file = signed(a, io, from, name, key, &g.why);
    }
};

/// `name` in `from`, a URL or a folder, checked against the `.sig` beside it if there's a `key`.
pub fn signed(a: std.mem.Allocator, io: std.Io, from: []const u8, name: []const u8, key: ?[]const u8, why: *Why) Error!Signed {
    const at = try std.mem.join(a, "/", &.{ from, name });
    const text = try install.fetch.text(a, io, at, why);
    const by = key orelse return .{ .text = text, .signature = null };
    const signature = try install.fetch.text(a, io, try sigOf(a, at), why);
    install.keys.verify(text, signature, by) catch return why.fail("{s} isn't signed by its repository's key", .{at});
    return .{ .text = text, .signature = signature };
}

fn parse(a: std.mem.Allocator, api: *const Api, texts: [names.len][]const u8, from: []const u8, why: *Why) Error!Catalog {
    const index = try plugins.Index.read(a, api, texts[0]) orelse return why.fail("{s} has a {s} Wraith can't read", .{ from, plugins_name });
    return .{ .plugins = index, .games = texts[1], .engines = texts[2], .features = texts[3], .tags = texts[4] };
}

fn sigOf(a: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{s}.sig", .{path});
}

const tests = struct {
    const testing = std.testing;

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
        try publish(io, site, &pair.secret, "engines.json", "{\"engines\":{}}");
        const source: Source = .{ .url = try std.fs.path.join(a, &.{ top, "site" }), .key = &pair.public };
        const saved = try std.fs.path.join(a, &.{ top, "saved" });
        var why: Why = .{ .a = a };
        const api = try Api.init(a);

        const c = try get(a, &api, io, source, saved, &why);
        try testing.expectEqual(null, c.offline);
        try testing.expectEqualStrings("1.0.0", plugins.Index.pick(plugins.Index.find(&c.plugins, "tools").?, null).?.manifest.plugin.version.slice());
        const ids = try c.idsOf(a, "steam.1");
        try testing.expectEqual(3, ids.len);
        try testing.expectEqualStrings("{\"engines\":{}}", c.engines);
        try testing.expectEqualStrings("", c.tags);

        // One it can do without is wrong, so only that's as it was saved
        try publish(io, site, &install.keys.generate(io).secret, "engines.json", "{}");
        try publish(io, site, &pair.secret, "tags.json", "{\"tags\":{}}");
        const some = try get(a, &api, io, source, saved, &why);
        try testing.expectEqual(null, some.offline);
        try testing.expectEqualStrings("{\"engines\":{}}", some.engines);
        try testing.expectEqualStrings("{\"tags\":{}}", some.tags);

        // The site's gone
        const gone: Source = .{ .url = try std.fs.path.join(a, &.{ top, "nowhere" }), .key = &pair.public };
        const offline = try get(a, &api, io, gone, saved, &why);
        try testing.expect(offline.offline != null);
        try testing.expectEqualStrings(games_json, offline.games);
        try testing.expectEqualStrings("{\"tags\":{}}", offline.tags);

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

    test "a store's picture is checked and saved, then read from where it's saved" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const top = try tmp.dir.realPathFileAlloc(io, ".", a);
        const url = try std.fs.path.join(a, &.{ top, "store.jpg" });
        try tmp.dir.writeFile(io, .{ .sub_path = "store.jpg", .data = "picture" });
        var why: Why = .{ .a = a };
        const md5 = "5456fc54c74a297ce994998c2873b370";

        try testing.expectError(error.Failed, storePicture(a, io, top, url, "00000000000000000000000000000000", &why));
        try testing.expectEqualStrings("picture", try storePicture(a, io, top, url, md5, &why));
        try tmp.dir.deleteFile(io, "store.jpg");
        try testing.expectEqualStrings("picture", try storePicture(a, io, top, url, md5, &why));
    }
};

test {
    _ = tests;
    _ = essentials;
    _ = installs;
    _ = Repository;
}
