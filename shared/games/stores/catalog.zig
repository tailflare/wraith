//! The site's game index, `games.json`: `games`, each game by its slug with its pictures, and `ids`, from each slug and store id to its slug. The daemon saves the latest, so games don't need the network.

const std = @import("std");

pub const Shape = enum { wide, tall };

/// The slug for install `id`, like `steam.1245620`, if the index has it.
pub fn slugOf(a: std.mem.Allocator, text: []const u8, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const ids = try section(a, text, "ids") orelse return null;
    return string(ids.get(id));
}

/// `id` and every other id its game goes by. Manifests match games by these.
pub fn idsOf(a: std.mem.Allocator, text: ?[]const u8, id: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, id);
    const ids = try section(a, text orelse return out.items, "ids") orelse return out.items;
    const slug = string(ids.get(id)) orelse return out.items;
    var it = ids.iterator();
    while (it.next()) |e| {
        const other = string(e.value_ptr.*) orelse continue;
        if (std.mem.eql(u8, other, slug) and !std.mem.eql(u8, e.key_ptr.*, id)) try out.append(a, e.key_ptr.*);
    }
    return out.items;
}

/// The slug of each game `listed` names, then every store id of theirs and what the site doesn't know, both in order.
pub fn allIds(a: std.mem.Allocator, text: []const u8, listed: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var slugs: std.array_hash_map.String(void) = .empty;
    var ids: std.array_hash_map.String(void) = .empty;
    for (listed) |id| {
        const slug = try slugOf(a, text, id) orelse {
            try ids.put(a, id, {});
            continue;
        };
        try slugs.put(a, slug, {});
        // One without a store is a slug, maybe an old one
        for (try idsOf(a, text, id)) |other| if (std.mem.findScalar(u8, other, '.') != null) try ids.put(a, other, {});
    }
    const out = try std.mem.concat(a, []const u8, &.{ slugs.keys(), ids.keys() });
    std.mem.sort([]const u8, out[0..slugs.count()], {}, before);
    std.mem.sort([]const u8, out[slugs.count()..], {}, before);
    return out;
}

fn before(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// Where install `id`'s picture of that shape is in the catalog, like `pictures/<sha256>.jpg`. Null for any other path, so the index can't point anywhere else.
pub fn pictureOf(a: std.mem.Allocator, text: []const u8, id: []const u8, shape: Shape) error{OutOfMemory}!?[]const u8 {
    const game = try gameOf(a, text, id) orelse return null;
    const path = string(game.get(@tagName(shape))) orelse return null;
    return if (isPicture(path)) path else null;
}

/// The engine install `id`'s game uses, like `unity`, if the site knows.
pub fn engineOf(a: std.mem.Allocator, text: []const u8, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const game = try gameOf(a, text, id) orelse return null;
    const engine = string(game.get("engine")) orelse return null;
    return if (engine.len > 0) engine else null;
}

/// What the site calls install `id`'s game, if it knows it.
pub fn nameOf(a: std.mem.Allocator, text: []const u8, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const game = try gameOf(a, text, id) orelse return null;
    return string(game.get("name"));
}

pub const Game = struct { slug: []const u8, name: []const u8 };

/// Every game the site has, by name.
pub fn games(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const Game {
    const all = try section(a, text, "games") orelse return &.{};
    const out = try a.alloc(Game, all.count());
    for (out, all.keys(), all.values()) |*o, slug, game| o.* = .{ .slug = slug, .name = (if (game == .object) string(game.object.get("name")) else null) orelse slug };
    std.mem.sort(Game, out, {}, struct {
        fn less(_: void, x: Game, y: Game) bool {
            return std.ascii.lessThanIgnoreCase(x.name, y.name);
        }
    }.less);
    return out;
}

fn gameOf(a: std.mem.Allocator, text: []const u8, id: []const u8) error{OutOfMemory}!?std.json.ObjectMap {
    const slug = try slugOf(a, text, id) orelse return null;
    const all = try section(a, text, "games") orelse return null;
    const game = all.get(slug) orelse return null;
    return if (game == .object) game.object else null;
}

/// `pictures/`, a SHA-256 in lowercase hex, and `.jpg`, `.png` or `.webp`.
fn isPicture(path: []const u8) bool {
    const name = if (std.mem.startsWith(u8, path, "pictures/")) path["pictures/".len..] else return false;
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return false;
    if (dot != 64 or typeOf(name) == null) return false;
    for (name[0..dot]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// A picture's MIME type, by its extension.
pub fn typeOf(path: []const u8) ?[]const u8 {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".jpg")) return "image/jpeg";
    if (std.mem.eql(u8, ext, ".png")) return "image/png";
    if (std.mem.eql(u8, ext, ".webp")) return "image/webp";
    return null;
}

fn section(a: std.mem.Allocator, text: []const u8, name: []const u8) error{OutOfMemory}!?std.json.ObjectMap {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (parsed != .object) return null;
    const got = parsed.object.get(name) orelse return null;
    return if (got == .object) got.object else null;
}

fn string(v: ?std.json.Value) ?[]const u8 {
    return if (v) |x| (if (x == .string) x.string else null) else null;
}

const tests = struct {
    test "an install's game, from any of its ids" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text =
            \\{"games":{"far":{},"kai":{}},"ids":{"far":"far","steam.2":"far","kai":"kai","old-kai":"kai","gog.1":"kai","steam.1":"kai"}}
        ;
        try std.testing.expectEqualStrings("kai", (try slugOf(a, text, "gog.1")).?);
        try std.testing.expectEqualStrings("kai", (try slugOf(a, text, "old-kai")).?);
        try std.testing.expectEqual(null, try slugOf(a, text, "steam.9"));
        try std.testing.expectEqual(null, try slugOf(a, "not json", "steam.1"));
        const ids = try idsOf(a, text, "steam.1");
        try std.testing.expectEqual(4, ids.len);
        try std.testing.expectEqualStrings("steam.1", ids[0]);
        for ([_][]const u8{ "kai", "old-kai", "gog.1" }) |want| {
            for (ids) |got| {
                if (std.mem.eql(u8, got, want)) break;
            } else return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(1, (try idsOf(a, null, "steam.2")).len);
        try std.testing.expectEqual(1, (try idsOf(a, text, "steam.9")).len);
    }

    test "ids with every other of their games, slugs first" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text =
            \\{"games":{},"ids":{"kai":"kai","old-kai":"kai","steam.1":"kai","gog.7":"kai","far":"far","steam.2":"far"}}
        ;
        const got = try allIds(a, text, &.{ "steam.9", "old-kai", "steam.2", "steam.1" });
        try std.testing.expectEqualStrings("far kai gog.7 steam.1 steam.2 steam.9", try std.mem.join(a, " ", got));
        try std.testing.expectEqual(1, (try allIds(a, "", &.{"steam.1"})).len);
    }

    test "a game's engine, if the site knows it" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text =
            \\{"games":{"kai":{"engine":"fdk"},"far":{}},"ids":{"far":"far","kai":"kai","gog.1":"kai"}}
        ;
        try std.testing.expectEqualStrings("fdk", (try engineOf(a, text, "gog.1")).?);
        try std.testing.expectEqual(null, try engineOf(a, text, "far"));
        try std.testing.expectEqual(null, try engineOf(a, text, "steam.9"));
    }

    test "every game, by name, and what one's called" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text =
            \\{"games":{"kai":{"name":"Kai"},"far":{"name":"Far"},"nameless":{}},"ids":{"kai":"kai","gog.1":"kai","nameless":"nameless"}}
        ;
        const all = try games(a, text);
        try std.testing.expectEqual(3, all.len);
        for (all, [_][]const u8{ "far", "kai", "nameless" }, [_][]const u8{ "Far", "Kai", "nameless" }) |g, slug, name| {
            try std.testing.expectEqualStrings(slug, g.slug);
            try std.testing.expectEqualStrings(name, g.name);
        }
        try std.testing.expectEqualStrings("Kai", (try nameOf(a, text, "gog.1")).?);
        try std.testing.expectEqual(null, try nameOf(a, text, "nameless"));
        try std.testing.expectEqual(0, (try games(a, "not json")).len);
    }

    test "a game's pictures, only where pictures are" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text =
            \\{"games":{"kai":{"wide":"pictures/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.jpg","tall":"../elsewhere.jpg"},"far":{}},
            \\"ids":{"far":"far","kai":"kai","steam.1":"kai"}}
        ;
        try std.testing.expectEqualStrings("pictures/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.jpg", (try pictureOf(a, text, "steam.1", .wide)).?);
        try std.testing.expectEqual(null, try pictureOf(a, text, "steam.1", .tall));
        try std.testing.expectEqual(null, try pictureOf(a, text, "far", .wide));
        try std.testing.expectEqual(null, try pictureOf(a, text, "steam.9", .wide));
    }
};

test {
    _ = tests;
}
