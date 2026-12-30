//! Gets a plugin's `PluginMain`, if its API works with this Wraith. The same `.skb` matches, others are compared by name, and older ones are bridged.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const W = @import("wraith").Wraith;
const Api = @import("shared_units");
const skry_rt = @import("skry_rt");
const folders = @import("shared_plugins");

pub const Error = error{ OutOfMemory, NotAPlugin, OtherApi };

pub const deps = folders.levels.deps;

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

/// The library's `PluginMain`, if the API in `deps`, its folder of `.skb`s, works with this Wraith. Runs none of its code until that's known.
pub fn find(a: std.mem.Allocator, io: std.Io, api: *const Api, library: anytype, deps_folder: ?[]const u8, why: *[]const u8) Error!Main {
    const older = try check(a, io, api, deps_folder orelse return refuse(a, why, no_info, .{}), why);
    errdefer if (older) |o| o.destroy();
    const main = (library.find(W.entry.Fn, W.entry.name) orelse return error.NotAPlugin)();
    if (main.table == null) return error.NotAPlugin;
    const o = older orelse return .{ .plugin = main };
    const plugin = o.bridge.cross(W.PluginMain, .old, "Wraith.PluginMain", main) catch |err| return cant(a, why, err);
    return .{ .plugin = plugin, .older = o };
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

/// Checks a plugin built with the `.skb` in `path` runs with this API.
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
    older.unit = lang.skb.readFolder(in, a, io, cwd, path, "Wraith", &problem) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => refuse(a, why, "can't read its API info, so it may need a newer Wraith: {s}", .{if (problem.len > 0) problem else @errorName(err)}),
    };
    const level = folders.levels.levelOf(&older.unit);
    if (level != W.api_level) return refuse(a, why, "{s}", .{if (level < W.api_level) needs_update else needs_wraith});
    if (try against(a, api, older, why)) return older;
    older.arena.deinit();
    a.destroy(older);
    return null;
}

/// Whether a plugin built with `older`'s unit needs its bridge, made here, to run with Wraith's API.
fn against(a: std.mem.Allocator, api: *const Api, older: *Older, why: *[]const u8) Error!bool {
    const in = older.arena.allocator();
    const changes = try lang.compat.compare(in, &older.unit, &api.unit);
    if (changes.none()) return false;
    if (changes.breaks.len == 0) {
        const variant = older.unit.variant(dyn.platform.?, &.{}).?;
        var problems: std.ArrayList([]const u8) = .empty;
        const bridge = skry_rt.Bridge.create(a, &older.unit, variant, &api.unit, api.variant, in, &problems) catch |err| return cant(a, why, err);
        older.bridge = bridge orelse return refuse(a, why, "it was built for an older Wraith. Rebuild it: {s}", .{try std.mem.join(in, ", ", problems.items)});
        return true;
    }
    if ((try lang.compat.compare(in, &api.unit, &older.unit)).breaks.len == 0) return refuse(a, why, "{s}", .{needs_wraith});
    return refuse(a, why, "Wraith's API has changed. Rebuild it: {s}", .{try std.mem.join(in, ", ", changes.breaks)});
}

const tests = struct {
    const testing = std.testing;

    /// A library with `main`'s export.
    const Fake = struct {
        main: ?W.entry.Fn,

        fn find(f: Fake, comptime T: type, name: [*:0]const u8) ?T {
            _ = name;
            return if (T == W.entry.Fn) f.main else null;
        }
    };

    const TestMain = struct {
        pub fn start(_: *TestMain, _: W.Api) @import("wraith").Skry.Promise(W.StartError) {
            return .none;
        }

        pub fn stop(_: *TestMain) @import("wraith").Skry.Done {
            return .none;
        }
    };

    var test_main: TestMain = .{};

    fn testEntry() callconv(.c) W.PluginMain {
        return .from(&test_main);
    }

    /// The API's own files with `from` replaced by `to`, checked in `a`.
    fn changed(a: std.mem.Allocator, from: []const u8, to: []const u8) !lang.Unit {
        const used = try Api.librariesOf(a, try Api.read(a, a));
        const wraith = used[used.len - 1].unit;
        var inputs: std.ArrayList(lang.CheckInput) = .empty;
        var found: usize = 0;
        for (wraith.files) |f| if (f.library == null) {
            found += std.mem.count(u8, f.source, from);
            try inputs.append(a, .{ .path = f.path, .source = try std.mem.replaceOwned(u8, a, f.source, from, to) });
        };
        try testing.expectEqual(1, found);
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        return lang.check(a, inputs.items, .{ .name = "Wraith", .libraries = used[0 .. used.len - 1] }, &diagnostics);
    }

    test "a plugin of another level isn't started, nor one that can't say what it was built with" {
        var api: Api = try .init(testing.allocator);
        defer api.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        // The API as built, and of the levels either side, each with the libraries it uses
        const levels = [_][]const u8{ "same", "older", "newer" };
        for (levels, [_]i128{ 0, -1, 1 }) |name, by| {
            const dir = try tmp.dir.createDirPathOpen(testing.io, name, .{});
            defer dir.close(testing.io);
            for (Api.skbs) |l| try dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.skb", .{l.name}), .data = l.text });
            if (by == 0) continue;
            const level = "const api_level: u32 = ";
            const unit = try changed(a, try std.fmt.allocPrint(a, "{s}{d};", .{ level, W.api_level }), try std.fmt.allocPrint(a, "{s}{d};", .{ level, W.api_level + by }));
            var text: std.Io.Writer.Allocating = .init(a);
            try lang.skb.write(a, unit, &text.writer);
            try dir.writeFile(testing.io, .{ .sub_path = "Wraith.skb", .data = text.written() });
        }
        // Another API of the same level, which is refused only once it's been compared
        const other = try tmp.dir.createDirPathOpen(testing.io, "other", .{});
        defer other.close(testing.io);
        for (Api.skbs) |l| try other.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.skb", .{l.name}), .data = l.text });
        var text: std.Io.Writer.Allocating = .init(a);
        try lang.skb.write(a, try changed(a, "fn about() About;", "fn about() About; fn another() u32;"), &text.writer);
        try other.writeFile(testing.io, .{ .sub_path = "Wraith.skb", .data = text.written() });
        const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
        for ([_]struct { ?[]const u8, []const u8 }{
            .{ try std.fs.path.join(a, &.{ folder, "same" }), "" },
            .{ try std.fs.path.join(a, &.{ folder, "older" }), needs_update },
            .{ try std.fs.path.join(a, &.{ folder, "newer" }), needs_wraith },
            .{ try std.fs.path.join(a, &.{ folder, "other" }), needs_wraith },
            .{ null, no_info },
            .{ "example-missing", no_info },
        }) |x| {
            var why: []const u8 = "";
            defer testing.allocator.free(why);
            if (find(testing.allocator, testing.io, &api, Fake{ .main = testEntry }, x[0], &why)) |_| {} else |err| try testing.expectEqual(error.OtherApi, err);
            try testing.expectEqualStrings(x[1], why);
        }
        var why: []const u8 = "";
        try testing.expectError(error.NotAPlugin, find(testing.allocator, testing.io, &api, Fake{ .main = null }, try std.fs.path.join(a, &.{ folder, "same" }), &why));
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
            var is_bridged = false;
            defer if (is_bridged) older.destroy() else {
                older.arena.deinit();
                testing.allocator.destroy(older);
            };
            older.unit = try changed(older.arena.allocator(), x[0], x[1]);
            var why: []const u8 = "";
            defer testing.allocator.free(why);
            if (against(testing.allocator, &api, older, &why)) |needed| {
                // Only one with less needs one
                is_bridged = needed;
                try testing.expectEqual(x[1].len == 0, needed);
            } else |err| try testing.expectEqual(error.OtherApi, err);
            try testing.expectEqualStrings(x[2], why);
        }
    }
};

test {
    _ = tests;
}
