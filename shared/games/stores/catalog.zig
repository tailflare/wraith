//! The site's game index, `games.json`: each id a game goes by, its slug and store ids, to its slug. The daemon saves the latest, so games don't need the network.

const std = @import("std");

/// The slug for install `id`, like `steam.1245620`, if the index has it.
pub fn slugOf(a: std.mem.Allocator, text: []const u8, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const index = try parse(a, text) orelse return null;
    return switch (index.get(id) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// `id` and every other id its game goes by. Manifests match games by these.
pub fn idsOf(a: std.mem.Allocator, text: ?[]const u8, id: []const u8) error{OutOfMemory}![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    try ids.append(a, id);
    const index = if (text) |t| try parse(a, t) orelse return ids.items else return ids.items;
    const slug = switch (index.get(id) orelse return ids.items) {
        .string => |s| s,
        else => return ids.items,
    };
    var it = index.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == .string and std.mem.eql(u8, e.value_ptr.string, slug) and !std.mem.eql(u8, e.key_ptr.*, id)) try ids.append(a, e.key_ptr.*);
    }
    return ids.items;
}

fn parse(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?std.json.ObjectMap {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    return if (parsed == .object) parsed.object else null;
}

test "an install's game, from any of its ids" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{"far":"far","steam.2":"far","kai":"kai","old-kai":"kai","gog.1":"kai","steam.1":"kai"}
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
