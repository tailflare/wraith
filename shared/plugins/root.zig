//! Plugins as folders with a `plugin.skry`, and finding them.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const Api = @import("shared_api");
const W = @import("wraith").Wraith;

pub const games = @import("games.zig");
pub const features = @import("features.zig");
pub const Manifest = @import("Manifest.zig");
pub const Package = @import("Package.zig");

/// In each plugin's folder, which is a Skry library, beside its `skry.json`.
pub const file_name = "plugin.skry";
pub const library_file = "skry.json";

/// What a plugin uses from its `skry.json`.
pub const Library = struct {
    name: []const u8 = "",
    version: ?[]const u8 = null,

    /// Parses `text` in `a`, an arena. Has no name if it's invalid.
    pub fn parse(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Library {
        return std.json.parseFromSliceLeaky(Library, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else .{};
    }
};

/// What a plugin's library says of it.
pub const Definition = struct {
    /// Its library's name in lower case.
    id: []const u8,
    name: []const u8,
    version: []const u8,
    plugin: *const W.Plugin,

    /// For all its games. Each game can add its own.
    listed: features.Listed = .{},

    /// The games in `plugin.skry`, or none for every game.
    games: []const games.Set = &.{},
};

/// Why a plugin can't be used.
pub const Problem = union(enum) {
    /// Why its files can't be read, or where they're wrong.
    text: []const u8,

    /// How many `Wraith.Plugin`s it has, if not one.
    count: usize,

    /// Its library's name.
    bad_name: []const u8,

    /// A dependency's.
    bad_id: []const u8,
    no_title,
    no_version,

    /// The invalid version, its own or a dependency's.
    bad_version: []const u8,
    no_code,

    /// It has both native code and .NET's.
    two_codes,

    /// An entry in its `Features` or `Without` that isn't a valid feature, as written.
    not_feature: []const u8,

    /// A script whose name doesn't end with a language.
    no_language: []const u8,

    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (p) {
            .text => |t| try w.writeAll(t),
            .count => |n| if (n == 0) try w.writeAll(file_name ++ " has no Wraith.Plugin constant") else try w.print(file_name ++ " needs one Wraith.Plugin constant, not {d}", .{n}),
            .bad_name => |n| try w.print("skry.json: \"{s}\" isn't a valid name. Use one like Example.Tools", .{n}),
            .bad_id => |id| try w.print(file_name ++ ": \"{s}\" isn't a valid id. Use one like example.tools", .{id}),
            .no_title => try w.writeAll(file_name ++ ": missing title"),
            .no_version => try w.writeAll("skry.json: missing version"),
            .bad_version => |v| try w.print("\"{s}\" isn't a valid version. Use one like 1.2.0", .{v}),
            .no_code => try w.writeAll(file_name ++ ": its code has no library"),
            .two_codes => try w.writeAll(file_name ++ ": it has both native and dotnet"),
            .not_feature => |n| try w.print(file_name ++ ": \"{s}\" isn't a feature. Use the full name, like Wraith.HideHud", .{n}),
            .no_language => |s| try w.print(file_name ++ ": \"{s}\" needs a language at the end, like main.lua", .{s}),
        }
    }
};

pub const Read = union(enum) {
    ok: Definition,
    bad: Problem,
};

/// The plugin in `folder`, or null if it has none. What it holds is in `a`.
pub fn read(a: std.mem.Allocator, io: std.Io, folder: []const u8) std.mem.Allocator.Error!?Read {
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ folder, file_name });
    const text = cwd.readFileAlloc(io, path, a, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return null,
        else => return .{ .bad = .{ .text = try std.fmt.allocPrint(a, file_name ++ ": can't read it: {t}", .{err}) } },
    };
    var why: []const u8 = "";
    const l = lang.library.manifest(a, io, cwd, folder, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .bad = .{ .text = if (why.len > 0) why else try std.fmt.allocPrint(a, "skry.json: can't read it: {t}", .{err}) } },
    };
    return try parse(a, l.name, l.version, text);
}

/// The plugin `text` says it is, in the library `name`. All of it's `a`'s.
pub fn parse(a: std.mem.Allocator, name: []const u8, version: ?[]const u8, text: []const u8) std.mem.Allocator.Error!Read {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const x = arena.allocator();
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    var unit = Api.check(x, &Api.libraries, .{ .path = file_name, .source = text }, &diagnostics) catch |err| return wrong(a, text, err, diagnostics.items);
    const variant = hereIn(&unit) orelse blk: {
        // None of its games are on this platform, which its constant doesn't need
        unit = Api.check(x, &Api.libraries, .{ .path = file_name, .source = try games.without(x, text) }, &diagnostics) catch |err| return wrong(a, text, err, diagnostics.items);
        break :blk hereIn(&unit).?;
    };

    const kind = unit.decl(unit.find("Wraith.Plugin").?).type.?;
    var found: ?lang.Unit.Value = null;
    var count: usize = 0;
    for (unit.decls) |*d| if (d.source.file == 0 and d.kind == .constant and d.kind.constant.type == kind) {
        found = d.kind.constant.value;
        count += 1;
    };
    if (count != 1) return .{ .bad = .{ .count = count } };
    const value = try dyn.fill.make(a, &unit, variant, kind);
    dyn.fill.fill(a, value, found.?) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .bad = .{ .text = try std.fmt.allocPrint(a, file_name ++ ": {t}", .{err}) } },
    };
    const id = try std.ascii.allocLowerString(a, name);
    const ast = lang.parse(x, text, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else unreachable;
    const names: features.Names = try .of(x, &unit, ast.items);
    const d: Definition = .{ .id = id, .name = try a.dupe(u8, name), .version = version orelse return .{ .bad = .no_version }, .plugin = @ptrCast(@alignCast(value.ptr)), .listed = try listedIn(a, ast.items, names), .games = try games.named(a, text, names) };
    if (!isId(id)) return .{ .bad = .{ .bad_name = name } };
    if (check(d)) |p| return .{ .bad = p };
    if (notFeature(&unit, d.listed)) |n| return .{ .bad = .{ .not_feature = n } };
    for (d.games) |g| for (g.tags) |t| if (notFeature(&unit, t.listed)) |n| return .{ .bad = .{ .not_feature = n } };
    return .{ .ok = d };
}

/// What the first constant that lists any does, which only a plugin's has a use for.
fn listedIn(a: std.mem.Allocator, items: []const lang.Ast.Item, names: features.Names) error{OutOfMemory}!features.Listed {
    for (items) |item| {
        const found = switch (item.kind) {
            .namespace => |n| try listedIn(a, n.items orelse continue, names),
            .constant => try features.Listed.in(a, item.attributes, names),
            else => continue,
        };
        if (!found.isEmpty()) return found;
    }
    return .{};
}

/// The first that isn't a full name, or is something else of Wraith's. Other plugins' names aren't checked.
fn notFeature(unit: *const lang.Unit, l: features.Listed) ?[]const u8 {
    for ([_][]const []const u8{ l.features, l.without }) |list| for (list) |name| {
        if (std.mem.findScalar(u8, name, '.') == null) return name;
        if (unit.find(name)) |found| if (unit.attribute(unit.decl(found).attributes, "Wraith.Feature") == null) return name;
    };
    return null;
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
    if (!isVersion(d.version)) return .{ .bad_version = d.version };
    const p = d.plugin;
    if (p.title.optional() == null) return .no_title;
    for (p.depends.slice()) |x| {
        if (!isId(x.id.slice())) return .{ .bad_id = x.id.slice() };
        if (x.min.optional()) |min| if (!isVersion(min)) return .{ .bad_version = min };
    }
    if (p.native.get()) |n| if (n.x64.optional() == null and n.x86.optional() == null) return .no_code;
    if (p.dotnet.get()) |n| if (n.x64.optional() == null and n.x86.optional() == null) return .no_code;
    for (p.scripts.slice()) |s| if (!isSkry(s.slice()) and languageOf(s.slice()).len == 0) return .{ .no_language = s.slice() };
    return if (p.native.get() != null and p.dotnet.get() != null) .two_codes else null;
}

/// What a plugin that `runs` .NET plugins says it runs.
pub const dotnet = "dotnet";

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

/// The languages `m` needs, as in plugins' `runs`. Doesn't look inside `.wrs` files.
pub fn runBy(a: std.mem.Allocator, m: *const W.Plugin) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (m.dotnet.get() != null) try out.append(a, dotnet);
    for (m.scripts.slice()) |s| {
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

/// The plugins in `dir`: itself, or each folder in it. Empty if it doesn't exist. Allocated in `a`.
/// If `built`, a project that `wraith build` has built is its `dist`.
pub fn scan(a: std.mem.Allocator, io: std.Io, dir: []const u8, built: bool, out: *std.ArrayList(Found)) std.mem.Allocator.Error!void {
    if (try readIn(a, io, dir, built)) |f| return out.append(a, f);
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        // Unfinished ones start with a dot
        if (e.kind != .directory or e.name[0] == '.') continue;
        const sub = try std.fs.path.join(a, &.{ dir, e.name });
        if (try readIn(a, io, sub, built)) |f| try out.append(a, f);
    }
}

/// The plugin in `dir`, or in its `dist` if `built` and it has one.
fn readIn(a: std.mem.Allocator, io: std.Io, dir: []const u8, built: bool) std.mem.Allocator.Error!?Found {
    if (built) {
        const dist = try std.fs.path.join(a, &.{ dir, "dist" });
        if (try read(a, io, dist)) |r| return .{ .folder = dist, .read = r };
    }
    return .{ .folder = dir, .read = try read(a, io, dir) orelse return null };
}

/// Lowercase words of letters and digits, joined by dots or dashes, like `example.free-cam`.
pub fn isId(id: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, id, ".-");
    var words: usize = 0;
    while (it.next()) |word| : (words += 1) {
        for (word) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c)) return false;
    }
    // Tokenizing skips empty words, so the separators are counted too
    var separators: usize = 0;
    for (id) |c| separators += @intFromBool(c == '.' or c == '-');
    return words > 0 and separators == words - 1 and id[0] != '.' and id[0] != '-';
}

/// `1.2.0`, or `1.2` or `1`: up to three numbers joined by dots.
pub fn isVersion(text: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '.');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == 3 or part.len == 0) return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Whether version `have` is older than `min`, a missing part counting as 0.
pub fn older(have: []const u8, min: []const u8) bool {
    var h = std.mem.splitScalar(u8, have, '.');
    var m = std.mem.splitScalar(u8, min, '.');
    while (true) {
        const hp = h.next();
        const mp = m.next() orelse return false;
        const hn = std.fmt.parseInt(u64, hp orelse "0", 10) catch 0;
        const mn = std.fmt.parseInt(u64, mp, 10) catch 0;
        if (hn != mn) return hn < mn;
    }
}

const testing = std.testing;

test "versions" {
    try testing.expect(older("1.2", "1.10"));
    try testing.expect(!older("1.10", "1.2"));
    try testing.expect(!older("1.2", "1.2.0"));
    try testing.expect(older("1", "1.0.1"));
    try testing.expect(isVersion("1") and isVersion("1.2.0"));
    try testing.expect(!isVersion("1.2.0.0") and !isVersion("1..2") and !isVersion("v1") and !isVersion(""));
}

test "ids" {
    try testing.expect(isId("example.tools") and isId("example.free-cam2") and isId("x"));
    for ([_][]const u8{ "", "Example", ".x", "x.", "x..y", "x-.y", "x y", "x_y" }) |id| {
        if (isId(id)) return error.TestUnexpectedResult;
    }
}

fn expectProblem(name: []const u8, version: ?[]const u8, text: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parse(arena.allocator(), name, version, text);
    errdefer if (r == .ok) std.debug.print("no problems: {s}\n", .{text});
    try testing.expect(r == .bad);
    try testing.expectFmt(expected, "{f}", .{r.bad});
}

test "what a plugin says it is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parse(arena.allocator(), "Example.Tools", "1.2",
        \\namespace Example.Tools;
        \\use Wraith;
        \\[Features(HideHud, Wraith.Speed, Example.Other.Thing)]
        \\const plugin: Plugin = {
        \\    title: "Tools",
        \\    native: { x64: "tools.dll", unloads: false },
        \\    depends: { { id: "example.base", min: "1.0" }, { id: "example.other" } },
        \\};
        \\targets Game { [Exes("first.exe")] First: linux-x64, [Exes({ "second.exe", "third.exe" })] Second: linux-x64, [Without(Speed)] Third: linux-x64 }
    );
    if (r == .bad) std.debug.print("{f}\n", .{r.bad});
    const d = r.ok;
    try testing.expectEqualStrings("example.tools", d.id);
    try testing.expectEqualStrings("1.2", d.version);
    try testing.expectEqualStrings("Tools", d.plugin.title.slice());
    try testing.expect(!d.plugin.native.get().?.unloads and d.plugin.native.get().?.fibers);
    try testing.expectEqual(2, d.plugin.depends.len);
    try testing.expectEqualStrings("1.0", d.plugin.depends.slice()[0].min.slice());
    try testing.expectEqualStrings("Game", d.games[0].name);
    try testing.expectEqualStrings("third.exe", d.games[0].tags[1].exes[1]);
    for ([_][]const u8{ "Wraith.HideHud", "Wraith.Speed", "Example.Other.Thing" }, d.listed.features) |name, found| try testing.expectEqualStrings(name, found);
    try testing.expectEqualStrings("Wraith.Speed", d.games[0].tags[2].listed.without[0]);
}

test "what's wrong with a plugin" {
    const start = "namespace N; use Wraith;\n";
    try expectProblem("N", "1", start ++ "const a: Plugin = { title: ", "plugin.skry:2:28: expected a value, found the end of the file");
    try expectProblem("N", "1", start ++ "const a: Plugin = {};", "plugin.skry: missing title");
    try expectProblem("N", "1", start ++ "const a: i32 = 1;", "plugin.skry has no Wraith.Plugin constant");
    try expectProblem("N", "1", start ++ "const a: Plugin = { title: \"T\" }; const b: Plugin = { title: \"T\" };", "plugin.skry needs one Wraith.Plugin constant, not 2");
    const whole = start ++ "const a: Plugin = { title: \"T\" };";
    try expectProblem("Not a name", "1", whole, "skry.json: \"Not a name\" isn't a valid name. Use one like Example.Tools");
    try expectProblem("N", null, whole, "skry.json: missing version");
    try expectProblem("N", "x", whole, "\"x\" isn't a valid version. Use one like 1.2.0");
    try expectProblem("N", "1", start ++ "const a: Plugin = { title: \"T\", depends: { { id: \"No\" } } };", "plugin.skry: \"No\" isn't a valid id. Use one like example.tools");
    try expectProblem("N", "1", start ++ "const a: Plugin = { title: \"T\", native: {} };", "plugin.skry: its code has no library");
    try expectProblem("N", "1", start ++ "const a: Plugin = { title: \"T\", native: { x64: \"a.dll\" }, dotnet: { x64: \"a.dll\" } };", "plugin.skry: it has both native and dotnet");
    try expectProblem("N", "1", start ++ "const a: Plugin = { title: \"T\", scripts: { \"a.wrs\", \"main\" } };", "plugin.skry: \"main\" needs a language at the end, like main.lua");
    inline for (.{ "Posing", "Wraith.Axis" }) |name| try expectProblem("N", "1", start ++ "[Features(" ++ name ++ ")] const a: Plugin = { title: \"T\" };", "plugin.skry: \"" ++ name ++ "\" isn't a feature. Use the full name, like Wraith.HideHud");
}

test "plugins found in a folder, or the folder itself" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][3][]const u8{
        .{ "one", "{ \"name\": \"Example.One\", \"version\": \"1.0.0\" }", "namespace Example.One;\nconst plugin: Wraith.Plugin = { title: \"One\" };" },
        .{ "two", "{ \"name\"", "namespace Example.Two;" },
    }) |plugin| {
        try tmp.dir.createDirPath(io, plugin[0]);
        for ([_][]const u8{ "skry.json", file_name }, plugin[1..]) |name, text| try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ plugin[0], name }), .data = text });
    }
    try tmp.dir.createDirPath(io, "empty");

    var found: std.ArrayList(Found) = .empty;
    try scan(a, io, top, false, &found);
    try testing.expectEqual(2, found.items.len);
    std.mem.sort(Found, found.items, {}, struct {
        fn less(_: void, x: Found, y: Found) bool {
            return std.mem.lessThan(u8, x.folder, y.folder);
        }
    }.less);
    try testing.expectEqualStrings("example.one", found.items[0].read.ok.id);
    try testing.expect(found.items[1].read == .bad);

    // A plugin's own folder is that plugin
    found.clearRetainingCapacity();
    try scan(a, io, try std.fs.path.join(a, &.{ top, "one" }), false, &found);
    try testing.expectEqual(1, found.items.len);

    // A built project is its `dist`, if asked for
    for ([_][]const u8{ "skry.json", file_name }) |name| try tmp.dir.copyFile(try std.fs.path.join(a, &.{ "one", name }), tmp.dir, try std.fs.path.join(a, &.{ "one", "dist", name }), io, .{ .make_path = true });
    for ([_]bool{ false, true }) |built| {
        found.clearRetainingCapacity();
        try scan(a, io, try std.fs.path.join(a, &.{ top, "one" }), built, &found);
        try testing.expectEqualStrings(if (built) "dist" else "one", std.fs.path.basename(found.items[0].folder));
    }

    // Nothing in a folder that doesn't exist
    found.clearRetainingCapacity();
    try scan(a, io, try std.fs.path.join(a, &.{ top, "gone" }), true, &found);
    try testing.expectEqual(0, found.items.len);
}

test {
    _ = games;
    _ = features;
    _ = Manifest;
    _ = Package;
}
