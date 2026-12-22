//! Plugins installed from the catalog. Each has a `.catalog.json` beside its files saying which release it is, so
//! updates and uninstalls leave plugins put there by hand alone.

const std = @import("std");
const files = @import("lib_files");
const install = @import("shared_install");
const plugins = @import("shared_plugins");
const Api = @import("shared_units");
const W = @import("wraith").Wraith;
const catalog = @import("root.zig");
const essentials = @import("essentials.zig");

const Why = install.Why;
const Index = plugins.Index;
const Allocator = std.mem.Allocator;

pub const Error = Why.Error;

/// In each installed plugin's folder. Packages can't have names starting with a dot, so none has one.
pub const record_name = ".catalog.json";

/// Which release it is.
pub const Record = struct {
    version: []const u8,
    sha256: []const u8,

    /// Got as one, so it can only be turned off.
    essential: bool = false,
};

pub const Installed = struct {
    id: []const u8,
    version: []const u8,
    folder: []const u8,
    games: []const plugins.games.Set,
    depends: []const W.Dependency,

    /// Null if it was put there by hand.
    record: ?Record,
};

/// Where plugins go.
pub const Place = struct {
    /// What plugins are read with.
    api: *const Api,

    /// Where they're installed, `Roots.plugins`.
    plugins: []const u8,

    /// Where they're downloaded to first.
    downloads: []const u8,

    /// The ids of Wraith's own, which are never installed.
    builtins: []const []const u8 = &.{},

    /// The ids of dev builds, which are had without being installed.
    dev: []const []const u8 = &.{},

    /// Who's told as each is downloaded.
    report: Report = .{},
};

/// Told before each plugin's downloaded, then how much of it has been.
pub const Report = struct {
    ctx: ?*anyopaque = null,
    getting: *const fn (ctx: ?*anyopaque, id: []const u8, title: []const u8, new: bool) void = ignore,
    progress: *const fn (ctx: ?*anyopaque, done: u64, total: u64) void = install.fetch.Progress.ignore,

    fn ignore(_: ?*anyopaque, _: []const u8, _: []const u8, _: bool) void {}
};

/// What was installed, updated or taken out.
pub const Change = struct {
    id: []const u8,

    /// Null if it's taken out.
    version: ?[]const u8,

    /// Null if it's new.
    was: ?[]const u8,
};

/// The plugins in `folder` with what's recorded of each. `a` is an arena, here and below.
pub fn installed(a: Allocator, api: *const Api, io: std.Io, folder: []const u8) error{OutOfMemory}![]Installed {
    var found: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(a, api, io, folder, false, &found);
    var out: std.ArrayList(Installed) = .empty;
    for (found.items) |f| {
        const d = switch (f.read) {
            .ok => |d| d,
            .bad => continue,
        };
        try out.append(a, .{ .id = d.id, .version = d.version, .folder = f.folder, .games = d.games, .depends = d.plugin.depends.slice(), .record = try recordIn(a, io, f.folder) });
    }
    return out.items;
}

/// What the catalog recorded of the plugin in `folder`, or null if it wasn't installed from it.
pub fn recordIn(a: Allocator, io: std.Io, folder: []const u8) error{OutOfMemory}!?Record {
    const path = try std.fs.path.join(a, &.{ folder, record_name });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return std.json.parseFromSliceLeaky(Record, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

fn find(all: []const Installed, id: []const u8) ?*const Installed {
    for (all) |*i| if (std.mem.eql(u8, i.id, id)) return i;
    return null;
}

fn isBuiltin(place: Place, id: []const u8) bool {
    for (place.builtins) |b| if (std.mem.eql(u8, b, id)) return true;
    return false;
}

/// Installs `id` from `c`, at `version` or its newest this Wraith loads, after what it depends on.
/// What it depends on that's built in, or installed at a version it works with, is left as it is. Nothing's installed if
/// the catalog can't give all of it.
pub fn add(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, id: []const u8, version: ?[]const u8, essential: bool, why: *Why) Error![]Change {
    var changes: std.ArrayList(Change) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    if (isBuiltin(place, id)) return why.fail("{s} comes with Wraith, so it can't be installed", .{id});
    try checkNeeds(a, io, c, place, id, (try release(c, id, version, why)).manifest.plugin.depends.slice(), why);
    try addIn(a, io, c, place, id, version, essential, &changes, &seen, why);
    return changes.items;
}

/// Installs `package`, in place of any with its id, after what it depends on from `c`, as `add` does.
pub fn addPackage(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, package: *const plugins.Package, why: *Why) Error![]Change {
    const d = &package.definition;
    if (isBuiltin(place, d.id)) return why.fail("{s} comes with Wraith, so it can't be installed", .{d.id});
    const depends = d.plugin.depends.slice();
    try checkNeeds(a, io, c, place, d.id, depends, why);
    var changes: std.ArrayList(Change) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    try seen.append(a, d.id);
    try addNeeds(a, io, c, place, d.id, depends, &changes, &seen, why);
    const was = find(try installed(a, place.api, io, place.plugins), d.id);
    var text: []const u8 = "";
    package.install(a, io, place.plugins, &text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s}", .{text});
    try changes.append(a, .{ .id = d.id, .version = d.version, .was = if (was) |w| w.version else null });
    return changes.items;
}

/// Installs those of `depends`, which are `by`'s, that aren't here or are too old, as `add` does.
pub fn addNeeded(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, by: []const u8, depends: []const W.Dependency, why: *Why) Error![]Change {
    try checkNeeds(a, io, c, place, by, depends, why);
    var changes: std.ArrayList(Change) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    try addNeeds(a, io, c, place, by, depends, &changes, &seen, why);
    return changes.items;
}

/// Fails if anything `id` needs, or that needs, isn't here and can't be had from `c`.
fn checkNeeds(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, id: []const u8, depends: []const W.Dependency, why: *Why) Error!void {
    var seen: std.ArrayList([]const u8) = .empty;
    try seen.append(a, id);
    try checkIn(a, c, place, try installed(a, place.api, io, place.plugins), id, depends, &seen, why);
}

fn checkIn(a: Allocator, c: *const catalog.Catalog, place: Place, have: []const Installed, id: []const u8, depends: []const W.Dependency, seen: *std.ArrayList([]const u8), why: *Why) Error!void {
    for (depends) |dep| {
        const dep_id = dep.id.slice();
        if (!try isNeeded(place, have, id, dep, why)) continue;
        const r = release(c, dep_id, null, why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s} needs {s}, but {s}", .{ id, dep_id, why.text });
        const newest = r.manifest.plugin.version.slice();
        if (dep.min.optional()) |min| if (plugins.older(newest, min)) return why.fail("{s} needs {s} {s} or newer, and the catalog's newest is {s}", .{ id, dep_id, min, newest });
        for (seen.items) |s| {
            if (std.mem.eql(u8, s, dep_id)) break;
        } else {
            try seen.append(a, dep_id);
            try checkIn(a, c, place, have, dep_id, r.manifest.plugin.depends.slice(), seen, why);
        }
    }
}

/// Whether `dep` of `id`'s has to be installed. Fails if one put there by hand is too old.
fn isNeeded(place: Place, have: []const Installed, id: []const u8, dep: W.Dependency, why: *Why) Error!bool {
    const dep_id = dep.id.slice();
    if (isBuiltin(place, dep_id)) return false;
    for (place.dev) |x| if (std.mem.eql(u8, x, dep_id)) return false;
    const h = find(have, dep_id) orelse return true;
    const min = dep.min.optional() orelse return false;
    if (!plugins.older(h.version, min)) return false;
    if (h.record == null) return why.fail("{s} needs {s} {s} or newer, and the one put there by hand is {s}", .{ id, dep_id, min, h.version });
    return true;
}

fn addIn(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, id: []const u8, version: ?[]const u8, essential: bool, changes: *std.ArrayList(Change), seen: *std.ArrayList([]const u8), why: *Why) Error!void {
    for (seen.items) |s| if (std.mem.eql(u8, s, id)) return;
    try seen.append(a, id);
    const r = try release(c, id, version, why);
    try addNeeds(a, io, c, place, id, r.manifest.plugin.depends.slice(), changes, seen, why);
    try put(a, io, place, r, essential, changes, why);
}

fn addNeeds(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, id: []const u8, depends: []const W.Dependency, changes: *std.ArrayList(Change), seen: *std.ArrayList([]const u8), why: *Why) Error!void {
    for (depends) |dep| {
        if (try isNeeded(place, try installed(a, place.api, io, place.plugins), id, dep, why)) try addIn(a, io, c, place, dep.id.slice(), null, false, changes, seen, why);
    }
}

/// `id`'s release at `version`, or its newest this Wraith loads, saying why if there's none.
fn release(c: *const catalog.Catalog, id: []const u8, version: ?[]const u8, why: *Why) Error!*const W.IndexedRelease {
    const p = Index.find(&c.plugins, id) orelse return why.fail("{s} isn't in the catalog", .{id});
    if (Index.pick(p, version)) |r| {
        if (r.manifest.apiLevel != W.api_level) return why.fail("{s} {s} is for another Wraith, of API level {d}, not {d}", .{ id, r.manifest.plugin.version.slice(), r.manifest.apiLevel, W.api_level });
        return r;
    }
    if (version) |v| return why.fail("{s} has no version {s} in the catalog", .{ id, v });
    return why.fail("{s} has no version for this Wraith", .{id});
}

/// `url` saying the daemon asked for it, so the site counts it apart.
fn fromDaemon(a: Allocator, url: []const u8) error{OutOfMemory}![]const u8 {
    if (!std.mem.startsWith(u8, url, "https://")) return url;
    const join: u8 = if (std.mem.findScalar(u8, url, '?') == null) '?' else '&';
    return std.fmt.allocPrint(a, "{s}{c}source=daemon", .{ url, join });
}

test "downloads say they're the daemon's" {
    const a = std.testing.allocator;
    const plain = try fromDaemon(a, "https://example.com/plugins/x/1.0.0/download");
    defer a.free(plain);
    try std.testing.expectEqualStrings("https://example.com/plugins/x/1.0.0/download?source=daemon", plain);
    const more = try fromDaemon(a, "https://example.com/x?a=1");
    defer a.free(more);
    try std.testing.expectEqualStrings("https://example.com/x?a=1&source=daemon", more);
    try std.testing.expectEqualStrings("C:/plugins/x.wrp", try fromDaemon(a, "C:/plugins/x.wrp"));
}

/// Downloads `r`, checks it and installs it, unless it's installed already.
fn put(a: Allocator, io: std.Io, place: Place, r: *const W.IndexedRelease, essential: bool, changes: *std.ArrayList(Change), why: *Why) Error!void {
    const id = r.manifest.id.slice();
    const version = r.manifest.plugin.version.slice();
    const was = find(try installed(a, place.api, io, place.plugins), id);
    const keep_essential = essential or (if (was) |w| if (w.record) |x| x.essential else false else false);
    const record: Record = .{ .version = version, .sha256 = r.sha256.slice(), .essential = keep_essential };
    const record_text = try std.json.Stringify.valueAlloc(a, record, .{});
    if (was) |w| if (w.record) |x| if (std.mem.eql(u8, x.version, version) and std.ascii.eqlIgnoreCase(x.sha256, r.sha256.slice())) {
        if (x.essential == keep_essential) return;
        const path = try std.fs.path.join(a, &.{ w.folder, record_name });
        files.writeOne(a, io, path, record_text) catch |err| return why.fail("can't write {s}: {t}", .{ path, err });
        return;
    };

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, place.downloads) catch |err| return why.fail("can't make {s}: {t}", .{ place.downloads, err });
    const to = try std.fs.path.join(a, &.{ place.downloads, try std.fmt.allocPrint(a, "{s}-{s}.wrp", .{ id, version }) });
    defer cwd.deleteFile(io, to) catch {};
    place.report.getting(place.report.ctx, id, r.manifest.plugin.title.slice(), was == null);
    try install.fetch.download(a, io, try fromDaemon(a, r.file.slice()), r.size, r.sha256.slice(), to, .{ .ctx = place.report.ctx, .func = place.report.progress }, why);
    var text: []const u8 = "";
    const package = plugins.Package.read(a, place.api, io, to, &text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s}", .{text});
    if (!std.mem.eql(u8, package.definition.id, id) or !std.mem.eql(u8, package.definition.version, version)) return why.fail("{s}'s package is {s} {s}, not {s}", .{ r.file.slice(), package.definition.id, package.definition.version, version });

    package.install(a, io, place.plugins, &text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s}", .{text});
    const path = try std.fs.path.join(a, &.{ place.plugins, id, record_name });
    files.writeOne(a, io, path, record_text) catch |err| return why.fail("can't write {s}: {t}", .{ path, err });
    try changes.append(a, .{ .id = id, .version = version, .was = if (was) |w| w.version else null });
}

/// The plugins in `all` that depend on `id`, directly or through others, nearest first.
pub fn needing(a: Allocator, all: []const Installed, id: []const u8) error{OutOfMemory}![]const *const Installed {
    var out: std.ArrayList(*const Installed) = .empty;
    var next: usize = 0;
    var of = id;
    while (true) {
        for (all) |*i| for (i.depends) |dep| {
            if (!std.mem.eql(u8, dep.id.slice(), of)) continue;
            const listed = for (out.items) |o| {
                if (o == i) break true;
            } else std.mem.eql(u8, i.id, id);
            if (!listed) try out.append(a, i);
            break;
        };
        if (next == out.items.len) return out.items;
        of = out.items[next].id;
        next += 1;
    }
}

/// Takes out `id` and every plugin that depends on it, if they came from the catalog. An essential's got again as a game it's
/// for is played.
pub fn remove(a: Allocator, io: std.Io, place: Place, id: []const u8, why: *Why) Error![]Change {
    if (isBuiltin(place, id)) return why.fail("{s} comes with Wraith, so it can only be turned off", .{id});
    const all = try installed(a, place.api, io, place.plugins);
    const have = find(all, id) orelse return why.fail("{s} isn't installed", .{id});
    try removable(have, why);
    const above = try needing(a, all, id);
    for (above) |x| removable(x, why) catch return why.fail("{s} needs {s}, and {s}", .{ x.id, id, why.text });
    var changes: std.ArrayList(Change) = .empty;
    // Furthest first
    var i = above.len;
    while (i > 0) {
        i -= 1;
        try takeOut(a, io, above[i], why);
        try changes.append(a, .{ .id = above[i].id, .version = null, .was = above[i].version });
    }
    try takeOut(a, io, have, why);
    try changes.append(a, .{ .id = id, .version = null, .was = have.version });
    return changes.items;
}

fn removable(have: *const Installed, why: *Why) Error!void {
    _ = have.record orelse return why.fail("{s} wasn't installed from the catalog. Delete {s} to take it out", .{ have.id, have.folder });
}

fn takeOut(a: Allocator, io: std.Io, have: *const Installed, why: *Why) Error!void {
    const cwd = std.Io.Dir.cwd();
    // Renamed first, so a plugin in use is left whole
    const gone = try std.fmt.allocPrint(a, "{s}\\.{s}.gone", .{ std.fs.path.dirname(have.folder) orelse ".", have.id });
    cwd.deleteTree(io, gone) catch {};
    cwd.rename(have.folder, cwd, gone, io) catch |err| return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.FileBusy => why.fail("{s} is in use. Close the games using it first", .{have.id}),
        else => why.fail("can't take out {s}: {t}", .{ have.folder, err }),
    };
    cwd.deleteTree(io, gone) catch {};
}

/// What `keep` did, and what it couldn't.
pub const Kept = struct {
    changes: []const Change,
    problems: []const []const u8,
};

/// Before a game is played: gets or updates its essentials, takes out or replaces releases the catalog pulled,
/// updates those it disabled if there's a newer one, and, if `all`, updates its other plugins from the catalog. What's put there by hand is left alone, and what can't
/// be done is skipped, so it never stops the game.
pub fn keep(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, here: plugins.games.Here, all: bool) error{OutOfMemory}!Kept {
    var changes: std.ArrayList(Change) = .empty;
    var problems: std.ArrayList([]const u8) = .empty;
    var why: Why = .{ .a = a };
    for (try essentials.forGame(a, &c.plugins, here)) |r| {
        const id = r.manifest.id.slice();
        if (isBuiltin(place, id)) continue;
        if (find(try installed(a, place.api, io, place.plugins), id)) |have| if (have.record == null) continue;
        const done = add(a, io, c, place, id, null, true, &why) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try problems.append(a, why.text);
            continue;
        };
        try changes.appendSlice(a, done);
    }
    for (try installed(a, place.api, io, place.plugins)) |*have| {
        const record = have.record orelse continue;
        const pulled = Index.pulled(&c.plugins, record.sha256) != null;
        if (!pulled) {
            if (!(all or Index.disabled(&c.plugins, record.sha256) != null) or !fits(have, here)) continue;
            const newest = Index.pick(Index.find(&c.plugins, have.id) orelse continue, null) orelse continue;
            if (!plugins.older(have.version, newest.manifest.plugin.version.slice())) continue;
        }
        const done = add(a, io, c, place, have.id, null, record.essential, &why) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (pulled) {
                // Nothing to replace it with
                takeOut(a, io, have, &why) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
                try changes.append(a, .{ .id = have.id, .version = null, .was = have.version });
            } else try problems.append(a, why.text);
            continue;
        };
        try changes.appendSlice(a, done);
    }
    return .{ .changes = changes.items, .problems = problems.items };
}

/// Whether it's for the game at `here`, or every game.
fn fits(have: *const Installed, here: plugins.games.Here) bool {
    if (have.games.len == 0) return true;
    for (have.games) |set| for (set.tags) |t| if (t.is(here)) return true;
    return false;
}

const testing = std.testing;

/// A test catalog of packages it makes in `top`.
const Site = struct {
    a: Allocator,
    api: *const Api,
    io: std.Io,
    top: []const u8,
    releases: std.ArrayList(u8) = .empty,
    disabled: []const u8 = "",
    pulled: []const u8 = "",

    /// Packs a plugin called `name` and lists it, with `more` of its `Wraith.Plugin` and its `targets`.
    fn publish(s: *Site, name: []const u8, version: []const u8, essential: bool, more: []const u8, targets: []const u8) ![]const u8 {
        const a = s.a;
        var why: []const u8 = "";
        const all = [_]files.File{
            .{ .path = "plugin.skry", .data = try std.fmt.allocPrint(a, "namespace {s};\nuse Wraith;\n{s}\nconst plugin: Plugin = {{ title: \"{s}\", version: \"{s}\"{s} }};", .{ name, targets, name, version, more }) },
        };
        const bytes = try plugins.Package.pack(a, s.api, &all, &.{}, &why);
        const id = try std.ascii.allocLowerString(a, name);
        const path = try std.fs.path.join(a, &.{ s.top, try std.fmt.allocPrint(a, "{s}-{s}.wrp", .{ id, version }) });
        try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = bytes });
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &sha, .{});
        const hex = std.fmt.bytesToHex(sha, .lower);
        if (s.releases.items.len > 0) try s.releases.append(a, ',');
        try s.releases.print(a, "{{\"id\":\"{s}\",\"essential\":{},\"releases\":[{{\"manifest\":{s},\"file\":{f},\"size\":{d},\"sha256\":\"{s}\",\"date\":\"2026-12-18T00:00:00Z\"}}]}}", .{ id, essential, try plugins.Package.describe(a, s.api, &all, null, &why), std.json.fmt(path, .{}), bytes.len, &hex });
        return try a.dupe(u8, &hex);
    }

    fn catalogOf(s: *Site) !catalog.Catalog {
        const text = try std.fmt.allocPrint(s.a, "{{\"plugins\":[{s}],\"disabled\":[{s}],\"pulled\":[{s}]}}", .{ s.releases.items, s.disabled, s.pulled });
        return .{ .plugins = (try Index.read(s.a, s.api, text)).?, .games = "{}" };
    }
};

fn versionOf(a: Allocator, io: std.Io, place: Place, id: []const u8) !?[]const u8 {
    return if (find(try installed(a, place.api, io, place.plugins), id)) |i| i.version else null;
}

test "installed with what it needs, essentials kept, taken down ones taken out, and only what the catalog put there removed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const api = try Api.init(a);
    const place: Place = .{ .api = &api, .plugins = try std.fs.path.join(a, &.{ top, "plugins" }), .downloads = try std.fs.path.join(a, &.{ top, "downloads" }), .builtins = &.{"wraith.shell"} };
    var site: Site = .{ .a = a, .api = &api, .io = io, .top = top };
    var why: Why = .{ .a = a };

    _ = try site.publish("Base", "1.0", false, "", "");
    _ = try site.publish("Tools", "1.0", false, ", depends: { { id: \"base\", min: \"1.0\" }, { id: \"wraith.shell\" } }", "");
    _ = try site.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
    var c = try site.catalogOf();

    const added = try add(a, io, &c, place, "tools", null, false, &why);
    try testing.expectEqual(2, added.len);
    try testing.expectEqualStrings("base", added[0].id);
    try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "tools")).?);
    try testing.expectEqual(0, (try add(a, io, &c, place, "tools", null, false, &why)).len);
    try testing.expectError(error.Failed, add(a, io, &c, place, "missing", null, false, &why));
    try testing.expectEqualStrings("missing isn't in the catalog", why.text);

    // One put there by hand stays
    try tmp.dir.createDirPath(io, "plugins/mine");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugins/mine/plugin.skry", .data = "namespace Mine;\nconst plugin: Wraith.Plugin = { title: \"Mine\", version: \"1.0\" };" });
    try testing.expectError(error.Failed, remove(a, io, place, "mine", &why));

    // A Unity game gets its essential, and again once it's uninstalled
    const here: plugins.games.Here = .{ .ids = &.{"steam.1"}, .engine = "unity" };
    const outcome = try keep(a, io, &c, place, here, false);
    try testing.expectEqual(0, outcome.problems.len);
    try testing.expectEqual(1, outcome.changes.len);
    try testing.expectEqualStrings("unity", outcome.changes[0].id);
    try testing.expectEqual(1, (try remove(a, io, place, "unity", &why)).len);
    try testing.expectEqual(null, try versionOf(a, io, place, "unity"));
    try testing.expectEqual(1, (try keep(a, io, &c, place, here, false)).changes.len);

    // Updated, with everything else, only when told to
    site.releases.clearRetainingCapacity();
    _ = try site.publish("Base", "1.0", false, "", "");
    _ = try site.publish("Tools", "1.1", false, "", "");
    _ = try site.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
    c = try site.catalogOf();
    try testing.expectEqual(0, (try keep(a, io, &c, place, here, false)).changes.len);
    try testing.expectEqual(1, (try keep(a, io, &c, place, here, true)).changes.len);
    try testing.expectEqualStrings("1.1", (try versionOf(a, io, place, "tools")).?);

    // Turned off, so it's updated even when the rest aren't
    site.releases.clearRetainingCapacity();
    _ = try site.publish("Base", "1.0", false, "", "");
    _ = try site.publish("Tools", "1.2", false, "", "");
    _ = try site.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
    site.disabled = try std.fmt.allocPrint(a, "{{\"sha256\":\"{s}\",\"why\":\"Broken by a patch\"}}", .{(try recordIn(a, io, try std.fs.path.join(a, &.{ place.plugins, "tools" }))).?.sha256});
    c = try site.catalogOf();
    try testing.expectEqual(1, (try keep(a, io, &c, place, here, false)).changes.len);
    try testing.expectEqualStrings("1.2", (try versionOf(a, io, place, "tools")).?);
    site.disabled = "";

    // Pulled, with nothing to replace it
    site.releases.clearRetainingCapacity();
    _ = try site.publish("Base", "1.0", false, "", "");
    _ = try site.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
    site.pulled = try std.fmt.allocPrint(a, "{{\"sha256\":\"{s}\",\"why\":\"Unsafe\"}}", .{(try recordIn(a, io, try std.fs.path.join(a, &.{ place.plugins, "tools" }))).?.sha256});
    c = try site.catalogOf();
    const gone = try keep(a, io, &c, place, here, false);
    try testing.expectEqual(1, gone.changes.len);
    try testing.expectEqual(null, gone.changes[0].version);
    try testing.expectEqual(null, try versionOf(a, io, place, "tools"));

    _ = try remove(a, io, place, "base", &why);
    try testing.expectEqual(null, try versionOf(a, io, place, "base"));
    try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "mine")).?);
}

test "a package is installed after what it needs, or nothing is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const api = try Api.init(a);
    const place: Place = .{ .api = &api, .plugins = try std.fs.path.join(a, &.{ top, "plugins" }), .downloads = try std.fs.path.join(a, &.{ top, "downloads" }), .builtins = &.{"wraith.shell"} };
    var site: Site = .{ .a = a, .api = &api, .io = io, .top = top };
    var why: Why = .{ .a = a };
    _ = try site.publish("Base", "1.0", false, "", "");
    _ = try site.publish("Mid", "1.0", false, ", depends: { { id: \"base\" } }", "");
    _ = try site.publish("Broken", "1.0", false, ", depends: { { id: \"gone\" } }", "");
    const c = try site.catalogOf();

    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "{ id: \"mid\" }, { id: \"broken\" }", "broken needs gone, but gone isn't in the catalog" },
        .{ "{ id: \"mid\", min: \"2.0\" }", "example.mine needs mid 2.0 or newer, and the catalog's newest is 1.0" },
        .{ "{ id: \"mid\" }, { id: \"wraith.shell\" }", null },
    };
    for (cases) |case| {
        const p = try packageWith(a, &api, case[0]);
        if (case[1]) |problem| {
            try testing.expectError(error.Failed, addPackage(a, io, &c, place, &p, &why));
            try testing.expectEqualStrings(problem, why.text);
            try testing.expectEqual(0, (try installed(a, &api, io, place.plugins)).len);
            continue;
        }
        const changes = try addPackage(a, io, &c, place, &p, &why);
        try testing.expectEqual(3, changes.len);
        for (changes, [_][]const u8{ "base", "mid", "example.mine" }) |x, id| try testing.expectEqualStrings(id, x.id);
        const again = try addPackage(a, io, &c, place, &p, &why);
        try testing.expectEqual(1, again.len);
        try testing.expectEqualStrings("1.0", again[0].was.?);
    }

    const needed = [_]W.Dependency{ .{ .id = .from("base") }, .{ .id = .from("gone") } };
    try testing.expectError(error.Failed, addNeeded(a, io, &c, place, "the project", &needed, &why));
    try testing.expectEqualStrings("the project needs gone, but gone isn't in the catalog", why.text);
    // A dev build of it counts
    var dev = place;
    dev.dev = &.{"gone"};
    try testing.expectEqual(0, (try addNeeded(a, io, &c, dev, "the project", &needed, &why)).len);
}

fn packageWith(a: Allocator, api: *const Api, depends: []const u8) !plugins.Package {
    const text = try std.fmt.allocPrint(a, "namespace Example.Mine;\nconst plugin: Wraith.Plugin = {{ title: \"Mine\", version: \"1.0\", depends: {{ {s} }} }};", .{depends});
    return .{ .definition = (try plugins.parse(a, api, text)).ok, .files = try a.dupe(files.File, &.{.{ .path = "plugin.skry", .data = text }}) };
}

test "taking one out takes out what depends on it, unless one of those can't be" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const api = try Api.init(a);
    const place: Place = .{ .api = &api, .plugins = try std.fs.path.join(a, &.{ top, "plugins" }), .downloads = try std.fs.path.join(a, &.{ top, "downloads" }) };
    var site: Site = .{ .a = a, .api = &api, .io = io, .top = top };
    var why: Why = .{ .a = a };

    _ = try site.publish("Base", "1.0", false, "", "");
    _ = try site.publish("Mid", "1.0", false, ", depends: { { id: \"base\" } }", "");
    _ = try site.publish("Top", "1.0", false, ", depends: { { id: \"mid\" }, { id: \"base\" } }", "");
    _ = try site.publish("Other", "1.0", false, "", "");
    const c = try site.catalogOf();
    try testing.expectEqual(3, (try add(a, io, &c, place, "top", null, false, &why)).len);
    try testing.expectEqual(1, (try add(a, io, &c, place, "other", null, false, &why)).len);

    const gone = try remove(a, io, place, "base", &why);
    try testing.expectEqual(3, gone.len);
    try testing.expectEqualStrings("base", gone[2].id);
    for (gone) |x| try testing.expectEqual(null, x.version);
    for ([_][]const u8{ "base", "mid", "top" }) |id| try testing.expectEqual(null, try versionOf(a, io, place, id));
    try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "other")).?);

    // One put there by hand needs it, so nothing goes
    _ = try add(a, io, &c, place, "mid", null, false, &why);
    try tmp.dir.createDirPath(io, "plugins/mine");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugins/mine/plugin.skry", .data = "namespace Mine;\nconst plugin: Wraith.Plugin = { title: \"Mine\", version: \"1.0\", depends: { { id: \"mid\" } } };" });
    try testing.expectError(error.Failed, remove(a, io, place, "base", &why));
    try testing.expect(std.mem.startsWith(u8, why.text, "mine needs base, and mine wasn't installed from the catalog"));
    try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "base")).?);
    try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "mid")).?);
}
