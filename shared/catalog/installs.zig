//! Plugins installed from the catalog. Each has a `.catalog.json` saying which release it is, so plugins put there by hand are left alone.

const std = @import("std");
const files = @import("lib_files");
const install = @import("shared_install");
const plugins = @import("shared_plugins");
const Api = @import("shared_units");
const W = @import("wraith").Wraith;
const catalog = @import("root.zig");
const essentials = @import("essentials.zig");
const Repository = @import("Repository.zig");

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

    /// The address of the repository it's from, the only one that updates it. Null for one installed from a file.
    repository: ?[]const u8 = Repository.site,

    pub fn isFrom(r: *const Record, address: []const u8) bool {
        return Repository.same(r.repository orelse return false, address);
    }
};

pub const Installed = struct {
    id: []const u8,
    version: []const u8,
    folder: []const u8,
    games: []const plugins.games.Set,
    depends: []const W.Dependency,
    library: bool,

    /// Null if it was put there by hand.
    record: ?Record,

    /// Its `plugin.skry` can't be read, like one another Wraith had, so its id is its folder's and little's known.
    unread: bool = false,
};

/// Where plugins go.
pub const Place = struct {
    /// What plugins are read with.
    api: *const Api,

    /// Where they're installed, `Roots.plugins`.
    plugins: []const u8,

    /// Where they're downloaded to first.
    downloads: []const u8,

    /// The ids of the built-in plugins, which are never installed.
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
        const record = try recordIn(a, io, f.folder);
        const d = switch (f.read) {
            .ok => |d| d,
            .bad => {
                const r = record orelse continue;
                try out.append(a, .{ .id = std.fs.path.basename(f.folder), .version = r.version, .folder = f.folder, .games = &.{}, .depends = &.{}, .library = false, .record = r, .unread = true });
                continue;
            },
        };
        try out.append(a, .{ .id = d.id, .version = d.version, .folder = f.folder, .games = d.games, .depends = d.depends, .library = d.plugin.library, .record = record });
    }
    return out.items;
}

/// What was recorded of the plugin in `folder` as it was installed, or null if it was put there by hand.
pub fn recordIn(a: Allocator, io: std.Io, folder: []const u8) error{OutOfMemory}!?Record {
    const path = try std.fs.path.join(a, &.{ folder, record_name });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return std.json.parseFromSliceLeaky(Record, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

pub fn find(all: []const Installed, id: []const u8) ?*const Installed {
    for (all) |*i| if (std.mem.eql(u8, i.id, id)) return i;
    return null;
}

fn isBuiltin(place: Place, id: []const u8) bool {
    for (place.builtins) |b| if (std.mem.eql(u8, b, id)) return true;
    return false;
}

/// Where a plugin's looked for.
const From = union(enum) {
    /// All of them, this one first.
    first: []const u8,

    only: []const u8,

    fn address(f: From) []const u8 {
        return switch (f) {
            inline else => |x| x,
        };
    }
};

/// Where plugin `id` comes from: where its installed copy did, or anywhere but `first` before the rest.
fn fromOf(have: []const Installed, id: []const u8, first: []const u8) From {
    if (find(have, id)) |h| if (h.record) |r| if (r.repository) |address| return .{ .only = address };
    return .{ .first = first };
}

/// Installs `id` from `c`, after what it depends on that's missing or too old, or nothing if any can't be had. A null `version` is the newest this Wraith loads. A null `repository` is where the installed copy is from, or the first with it.
pub fn add(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, id: []const u8, version: ?[]const u8, repository: ?[]const u8, essential: bool, why: *Why) Error![]Change {
    var changes: std.ArrayList(Change) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    if (isBuiltin(place, id)) return why.fail("{s} comes with Wraith, so it can't be installed", .{id});
    const from: From = if (repository) |r| .{ .only = r } else fromOf(try installed(a, place.api, io, place.plugins), id, Repository.site);
    const found = try release(a, c, id, version, null, from, why);
    try checkNeeds(a, io, c, place, id, try plugins.dependsOf(a, &found.release.manifest), found.address, why);
    try addIn(a, io, c, place, id, version, null, from, essential, &changes, &seen, why);
    return changes.items;
}

/// Installs `package`, in place of any with its id, after what it depends on from `c`, as `add` does.
pub fn addPackage(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, package: *const plugins.Package, why: *Why) Error![]Change {
    const d = &package.definition;
    if (isBuiltin(place, d.id)) return why.fail("{s} comes with Wraith, so it can't be installed", .{d.id});
    const depends = d.depends;
    try checkNeeds(a, io, c, place, d.id, depends, Repository.site, why);
    var changes: std.ArrayList(Change) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    try seen.append(a, d.id);
    try addNeeds(a, io, c, place, d.id, depends, Repository.site, &changes, &seen, why);
    const was = find(try installed(a, place.api, io, place.plugins), d.id);
    var text: []const u8 = "";
    package.install(a, io, place.plugins, &text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s}", .{text});
    try writeRecord(a, io, try std.fs.path.join(a, &.{ place.plugins, d.id }), .{ .version = d.version, .sha256 = &package.sha256, .repository = try havingFile(a, c, d.id, &package.sha256) }, why);
    try changes.append(a, .{ .id = d.id, .version = d.version, .was = if (was) |w| w.version else null });
    return changes.items;
}

/// The repository with the file of plugin `id` that has `sha256`, or null if none does.
pub fn havingFile(a: Allocator, c: *const catalog.Catalog, id: []const u8, sha256: []const u8) error{OutOfMemory}!?[]const u8 {
    for (try c.stocks(a, Repository.site)) |s| {
        const p = Index.find(s.plugins, id) orelse continue;
        for (p.releases.slice()) |*r| if (std.ascii.eqlIgnoreCase(r.sha256.slice(), sha256)) return s.address;
    }
    return null;
}

fn writeRecord(a: Allocator, io: std.Io, folder: []const u8, record: Record, why: *Why) Error!void {
    const path = try std.fs.path.join(a, &.{ folder, record_name });
    files.writeOne(io, path, try std.json.Stringify.valueAlloc(a, record, .{})) catch |err| return why.fail("can't write {s}: {t}", .{ path, err });
}

/// Installs those of `depends`, which are `by`'s, that aren't here or are too old, as `add` does.
pub fn addNeeded(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, by: []const u8, depends: []const W.Dependency, why: *Why) Error![]Change {
    try checkNeeds(a, io, c, place, by, depends, Repository.site, why);
    var changes: std.ArrayList(Change) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    try addNeeds(a, io, c, place, by, depends, Repository.site, &changes, &seen, why);
    return changes.items;
}

/// Fails if anything `id`, from the repository at `first`, needs, directly or not, isn't here and can't be had from `c`.
fn checkNeeds(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, id: []const u8, depends: []const W.Dependency, first: []const u8, why: *Why) Error!void {
    var seen: std.ArrayList([]const u8) = .empty;
    try seen.append(a, id);
    try checkIn(a, c, place, try installed(a, place.api, io, place.plugins), id, depends, first, &seen, why);
}

fn checkIn(a: Allocator, c: *const catalog.Catalog, place: Place, have: []const Installed, id: []const u8, depends: []const W.Dependency, first: []const u8, seen: *std.ArrayList([]const u8), why: *Why) Error!void {
    for (depends) |dep| {
        const dep_id = dep.id.slice();
        if (!try isNeeded(place, have, id, dep, why)) continue;
        const found = release(a, c, dep_id, null, dep.min.optional(), fromOf(have, dep_id, first), why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s} needs {s}, but {s}", .{ id, dep_id, why.text });
        const newest = found.release.manifest.plugin.version.slice();
        if (dep.min.optional()) |min| if (plugins.older(newest, min)) return why.fail("{s} needs {s} {s} or newer, and the newest in {s} is {s}", .{ id, dep_id, min, found.address, newest });
        for (seen.items) |s| {
            if (std.mem.eql(u8, s, dep_id)) break;
        } else {
            try seen.append(a, dep_id);
            try checkIn(a, c, place, have, dep_id, try plugins.dependsOf(a, &found.release.manifest), found.address, seen, why);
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
    const record = h.record orelse return why.fail("{s} needs {s} {s} or newer, and the one put there by hand is {s}", .{ id, dep_id, min, h.version });
    if (record.repository == null) return why.fail("{s} needs {s} {s} or newer, and the one installed from a file is {s}", .{ id, dep_id, min, h.version });
    return true;
}

fn addIn(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, id: []const u8, version: ?[]const u8, min: ?[]const u8, from: From, essential: bool, changes: *std.ArrayList(Change), seen: *std.ArrayList([]const u8), why: *Why) Error!void {
    for (seen.items) |s| if (std.mem.eql(u8, s, id)) return;
    try seen.append(a, id);
    const found = try release(a, c, id, version, min, from, why);
    try addNeeds(a, io, c, place, id, try plugins.dependsOf(a, &found.release.manifest), found.address, changes, seen, why);
    try put(a, io, place, found, essential, changes, why);
}

fn addNeeds(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, id: []const u8, depends: []const W.Dependency, first: []const u8, changes: *std.ArrayList(Change), seen: *std.ArrayList([]const u8), why: *Why) Error!void {
    for (depends) |dep| {
        const have = try installed(a, place.api, io, place.plugins);
        const dep_id = dep.id.slice();
        if (try isNeeded(place, have, id, dep, why)) try addIn(a, io, c, place, dep_id, null, dep.min.optional(), fromOf(have, dep_id, first), false, changes, seen, why);
    }
}

const Found = struct {
    release: *const W.IndexedRelease,

    /// The repository with it.
    address: []const u8,
};

/// `id`'s release at `version`, or its newest this Wraith loads, saying why if there's none. One older than `min` is only given if there's nothing newer.
fn release(a: Allocator, c: *const catalog.Catalog, id: []const u8, version: ?[]const u8, min: ?[]const u8, from: From, why: *Why) Error!Found {
    var old: ?Found = null;
    var failed: ?[]const u8 = null;
    for (try c.stocks(a, from.address())) |s| {
        if (from == .only and !Repository.same(s.address, from.only)) continue;
        const p = Index.find(s.plugins, id) orelse continue;
        const r = Index.pick(p, version) orelse {
            if (failed == null) failed = if (version) |v| try std.fmt.allocPrint(a, "{s} has no version {s} in {s}", .{ id, v, s.address }) else try std.fmt.allocPrint(a, "{s} has no version for this Wraith", .{id});
            continue;
        };
        const v = r.manifest.plugin.version.slice();
        if (r.manifest.apiLevel != W.api_level) {
            if (failed == null) failed = try std.fmt.allocPrint(a, "{s} {s} is for another Wraith, of API level {d}, not {d}", .{ id, v, r.manifest.apiLevel, W.api_level });
            continue;
        }
        const found: Found = .{ .release = r, .address = s.address };
        if (min == null or !plugins.older(v, min.?)) return found;
        if (old == null) old = found;
    }
    if (old) |found| return found;
    if (failed) |text| return why.fail("{s}", .{text});
    if (from == .only and c.stockOf(from.only) == null) return why.fail("{s} is from {s}, which isn't one of your repositories", .{ id, from.only });
    if (c.others.len == 0) return why.fail("{s} isn't in the catalog", .{id});
    return if (from == .only) why.fail("{s} isn't in {s}", .{ id, from.only }) else why.fail("{s} isn't in any of your repositories", .{id});
}

/// `url` saying the daemon asked for it, so the site counts it apart.
fn fromDaemon(a: Allocator, url: []const u8) error{OutOfMemory}![]const u8 {
    if (!std.mem.startsWith(u8, url, "https://")) return url;
    const join: u8 = if (std.mem.findScalar(u8, url, '?') == null) '?' else '&';
    return std.fmt.allocPrint(a, "{s}{c}source=daemon", .{ url, join });
}

/// Where to get `r`, a release of the repository at `address`.
fn fileOf(a: Allocator, address: []const u8, r: *const W.IndexedRelease, why: *Why) Error![]const u8 {
    const file = r.file.slice();
    if (std.mem.eql(u8, address, Repository.site)) return fromDaemon(a, file);
    if (!Repository.isSafe(file)) return why.fail("{s} says {s} is at {s}, which isn't in it or on the web", .{ address, r.manifest.id.slice(), file });
    return if (std.mem.startsWith(u8, file, "https://")) file else Repository.fileIn(a, address, file);
}

/// Downloads `r`, checks it and installs it, unless it's installed already.
fn put(a: Allocator, io: std.Io, place: Place, found: Found, essential: bool, changes: *std.ArrayList(Change), why: *Why) Error!void {
    const r = found.release;
    const id = r.manifest.id.slice();
    const version = r.manifest.plugin.version.slice();
    const was = find(try installed(a, place.api, io, place.plugins), id);
    const keep_essential = essential or (if (was) |w| if (w.record) |x| x.essential else false else false);
    const record: Record = .{ .version = version, .sha256 = r.sha256.slice(), .essential = keep_essential, .repository = found.address };
    if (was) |w| if (w.record) |x| if (std.mem.eql(u8, x.version, version) and std.ascii.eqlIgnoreCase(x.sha256, r.sha256.slice())) {
        if (x.essential == keep_essential and x.isFrom(found.address)) return;
        return writeRecord(a, io, w.folder, record, why);
    };

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, place.downloads) catch |err| return why.fail("can't make {s}: {t}", .{ place.downloads, err });
    const to = try std.fs.path.join(a, &.{ place.downloads, try std.fmt.allocPrint(a, "{s}-{s}.wrp", .{ id, version }) });
    defer cwd.deleteFile(io, to) catch {};
    place.report.getting(place.report.ctx, id, r.manifest.plugin.title.slice(), was == null);
    try install.fetch.download(a, io, try fileOf(a, found.address, r, why), r.size, r.sha256.slice(), to, .{ .ctx = place.report.ctx, .func = place.report.progress }, why);
    var text: []const u8 = "";
    const package = plugins.Package.read(a, place.api, io, to, &text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s}", .{text});
    if (!std.mem.eql(u8, package.definition.id, id) or !std.mem.eql(u8, package.definition.version, version)) return why.fail("{s}'s package is {s} {s}, not {s}", .{ r.file.slice(), package.definition.id, package.definition.version, version });

    package.install(a, io, place.plugins, &text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s}", .{text});
    try writeRecord(a, io, try std.fs.path.join(a, &.{ place.plugins, id }), record, why);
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

/// Whether `have`, of `all`, loads in the game at `here`. A library only does if one that isn't in `off` depends on it.
pub fn loadsIn(a: Allocator, all: []const Installed, have: *const Installed, here: plugins.games.Here, off: []const []const u8) error{OutOfMemory}!bool {
    if (!plugins.games.fits(have.games, here)) return false;
    if (!have.library) return true;
    for (try needing(a, all, have.id)) |x| {
        if (x.library or !plugins.games.fits(x.games, here)) continue;
        for (off) |id| {
            if (std.mem.eql(u8, id, x.id)) break;
        } else return true;
    }
    return false;
}

/// Takes out `id` and every plugin that depends on it, unless one was put there by hand. An essential's installed again when a game it's for is played.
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
    _ = have.record orelse return why.fail("{s} was put there by hand. Delete {s} to take it out", .{ have.id, have.folder });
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

/// Takes out the essentials the site no longer has for this Wraith, which nobody picked, but for those another plugin needs.
fn takeOutGone(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, changes: *std.ArrayList(Change), problems: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    if (c.missing != null) return;
    const all = try installed(a, place.api, io, place.plugins);
    for (all) |*have| {
        const record = have.record orelse continue;
        if (!record.essential or !record.isFrom(Repository.site)) continue;
        if (Index.find(&c.plugins, have.id)) |p| if (Index.pick(p, null) != null) continue;
        if ((try needing(a, all, have.id)).len > 0) continue;
        var why: Why = .{ .a = a };
        takeOut(a, io, have, &why) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try problems.append(a, why.text);
            continue;
        };
        try changes.append(a, .{ .id = have.id, .version = null, .was = have.version });
    }
}

/// What `prepare` did, and what it couldn't.
pub const Prepared = struct {
    changes: []const Change,
    problems: []const []const u8,
};

/// Before a game is played: installs or updates its essentials, takes out those the site no longer has, replaces or takes out releases the catalog pulled or disabled, and if `all`, updates its other plugins. What can't be done is skipped, so it never stops the game.
pub fn prepare(a: Allocator, io: std.Io, c: *const catalog.Catalog, place: Place, here: plugins.games.Here, all: bool) error{OutOfMemory}!Prepared {
    var changes: std.ArrayList(Change) = .empty;
    var problems: std.ArrayList([]const u8) = .empty;
    var why: Why = .{ .a = a };
    for (try essentials.forGame(a, &c.plugins, here)) |r| {
        const id = r.manifest.id.slice();
        if (isBuiltin(place, id)) continue;
        // One from elsewhere was picked over it
        if (find(try installed(a, place.api, io, place.plugins), id)) |have| if (have.record == null or !have.record.?.isFrom(Repository.site)) continue;
        const done = add(a, io, c, place, id, null, Repository.site, true, &why) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try problems.append(a, why.text);
            continue;
        };
        try changes.appendSlice(a, done);
    }
    const all_installed = try installed(a, place.api, io, place.plugins);
    for (all_installed) |*have| {
        const record = have.record orelse continue;
        const stock = c.stockOf(record.repository orelse continue) orelse continue;
        const pulled = Index.pulled(stock, record.sha256) != null;
        if (!pulled) {
            if (!(all or Index.disabled(stock, record.sha256) != null) or !try loadsIn(a, all_installed, have, here, &.{})) continue;
            const newest = Index.pick(Index.find(stock, have.id) orelse continue, null) orelse continue;
            if (!plugins.older(have.version, newest.manifest.plugin.version.slice())) continue;
        }
        const done = add(a, io, c, place, have.id, null, null, record.essential, &why) catch |err| {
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
    try takeOutGone(a, io, c, place, &changes, &problems);
    return .{ .changes = changes.items, .problems = problems.items };
}

const tests = struct {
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

        /// Whether its files are said by name, as beside the index.
        is_beside: bool = false,

        /// Packs a plugin called `name` and lists it, with `more` of its `Wraith.Plugin` and its `targets`.
        fn publish(s: *Site, name: []const u8, version: []const u8, essential: bool, more: []const u8, targets: []const u8) ![]const u8 {
            const a = s.a;
            var why: []const u8 = "";
            const all = [_]files.File{
                .{ .path = "plugin.skry", .data = try std.fmt.allocPrint(a, "namespace Example.{s};\nuse Wraith;\n{s}\nconst plugin: Plugin = {{ title: \"{s}\", version: \"{s}\"{s} }};", .{ name, targets, name, version, more }) },
            };
            const bytes = try plugins.Package.pack(a, s.api, &all, &.{}, &why);
            const id = try std.fmt.allocPrint(a, "example.{s}", .{try std.ascii.allocLowerString(a, name)});
            const path = try std.fs.path.join(a, &.{ s.top, try std.fmt.allocPrint(a, "{s}-{s}.wrp", .{ id, version }) });
            try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = bytes });
            var sha: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &sha, .{});
            const hex = std.fmt.bytesToHex(sha, .lower);
            if (s.releases.items.len > 0) try s.releases.append(a, ',');
            try s.releases.print(a, "{{\"id\":\"{s}\",\"essential\":{},\"releases\":[{{\"manifest\":{s},\"file\":{f},\"size\":{d},\"sha256\":\"{s}\",\"date\":\"2026-12-18T00:00:00Z\"}}]}}", .{ id, essential, try plugins.Package.describe(a, s.api, &all, null, &why), std.json.fmt(if (s.is_beside) std.fs.path.basename(path) else path, .{}), bytes.len, &hex });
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
        _ = try site.publish("Tools", "1.0", false, ", depends: { { id: \"example.base\", min: \"1.0\" }, { id: \"wraith.shell\" } }", "");
        _ = try site.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
        var c = try site.catalogOf();

        const added = try add(a, io, &c, place, "example.tools", null, null, false, &why);
        try testing.expectEqual(2, added.len);
        try testing.expectEqualStrings("example.base", added[0].id);
        try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "example.tools")).?);
        try testing.expectEqual(0, (try add(a, io, &c, place, "example.tools", null, null, false, &why)).len);
        try testing.expectError(error.Failed, add(a, io, &c, place, "missing", null, null, false, &why));
        try testing.expectEqualStrings("missing isn't in the catalog", why.text);

        // One put there by hand stays
        try tmp.dir.createDirPath(io, "plugins/mine");
        try tmp.dir.writeFile(io, .{ .sub_path = "plugins/mine/plugin.skry", .data = "namespace Example.Mine;\nconst plugin: Wraith.Plugin = { title: \"Mine\", version: \"1.0\" };" });
        try testing.expectError(error.Failed, remove(a, io, place, "example.mine", &why));

        // A Unity game gets its essential, and again once it's uninstalled
        const here: plugins.games.Here = .{ .ids = &.{"steam.1"}, .engine = "unity" };
        const outcome = try prepare(a, io, &c, place, here, false);
        try testing.expectEqual(0, outcome.problems.len);
        try testing.expectEqual(1, outcome.changes.len);
        try testing.expectEqualStrings("example.unity", outcome.changes[0].id);
        try testing.expectEqual(1, (try remove(a, io, place, "example.unity", &why)).len);
        try testing.expectEqual(null, try versionOf(a, io, place, "example.unity"));
        try testing.expectEqual(1, (try prepare(a, io, &c, place, here, false)).changes.len);

        // Updated, with everything else, only when told to
        site.releases.clearRetainingCapacity();
        _ = try site.publish("Base", "1.0", false, "", "");
        _ = try site.publish("Tools", "1.1", false, "", "");
        _ = try site.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
        c = try site.catalogOf();
        try testing.expectEqual(0, (try prepare(a, io, &c, place, here, false)).changes.len);
        try testing.expectEqual(1, (try prepare(a, io, &c, place, here, true)).changes.len);
        try testing.expectEqualStrings("1.1", (try versionOf(a, io, place, "example.tools")).?);

        // Turned off, so it's updated even when the rest aren't
        site.releases.clearRetainingCapacity();
        _ = try site.publish("Base", "1.0", false, "", "");
        _ = try site.publish("Tools", "1.2", false, "", "");
        _ = try site.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
        site.disabled = try std.fmt.allocPrint(a, "{{\"sha256\":\"{s}\",\"why\":\"Broken by a patch\"}}", .{(try recordIn(a, io, try std.fs.path.join(a, &.{ place.plugins, "example.tools" }))).?.sha256});
        c = try site.catalogOf();
        try testing.expectEqual(1, (try prepare(a, io, &c, place, here, false)).changes.len);
        try testing.expectEqualStrings("1.2", (try versionOf(a, io, place, "example.tools")).?);
        site.disabled = "";

        // Pulled, with nothing to replace it
        site.releases.clearRetainingCapacity();
        _ = try site.publish("Base", "1.0", false, "", "");
        _ = try site.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
        site.pulled = try std.fmt.allocPrint(a, "{{\"sha256\":\"{s}\",\"why\":\"Unsafe\"}}", .{(try recordIn(a, io, try std.fs.path.join(a, &.{ place.plugins, "example.tools" }))).?.sha256});
        c = try site.catalogOf();
        const gone = try prepare(a, io, &c, place, here, false);
        try testing.expectEqual(1, gone.changes.len);
        try testing.expectEqual(null, gone.changes[0].version);
        try testing.expectEqual(null, try versionOf(a, io, place, "example.tools"));

        _ = try remove(a, io, place, "example.base", &why);
        try testing.expectEqual(null, try versionOf(a, io, place, "example.base"));
        try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "example.mine")).?);
    }

    test "an essential the site no longer has is taken out, read or not, and one that was picked stays" {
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
        const here: plugins.games.Here = .{ .engine = "unity" };

        for ([_][]const u8{ "Unity", "Needed", "Stays" }) |name| _ = try site.publish(name, "1.0", true, "", "targets Games { [Engine(unity)] Made }");
        _ = try site.publish("Picked", "1.0", false, ", depends: { { id: \"example.needed\" } }", "");
        var c = try site.catalogOf();
        try testing.expectEqual(3, (try prepare(a, io, &c, place, here, false)).changes.len);
        _ = try add(a, io, &c, place, "example.picked", null, null, false, &why);
        // As one's left by a Wraith whose ids were other
        try tmp.dir.createDirPath(io, "plugins/unity");
        try tmp.dir.writeFile(io, .{ .sub_path = "plugins/unity/plugin.skry", .data = "namespace UnityPlugin;\nconst plugin: Wraith.Plugin = { title: \"Unity\", id: \"unity\", version: \"0.5\" };" });
        try writeRecord(a, io, try std.fs.path.join(a, &.{ place.plugins, "unity" }), .{ .version = "0.5", .sha256 = "", .essential = true }, &why);
        try testing.expectEqualStrings("0.5", (try versionOf(a, io, place, "unity")).?);

        // Without the site's list nothing goes
        const none: catalog.Catalog = blk: {
            var x: catalog.Catalog = .none;
            x.missing = "offline";
            break :blk x;
        };
        try testing.expectEqual(0, (try prepare(a, io, &none, place, here, true)).changes.len);

        site.releases.clearRetainingCapacity();
        _ = try site.publish("Stays", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
        c = try site.catalogOf();
        const gone = try prepare(a, io, &c, place, here, false);
        try testing.expectEqual(0, gone.problems.len);
        try testing.expectEqual(2, gone.changes.len);
        for ([_][]const u8{ "unity", "example.unity" }) |id| try testing.expectEqual(null, try versionOf(a, io, place, id));
        for ([_][]const u8{ "example.stays", "example.picked", "example.needed" }) |id| try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, id)).?);
    }

    test "what a plugin needs in some game is installed with it, and taking that out takes it out" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const top = try tmp.dir.realPathFileAlloc(io, ".", a);
        const api = try Api.init(a);
        const place: Place = .{ .api = &api, .plugins = try std.fs.path.join(a, &.{ top, "plugins" }), .downloads = try std.fs.path.join(a, &.{ top, "downloads" }), .builtins = &.{} };
        var site: Site = .{ .a = a, .api = &api, .io = io, .top = top };
        var why: Why = .{ .a = a };
        _ = try site.publish("One", "1.0", false, "", "");
        _ = try site.publish("Two", "1.0", false, "", "");
        _ = try site.publish("Top", "1.0", false, "", "targets Games { [Depends(\"example.one\")] First, [Depends(\"example.two@1.0\")] Second }");
        var c = try site.catalogOf();
        try testing.expectEqual(3, (try add(a, io, &c, place, "example.top", null, null, false, &why)).len);
        try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "example.two")).?);
        try testing.expectEqual(2, (try remove(a, io, place, "example.two", &why)).len);
        try testing.expectEqual(null, try versionOf(a, io, place, "example.top"));
    }

    test "a library's only updated for a game with a plugin that needs it" {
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
        const depends = ", depends: { { id: \"example.tiles\" } }";
        const games = "targets Games { [GameId(\"steam.1\")] Made }";
        _ = try site.publish("Tiles", "1.0", false, ", library: true", "");
        _ = try site.publish("Maker", "1.0", false, depends, games);
        var c = try site.catalogOf();
        try testing.expectEqual(2, (try add(a, io, &c, place, "example.maker", null, null, false, &why)).len);

        site.releases.clearRetainingCapacity();
        _ = try site.publish("Tiles", "1.1", false, ", library: true", "");
        _ = try site.publish("Maker", "1.0", false, depends, games);
        c = try site.catalogOf();
        try testing.expectEqual(0, (try prepare(a, io, &c, place, .{ .ids = &.{"steam.2"} }, true)).changes.len);
        const all = try installed(a, &api, io, place.plugins);
        const here: plugins.games.Here = .{ .ids = &.{"steam.1"} };
        try testing.expect(try loadsIn(a, all, find(all, "example.tiles").?, here, &.{}));
        try testing.expect(!try loadsIn(a, all, find(all, "example.tiles").?, here, &.{"example.maker"}));
        try testing.expectEqual(1, (try prepare(a, io, &c, place, here, true)).changes.len);
        try testing.expectEqualStrings("1.1", (try versionOf(a, io, place, "example.tiles")).?);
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
        _ = try site.publish("Mid", "1.0", false, ", depends: { { id: \"example.base\" } }", "");
        _ = try site.publish("Broken", "1.0", false, ", depends: { { id: \"example.gone\" } }", "");
        const c = try site.catalogOf();

        const cases = [_]struct { []const u8, ?[]const u8 }{
            .{ "{ id: \"example.mid\" }, { id: \"example.broken\" }", "example.broken needs example.gone, but example.gone isn't in the catalog" },
            .{ "{ id: \"example.mid\", min: \"2.0\" }", "example.mine needs example.mid 2.0 or newer, and the newest in wraith.io is 1.0" },
            .{ "{ id: \"example.mid\" }, { id: \"wraith.shell\" }", null },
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
            for (changes, [_][]const u8{ "example.base", "example.mid", "example.mine" }) |x, id| try testing.expectEqualStrings(id, x.id);
            const again = try addPackage(a, io, &c, place, &p, &why);
            try testing.expectEqual(1, again.len);
            try testing.expectEqualStrings("1.0", again[0].was.?);
        }

        // It's from a file, so it's taken out as others are
        try testing.expectEqual(null, (try recordIn(a, io, try std.fs.path.join(a, &.{ place.plugins, "example.mine" }))).?.repository);
        try testing.expectEqual(1, (try remove(a, io, place, "example.mine", &why)).len);

        const needed = [_]W.Dependency{ .{ .id = .from("example.base") }, .{ .id = .from("example.gone") } };
        try testing.expectError(error.Failed, addNeeded(a, io, &c, place, "the project", &needed, &why));
        try testing.expectEqualStrings("the project needs example.gone, but example.gone isn't in the catalog", why.text);
        // A dev build of it counts
        var dev = place;
        dev.dev = &.{"example.gone"};
        try testing.expectEqual(0, (try addNeeded(a, io, &c, dev, "the project", &needed, &why)).len);
    }

    fn packageWith(a: Allocator, api: *const Api, depends: []const u8) !plugins.Package {
        const text = try std.fmt.allocPrint(a, "namespace Example.Mine;\nconst plugin: Wraith.Plugin = {{ title: \"Mine\", version: \"1.0\", depends: {{ {s} }} }};", .{depends});
        return .{ .definition = (try plugins.parse(a, a, api, text)).ok, .files = try a.dupe(files.File, &.{.{ .path = "plugin.skry", .data = text }}) };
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
        _ = try site.publish("Mid", "1.0", false, ", depends: { { id: \"example.base\" } }", "");
        _ = try site.publish("Top", "1.0", false, ", depends: { { id: \"example.mid\" }, { id: \"example.base\" } }", "");
        _ = try site.publish("Other", "1.0", false, "", "");
        const c = try site.catalogOf();
        try testing.expectEqual(3, (try add(a, io, &c, place, "example.top", null, null, false, &why)).len);
        try testing.expectEqual(1, (try add(a, io, &c, place, "example.other", null, null, false, &why)).len);

        const gone = try remove(a, io, place, "example.base", &why);
        try testing.expectEqual(3, gone.len);
        try testing.expectEqualStrings("example.base", gone[2].id);
        for (gone) |x| try testing.expectEqual(null, x.version);
        for ([_][]const u8{ "example.base", "example.mid", "example.top" }) |id| try testing.expectEqual(null, try versionOf(a, io, place, id));
        try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "example.other")).?);

        // One put there by hand needs it, so nothing goes
        _ = try add(a, io, &c, place, "example.mid", null, null, false, &why);
        try tmp.dir.createDirPath(io, "plugins/mine");
        try tmp.dir.writeFile(io, .{ .sub_path = "plugins/mine/plugin.skry", .data = "namespace Example.Mine;\nconst plugin: Wraith.Plugin = { title: \"Mine\", version: \"1.0\", depends: { { id: \"example.mid\" } } };" });
        try testing.expectError(error.Failed, remove(a, io, place, "example.base", &why));
        try testing.expect(std.mem.startsWith(u8, why.text, "example.mine needs example.base, and example.mine was put there by hand"));
        try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "example.base")).?);
        try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "example.mid")).?);
    }

    test "one from another repository only updates from there, and its essentials don't count" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const top = try tmp.dir.realPathFileAlloc(io, ".", a);
        const api = try Api.init(a);
        const place: Place = .{ .api = &api, .plugins = try std.fs.path.join(a, &.{ top, "plugins" }), .downloads = try std.fs.path.join(a, &.{ top, "downloads" }) };
        var why: Why = .{ .a = a };
        try tmp.dir.createDirPath(io, "site");
        try tmp.dir.createDirPath(io, "mine");
        const mine_at = try std.fs.path.join(a, &.{ top, "mine" });
        var site: Site = .{ .a = a, .api = &api, .io = io, .top = try std.fs.path.join(a, &.{ top, "site" }) };
        var mine: Site = .{ .a = a, .api = &api, .io = io, .top = mine_at, .is_beside = true };
        _ = try site.publish("Base", "1.0", false, "", "");
        _ = try site.publish("Both", "2.0", false, "", "");
        _ = try mine.publish("Base", "3.0", false, "", "");
        _ = try mine.publish("Both", "1.0", false, "", "");
        _ = try mine.publish("Tools", "1.0", false, ", depends: { { id: \"example.base\" } }", "");
        _ = try mine.publish("Unity", "1.0", true, "", "targets Games { [Engine(unity)] Made }");
        var c = try site.catalogOf();
        const repository = [_]Repository{.{ .added = .{ .address = mine_at }, .plugins = (try mine.catalogOf()).plugins }};
        c.others = &repository;

        // The site's first, unless one's picked
        _ = try add(a, io, &c, place, "example.both", null, null, false, &why);
        try testing.expectEqualStrings("2.0", (try versionOf(a, io, place, "example.both")).?);
        _ = try add(a, io, &c, place, "example.both", null, mine_at, false, &why);
        try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "example.both")).?);
        try testing.expectEqualStrings(mine_at, (try recordIn(a, io, try std.fs.path.join(a, &.{ place.plugins, "example.both" }))).?.repository.?);
        // What it needs is from the same repository
        _ = try add(a, io, &c, place, "example.tools", null, null, false, &why);
        try testing.expectEqualStrings("3.0", (try versionOf(a, io, place, "example.base")).?);

        const here: plugins.games.Here = .{ .ids = &.{"steam.1"}, .engine = "unity" };
        try testing.expectEqual(0, (try prepare(a, io, &c, place, here, true)).changes.len);

        // Installed from the site, so another's newer one isn't taken for it
        _ = try remove(a, io, place, "example.base", &why);
        _ = try add(a, io, &c, place, "example.base", null, Repository.site, false, &why);
        try testing.expectEqual(0, (try prepare(a, io, &c, place, here, true)).changes.len);
        try testing.expectEqualStrings("1.0", (try versionOf(a, io, place, "example.base")).?);
        const newer = [_]W.Dependency{.{ .id = .from("example.base"), .min = .from("2.0") }};
        try testing.expectError(error.Failed, addNeeded(a, io, &c, place, "the project", &newer, &why));
        try testing.expectEqualStrings("the project needs example.base 2.0 or newer, and the newest in wraith.io is 1.0", why.text);

        // Its repository's gone, so it stays as it is
        c.others = &.{};
        try testing.expectEqual(0, (try prepare(a, io, &c, place, here, true)).changes.len);
        try testing.expectError(error.Failed, add(a, io, &c, place, "example.both", null, null, false, &why));
        try testing.expectError(error.Failed, add(a, io, &c, place, "example.tools", null, mine_at, false, &why));
        try testing.expect(std.mem.endsWith(u8, why.text, "which isn't one of your repositories"));
    }
};

test {
    _ = tests;
}
