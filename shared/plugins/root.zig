//! Plugins as folders with a `plugin.skry`, and finding them.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const Api = @import("shared_units");
const W = @import("wraith").Wraith;
const naming = @import("shared_plugin_names");

pub const levels = @import("levels.zig");
pub const games = @import("games.zig");
pub const Manifest = @import("Manifest.zig");
pub const Index = @import("Index.zig");
pub const Package = @import("Package.zig");

/// In each plugin's folder, which is a Skry library named by its namespace.
pub const file_name = "plugin.skry";

/// What a plugin's `plugin.skry` says of it.
pub const Definition = struct {
    /// Its owner and its own name, like `example.tools`.
    id: []const u8,

    /// Its library's: the namespace of its `Wraith.Plugin`.
    name: []const u8,
    version: []const u8,
    plugin: *const W.Plugin,

    /// The games in `plugin.skry`, or none for every game.
    games: []const games.Set = &.{},

    /// What it depends on in any game: the plugin's, and each tag's.
    depends: []const W.Dependency = &.{},
};

/// What the plugin `m` is of depends on in any game.
pub fn dependsOf(a: std.mem.Allocator, m: *const W.PluginManifest) error{OutOfMemory}![]const W.Dependency {
    var out: std.ArrayList(W.Dependency) = .empty;
    try addDepends(a, &out, m.plugin.depends.slice());
    for (m.games.slice()) |g| try addDepends(a, &out, g.depends.slice());
    return out.items;
}

/// Adds `more` to `out`, each plugin once with the newest version anything needs.
pub fn addDepends(a: std.mem.Allocator, out: *std.ArrayList(W.Dependency), more: []const W.Dependency) error{OutOfMemory}!void {
    for (more) |x| {
        for (out.items) |*o| {
            if (!std.mem.eql(u8, o.id.slice(), x.id.slice())) continue;
            const min = x.min.optional() orelse break;
            if (o.min.optional()) |was| if (!older(was, min)) break;
            o.min = x.min;
            break;
        } else try out.append(a, x);
    }
}

/// A `skry.json` for plugin `d`, built, so Skry's tools read its folder as a library. It uses the API and `uses`.
pub fn libraryFile(a: std.mem.Allocator, d: Definition, uses: []const []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var w: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    w.beginObject() catch return error.OutOfMemory;
    w.objectField("name") catch return error.OutOfMemory;
    w.write(d.name) catch return error.OutOfMemory;
    w.objectField("libraries") catch return error.OutOfMemory;
    w.beginObject() catch return error.OutOfMemory;
    for (Api.names) |name| {
        w.objectField(name) catch return error.OutOfMemory;
        w.write(.{}) catch return error.OutOfMemory;
    }
    for (uses) |name| {
        w.objectField(name) catch return error.OutOfMemory;
        w.write(.{}) catch return error.OutOfMemory;
    }
    w.endObject() catch return error.OutOfMemory;
    w.endObject() catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

/// Wraith itself at `version`, as `api/plugin.skry` declares it.
pub fn wraith(version: []const u8) Definition {
    return .{ .id = "wraith", .name = "Wraith", .version = version, .plugin = &W.plugin };
}

/// Why a plugin can't be used.
pub const Problem = union(enum) {
    /// Why its files can't be read, or where they're wrong.
    text: []const u8,

    /// How many `Wraith.Plugin`s it has, if not one.
    count: usize,

    /// The namespace of its `Wraith.Plugin`.
    bad_name: []const u8,

    /// The invalid id, the plugin's or a dependency's.
    bad_id: []const u8,

    no_title,
    no_version,

    /// The invalid version, the plugin's or a dependency's.
    bad_version: []const u8,

    no_code,

    /// It has both native code and .NET's.
    two_codes,

    /// A listed feature that isn't a plugin's id and a feature's.
    not_feature: []const u8,

    /// One of the plugin's features it lists but doesn't declare, in full.
    not_declared: []const u8,

    /// A declared feature's id that's invalid, used twice, or a sub-feature of one it doesn't declare.
    bad_feature: []const u8,

    twice: []const u8,
    no_parent: []const u8,

    /// A script whose name doesn't end with a language.
    no_language: []const u8,

    /// Its code's file, not in the language of the field it's in.
    wrong_language: Script,

    /// One it supersedes that it depends on, or is itself.
    supersedes_needed: []const u8,

    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (p) {
            .text => |t| try w.writeAll(t),
            .count => |n| if (n == 0) try w.writeAll(file_name ++ " has no Wraith.Plugin constant") else try w.print(file_name ++ " needs one Wraith.Plugin constant, not {d}", .{n}),
            .bad_name => |n| try w.print(file_name ++ ": \"{s}\" isn't a valid namespace. Use one like Example.Tools", .{n}),
            .bad_id => |id| try w.print(file_name ++ ": \"{s}\" isn't a valid id. Use one like example.tools", .{id}),
            .no_title => try w.writeAll(file_name ++ ": missing title"),
            .no_version => try w.writeAll(file_name ++ ": missing version"),
            .bad_version => |v| try w.print("\"{s}\" isn't a valid version. Use one like 1.2.0", .{v}),
            .no_code => try w.writeAll(file_name ++ ": its code has no library"),
            .two_codes => try w.writeAll(file_name ++ ": it has more than one of native, dotnet, lua and js"),
            .not_feature => |n| try w.print(file_name ++ ": \"{s}\" isn't a feature. Use a plugin's id and the feature's, like wraith.posing", .{n}),
            .not_declared => |n| try w.print(file_name ++ ": \"{s}\" isn't in its declares", .{n}),
            .bad_feature => |n| try w.print(file_name ++ ": \"{s}\" isn't a valid feature id. Use one like posing or posing.ik", .{n}),
            .twice => |n| try w.print(file_name ++ ": \"{s}\" is declared twice", .{n}),
            .no_parent => |n| try w.print(file_name ++ ": \"{s}\" needs the feature it's part of declared too", .{n}),
            .no_language => |s| try w.print(file_name ++ ": \"{s}\" needs a language at the end, like main.lua", .{s}),
            .wrong_language => |s| try w.print(file_name ++ ": {s} is \"{s}\", which isn't a .{s}", .{ s.language, s.path, s.language }),
            .supersedes_needed => |id| try w.print(file_name ++ ": it can't supersede \"{s}\", itself or one it depends on", .{id}),
        }
    }
};

pub const Read = union(enum) {
    ok: Definition,
    bad: Problem,
};

/// The plugin in `folder`, or null if it has none. In `a`, an arena. `temp` is as in `parse`.
pub fn read(a: std.mem.Allocator, temp: std.mem.Allocator, api: *const Api, io: std.Io, folder: []const u8) std.mem.Allocator.Error!?Read {
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ folder, file_name });
    const text = cwd.readFileAlloc(io, path, a, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return null,
        else => return .{ .bad = .{ .text = try std.fmt.allocPrint(a, file_name ++ ": can't read it: {t}", .{err}) } },
    };
    return try parse(a, temp, api, text);
}

/// The plugin `text` says it is, checked with `api`. In `a`, an arena. Checking takes megabytes of `temp`.
pub fn parse(a: std.mem.Allocator, temp: std.mem.Allocator, api: *const Api, text: []const u8) std.mem.Allocator.Error!Read {
    var arena: std.heap.ArenaAllocator = .init(temp);
    defer arena.deinit();
    const x = arena.allocator();
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    var unit = api.check(x, .{ .path = file_name, .source = text }, &diagnostics) catch |err| return wrong(a, text, err, diagnostics.items);
    const variant = hereIn(&unit) orelse blk: {
        // None of its games are on this platform, which its constant doesn't need
        unit = api.check(x, .{ .path = file_name, .source = try games.without(x, text) }, &diagnostics) catch |err| return wrong(a, text, err, diagnostics.items);
        break :blk hereIn(&unit).?;
    };

    const kind = unit.decl(unit.find("Wraith.Plugin").?).type.?;
    var found: ?lang.Unit.Value = null;
    var full: []const u8 = "";
    var count: usize = 0;
    for (unit.decls) |*d| if (d.source.file == 0 and d.kind == .constant and d.kind.constant.type == kind) {
        found = d.kind.constant.value;
        full = d.name;
        count += 1;
    };
    if (count != 1) return .{ .bad = .{ .count = count } };
    const value = try dyn.fill.make(a, &unit, variant, kind);
    dyn.fill.fill(a, value, found.?) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .bad = .{ .text = try std.fmt.allocPrint(a, file_name ++ ": {t}", .{err}) } },
    };
    const name = try a.dupe(u8, full[0 .. std.mem.findScalarLast(u8, full, '.') orelse 0]);
    const plugin: *const W.Plugin = @ptrCast(@alignCast(value.ptr));
    const id = plugin.id.optional() orelse try naming.idOf(a, name);
    var d: Definition = .{ .id = id, .name = name, .version = plugin.version.slice(), .plugin = plugin, .games = try games.in(a, temp, text) };
    var depends: std.ArrayList(W.Dependency) = .empty;
    try addDepends(a, &depends, plugin.depends.slice());
    for (d.games) |g| for (g.tags) |t| try addDepends(a, &depends, t.depends);
    d.depends = depends.items;
    if (!naming.isPath(try std.ascii.allocLowerString(a, name))) return .{ .bad = .{ .bad_name = name } };
    if (!isId(id)) return .{ .bad = .{ .bad_id = id } };
    if (check(d)) |p| return .{ .bad = p };
    if (checkFeatures(d)) |p| return .{ .bad = p };
    return .{ .ok = d };
}

fn checkFeatures(d: Definition) ?Problem {
    const declares = d.plugin.declares.slice();
    for (declares, 0..) |f, i| {
        const id = f.id.slice();
        if (!naming.isPath(id)) return .{ .bad_feature = id };
        for (declares[0..i]) |before| if (std.mem.eql(u8, before.id.slice(), id)) return .{ .twice = id };
        const parent = id[0 .. std.mem.findScalarLast(u8, id, '.') orelse continue];
        for (declares) |p| {
            if (std.mem.eql(u8, p.id.slice(), parent)) break;
        } else return .{ .no_parent = id };
    }
    for (d.plugin.features.slice()) |name| if (wrongFeature(d, name.slice())) |p| return p;
    for (d.plugin.without.slice()) |name| if (wrongFeature(d, name.slice())) |p| return p;
    for (d.games) |g| for (g.tags) |t| for ([_][]const []const u8{ t.features, t.without }) |list| for (list) |name| if (wrongFeature(d, name)) |p| return p;
    return null;
}

/// Only the plugin's features are checked, not those a dependency could declare.
fn wrongFeature(d: Definition, name: []const u8) ?Problem {
    if (!naming.isPath(name) or std.mem.findScalar(u8, name, '.') == null) return .{ .not_feature = name };
    const feature = featureIn(d.id, name) orelse return null;
    for (d.plugin.declares.slice()) |f| if (std.mem.eql(u8, f.id.slice(), feature)) return null;
    for (d.depends) |x| if (featureIn(x.id.slice(), name) != null) return null;
    return .{ .not_declared = name };
}

/// The feature's id in `name`, if it's the plugin `id`'s.
pub fn featureIn(id: []const u8, name: []const u8) ?[]const u8 {
    if (name.len <= id.len + 1 or name[id.len] != '.' or !std.mem.startsWith(u8, name, id)) return null;
    return name[id.len + 1 ..];
}

/// A variant of `unit`'s on this platform.
fn hereIn(unit: *const lang.Unit) ?usize {
    for (unit.variants, 0..) |v, i| if (v.platform == dyn.platform.?) return i;
    return null;
}

fn wrong(a: std.mem.Allocator, text: []const u8, err: error{ OutOfMemory, CheckFailed }, diagnostics: []const lang.CheckDiagnostic) std.mem.Allocator.Error!Read {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    var out: std.ArrayList(u8) = .empty;
    for (diagnostics) |d| {
        if (out.items.len > 0) try out.append(a, '\n');
        const at = if (d.file == 0) lang.location(text, d.at) else {
            try out.print(a, file_name ++ ": {s}", .{d.message});
            continue;
        };
        try out.print(a, file_name ++ ":{d}:{d}: {s}", .{ at.line, at.column, d.message });
    }
    return .{ .bad = .{ .text = out.items } };
}

fn check(d: Definition) ?Problem {
    const p = d.plugin;
    if (p.title.optional() == null) return .no_title;
    if (d.version.len == 0) return .no_version;
    if (!isVersion(d.version)) return .{ .bad_version = d.version };
    for (d.depends) |x| {
        if (!isId(x.id.slice())) return .{ .bad_id = x.id.slice() };
        if (x.min.optional()) |min| if (!isVersion(min)) return .{ .bad_version = min };
    }
    if (p.native.get()) |n| if (n.x64.optional() == null and n.x86.optional() == null) return .no_code;
    if (p.dotnet.get()) |n| if (n.x64.optional() == null and n.x86.optional() == null) return .no_code;
    for (p.wrs.slice()) |s| if (!isSkry(s.slice()) and languageOf(s.slice()).len == 0) return .{ .no_language = s.slice() };
    for (p.preludes.slice()) |s| if (isSkry(s.slice()) or languageOf(s.slice()).len == 0) return .{ .no_language = s.slice() };
    for ([_]?[]const u8{ p.lua.optional(), p.js.optional() }, [_][]const u8{ lua, js }) |path, language| if (path) |x| {
        if (!std.ascii.eqlIgnoreCase(languageOf(x), language)) return .{ .wrong_language = .{ .path = x, .language = language } };
    };
    for (p.supersedes.slice()) |x| {
        if (!isId(x.slice())) return .{ .bad_id = x.slice() };
        if (std.mem.eql(u8, x.slice(), d.id) or dependsOn(d, x.slice())) return .{ .supersedes_needed = x.slice() };
    }
    const codes = @as(u8, @intFromBool(p.native.get() != null)) + @intFromBool(p.dotnet.get() != null) + @intFromBool(p.lua.optional() != null) + @intFromBool(p.js.optional() != null);
    return if (codes > 1) .two_codes else null;
}

/// Whether `d` depends on `id` in any game.
fn dependsOn(d: Definition, id: []const u8) bool {
    for (d.depends) |x| if (std.mem.eql(u8, x.id.slice(), id)) return true;
    return false;
}

/// Whether `p` lists `id` in its `supersedes`.
pub fn supersedes(p: *const W.Plugin, id: []const u8) bool {
    for (p.supersedes.slice()) |x| if (std.mem.eql(u8, x.slice(), id)) return true;
    return false;
}

/// What a plugin that `runs` .NET plugins says it runs.
pub const dotnet = "dotnet";

/// What one that runs Lua plugins says.
pub const lua = "lua";

/// What one that runs JavaScript plugins says.
pub const js = "js";

/// A file, and what it's written in.
pub const Script = struct { path: []const u8, language: []const u8 };

/// The file with `m`'s code, if it's in a script language.
pub fn scriptOf(m: *const W.Plugin) ?Script {
    if (m.lua.optional()) |path| return .{ .path = path, .language = lua };
    if (m.js.optional()) |path| return .{ .path = path, .language = js };
    return null;
}

/// The languages of `m`'s code and preludes.
pub fn languagesIn(a: std.mem.Allocator, m: *const W.Plugin) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (scriptOf(m)) |s| try out.append(a, s.language);
    for (m.preludes.slice()) |s| {
        const language = languageOf(s.slice());
        for (out.items) |x| {
            if (std.mem.eql(u8, x, language)) break;
        } else try out.append(a, language);
    }
    return out.items;
}

/// What its name says the script at `path` is in, or empty if it doesn't.
pub fn languageOf(path: []const u8) []const u8 {
    const ending = std.fs.path.extension(path);
    return if (ending.len > 0) ending[1..] else "";
}

/// A `.skry`, or a `.wrs`, which can also have code.
pub fn isSkry(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".skry") or isPrivate(path);
}

/// Declarations are private by default.
pub fn isPrivate(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".wrs");
}

/// Whether `source` names the library `name`, by the last part of its namespace. In a comment counts, in quotes doesn't.
pub fn names(source: []const u8, name: []const u8) bool {
    const last = name[if (std.mem.findScalarLast(u8, name, '.')) |dot| dot + 1 else 0..];
    var from: usize = 0;
    while (std.mem.findPos(u8, source, from, last)) |at| : (from = at + 1) {
        const end = at + last.len;
        if ((at > 0 and isWord(source[at - 1])) or (end < source.len and isWord(source[end]))) continue;
        const line = if (std.mem.findScalarLast(u8, source[0..at], '\n')) |x| x + 1 else 0;
        if (std.mem.count(u8, source[line..at], "\"") % 2 == 0) return true;
    }
    return false;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The languages `m` needs, as in plugins' `runs`. Doesn't look inside `.wrs` files.
pub fn runBy(a: std.mem.Allocator, m: *const W.Plugin) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (m.dotnet.get() != null) try out.append(a, dotnet);
    if (scriptOf(m)) |s| try out.append(a, s.language);
    for (m.wrs.slice()) |s| {
        if (isSkry(s.slice())) continue;
        const language = languageOf(s.slice());
        for (out.items) |x| {
            if (std.mem.eql(u8, x, language)) break;
        } else try out.append(a, language);
    }
    return out.items;
}

pub const Found = struct {
    folder: []const u8,
    read: Read,
};

/// The plugins in `dir`: itself, or each folder in it. If `built`, it's a dev folder: built projects count as their `dist`, at any depth, but not in folders a `.wraithignore` lists. Allocated in `a`.
pub fn scan(a: std.mem.Allocator, api: *const Api, io: std.Io, dir: []const u8, built: bool, out: *std.ArrayList(Found)) std.mem.Allocator.Error!void {
    if (try readIn(a, api, io, dir, built)) |f| return out.append(a, f);
    var ignored: std.ArrayList([]const u8) = .empty;
    try scanIn(a, api, io, dir, built, &ignored, out);
}

fn scanIn(a: std.mem.Allocator, api: *const Api, io: std.Io, dir: []const u8, built: bool, ignored: *std.ArrayList([]const u8), out: *std.ArrayList(Found)) std.mem.Allocator.Error!void {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    if (built) try readIgnored(a, io, dir, ignored);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        // Unfinished ones start with a dot
        if (e.kind != .directory or e.name[0] == '.') continue;
        if (built and isBuildFolder(e.name)) continue;
        const sub = try std.fs.path.join(a, &.{ dir, e.name });
        if (isIgnored(ignored.items, sub)) continue;
        if (try readIn(a, api, io, sub, built)) |f| {
            try out.append(a, f);
        } else if (built) try scanIn(a, api, io, sub, built, ignored, out);
    }
}

pub const ignore_name = ".wraithignore";

/// Adds the folders `dir`'s `.wraithignore` lists, a line each, like `examples` or `games/old`. `#` starts a comment.
fn readIgnored(a: std.mem.Allocator, io: std.Io, dir: []const u8, ignored: *std.ArrayList([]const u8)) std.mem.Allocator.Error!void {
    const path = try std.fs.path.join(a, &.{ dir, ignore_name });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return,
        else => return std.log.scoped(.plugins).warn("can't read {s}: {t}", .{ path, err }),
    };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |l| {
        const line = std.mem.trim(u8, l, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        var folder = dir;
        var parts = std.mem.tokenizeAny(u8, line, "/\\");
        while (parts.next()) |name| if (!std.mem.eql(u8, name, ".")) {
            folder = try std.fs.path.join(a, &.{ folder, name });
        };
        try ignored.append(a, folder);
    }
}

fn isIgnored(ignored: []const []const u8, folder: []const u8) bool {
    for (ignored) |x| if (std.ascii.eqlIgnoreCase(x, folder)) return true;
    return false;
}

/// Folders tools make, which have no plugins.
fn isBuildFolder(name: []const u8) bool {
    for ([_][]const u8{ "node_modules", "zig-out", "zig-pkg", "target", "obj", "bin" }) |x| if (std.ascii.eqlIgnoreCase(name, x)) return true;
    return false;
}

/// The plugin in `dir`, or in its `dist` if `built` and it has one. None for a project that's still to be built.
fn readIn(a: std.mem.Allocator, api: *const Api, io: std.Io, dir: []const u8, built: bool) std.mem.Allocator.Error!?Found {
    if (built) {
        const dist = try std.fs.path.join(a, &.{ dir, "dist" });
        if (try read(a, a, api, io, dist)) |r| return .{ .folder = dist, .read = r };
    }
    const r = try read(a, a, api, io, dir) orelse return null;
    if (built and r == .ok and !try isMade(a, io, dir, r.ok.plugin)) return null;
    return .{ .folder = dir, .read = r };
}

/// Whether any of the code it names that's compiled is there. Its paths are from `dir`, or whole.
fn isMade(a: std.mem.Allocator, io: std.Io, dir: []const u8, plugin: *const W.Plugin) std.mem.Allocator.Error!bool {
    var names_any = false;
    inline for (.{ plugin.native.get(), plugin.dotnet.get() }) |code| if (code) |n| for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }) |named| {
        const path = try std.fs.path.resolve(a, &.{ dir, named orelse continue });
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| return true else |_| {}
        names_any = true;
    };
    return !names_any;
}

pub const local = naming.local;
pub const isId = naming.isId;
pub const isPublic = naming.isPublic;
pub const isVersion = naming.isVersion;
pub const older = naming.older;

const tests = struct {
    test names {
        try testing.expect(names("use Example;", "Example"));
        try testing.expect(names("[Offset(0)] at: Tools.Place", "Example.Tools"));
        try testing.expect(!names("use Examples;\nstruct MyExample {}", "Example"));
        try testing.expect(!names("[Depends(\"Example\")] First", "Example"));
        try testing.expect(names("[Needs(\"it\")] at: Example.Place", "Example"));
        try testing.expect(!names("", "Example"));
    }

    const testing = std.testing;

    test "only the plugin is left once it's read" {
        var api = try Api.init(testing.allocator);
        defer api.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        // The second is for no game here, so it's checked twice
        for ([_][]const u8{ "", "targets Game { [Exes(\"a.exe\")] First: linux-x64 }" }) |games_text| {
            const text = try std.mem.concat(arena.allocator(), u8, &.{ "namespace Example.Tools; use Wraith; const plugin: Plugin = { title: \"Tools\", version: \"1.0\" }; ", games_text });
            const r = try parse(arena.allocator(), testing.allocator, &api, text);
            try testing.expectEqualStrings("Tools", r.ok.plugin.title.slice());
        }
        try testing.expect(arena.queryCapacity() < 64 << 10);
    }

    fn expectProblem(api: *const Api, text: []const u8, expected: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const r = try parse(arena.allocator(), testing.allocator, api, text);
        errdefer if (r == .ok) std.debug.print("no problems: {s}\n", .{text});
        try testing.expect(r == .bad);
        try testing.expectFmt(expected, "{f}", .{r.bad});
    }

    test "what a plugin says it is" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const api = try Api.init(arena.allocator());
        const r = try parse(arena.allocator(), testing.allocator, &api,
            \\namespace Example.Tools;
            \\use Wraith;
            \\const plugin: Plugin = {
            \\    title: "Tools",
            \\    version: "1.2",
            \\    native: { x64: "tools.dll", unloads: false },
            \\    depends: { { id: "example.base", min: "1.0" }, { id: "example.other" } },
            \\    features: { "example.tools.paint", "example.tools.paint.fill", "example.other.thing" },
            \\    declares: { { id: "paint", title: "Paint", summary: "Paint it.", icon: "brush" }, { id: "paint.fill", title: "Fill", summary: "" } },
            \\};
            \\targets Game { [Exes("first.exe")] First: linux-x64, [Exes({ "second.exe", "third.exe" })] Second: linux-x64, [Without("example.tools.paint.fill"), Depends({ "example.other@2.1", "example.third" })] Third: linux-x64 }
        );
        if (r == .bad) std.debug.print("{f}\n", .{r.bad});
        const d = r.ok;
        try testing.expectEqualStrings("example.tools", d.id);
        try testing.expectEqualStrings("1.2", d.version);
        try testing.expectEqualStrings("Tools", d.plugin.title.slice());
        try testing.expect(!d.plugin.native.get().?.unloads and d.plugin.native.get().?.fibers);
        try testing.expectEqual(2, d.plugin.depends.len);
        try testing.expectEqualStrings("1.0", d.plugin.depends.slice()[0].min.slice());
        try testing.expectEqual(3, d.depends.len);
        try testing.expectEqualStrings("2.1", d.depends[1].min.slice());
        try testing.expectEqualStrings("example.third", d.depends[2].id.slice());
        try testing.expectEqualStrings("Game", d.games[0].name);
        try testing.expectEqualStrings("third.exe", d.games[0].tags[1].exes[1]);
        try testing.expectEqualStrings("example.other.thing", d.plugin.features.slice()[2].slice());
        try testing.expectEqualStrings("brush", d.plugin.declares.slice()[0].icon.slice());
        try testing.expectEqualStrings("example.tools.paint.fill", d.games[0].tags[2].without[0]);
    }

    test "Wraith's own features" {
        const d = wraith("1.0.0");
        try testing.expect(check(d) == null and checkFeatures(d) == null);
        try testing.expect(d.plugin.declares.slice().len > 0);
    }

    test "what's wrong with a plugin" {
        var api = try Api.init(testing.allocator);
        defer api.deinit();
        const start = "namespace N; use Wraith;\n";
        try expectProblem(&api, start ++ "const a: Plugin = { title: ", "plugin.skry:2:28: expected a value, found the end of the file");
        try expectProblem(&api, start ++ "const a: Plugin = {};", "plugin.skry: missing title");
        try expectProblem(&api, start ++ "const a: i32 = 1;", "plugin.skry has no Wraith.Plugin constant");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\" }; const b: Plugin = { title: \"T\", version: \"1\" };", "plugin.skry needs one Wraith.Plugin constant, not 2");
        try expectProblem(&api, "use Wraith;\nconst a: Plugin = { title: \"T\", version: \"1\" };", "plugin.skry: \"\" isn't a valid namespace. Use one like Example.Tools");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\" };", "plugin.skry: missing version");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"x\" };", "\"x\" isn't a valid version. Use one like 1.2.0");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", id: \"Bad\" };", "plugin.skry: \"Bad\" isn't a valid id. Use one like example.tools");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", depends: { { id: \"No\" } } };", "plugin.skry: \"No\" isn't a valid id. Use one like example.tools");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", native: {} };", "plugin.skry: its code has no library");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", depends: { { id: \"example.base\" } }, supersedes: { \"example.base\" } };", "plugin.skry: it can't supersede \"example.base\", itself or one it depends on");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", supersedes: { \"local.n\" } };", "plugin.skry: it can't supersede \"local.n\", itself or one it depends on");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\" }; targets G { [Depends(\"No\")] A }", "plugin.skry: \"No\" isn't a valid id. Use one like example.tools");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\" }; targets G { [Depends(\"example.base@x\")] A }", "\"x\" isn't a valid version. Use one like 1.2.0");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", native: { x64: \"a.dll\" }, dotnet: { x64: \"a.dll\" } };", "plugin.skry: it has more than one of native, dotnet, lua and js");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", wrs: { \"a.wrs\", \"main\" } };", "plugin.skry: \"main\" needs a language at the end, like main.lua");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", preludes: { \"a.lua\", \"b.wrs\" } };", "plugin.skry: \"b.wrs\" needs a language at the end, like main.lua");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", lua: \"main.js\" };", "plugin.skry: lua is \"main.js\", which isn't a .lua");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", js: \"main.ts\" };", "plugin.skry: js is \"main.ts\", which isn't a .js");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", native: { x64: \"a.dll\" }, lua: \"a.lua\" };", "plugin.skry: it has more than one of native, dotnet, lua and js");
        inline for (.{ "posing", "Wraith.Studio.Posing" }) |name| try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", features: { \"" ++ name ++ "\" } };", "plugin.skry: \"" ++ name ++ "\" isn't a feature. Use a plugin's id and the feature's, like wraith.posing");
        try expectProblem(&api, start ++ "targets G { [Without(\"x\")] T }\nconst a: Plugin = { title: \"T\", version: \"1\" };", "plugin.skry: \"x\" isn't a feature. Use a plugin's id and the feature's, like wraith.posing");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", without: { \"local.n.paint\" } };", "plugin.skry: \"local.n.paint\" isn't in its declares");
        const one = "{ id: \"paint\", title: \"P\", summary: \"\" }";
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", declares: { { id: \"Paint\", title: \"P\", summary: \"\" } } };", "plugin.skry: \"Paint\" isn't a valid feature id. Use one like posing or posing.ik");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", declares: { " ++ one ++ ", " ++ one ++ " } };", "plugin.skry: \"paint\" is declared twice");
        try expectProblem(&api, start ++ "const a: Plugin = { title: \"T\", version: \"1\", declares: { { id: \"paint.fill\", title: \"P\", summary: \"\" } } };", "plugin.skry: \"paint.fill\" needs the feature it's part of declared too");
    }

    test "plugins found in a folder, or the folder itself" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        const api = try Api.init(a);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const top = try tmp.dir.realPathFileAlloc(io, ".", a);
        for ([_][2][]const u8{
            .{ "one", "namespace Example.One;\nconst plugin: Wraith.Plugin = { title: \"One\", version: \"1.0.0\" };" },
            .{ "two", "namespace Example.Two;" },
        }) |plugin| {
            try tmp.dir.createDirPath(io, plugin[0]);
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ plugin[0], file_name }), .data = plugin[1] });
        }
        try tmp.dir.createDirPath(io, "empty");

        var found: std.ArrayList(Found) = .empty;
        try scan(a, &api, io, top, false, &found);
        try testing.expectEqual(2, found.items.len);
        std.mem.sort(Found, found.items, {}, struct {
            fn less(_: void, x: Found, y: Found) bool {
                return std.mem.lessThan(u8, x.folder, y.folder);
            }
        }.less);
        try testing.expectEqualStrings("example.one", found.items[0].read.ok.id);
        try testing.expect(found.items[1].read == .bad);

        // A plugin's folder is that plugin
        found.clearRetainingCapacity();
        try scan(a, &api, io, try std.fs.path.join(a, &.{ top, "one" }), false, &found);
        try testing.expectEqual(1, found.items.len);

        // A built project is its `dist`, if asked for
        try tmp.dir.copyFile(try std.fs.path.join(a, &.{ "one", file_name }), tmp.dir, try std.fs.path.join(a, &.{ "one", "dist", file_name }), io, .{ .make_path = true });
        for ([_]bool{ false, true }) |built| {
            found.clearRetainingCapacity();
            try scan(a, &api, io, try std.fs.path.join(a, &.{ top, "one" }), built, &found);
            try testing.expectEqualStrings(if (built) "dist" else "one", std.fs.path.basename(found.items[0].folder));
        }

        // A dev folder's are found at any depth, but in what tools make
        for ([_][]const u8{ "games/three", "zig-out/four" }) |dir| {
            try tmp.dir.copyFile(try std.fs.path.join(a, &.{ "one", file_name }), tmp.dir, try std.fs.path.join(a, &.{ dir, file_name }), io, .{ .make_path = true });
        }
        for ([_]bool{ false, true }) |built| {
            found.clearRetainingCapacity();
            try scan(a, &api, io, top, built, &found);
            try testing.expectEqual(@as(usize, if (built) 3 else 2), found.items.len);
        }

        // Nor in what it says to ignore, unless that's the dev folder itself
        try tmp.dir.writeFile(io, .{ .sub_path = ignore_name, .data = "# Only to read\r\n\r\nTwo/\r\n./games/three\r\nnowhere\r\n" });
        for ([_]bool{ false, true }) |built| {
            found.clearRetainingCapacity();
            try scan(a, &api, io, top, built, &found);
            try testing.expectEqual(@as(usize, if (built) 1 else 2), found.items.len);
        }
        try testing.expectEqualStrings("example.one", found.items[0].read.ok.id);
        found.clearRetainingCapacity();
        try scan(a, &api, io, try std.fs.path.join(a, &.{ top, "games" }), true, &found);
        try testing.expectEqual(1, found.items.len);

        // Nor a project that's still to be built
        try tmp.dir.createDirPath(io, "five");
        try tmp.dir.writeFile(io, .{ .sub_path = "five/" ++ file_name, .data = "namespace Example.Five;\nconst plugin: Wraith.Plugin = { title: \"Five\", version: \"1.0.0\", native: { x64: \"five.dll\" } };" });
        for ([_]usize{ 0, 1 }) |count| {
            found.clearRetainingCapacity();
            try scan(a, &api, io, try std.fs.path.join(a, &.{ top, "five" }), true, &found);
            try testing.expectEqual(count, found.items.len);
            try tmp.dir.writeFile(io, .{ .sub_path = "five/five.dll", .data = "" });
        }

        // Its code can be anywhere
        const whole = try std.fmt.allocPrint(a, "namespace Example.Five;\nconst plugin: Wraith.Plugin = {{ title: \"Five\", version: \"1.0.0\", native: {{ x64: {f} }} }};", .{std.json.fmt(try std.fs.path.join(a, &.{ top, "five", "five.dll" }), .{})});
        try tmp.dir.createDirPath(io, "six");
        try tmp.dir.writeFile(io, .{ .sub_path = "six/" ++ file_name, .data = whole });
        found.clearRetainingCapacity();
        try scan(a, &api, io, try std.fs.path.join(a, &.{ top, "six" }), true, &found);
        try testing.expectEqual(1, found.items.len);

        // Nothing in a folder that doesn't exist
        found.clearRetainingCapacity();
        try scan(a, &api, io, try std.fs.path.join(a, &.{ top, "gone" }), true, &found);
        try testing.expectEqual(0, found.items.len);
    }
};

test {
    _ = tests;
    _ = levels;
    _ = games;
    _ = Manifest;
    _ = Index;
    _ = Package;
}
