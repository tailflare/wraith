//! A whole plugin in one file, a `.wrp`: a zip of its folder and its `Manifest`, and in `extra/` what isn't installed,
//! like its symbols, which the site takes out.

const std = @import("std");
const lib_files = @import("lib_files");
const File = lib_files.File;
const W = @import("wraith").Wraith;
const plugins = @import("root.zig");
const Manifest = plugins.Manifest;

const Allocator = std.mem.Allocator;
const Package = @This();

definition: plugins.Definition,

/// Without its manifest or `extra/`.
files: []const File,

/// The folder of what isn't installed, which its manifest doesn't list.
pub const extra = "extra/";

pub const Error = error{ OutOfMemory, NotFound, NotAPlugin, Failed };

/// Packs a plugin's folder into a `.wrp`, with `extras` in `extra/`. `a` should be an arena. `why` has the problem, if any.
pub fn pack(a: Allocator, files: []const File, extras: []const File, why: *[]const u8) Error![]const u8 {
    for (files) |f| if (isExtra(f.path)) {
        why.* = try std.fmt.allocPrint(a, "{s} can't be packed, as " ++ extra ++ " is for what isn't installed", .{f.path});
        return error.NotAPlugin;
    };
    const first = [_]File{.{ .path = Manifest.file_name, .data = try describe(a, files, null, why) }};
    const added = try a.alloc(File, extras.len);
    for (extras, added) |f, *to| to.* = .{ .path = try std.mem.concat(a, u8, &.{ extra, f.path }), .data = f.data };
    return lib_files.zip.write(a, try std.mem.concat(a, File, &.{ &first, try others(a, files), added }), .deflated);
}

fn isExtra(path: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(path, extra);
}

/// The `Manifest` `pack` puts in a package of `files`, as `version` if it's given. `a` should be an arena.
pub fn describe(a: Allocator, files: []const File, version: ?[]const u8, why: *[]const u8) Error![]const u8 {
    var p = try of(a, try others(a, files), why);
    if (version) |v| p.definition.version = v;
    return Manifest.write(a, &p.definition, p.files) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        why.* = "its " ++ Manifest.file_name ++ " can't be written";
        return error.Failed;
    };
}

/// `all` without a manifest or `extra/`.
fn others(a: Allocator, all: []const File) error{OutOfMemory}![]const File {
    var out: std.ArrayList(File) = .empty;
    for (all) |f| if (!std.ascii.eqlIgnoreCase(f.path, Manifest.file_name) and !isExtra(f.path)) try out.append(a, f);
    return out.items;
}

/// Reads the package at `path`. It and any problem, `why`, are in `a`, an arena.
pub fn read(a: Allocator, io: std.Io, path: []const u8, why: *[]const u8) Error!Package {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.BadPathName => {
            why.* = try std.fmt.allocPrint(a, "can't find {s}", .{path});
            return error.NotFound;
        },
        else => {
            why.* = try std.fmt.allocPrint(a, "can't read {s}: {t}", .{ path, err });
            return error.Failed;
        },
    };
    const all = lib_files.zip.read(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadZip => {
            why.* = try std.fmt.allocPrint(a, "{s} isn't a plugin's package", .{path});
            return error.NotAPlugin;
        },
    };
    const p = try of(a, try others(a, all), why);
    const manifest = try Manifest.read(a, dataOf(all, Manifest.file_name) orelse "") orelse {
        why.* = try std.fmt.allocPrint(a, "{s} isn't a plugin's package, it has no " ++ Manifest.file_name ++ " that can be read", .{path});
        return error.NotAPlugin;
    };
    why.* = try p.unlike(a, &manifest) orelse return p;
    return error.NotAPlugin;
}

/// How it isn't as `m` says, if it isn't.
fn unlike(p: *const Package, a: Allocator, m: *const W.PluginManifest) error{OutOfMemory}!?[]const u8 {
    const said = " isn't as its " ++ Manifest.file_name ++ " says";
    const d = &p.definition;
    if (!std.mem.eql(u8, m.id.slice(), d.id) or !std.mem.eql(u8, m.version.slice(), d.version)) return try std.fmt.allocPrint(a, "{s} {s}" ++ said, .{ d.id, d.version });
    for (p.files) |f| {
        const same = for (m.files.slice()) |*x| {
            if (std.mem.eql(u8, x.path.slice(), f.path)) break x.size == f.data.len and std.mem.eql(u8, x.sha256.slice(), &Manifest.hashOf(f.data));
        } else false;
        if (!same) return try std.fmt.allocPrint(a, "{s}" ++ said, .{f.path});
    }
    for (m.files.slice()) |*x| if (dataOf(p.files, x.path.slice()) == null) return try std.fmt.allocPrint(a, "{s} is missing", .{x.path.slice()});
    return null;
}

/// The plugin `all` is.
fn of(a: Allocator, all: []const File, why: *[]const u8) Error!Package {
    for (all) |f| if (!lib_files.isValid(f.path)) {
        why.* = try std.fmt.allocPrint(a, "it has a file with an invalid path, {s}", .{f.path});
        return error.NotAPlugin;
    };
    const text = dataOf(all, plugins.file_name) orelse {
        why.* = "it isn't a plugin, it has no " ++ plugins.file_name;
        return error.NotAPlugin;
    };
    const library = dataOf(all, plugins.library_file) orelse {
        why.* = "it isn't a plugin, it has no " ++ plugins.library_file;
        return error.NotAPlugin;
    };
    const named: plugins.Library = try .parse(a, library);
    switch (try plugins.parse(a, named.name, named.version, text)) {
        .ok => |d| return .{ .definition = d, .files = all },
        .bad => |p| {
            why.* = try std.fmt.allocPrint(a, "{f}", .{p});
            return error.NotAPlugin;
        },
    }
}

fn dataOf(all: []const File, path: []const u8) ?[]const u8 {
    for (all) |f| if (std.mem.eql(u8, f.path, path)) return f.data;
    return null;
}

/// Puts it in `folder`, where they're installed, in place of any with its id.
pub fn install(p: *const Package, a: Allocator, io: std.Io, folder: []const u8, why: *[]const u8) Error!void {
    p.put(a, io, folder) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        why.* = switch (err) {
            // Its libraries are loaded
            error.AccessDenied, error.PermissionDenied, error.FileBusy => try std.fmt.allocPrint(a, "{s} is in use. Close the games using it first", .{p.definition.id}),
            else => try std.fmt.allocPrint(a, "can't install it to {s}: {t}", .{ folder, err }),
        };
        return error.Failed;
    };
}

fn put(p: *const Package, a: Allocator, io: std.Io, folder: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const id = p.definition.id;
    const to = try std.fs.path.join(a, &.{ folder, id });
    // `scan` leaves out what starts with a dot
    const new = try std.fmt.allocPrint(a, "{s}\\.{s}.new", .{ folder, id });
    const old = try std.fmt.allocPrint(a, "{s}\\.{s}.old", .{ folder, id });
    errdefer cwd.deleteTree(io, new) catch {};
    try cwd.deleteTree(io, new);
    try cwd.deleteTree(io, old);
    try lib_files.write(a, io, new, p.files);
    var was = true;
    cwd.rename(to, cwd, old, io) catch |err| switch (err) {
        error.FileNotFound => was = false,
        else => return err,
    };
    cwd.rename(new, cwd, to, io) catch |err| {
        if (was) cwd.rename(old, cwd, to, io) catch {};
        return err;
    };
    if (was) cwd.deleteTree(io, old) catch {};
}

/// The version of plugin `id` in `folder`, in `a`, or null without one.
pub fn installed(a: Allocator, io: std.Io, folder: []const u8, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const path = try std.fs.path.join(a, &.{ folder, id });
    return switch (try plugins.read(a, io, path) orelse return null) {
        .ok => |d| d.version,
        .bad => "",
    };
}

const testing = std.testing;

test "one's read, installed and replaced, and what isn't one says why" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ top, "tools.wrp" });
    const folder = try std.fs.path.join(a, &.{ top, "plugins" });
    var why: []const u8 = "";
    try testing.expectError(error.NotFound, read(a, io, path, &why));

    const manifest: File = .{ .path = "plugin.skry", .data = "namespace Example.Tools;\nconst plugin: Wraith.Plugin = { title: \"Tools\", scripts: { \"code/main.lua\" } };" };
    const first = [_]File{ manifest, .{ .path = "skry.json", .data = "{ \"name\": \"Example.Tools\", \"version\": \"1.0\" }" }, .{ .path = "code/main.lua", .data = "print('hi')" }, .{ .path = "gone.txt", .data = "" } };
    const second = [_]File{ manifest, .{ .path = "skry.json", .data = "{ \"name\": \"Example.Tools\", \"version\": \"1.1\" }" } };
    try testing.expectEqual(null, try installed(a, io, folder, "example.tools"));
    for ([_][]const File{ &first, &second }, [_][]const u8{ "1.0", "1.1" }) |has, version| {
        try tmp.dir.writeFile(io, .{ .sub_path = "tools.wrp", .data = try pack(a, has, &.{.{ .path = "symbols/tools.pdb", .data = "pdb" }}, &why) });
        const p = try read(a, io, path, &why);
        try testing.expectEqualStrings("example.tools", p.definition.id);
        try testing.expectEqual(has.len, p.files.len);
        try p.install(a, io, folder, &why);
        try testing.expectEqualStrings(version, (try installed(a, io, folder, "example.tools")).?);
        try testing.expectEqual(has.len, (try lib_files.read(a, io, try std.fs.path.join(a, &.{ folder, "example.tools" }))).len);
    }
    var found: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(a, io, folder, false, &found);
    try testing.expectEqual(1, found.items.len);

    for ([_]struct { []const File, []const u8 }{
        .{ &.{manifest}, "has no skry.json" },
        .{ second[1..], "has no plugin.skry" },
        .{ &.{ manifest, .{ .path = "skry.json", .data = "{ \"version\": \"1.0\" }" } }, "isn't a valid name" },
        .{ &.{ manifest, .{ .path = "../out.txt", .data = "" } }, "../out.txt" },
    }) |x| {
        try testing.expectError(error.NotAPlugin, pack(a, x[0], &.{}, &why));
        try tmp.dir.writeFile(io, .{ .sub_path = "tools.wrp", .data = try lib_files.zip.write(a, x[0], .stored) });
        try testing.expectError(error.NotAPlugin, read(a, io, path, &why));
        errdefer std.debug.print("{s}\n", .{why});
        try testing.expect(std.mem.find(u8, why, x[1]) != null);
    }
}

test "one says what it has, and isn't read if it's been changed since" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "tools.wrp" });
    var why: []const u8 = "";
    const has = [_]File{
        .{
            .path = "plugin.skry",
            .data =
            \\namespace Example.Tools;
            \\const plugin: Wraith.Plugin = {
            \\    title: "Tools",
            \\    summary: "S",
            \\    depends: { { id: "example.base", min: "1.0" } },
            \\    features: { "wraith.shell.hide-hud", "example.tools.paint" },
            \\    declares: { { id: "paint", title: "Paint", summary: "Colours." } },
            \\};
            \\targets Games { [Wraith.GameId("steam.1")] One: windows-x64, [Wraith.Engine(unity), Wraith.Without("wraith.shell.hide-hud")] Made }
            ,
        },
        .{ .path = "skry.json", .data = "{ \"name\": \"Example.Tools\", \"version\": \"1.0\" }" },
        .{ .path = "paint.skry", .data = "namespace Example.Tools; struct Paint {}" },
        // A leftover one is replaced
        .{ .path = "plugin.json", .data = "{}" },
    };
    const bytes = try pack(a, &has, &.{.{ .path = "api.json", .data = "{}" }}, &why);
    try tmp.dir.writeFile(io, .{ .sub_path = "tools.wrp", .data = bytes });
    const all = try lib_files.zip.read(a, bytes);
    try testing.expectEqual(5, all.len);
    try testing.expectEqualStrings("{}", dataOf(all, "extra/api.json").?);
    try testing.expectError(error.NotAPlugin, pack(a, &.{ has[0], has[1], .{ .path = "extra/x.txt", .data = "" } }, &.{}, &why));
    const text = dataOf(all, "plugin.json").?;
    errdefer std.debug.print("{s}\n", .{text});
    const m = (try Manifest.read(a, text)).?;
    try testing.expectEqualStrings("Example.Tools", m.name.slice());
    try testing.expectEqualStrings("example.base", m.plugin.depends.slice()[0].id.slice());
    try testing.expectEqualStrings("example.tools.paint", m.plugin.features.slice()[1].slice());
    try testing.expectEqualStrings("Colours.", m.plugin.declares.slice()[0].summary.slice());
    const games = m.games.slice();
    try testing.expectEqualStrings("steam.1", games[0].ids.slice()[0].slice());
    try testing.expectEqualStrings("windows-x64", games[0].platforms.slice()[0].slice());
    try testing.expectEqual(W.GameEngine.unity, games[1].engine.get().?);
    try testing.expectEqual(0, games[1].platforms.len);
    try testing.expectEqualStrings("wraith.shell.hide-hud", games[1].without.slice()[0].slice());
    try testing.expectEqual(3, (try read(a, io, path, &why)).files.len);

    const changed = try a.dupe(File, all);
    for (changed) |*f| if (std.mem.eql(u8, f.path, "paint.skry")) {
        f.data = "namespace Example.Tools;";
    };
    const more = try std.mem.concat(a, File, &.{ all, &.{.{ .path = "more.txt", .data = "" }} });
    var fewer: std.ArrayList(File) = .empty;
    for (all) |f| if (!std.mem.eql(u8, f.path, "paint.skry")) try fewer.append(a, f);
    for ([_][]const File{ changed, more, fewer.items }, [_][]const u8{ "paint.skry isn't as", "more.txt isn't as", "paint.skry is missing" }) |files, said| {
        try tmp.dir.writeFile(io, .{ .sub_path = "tools.wrp", .data = try lib_files.zip.write(a, files, .stored) });
        try testing.expectError(error.NotAPlugin, read(a, io, path, &why));
        try testing.expect(std.mem.find(u8, why, said) != null);
    }
}

test "what ships with Wraith is described as Wraith's version" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const has = [_]File{
        .{ .path = "plugin.skry", .data = "namespace Example.Tools;\nconst plugin: Wraith.Plugin = { title: \"Tools\", native: { x64: \"tools_x64.dll\" } };" },
        .{ .path = "skry.json", .data = "{ \"name\": \"Example.Tools\", \"version\": \"0.0.0\" }" },
        .{ .path = "tools_x64.dll", .data = "MZ" },
    };
    const m = (try Manifest.read(a, try describe(a, &has, "1.2.3", &why))).?;
    try testing.expectEqualStrings("1.2.3", m.version.slice());
    try testing.expectEqual(3, m.files.len);
}
