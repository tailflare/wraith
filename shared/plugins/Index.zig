//! The site's `plugins.json`: a `Wraith.PluginIndex` of every published plugin and its releases.

const std = @import("std");
const dyn = @import("skry_dyn");
const Api = @import("shared_api");
const W = @import("wraith").Wraith;
const plugins = @import("root.zig");

const Allocator = std.mem.Allocator;

pub const file_name = "plugins.json";

/// Parses `text`, or null if it isn't one. Allocated in `a`, an arena.
pub fn read(a: Allocator, text: []const u8) error{OutOfMemory}!?W.PluginIndex {
    var api = Api.init(a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer api.deinit();
    const value = dyn.json.read(a, &api.unit, api.variant, api.typeOf("Wraith.PluginIndex"), text, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return @as(*const W.PluginIndex, @ptrCast(@alignCast(value.ptr))).*;
}

/// Plugin `id`'s, if it has any.
pub fn find(index: *const W.PluginIndex, id: []const u8) ?*const W.IndexedPlugin {
    for (index.plugins.slice()) |*p| if (std.mem.eql(u8, p.id.slice(), id)) return p;
    return null;
}

/// Its newest release this Wraith loads, of its API level, or exactly `version` if it's given.
pub fn pick(p: *const W.IndexedPlugin, version: ?[]const u8) ?*const W.IndexedRelease {
    var best: ?*const W.IndexedRelease = null;
    for (p.releases.slice()) |*r| {
        const v = r.manifest.version.slice();
        if (version) |wanted| {
            if (std.mem.eql(u8, v, wanted)) return r;
            continue;
        }
        if (r.manifest.apiLevel != W.api_level) continue;
        if (best == null or plugins.older(best.?.manifest.version.slice(), v)) best = r;
    }
    return best;
}

/// Whether the release with this SHA-256 was taken down.
pub fn isRevoked(index: *const W.PluginIndex, sha256: []const u8) bool {
    for (index.revoked.slice()) |s| if (std.ascii.eqlIgnoreCase(s.slice(), sha256)) return true;
    return false;
}

const testing = std.testing;

test "read, picked by API level and version, and what's revoked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const release =
        \\{"manifest":{"id":"tools","name":"Tools","version":"VERSION","apiLevel":LEVEL,"plugin":{"title":"Tools","summary":null,"author":null,"native":null,"dotnet":null},"games":[],"files":[]},
        \\ "file":"https://example.com/tools-VERSION.wrp","size":3,"sha256":"SHA","date":"2026-12-18T00:00:00Z"}
    ;
    var releases: std.ArrayList(u8) = .empty;
    for ([_][3][]const u8{ .{ "1.2.0", "0", "aa" }, .{ "1.10.0", "LEVEL", "bb" }, .{ "1.9.0", "LEVEL", "cc" } }, 0..) |r, i| {
        if (i > 0) try releases.append(a, ',');
        var text: []const u8 = try std.mem.replaceOwned(u8, a, release, "VERSION", r[0]);
        text = try std.mem.replaceOwned(u8, a, text, "SHA", r[2]);
        text = try std.mem.replaceOwned(u8, a, text, "LEVEL", if (std.mem.eql(u8, r[1], "0")) "0" else try std.fmt.allocPrint(a, "{d}", .{W.api_level}));
        try releases.appendSlice(a, text);
    }
    const text = try std.fmt.allocPrint(a, "{{\"plugins\":[{{\"id\":\"tools\",\"essential\":true,\"releases\":[{s}]}}],\"revoked\":[\"DD\"]}}", .{releases.items});
    const index = (try read(a, text)) orelse return error.TestUnexpectedResult;
    const p = find(&index, "tools") orelse return error.TestUnexpectedResult;
    try testing.expect(p.essential and find(&index, "other") == null);
    try testing.expectEqualStrings("1.10.0", pick(p, null).?.manifest.version.slice());
    try testing.expectEqualStrings("1.2.0", pick(p, "1.2.0").?.manifest.version.slice());
    try testing.expectEqual(null, pick(p, "3.0.0"));
    try testing.expect(isRevoked(&index, "dd") and !isRevoked(&index, "aa"));
    try testing.expectEqual(null, try read(a, "{\"plugins\":3}"));
}
