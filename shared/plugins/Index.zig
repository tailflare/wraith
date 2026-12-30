//! The site's `plugins-<API level>.json`: a `Wraith.PluginIndex` of every published plugin and its releases of that level.

const std = @import("std");
const dyn = @import("skry_dyn");
const Api = @import("shared_units");
const W = @import("wraith").Wraith;
const plugins = @import("root.zig");

const Allocator = std.mem.Allocator;

pub const file_name = std.fmt.comptimePrint("plugins-{d}.json", .{W.api_level});

/// Parses `text`, or null if it isn't one. Ignores fields it doesn't know, and leaves out releases it can't read. Allocated in `a`, an arena.
pub fn read(a: Allocator, api: *const Api, text: []const u8) error{OutOfMemory}!?W.PluginIndex {
    var tree = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    try leaveOutBad(a, api, &tree);
    return @as(*const W.PluginIndex, @ptrCast(@alignCast((try valueOf(a, api, "Wraith.PluginIndex", tree) orelse return null).ptr))).*;
}

fn valueOf(a: Allocator, api: *const Api, name: []const u8, j: std.json.Value) error{OutOfMemory}!?dyn.Value {
    const x = dyn.fill.make(a, &api.unit, api.variant, api.typeOf(name)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    dyn.json.readKnown(a, x, j, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return x;
}

/// One bad release would otherwise fail the whole index.
fn leaveOutBad(a: Allocator, api: *const Api, tree: *std.json.Value) error{OutOfMemory}!void {
    if (tree.* != .object) return;
    const list = tree.object.getPtr("plugins") orelse return;
    if (list.* != .array) return;
    for (list.array.items) |*p| {
        if (p.* != .object) continue;
        const releases = p.object.getPtr("releases") orelse continue;
        if (releases.* != .array) continue;
        var n: usize = 0;
        for (releases.array.items) |r| if (try valueOf(a, api, "Wraith.IndexedRelease", r) != null) {
            releases.array.items[n] = r;
            n += 1;
        };
        releases.array.shrinkRetainingCapacity(n);
    }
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
        const v = r.manifest.plugin.version.slice();
        if (version) |wanted| {
            if (std.mem.eql(u8, v, wanted)) return r;
            continue;
        }
        if (r.manifest.apiLevel != W.api_level) continue;
        if (best == null or plugins.older(best.?.manifest.plugin.version.slice(), v)) best = r;
    }
    return best;
}

/// The release with this SHA-256 if it was taken down so it doesn't load.
pub fn disabled(index: *const W.PluginIndex, sha256: []const u8) ?*const W.TakenDown {
    return takenDown(index.disabled.slice(), sha256);
}

/// The release with this SHA-256 if it was taken down so it's taken out.
pub fn pulled(index: *const W.PluginIndex, sha256: []const u8) ?*const W.TakenDown {
    return takenDown(index.pulled.slice(), sha256);
}

fn takenDown(list: []const W.TakenDown, sha256: []const u8) ?*const W.TakenDown {
    for (list) |*t| if (std.ascii.eqlIgnoreCase(t.sha256.slice(), sha256)) return t;
    return null;
}

const tests = struct {
    const testing = std.testing;

    test "read, picked by API level and version, and what's taken down" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const release =
            \\{"manifest":{"id":"tools","name":"Tools","apiLevel":LEVEL,"plugin":{"title":"Tools","version":"VERSION","summary":null,"author":null,"native":null,"dotnet":null},"games":[],"files":[]},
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
        const text = try std.fmt.allocPrint(a, "{{\"plugins\":[{{\"id\":\"tools\",\"essential\":true,\"releases\":[{s}]}}],\"disabled\":[{{\"sha256\":\"DD\",\"why\":\"Broken by a patch\"}}],\"pulled\":[{{\"sha256\":\"EE\",\"why\":\"Unsafe\"}}]}}", .{releases.items});
        const api = try Api.init(a);
        const index = (try read(a, &api, text)) orelse return error.TestUnexpectedResult;
        const p = find(&index, "tools") orelse return error.TestUnexpectedResult;
        try testing.expect(p.essential and find(&index, "other") == null);
        try testing.expectEqualStrings("1.10.0", pick(p, null).?.manifest.plugin.version.slice());
        try testing.expectEqualStrings("1.2.0", pick(p, "1.2.0").?.manifest.plugin.version.slice());
        try testing.expectEqual(null, pick(p, "3.0.0"));
        try testing.expectEqualStrings("Broken by a patch", disabled(&index, "dd").?.why.slice());
        try testing.expect(disabled(&index, "ee") == null and disabled(&index, "aa") == null);
        try testing.expectEqualStrings("Unsafe", pulled(&index, "ee").?.why.slice());
        try testing.expect(pulled(&index, "dd") == null);
        try testing.expectEqual(null, try read(a, &api, "{\"plugins\":3}"));

        // Fields this Wraith doesn't know are ignored, everywhere
        var newer = try std.mem.replaceOwned(u8, a, text, "\"version\":\"1.10.0\"", "\"version\":\"1.10.0\",\"added\":1");
        newer = try std.mem.replaceOwned(u8, a, newer, "\"essential\":true", "\"essential\":true,\"added\":[1]");
        newer = try std.mem.replaceOwned(u8, a, newer, "\"disabled\":", "\"added\":{},\"disabled\":");
        const known = (try read(a, &api, newer)) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("1.10.0", pick(find(&known, "tools").?, null).?.manifest.plugin.version.slice());

        // The newest can't be read, so the one before it's picked
        const bad = try std.mem.replaceOwned(u8, a, text, "\"version\":\"1.10.0\"", "\"version\":110");
        const rest = (try read(a, &api, bad)) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("1.9.0", pick(find(&rest, "tools").?, null).?.manifest.plugin.version.slice());
    }
};

test {
    _ = tests;
}
