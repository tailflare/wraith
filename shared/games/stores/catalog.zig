//! The site's game index, `games.json`: `games`, each game by its slug with its pictures, and `ids`, each id a game
//! goes by, its slug and store ids, to its slug. The daemon saves the latest, so games don't need the network.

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

/// Where install `id`'s picture of that shape is in the catalog, like `pictures/<sha256>.jpg`. Null if it has none, or
/// a path that isn't one, so the index can't point anywhere else.
pub fn pictureOf(a: std.mem.Allocator, text: []const u8, id: []const u8, shape: Shape) error{OutOfMemory}!?[]const u8 {
    const slug = try slugOf(a, text, id) orelse return null;
    const all = try section(a, text, "games") orelse return null;
    const game = all.get(slug) orelse return null;
    if (game != .object) return null;
    const path = string(game.object.get(@tagName(shape))) orelse return null;
    return if (isPicture(path)) path else null;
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
