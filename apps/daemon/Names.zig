//! What staff on the site call engines, features and tags. What can't be read is left out, as names aren't worth failing for.

const std = @import("std");
const wraith = @import("wraith");
const catalog = @import("shared_catalog");
const C = @import("shared_commands").Commands;

const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Map = std.json.ObjectMap;

const Names = @This();

engines: Map = .empty,
features: Map = .empty,
tags: Map = .empty,

/// Allocated in `a`, an arena, and pointing into `c`.
pub fn of(a: Allocator, c: *const catalog.Catalog) error{OutOfMemory}!Names {
    return .{ .engines = try section(a, c.engines, "engines"), .features = try section(a, c.features, "features"), .tags = try section(a, c.tags, "tags") };
}

/// Engine `id`'s, in any case, or null if staff haven't listed it.
pub fn engine(n: *const Names, id: []const u8) ?[]const u8 {
    for (n.engines.keys(), n.engines.values()) |k, v| if (std.ascii.eqlIgnoreCase(k, id)) return string(v, "name");
    return null;
}

/// Those of `ids` staff have, in `a`.
pub fn tagsOf(n: *const Names, a: Allocator, ids: []const skry.String) error{OutOfMemory}!skry.Slice(W.PluginTag) {
    var out: std.ArrayList(W.PluginTag) = .empty;
    for (ids) |id| {
        const v = n.tags.get(id.slice()) orelse continue;
        const tone = std.meta.stringToEnum(W.TagTone, string(v, "tone") orelse "") orelse .plain;
        try out.append(a, .{ .id = try text(a, id.slice()), .title = try text(a, string(v, "title") orelse continue), .tone = tone });
    }
    return .from(out.items);
}

/// All but the tags, which come with each plugin, in `a`.
pub fn answer(n: *const Names, a: Allocator) error{OutOfMemory}!C.Names {
    var engines: std.ArrayList(C.EngineName) = .empty;
    for (n.engines.keys(), n.engines.values()) |id, v| try engines.append(a, .{ .id = try text(a, id), .name = try text(a, string(v, "name") orelse continue) });
    var features: std.ArrayList(C.Feature) = .empty;
    for (n.features.keys(), n.features.values()) |name, v| try features.append(a, .{
        .name = try text(a, name),
        .title = try text(a, string(v, "title") orelse continue),
        .summary = try text(a, string(v, "summary") orelse ""),
        .icon = .from(if (string(v, "icon")) |i| try a.dupe(u8, i) else null),
        .plugin = try text(a, string(v, "plugin") orelse ""),
        .highlighted = if (v.object.get("highlighted")) |h| h == .bool and h.bool else false,
    });
    return .{ .engines = .from(engines.items), .features = .from(features.items) };
}

fn text(a: Allocator, from: []const u8) error{OutOfMemory}!skry.String {
    return .from(try a.dupe(u8, from));
}

fn string(v: std.json.Value, name: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const got = v.object.get(name) orelse return null;
    return if (got == .string) got.string else null;
}

fn section(a: Allocator, from: []const u8, name: []const u8) error{OutOfMemory}!Map {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, from, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .empty;
    if (parsed != .object) return .empty;
    const got = parsed.object.get(name) orelse return .empty;
    return if (got == .object) got.object else .empty;
}

const tests = struct {
    test "names in the site's order, and what isn't known or right left out" {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const n: Names = try .of(a, &.{
            .plugins = .{ .plugins = .empty, .disabled = .empty, .pulled = .empty },
            .games = "",
            .engines = "{\"engines\":{\"unity\":{\"name\":\"Unity 3D\"},\"FDK\":{\"name\":\"Falcom FDK\"},\"odd\":3}}",
            .features = "{\"features\":{\"wraith.speed\":{\"title\":\"Speed\",\"summary\":\"Slower or faster.\",\"plugin\":\"wraith\"},\"wraith.camera\":{\"title\":\"Camera\",\"summary\":\"Fly.\",\"icon\":\"camera\",\"plugin\":\"wraith\",\"highlighted\":true,\"added\":1}}}",
            .tags = "{\"tags\":{\"featured\":{\"title\":\"Featured\",\"tone\":\"main\"},\"new\":{\"title\":\"New\",\"tone\":\"sparkling\"}}}",
        });
        try testing.expectEqualStrings("Falcom FDK", n.engine("fdk").?);
        try testing.expectEqual(null, n.engine("godot"));
        const all = try n.answer(a);
        try testing.expectEqual(2, all.engines.len);
        try testing.expectEqualStrings("wraith.speed", all.features.slice()[0].name.slice());
        try testing.expectEqualStrings("camera", all.features.slice()[1].icon.optional().?);
        try testing.expect(all.features.slice()[1].highlighted and !all.features.slice()[0].highlighted);
        const tags = try n.tagsOf(a, &.{ .from("new"), .from("gone"), .from("featured") });
        try testing.expectEqual(2, tags.len);
        try testing.expectEqual(.plain, tags.slice()[0].tone);
        try testing.expectEqualStrings("Featured", tags.slice()[1].title.slice());

        const nothing: Names = try .of(a, &.{ .plugins = .{ .plugins = .empty, .disabled = .empty, .pulled = .empty }, .games = "", .engines = "[]" });
        try testing.expectEqual(0, (try nothing.answer(a)).engines.len);
    }
};

test {
    _ = tests;
}
