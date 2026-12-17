//! The site's game list, `games.json`: every game's slug and store ids. The daemon saves the latest, so games don't need the network.

const std = @import("std");

/// The slug for install `id`, like `steam-1245620`, if it's in the catalog.
pub fn slugOf(a: std.mem.Allocator, text: []const u8, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const games = field(parsed, "games", .array) orelse return null;
    for (games.items) |g| {
        const slug = field(g, "slug", .string) orelse continue;
        const ids = field(g, "ids", .array) orelse continue;
        for (ids.items) |entry| if (field(entry, "id", .string)) |ident| if (std.mem.eql(u8, ident, id)) return slug;
    }
    return null;
}

/// `id` and its slug if it has one. Manifests match games by these.
pub fn idsOf(a: std.mem.Allocator, text: ?[]const u8, id: []const u8) error{OutOfMemory}![]const []const u8 {
    const slug = if (text) |t| try slugOf(a, t, id) else null;
    return if (slug) |s| try a.dupe([]const u8, &.{ id, s }) else try a.dupe([]const u8, &.{id});
}

fn field(v: std.json.Value, name: []const u8, comptime kind: std.meta.Tag(std.json.Value)) ?@FieldType(std.json.Value, @tagName(kind)) {
    if (v != .object) return null;
    const got = v.object.get(name) orelse return null;
    return if (got == kind) @field(got, @tagName(kind)) else null;
}

test "an install's slug, from any of its stores' ids" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{"games":[
        \\  {"slug":"far","name":"Far","ids":[{"id":"steam-2"}]},
        \\  {"slug":"kai","name":"Kai","ids":[{"id":"gog-1"},{"id":"steam-1","url":"https://example.com"}]}
        \\]}
    ;
    try std.testing.expectEqualStrings("kai", (try slugOf(a, text, "gog-1")).?);
    try std.testing.expectEqualStrings("kai", (try slugOf(a, text, "steam-1")).?);
    try std.testing.expectEqual(null, try slugOf(a, text, "steam-9"));
    try std.testing.expectEqual(null, try slugOf(a, "not json", "steam-1"));
    const ids = try idsOf(a, text, "steam-2");
    try std.testing.expectEqual(2, ids.len);
    try std.testing.expectEqualStrings("far", ids[1]);
    try std.testing.expectEqual(1, (try idsOf(a, null, "steam-2")).len);
}
