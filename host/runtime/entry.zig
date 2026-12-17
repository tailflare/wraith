//! Gets a plugin's `PluginMain`, if its API works with this Wraith. Same hashes match, others are compared by name. Older APIs go through a bridge.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const W = @import("wraith").Wraith;
const Api = @import("shared_api");
const skry_rt = @import("skry_rt");

const embedded = lang.embedded;

/// What has the API a plugin was built with, and Wraith too, as `api/skry.json` names it.
const api_export = "wraith_api";

pub const Error = error{ OutOfMemory, NotAPlugin, OtherApi };

/// Between Wraith and a plugin built with an older API of the same level.
pub const Older = struct {
    a: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    unit: lang.Unit,
    bridge: *skry_rt.Bridge,

    /// Once the plugin's code is gone.
    pub fn destroy(o: *Older) void {
        o.bridge.destroy();
        o.arena.deinit();
        o.a.destroy(o);
    }
};

/// A plugin's, as one built with Wraith's own API gives it.
pub const Main = struct { plugin: W.PluginMain, older: ?*Older = null };

/// The library's `PluginMain`. On `OtherApi`, `why` has the reason. Runs none of its code except for the API level.
pub fn find(a: std.mem.Allocator, api: *const Api, library: anytype, why: *[]const u8) Error!Main {
    const main = (library.find(W.Entry, W.entry) orelse return error.NotAPlugin)();
    if (main.table == null) return error.NotAPlugin;
    const level = main.apiLevel();
    if (level != W.api_level) return refuse(a, why, "{s}", .{if (level < W.api_level) needs_update else needs_wraith});
    const text = library.find(embedded.Find, api_export) orelse return refuse(a, why, "it has no API info. Rebuild it", .{});
    const older = try check(a, api, bytesOf(text), bytesOf(@extern(embedded.Find, .{ .name = api_export })), why) orelse return .{ .plugin = main };
    errdefer older.destroy();
    const plugin = older.bridge.cross(W.PluginMain, .old, "Wraith.PluginMain", main) catch |err| return cant(a, why, err);
    return .{ .plugin = plugin, .older = older };
}

const needs_update = "it's for an older Wraith and needs an update";
const needs_wraith = "it needs a newer Wraith";

fn bytesOf(text: embedded.Find) []const u8 {
    var len: usize = 0;
    const bytes = text(&len);
    return bytes[0..len];
}

fn refuse(a: std.mem.Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    why.* = try std.fmt.allocPrint(a, fmt, args);
    return error.OtherApi;
}

fn cant(a: std.mem.Allocator, why: *[]const u8, err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else refuse(a, why, "can't compare its API with Wraith's: {t}", .{err});
}

/// Checks that a plugin built with `theirs` can run with `ours`. Returns the bridge between them, if needed.
fn check(a: std.mem.Allocator, api: *const Api, theirs: []const u8, ours: []const u8, why: *[]const u8) Error!?*Older {
    const unreadable = "can't read its API info, so it may need a newer Wraith";
    const x = embedded.head(theirs) catch return refuse(a, why, unreadable, .{});
    const y = embedded.head(ours) catch unreachable;
    if (x.abi != y.abi) return refuse(a, why, "{s}", .{if (x.abi < y.abi) needs_update else needs_wraith});
    if (x.hash == y.hash) return null;

    const older = try a.create(Older);
    errdefer a.destroy(older);
    older.* = .{ .a = a, .arena = .init(a), .unit = undefined, .bridge = undefined };
    errdefer older.arena.deinit();
    const in = older.arena.allocator();
    const text = embedded.read(in, theirs) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(a, why, unreadable, .{});
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    older.unit = lang.check(in, text.inputs, text.options, &diagnostics) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(a, why, unreadable, .{});
    const changes = try lang.compat.compare(in, &older.unit, &api.unit);
    if (changes.none()) {
        older.arena.deinit();
        a.destroy(older);
        return null;
    }
    if (changes.breaks.len == 0) {
        const variant = older.unit.variant(dyn.platform.?, &.{}).?;
        var problems: std.ArrayList([]const u8) = .empty;
        const bridge = skry_rt.Bridge.create(a, &older.unit, variant, &api.unit, api.variant, in, &problems) catch |err| return cant(a, why, err);
        older.bridge = bridge orelse return refuse(a, why, "it was built for an older Wraith. Rebuild it: {s}", .{try std.mem.join(in, ", ", problems.items)});
        return older;
    }
    if ((try lang.compat.compare(in, &api.unit, &older.unit)).breaks.len == 0) return refuse(a, why, "{s}", .{needs_wraith});
    return refuse(a, why, "Wraith's API has changed since it was built, so it needs an update: {s}", .{try std.mem.join(in, ", ", changes.breaks)});
}

const testing = std.testing;

/// A library with `main`'s and `text`'s exports.
const Fake = struct {
    main: ?W.Entry,
    text: ?embedded.Find,

    fn find(f: Fake, comptime T: type, name: [*:0]const u8) ?T {
        const is_main = std.mem.eql(u8, std.mem.span(name), std.mem.span(W.entry));
        return if (T == W.Entry) (if (is_main) f.main else null) else if (is_main) null else f.text;
    }
};

const TestMain = struct {
    level: u32,

    pub fn apiLevel(m: *TestMain) u32 {
        return m.level;
    }

    pub fn start(_: *TestMain, _: W.Api) @import("wraith").Skry.Promise(W.StartError) {
        return .none;
    }

    pub fn stop(_: *TestMain) @import("wraith").Skry.Done {
        return .none;
    }
};

var test_main: TestMain = .{ .level = 0 };

fn testEntry() callconv(.c) W.PluginMain {
    return .from(&test_main);
}

test "a plugin of another level isn't started, nor one that can't say what it was built with" {
    var api: Api = try .init(testing.allocator);
    defer api.deinit();
    const text = @extern(embedded.Find, .{ .name = api_export });
    for ([_]struct { u32, ?W.Entry, ?embedded.Find, []const u8 }{
        .{ W.api_level, testEntry, text, "" },
        .{ W.api_level - 1, testEntry, text, needs_update },
        .{ W.api_level + 1, testEntry, text, needs_wraith },
        .{ W.api_level, testEntry, null, "it has no API info. Rebuild it" },
    }) |x| {
        test_main.level = x[0];
        var why: []const u8 = "";
        defer testing.allocator.free(why);
        if (find(testing.allocator, &api, Fake{ .main = x[1], .text = x[2] }, &why)) |_| {} else |err| try testing.expectEqual(error.OtherApi, err);
        try testing.expectEqualStrings(x[3], why);
    }
    var why: []const u8 = "";
    try testing.expectError(error.NotAPlugin, find(testing.allocator, &api, Fake{ .main = null, .text = text }, &why));
}

test "one built with another API of the level is told what it needs" {
    var api: Api = try .init(testing.allocator);
    defer api.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ours = bytesOf(@extern(embedded.Find, .{ .name = api_export }));
    for ([_][3][]const u8{
        .{ "fn about() About;", "fn about() About; // the same", "" },
        .{ "fn about() About;", "", "" },
        .{ "fn about() About;", "fn about() About; fn another() u32;", needs_wraith },
        .{ "fn about() About;", "fn about(n: u32) u32;", "Wraith's API has changed since it was built, so it needs an update: `Wraith.Api.about` takes other arguments, `Wraith.Api.about` gives something else" },
    }) |x| {
        const text = try embedded.read(a, ours);
        var found: usize = 0;
        for (@constCast(text.inputs)) |*in| {
            found += std.mem.count(u8, in.source, x[0]);
            in.source = try std.mem.replaceOwned(u8, a, in.source, x[0], x[1]);
        }
        try testing.expectEqual(1, found);
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        const unit = try lang.check(a, text.inputs, text.options, &diagnostics);
        var why: []const u8 = "";
        if (check(testing.allocator, &api, try embedded.pack(a, &unit), ours, &why)) |older| {
            // Only one with less needs one
            try testing.expectEqual(x[1].len == 0, older != null);
            if (older) |o| o.destroy();
        } else |err| try testing.expectEqual(error.OtherApi, err);
        defer testing.allocator.free(why);
        try testing.expectEqualStrings(x[2], why);
    }
}

test "what gives the level is first in both tables, in every level" {
    var api: Api = try .init(testing.allocator);
    defer api.deinit();
    for ([_][]const u8{ "Wraith.PluginMain", "Wraith.Api" }) |name| {
        const t = api.unit.decl(api.decl(name)).kind.trait;
        try testing.expectEqual(0, t.bases.len);
        try testing.expectEqualStrings("apiLevel", t.functions[0].name);
        try testing.expectEqual(0, t.functions[0].slot);
    }
}
