//! Essentials: plugins admins mark on the site, installed and updated in every game they're for, unless another essential for that game supersedes one.

const std = @import("std");
const plugins = @import("shared_plugins");
const W = @import("wraith").Wraith;

const Index = plugins.Index;
const Here = plugins.games.Here;

/// How a plugin is for a game.
pub const Fit = enum { game, engine, any };

/// How `m` is for the game at `here`, or null if it isn't. `a` is an arena.
pub fn fit(a: std.mem.Allocator, m: *const W.PluginManifest, here: Here) error{OutOfMemory}!?Fit {
    if (m.games.len == 0) return .any;
    var by_engine = false;
    for (m.games.slice()) |*g| {
        const by = (try tagOf(a, g)).match(here) orelse continue;
        if (by != .engine) return .game;
        by_engine = true;
    }
    return if (by_engine) .engine else null;
}

/// A manifest's game as a tag, without its platforms.
pub fn tagOf(a: std.mem.Allocator, g: *const W.PluginGame) error{OutOfMemory}!plugins.games.Tag {
    return .{ .name = g.name.slice(), .platforms = .full, .exes = try texts(a, g.exes.slice()), .ids = try texts(a, g.ids.slice()), .engine = g.engine.optional() };
}

fn texts(a: std.mem.Allocator, from: anytype) error{OutOfMemory}![]const []const u8 {
    const out = try a.alloc([]const u8, from.len);
    for (from, out) |s, *o| o.* = s.slice();
    return out;
}

/// The newest release this Wraith loads of each essential for the game at `here`. `a` is an arena.
pub fn forGame(a: std.mem.Allocator, index: *const W.PluginIndex, here: Here) error{OutOfMemory}![]const *const W.IndexedRelease {
    var made: std.ArrayList(*const W.IndexedRelease) = .empty;
    for (index.plugins.slice()) |*p| {
        if (!p.essential) continue;
        const r = Index.pick(p, null) orelse continue;
        const f = try fit(a, &r.manifest, here) orelse continue;
        if (f != .any) try made.append(a, r);
    }
    var out: std.ArrayList(*const W.IndexedRelease) = .empty;
    for (made.items) |r| if (!stoodIn(made.items, r)) try out.append(a, r);
    return out.items;
}

/// Whether another of `all` supersedes `r`: not one it names back.
fn stoodIn(all: []const *const W.IndexedRelease, r: *const W.IndexedRelease) bool {
    const id = r.manifest.id.slice();
    for (all) |q| {
        if (q == r) continue;
        if (plugins.supersedes(&q.manifest.plugin, id) and !plugins.supersedes(&r.manifest.plugin, q.manifest.id.slice())) return true;
    }
    return false;
}

/// A `plugins-<API level>.json` with a release of each, as `{ id, essential, games, supersedes }`.
pub fn indexJson(a: std.mem.Allocator, all: []const [4][]const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"plugins\":[");
    for (all, 0..) |p, i| {
        if (i > 0) try out.append(a, ',');
        try out.print(a,
            \\{{"id":"{0s}","essential":{1s},"releases":[{{"manifest":{{"id":"{0s}","name":"{0s}","apiLevel":{4d},"plugin":{{"title":"{0s}","version":"1.0.0","summary":null,"author":null,"native":null,"dotnet":null,"supersedes":[{3s}]}},"games":[{2s}],"files":[]}},"file":"{0s}-1.0.0.wrp","size":0,"sha256":"","date":"2026-12-18T00:00:00Z"}}]}}
        , .{ p[0], p[1], p[2], p[3], W.api_level });
    }
    try out.appendSlice(a, "],\"disabled\":[],\"pulled\":[]}");
    return out.items;
}

const tests = struct {
    const Api = @import("shared_units");

    const testing = std.testing;

    const unity_tag =
        \\{"family":"","name":"Unity","platforms":[],"exes":[],"ids":[],"engine":"unity","features":[],"without":[]}
    ;
    const game_tag =
        \\{"family":"","name":"Game","platforms":[],"exes":[],"ids":["steam.1"],"engine":null,"features":[],"without":[]}
    ;

    test "a game's essentials: its own and its engine's, not every game's, and not one another supersedes" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const api = try Api.init(a);
        const index = (try Index.read(a, &api, try indexJson(a, &.{
            .{ "unity", "true", unity_tag, "" },
            .{ "fix", "true", game_tag, "\"unity\"" },
            .{ "everywhere", "true", "", "" },
            .{ "optional", "false", game_tag, "" },
            // Naming each other, both are got
            .{ "left", "true", game_tag, "\"right\"" },
            .{ "right", "true", game_tag, "\"left\"" },
        }))).?;
        const ids = struct {
            fn of(x: std.mem.Allocator, got: []const *const W.IndexedRelease) ![]const u8 {
                var out: std.ArrayList(u8) = .empty;
                for (got) |r| try out.print(x, "{s} ", .{r.manifest.id.slice()});
                return out.items;
            }
        };
        try testing.expectEqualStrings("fix left right ", try ids.of(a, try forGame(a, &index, .{ .ids = &.{"steam.1"}, .engine = "unity" })));
        try testing.expectEqualStrings("unity ", try ids.of(a, try forGame(a, &index, .{ .ids = &.{"steam.2"}, .engine = "unity" })));
        try testing.expectEqualStrings("", try ids.of(a, try forGame(a, &index, .{ .ids = &.{"steam.2"} })));
    }
};

test {
    _ = tests;
}
