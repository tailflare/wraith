//! Gets a plugin's `PluginMain`, if the API its `deps` has works with this Wraith. The same `.skb` matches, others are compared by name. Older APIs go through a bridge.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const W = @import("wraith").Wraith;
const Api = @import("shared_units");
const skry_rt = @import("skry_rt");

pub const Error = error{ OutOfMemory, NotAPlugin, OtherApi };

/// The folder in a plugin's with the `.skb` of each library it was built with, as `skry skb` writes it.
pub const deps = "deps";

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

/// The library's `PluginMain`, if the API `deps` has, the folder of the `.skb` it was built with, works with this
/// Wraith. On `OtherApi`, `why` has the reason. Runs none of its code except for the API level.
pub fn find(a: std.mem.Allocator, io: std.Io, api: *const Api, library: anytype, deps_folder: ?[]const u8, why: *[]const u8) Error!Main {
    const main = (library.find(W.Entry, W.entry) orelse return error.NotAPlugin)();
    if (main.table == null) return error.NotAPlugin;
    const level = main.apiLevel();
    if (level != W.api_level) return refuse(a, why, "{s}", .{if (level < W.api_level) needs_update else needs_wraith});
    const older = try check(a, io, api, deps_folder orelse return refuse(a, why, no_info, .{}), why) orelse return .{ .plugin = main };
    errdefer older.destroy();
    const plugin = older.bridge.cross(W.PluginMain, .old, "Wraith.PluginMain", main) catch |err| return cant(a, why, err);
    return .{ .plugin = plugin, .older = older };
}

const needs_update = "it's for an older Wraith and needs an update";
const needs_wraith = "it needs a newer Wraith";
const no_info = "it has no API info. Rebuild it";

fn refuse(a: std.mem.Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    why.* = try std.fmt.allocPrint(a, fmt, args);
    return error.OtherApi;
}

fn cant(a: std.mem.Allocator, why: *[]const u8, err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else refuse(a, why, "can't compare its API with Wraith's: {t}", .{err});
}

/// Checks that a plugin built with the `.skb` in `path` can run with Wraith's API. Returns the bridge between them, if
/// needed.
fn check(a: std.mem.Allocator, io: std.Io, api: *const Api, path: []const u8, why: *[]const u8) Error!?*Older {
    const cwd = std.Io.Dir.cwd();
    const name = try std.fs.path.join(a, &.{ path, "Wraith.skb" });
    defer a.free(name);
    const theirs = cwd.readFileAlloc(io, name, a, .unlimited) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => refuse(a, why, no_info, .{}),
        else => refuse(a, why, "can't read its API info: {t}", .{err}),
    };
    defer a.free(theirs);
    if (std.mem.eql(u8, theirs, Api.wraith_skb)) return null;

    const older = try a.create(Older);
    errdefer a.destroy(older);
    older.* = .{ .a = a, .arena = .init(a), .unit = undefined, .bridge = undefined };
    errdefer older.arena.deinit();
    const in = older.arena.allocator();
    var problem: []const u8 = "";
    older.unit = lang.skb.readFolder(in, io, cwd, path, "Wraith", &problem) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => refuse(a, why, "can't read its API info, so it may need a newer Wraith: {s}", .{if (problem.len > 0) problem else @errorName(err)}),
    };
    return against(a, api, older, why);
}

/// `older` if a plugin built with its unit needs it to run with Wraith's API, null if it needs nothing. Unless it's
/// given back, it's destroyed.
fn against(a: std.mem.Allocator, api: *const Api, older: *Older, why: *[]const u8) Error!?*Older {
    const in = older.arena.allocator();
    const changes = try lang.compat.compare(in, &older.unit, &api.unit);
    if (changes.breaks.len == 0 and !changes.none()) {
        const variant = older.unit.variant(dyn.platform.?, &.{}).?;
        var problems: std.ArrayList([]const u8) = .empty;
        const bridge = skry_rt.Bridge.create(a, &older.unit, variant, &api.unit, api.variant, in, &problems) catch |err| return gone(older, cant(a, why, err));
        older.bridge = bridge orelse return gone(older, refuse(a, why, "it was built for an older Wraith. Rebuild it: {s}", .{try std.mem.join(in, ", ", problems.items)}));
        return older;
    }
    defer {
        older.arena.deinit();
        a.destroy(older);
    }
    if (changes.none()) return null;
    if ((try lang.compat.compare(in, &api.unit, &older.unit)).breaks.len == 0) return refuse(a, why, "{s}", .{needs_wraith});
    return refuse(a, why, "Wraith's API has changed. Rebuild it: {s}", .{try std.mem.join(in, ", ", changes.breaks)});
}

/// Destroys `older`, giving `err`.
fn gone(older: *Older, err: Error) Error {
    older.arena.deinit();
    older.a.destroy(older);
    return err;
}

const testing = std.testing;

/// A library with `main`'s export.
const Fake = struct {
    main: ?W.Entry,

    fn find(f: Fake, comptime T: type, name: [*:0]const u8) ?T {
        _ = name;
        return if (T == W.Entry) f.main else null;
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
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Wraith.skb", .data = Api.wraith_skb });
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    for ([_]struct { u32, ?[]const u8, []const u8 }{
        .{ W.api_level, folder, "" },
        .{ W.api_level - 1, folder, needs_update },
        .{ W.api_level + 1, folder, needs_wraith },
        .{ W.api_level, null, no_info },
        .{ W.api_level, "example-missing", no_info },
    }) |x| {
        test_main.level = x[0];
        var why: []const u8 = "";
        defer testing.allocator.free(why);
        if (find(testing.allocator, testing.io, &api, Fake{ .main = testEntry }, x[1], &why)) |_| {} else |err| try testing.expectEqual(error.OtherApi, err);
        try testing.expectEqualStrings(x[2], why);
    }
    var why: []const u8 = "";
    try testing.expectError(error.NotAPlugin, find(testing.allocator, testing.io, &api, Fake{ .main = null }, folder, &why));
}

test "one built with another API of the level is told what it needs" {
    var api: Api = try .init(testing.allocator);
    defer api.deinit();
    for ([_][3][]const u8{
        .{ "fn about() About;", "fn about() About; // the same", "" },
        .{ "fn about() About;", "", "" },
        .{ "fn about() About;", "fn about() About; fn another() u32;", needs_wraith },
        .{ "fn about() About;", "fn about(n: u32) u32;", "Wraith's API has changed. Rebuild it: `Wraith.Api.about` takes other arguments, `Wraith.Api.about` gives something else" },
    }) |x| {
        const older = try testing.allocator.create(Older);
        older.* = .{ .a = testing.allocator, .arena = .init(testing.allocator), .unit = undefined, .bridge = undefined };
        const a = older.arena.allocator();
        // The API's own files, changed, with what it uses
        const used = try Api.librariesOf(a, try Api.read(a));
        const wraith = used[used.len - 1].unit;
        var inputs: std.ArrayList(lang.CheckInput) = .empty;
        var found: usize = 0;
        for (wraith.files) |f| if (f.library == null) {
            found += std.mem.count(u8, f.source, x[0]);
            try inputs.append(a, .{ .path = f.path, .source = try std.mem.replaceOwned(u8, a, f.source, x[0], x[1]) });
        };
        try testing.expectEqual(1, found);
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        older.unit = try lang.check(a, inputs.items, .{ .name = "Wraith", .libraries = used[0 .. used.len - 1] }, &diagnostics);
        var why: []const u8 = "";
        defer testing.allocator.free(why);
        if (against(testing.allocator, &api, older, &why)) |needed| {
            // Only one with less needs one
            try testing.expectEqual(x[1].len == 0, needed != null);
            if (needed) |o| o.destroy();
        } else |err| try testing.expectEqual(error.OtherApi, err);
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
