//! The site's catalog: what it has, installing, and updating a game's plugins.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const catalog = @import("shared_catalog");
const plugins = @import("shared_plugins");
const rules = @import("shared_games").detect.rules;
const installing = @import("shared_install");
const C = @import("shared_commands").Commands;
const Daemon = @import("Daemon.zig");
const Names = @import("Names.zig");

const W = wraith.Wraith;
const skry = wraith.skry;
const installs = catalog.installs;
const Why = installing.Why;
const Here = plugins.games.Here;

const log = std.log.scoped(.daemon);

const Error = C.BootError.Error;

/// A catalog with nothing in it.
const none: catalog.Catalog = .{ .plugins = .{ .plugins = .empty, .disabled = .empty, .pulled = .empty }, .games = "" };

/// The site's, or the copy saved last if it can't be had.
fn get(d: *Daemon, a: std.mem.Allocator, why: *Why) Why.Error!catalog.Catalog {
    const c = try catalog.get(a, &d.unit, d.io(), d.options.catalog, d.options.roots.catalog(a) catch |err| return why.fail("can't find where the catalog's saved: {t}", .{err}), why);
    if (c.offline) |reason| log.info("using the catalog saved last, as {s}", .{reason});
    return c;
}

/// Each install's engine, as a plugin's tag says, over the one detected, by the site's name for it.
pub fn stateEngines(d: *Daemon, a: std.mem.Allocator, list: []W.Install) error{OutOfMemory}!void {
    const saved = try getSaved(d, a);
    const tags = try engineTags(d, a, if (saved) |*c| &c.plugins else null);
    if (tags.len > 0) try applyTags(a, tags, list);
    const names: Names = try .of(a, if (saved) |*c| c else return);
    for (list) |*install| {
        var engine = install.engine.get() orelse continue;
        engine.label = .from(names.engine(engine.id.slice()) orelse continue);
        install.engine = .from(engine);
    }
}

fn applyTags(a: std.mem.Allocator, tags: []const plugins.games.Tag, list: []W.Install) error{OutOfMemory}!void {
    for (list) |*install| {
        var ids: std.ArrayList([]const u8) = .empty;
        for ([_]?[]const u8{ install.id.slice(), install.game.optional() }) |id| try ids.append(a, id orelse continue);
        const exe = if (install.launch.gameExe.optional()) |x| std.fs.path.basename(x) else "";
        const said = plugins.games.statedEngine(tags, .{ .exe = exe, .ids = ids.items }) orelse continue;
        // What detection found of the same engine says more
        if (install.engine.get()) |found| if (std.ascii.eqlIgnoreCase(found.id.slice(), said)) continue;
        install.engine = .from(W.EngineInfo{ .id = .from(said), .label = .from(rules.labelOfId(said)), .variant = .from(null), .version = .from(null), .file = .from(null) });
    }
}

/// Every plugin's tags that name an engine, Wraith's built-ins too.
fn engineTags(d: *Daemon, a: std.mem.Allocator, saved: ?*const W.PluginIndex) error{OutOfMemory}![]const plugins.games.Tag {
    var out: std.ArrayList(plugins.games.Tag) = .empty;
    if (saved) |index| for (index.plugins.slice()) |*p| {
        const r = plugins.Index.pick(p, null) orelse continue;
        for (r.manifest.games.slice()) |*g| if (g.engine.optional() != null) try out.append(a, try catalog.essentials.tagOf(a, g));
    };
    var found: std.ArrayList(plugins.Found) = .empty;
    if (placeOf(d, a)) |place| try plugins.scan(a, &d.unit, d.io(), place.plugins, false, &found) else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    try plugins.scan(a, &d.unit, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &found);
    for (found.items) |f| switch (f.read) {
        .ok => |def| for (def.games) |set| for (set.tags) |t| if (t.engine != null) try out.append(a, t),
        .bad => {},
    };
    return out.items;
}

/// The saved catalog, or null if none is. Never asks the site.
fn getSaved(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}!?catalog.Catalog {
    var why: Why = .{ .a = a };
    const folder = d.options.roots.catalog(a) catch return null;
    return catalog.getSaved(a, &d.unit, d.io(), d.options.catalog, folder, &why) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

/// The saved catalog's plugins, to tell what it disabled, or null if none is saved.
pub fn savedIndex(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}!?W.PluginIndex {
    return if (try getSaved(d, a)) |c| c.plugins else null;
}

pub fn namesLater(d: *Daemon, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    rt.resolve(resolver, namesOf(d, arena.allocator(), rt.holding(&resolver)) catch return resolver.fail(.internal));
}

fn namesOf(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator) error{OutOfMemory}!C.Names {
    const names: Names = try .of(a, &(try getSaved(d, a) orelse none));
    return names.answer(out_a);
}

/// Why `index` disabled the copy installed in `folder`, if it did. Only one the catalog installed can be.
pub fn disabledWhy(d: *Daemon, a: std.mem.Allocator, index: ?*const W.PluginIndex, folder: []const u8) error{OutOfMemory}!?[]const u8 {
    const in = index orelse return null;
    const record = try installs.recordIn(a, d.io(), folder) orelse return null;
    return if (plugins.Index.disabled(in, record.sha256)) |t| t.why.slice() else null;
}

/// Where plugins go, and Wraith's own, which are left alone.
fn placeOf(d: *Daemon, a: std.mem.Allocator) error{ OutOfMemory, Unexpected }!installs.Place {
    var found: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(a, &d.unit, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &found);
    var builtins: std.ArrayList([]const u8) = .empty;
    for (found.items) |f| if (f.read == .ok) try builtins.append(a, f.read.ok.id);
    var dev: std.ArrayList([]const u8) = .empty;
    for (try d.devBuilds(a, try d.settings.devFolders(a))) |b| if (b.twin == null) try dev.append(a, b.id orelse continue);
    return .{
        .api = &d.unit,
        .plugins = try d.options.roots.plugins(a),
        .downloads = try std.fs.path.join(a, &.{ try d.options.roots.catalog(a), "downloads" }),
        .builtins = builtins.items,
        .dev = dev.items,
        .report = d.work.report(),
    };
}

/// How plugins tell `install` is theirs: its ids, every one its game goes by, its engine and exe.
fn hereOf(a: std.mem.Allocator, c: *const catalog.Catalog, install: W.Install, exe: ?[]const u8) error{OutOfMemory}!Here {
    var ids: std.ArrayList([]const u8) = .empty;
    try ids.appendSlice(a, try c.idsOf(a, install.id.slice()));
    if (install.game.optional()) |g| for (try c.idsOf(a, g)) |id| {
        for (ids.items) |x| {
            if (std.mem.eql(u8, x, id)) break;
        } else try ids.append(a, id);
    };
    return .{
        .exe = if (exe) |x| std.fs.path.basename(x) else "",
        .ids = ids.items,
        .engine = if (install.engine.get()) |e| e.id.slice() else null,
    };
}

fn refuse(d: *Daemon, why: *const Why) Error {
    return d.refuse(error.Failed, "{s}", .{why.text});
}

fn changesOf(a: std.mem.Allocator, from: []const installs.Change) error{OutOfMemory}!skry.Slice(W.PluginChange) {
    const out = try a.alloc(W.PluginChange, from.len);
    for (from, out) |x, *o| o.* = .{ .id = .from(try a.dupe(u8, x.id)), .version = .from(if (x.version) |v| try a.dupe(u8, v) else null), .was = .from(if (x.was) |v| try a.dupe(u8, v) else null) };
    return .from(out);
}

pub const Available = skry.Result(C.BootError, skry.Slice(W.PluginListing));

pub fn availableLater(d: *Daemon, game: ?[]const u8, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    rt.resolve(resolver, Available.from(available(d, arena.allocator(), rt.holding(&resolver), game) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| e,
    }));
}

/// The catalog's plugins, then other installed ones, then built-ins.
fn available(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator, game: ?[]const u8) (Error || error{OutOfMemory})!skry.Slice(W.PluginListing) {
    var why: Why = .{ .a = a };
    const got: ?catalog.Catalog = get(d, a, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            log.info("listing plugins without the catalog: {s}", .{why.text});
            break :blk null;
        },
    };
    const c = if (got) |*x| x else &none;
    const here: ?Here = if (game) |id| try hereOf(a, c, try d.inspectedOf(a, id), null) else null;
    const yours = try heresOf(d, a, c);
    const names: Names = try .of(a, c);
    const off: []const []const u8 = if (game) |id| try d.settings.offIn(a, id) else &.{};
    const place = placeOf(d, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const have = try installs.installed(a, &d.unit, d.io(), place.plugins);
    var local: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(a, &d.unit, d.io(), place.plugins, false, &local);
    var built: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(a, &d.unit, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &built);

    var out: std.ArrayList(W.PluginListing) = .empty;
    for (c.plugins.plugins.slice()) |*p| {
        // Listed with the built-ins below
        if (contains(place.builtins, p.id.slice())) continue;
        const r = plugins.Index.pick(p, null) orelse continue;
        const m = &r.manifest;
        if (here) |h| if (try catalog.essentials.fit(a, m, h) == null) continue;
        const installed = for (have) |i| {
            if (std.mem.eql(u8, i.id, p.id.slice())) break i;
        } else null;
        var count: u32 = 0;
        for (yours) |h| count += @intFromBool(try catalog.essentials.fit(a, m, h) != null);
        try out.append(out_a, .{
            .id = .from(try out_a.dupe(u8, p.id.slice())),
            .manifest = try manifestCopy(d, out_a, m),
            .installed = .from(if (installed) |i| try out_a.dupe(u8, i.version) else null),
            .builtin = false,
            .byHand = if (installed) |i| i.record == null else false,
            .essential = p.essential,
            .tags = try names.tagsOf(out_a, p.tags.slice()),
            .yours = count,
            .page = .from(try std.fmt.allocPrint(out_a, "{s}/plugins/{s}", .{ d.options.catalog.site, p.id.slice() })),
            .off = contains(off, p.id.slice()),
            .neededBy = try neededBy(a, out_a, have, p.id.slice()),
            .disabled = .from(if (installed) |i| if (i.record) |rec| if (plugins.Index.disabled(&c.plugins, rec.sha256)) |t| try out_a.dupe(u8, t.why.slice()) else null else null else null),
        });
    }
    for ([_][]const plugins.Found{ local.items, built.items }, [_]bool{ false, true }) |found, builtin| for (found) |f| {
        const def = switch (f.read) {
            .ok => |x| x,
            .bad => continue,
        };
        // The catalog's, listed above
        if (!builtin and plugins.Index.find(&c.plugins, def.id) != null) continue;
        if (here) |h| if (!fits(def.games, h)) continue;
        var count: u32 = 0;
        for (yours) |h| count += @intFromBool(fits(def.games, h));
        try out.append(out_a, .{
            .id = .from(try out_a.dupe(u8, def.id)),
            .manifest = try manifestCopy(d, out_a, &try plugins.Manifest.of(a, &def, &.{})),
            .installed = .from(try out_a.dupe(u8, def.version)),
            .builtin = builtin,
            .byHand = !builtin,
            .essential = false,
            .tags = .empty,
            .yours = count,
            .page = .from(null),
            .off = contains(off, def.id),
            .neededBy = try neededBy(a, out_a, have, def.id),
            .disabled = .from(null),
        });
    };
    return .from(out.items);
}

/// `m` without its files, in `out_a`.
fn manifestCopy(d: *Daemon, out_a: std.mem.Allocator, m: *const W.PluginManifest) error{OutOfMemory}!W.PluginManifest {
    var bare = m.*;
    bare.files = .empty;
    const copy = d.unit.copyOf("Wraith.PluginManifest", &bare, out_a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else unreachable;
    return @as(*const W.PluginManifest, @ptrCast(@alignCast(copy.value.ptr))).*;
}

/// The ids of those in `have` that depend on `id`, directly or through others, in `out_a`.
fn neededBy(a: std.mem.Allocator, out_a: std.mem.Allocator, have: []const installs.Installed, id: []const u8) error{OutOfMemory}!skry.Slice(skry.String) {
    const by = try installs.needing(a, have, id);
    const out = try out_a.alloc(skry.String, by.len);
    for (by, out) |x, *o| o.* = .from(try out_a.dupe(u8, x.id));
    return .from(out);
}

fn contains(list: []const []const u8, id: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

/// Whether a plugin declaring `sets` is for the game at `here`. One declaring none is for every game.
fn fits(sets: []const plugins.games.Set, here: Here) bool {
    if (sets.len == 0) return true;
    for (sets) |set| for (set.tags) |t| if (t.is(here)) return true;
    return false;
}

/// Each of the player's games, as plugins tell them.
fn heresOf(d: *Daemon, a: std.mem.Allocator, c: *const catalog.Catalog) error{OutOfMemory}![]Here {
    const games = try d.knownGames(a);
    const out = try a.alloc(Here, games.len);
    for (games, out) |g, *h| h.* = try hereOf(a, c, g, null);
    return out;
}

pub const Changed = skry.Result(C.BootError, skry.Slice(W.PluginChange));

pub fn installLater(d: *Daemon, id: []const u8, version: ?[]const u8, resolver: rt.Resolver) void {
    changeLater(d, .{ .install = .{ id, version } }, resolver);
}

pub fn installPackageLater(d: *Daemon, path: []const u8, resolver: rt.Resolver) void {
    changeLater(d, .{ .package = path }, resolver);
}

pub fn updateLater(d: *Daemon, id: ?[]const u8, resolver: rt.Resolver) void {
    changeLater(d, .{ .update = id }, resolver);
}

const Change = union(enum) {
    install: struct { []const u8, ?[]const u8 },

    /// The path of a `.wrp`.
    package: []const u8,

    /// What the project depends on.
    needed: []const W.Dependency,

    /// One, or all the catalog installed.
    update: ?[]const u8,
};

fn changeLater(d: *Daemon, what: Change, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const done = change(d, arena.allocator(), what) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| return rt.resolve(resolver, Changed.from(e)),
    };
    rt.resolve(resolver, Changed.from(changesOf(rt.holding(&resolver), done) catch return resolver.fail(.internal)));
}

fn change(d: *Daemon, a: std.mem.Allocator, what: Change) (Error || error{OutOfMemory})![]const installs.Change {
    const io = d.io();
    d.changing_plugins.lock(io) catch return error.Failed;
    defer d.changing_plugins.unlock(io);
    switch (what) {
        .install => |x| d.work.begin(.installing, x[0], ""),
        .package, .needed => d.work.begin(.installing, "", ""),
        .update => |one| d.work.begin(.updating, one orelse "", ""),
    }
    defer d.work.end();
    var why: Why = .{ .a = a };
    const place = placeOf(d, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    // These may need nothing from it
    var missing: ?[]const u8 = null;
    const c = get(d, a, &why) catch |err| blk: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        switch (what) {
            .package, .needed => {},
            .install, .update => return refuse(d, &why),
        }
        missing = why.text;
        break :blk none;
    };
    const done = switch (what) {
        .package => |path| package(a, io, &c, place, path, &why),
        .needed => |depends| installs.addNeeded(a, io, &c, place, "the project", depends, &why),
        .install => |x| installs.add(a, io, &c, place, x[0], x[1], false, &why),
        .update => |one| update(a, io, &c, place, one, &why),
    } catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (missing) |text| why.text = try std.fmt.allocPrint(a, "{s}. Wraith can't get the catalog: {s}", .{ why.text, text });
        return refuse(d, &why);
    };
    for (done) |x| log.info("{s} {s}{s}{s}", .{ x.id, x.version orelse "taken out", if (x.was != null) ", was " else "", x.was orelse "" });
    if (done.len > 0) {
        d.reload();
        d.changes.mark(.plugins);
    }
    return done;
}

fn package(a: std.mem.Allocator, io: std.Io, c: *const catalog.Catalog, place: installs.Place, path: []const u8, why: *Why) Why.Error![]const installs.Change {
    if (!std.fs.path.isAbsolute(path)) return why.fail("enter a full path, like C:\\games\\mine.wrp", .{});
    var text: []const u8 = "";
    const p = plugins.Package.read(a, place.api, io, path, &text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s}", .{text});
    return installs.addPackage(a, io, c, place, &p, why);
}

/// `one`, or every plugin the catalog installed, to its newest. Stops at the first that can't be.
fn update(a: std.mem.Allocator, io: std.Io, c: *const catalog.Catalog, place: installs.Place, one: ?[]const u8, why: *Why) Why.Error![]const installs.Change {
    var done: std.ArrayList(installs.Change) = .empty;
    for (try installs.installed(a, place.api, io, place.plugins)) |have| {
        if (one) |id| if (!std.mem.eql(u8, have.id, id)) continue;
        const record = have.record orelse if (one != null) return why.fail("{s} wasn't installed from the catalog", .{have.id}) else continue;
        const newest = plugins.Index.pick(plugins.Index.find(&c.plugins, have.id) orelse continue, null) orelse continue;
        if (!plugins.older(have.version, newest.manifest.plugin.version.slice())) continue;
        try done.appendSlice(a, try installs.add(a, io, c, place, have.id, null, record.essential, why));
    }
    if (one) |id| if (done.items.len == 0 and try plugins.Package.installed(a, place.api, io, place.plugins, id) == null) return why.fail("{s} isn't installed", .{id});
    return done.items;
}

pub fn uninstallLater(d: *Daemon, id: []const u8, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const done = uninstall(d, arena.allocator(), id) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| return rt.resolve(resolver, Changed.from(e)),
    };
    rt.resolve(resolver, Changed.from(changesOf(rt.holding(&resolver), done) catch return resolver.fail(.internal)));
}

fn uninstall(d: *Daemon, a: std.mem.Allocator, id: []const u8) (Error || error{OutOfMemory})![]const installs.Change {
    const io = d.io();
    d.changing_plugins.lock(io) catch return error.Failed;
    defer d.changing_plugins.unlock(io);
    d.work.begin(.uninstalling, id, "");
    defer d.work.end();
    var why: Why = .{ .a = a };
    const place = placeOf(d, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const done = installs.remove(a, io, place, id, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(d, &why);
    for (done) |x| log.info("{s} uninstalled", .{x.id});
    d.reload();
    d.changes.mark(.plugins);
    return done;
}

/// What a game's runtime gets, as `Wraith.CatalogError`.
fn asCatalog(err: Error) W.CatalogError.Error {
    return if (err == error.NotFound) error.NotFound else error.Failed;
}

pub const GameAvailable = skry.Result(W.CatalogError, skry.Slice(W.PluginListing));

pub fn availableForLater(d: *Daemon, game: []const u8, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    rt.resolve(resolver, GameAvailable.from(available(d, arena.allocator(), rt.holding(&resolver), game) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| asCatalog(e),
    }));
}

pub const Games = skry.Result(W.CatalogError, skry.Slice(W.PluginGame));

/// The player's games, with `game` first.
pub fn gamesLater(d: *Daemon, game: []const u8, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var why: Why = .{ .a = a };
    const c = get(d, a, &why) catch |err| blk: {
        if (err == error.OutOfMemory) return resolver.fail(.internal);
        log.info("listing games without the catalog: {s}", .{why.text});
        break :blk none;
    };
    const found = d.knownGames(a) catch return resolver.fail(.internal);
    rt.resolve(resolver, Games.from(asPluginGames(a, rt.holding(&resolver), &c, found, game) catch return resolver.fail(.internal)));
}

/// `all` as a plugin's targets would say them, in `out_a`.
fn asPluginGames(a: std.mem.Allocator, out_a: std.mem.Allocator, c: *const catalog.Catalog, all: []const W.Install, first: []const u8) error{OutOfMemory}!skry.Slice(W.PluginGame) {
    var out: std.ArrayList(W.PluginGame) = .empty;
    for ([_]bool{ true, false }) |is_first| for (all) |install| {
        if (std.mem.eql(u8, install.id.slice(), first) != is_first) continue;
        const here = try hereOf(a, c, install, install.launch.gameExe.optional());
        var ids: std.ArrayList(skry.String) = .empty;
        // A game added by hand has one only on this PC
        for (here.ids) |id| if (!std.mem.startsWith(u8, id, "local.")) try ids.append(out_a, .from(try out_a.dupe(u8, id)));
        const exes = try out_a.alloc(skry.String, @intFromBool(here.exe.len > 0));
        for (exes) |*x| x.* = .from(try out_a.dupe(u8, here.exe));
        try out.append(out_a, .{
            .family = .empty,
            .platforms = .empty,
            .name = .from(try out_a.dupe(u8, install.name.optional() orelse std.fs.path.stem(here.exe))),
            .exes = .from(exes),
            .ids = .from(ids.items),
            .engine = .from(if (here.engine) |e| try out_a.dupe(u8, e) else null),
            .features = .empty,
            .without = .empty,
        });
    };
    return .from(out.items);
}

pub const GameChanged = skry.Result(W.CatalogError, skry.Slice(W.PluginChange));

pub fn installForLater(d: *Daemon, id: []const u8, resolver: rt.Resolver) void {
    changeForLater(d, .{ .install = .{ id, null } }, resolver);
}

pub fn installPackageForLater(d: *Daemon, path: []const u8, resolver: rt.Resolver) void {
    changeForLater(d, .{ .package = path }, resolver);
}

pub fn installNeededForLater(d: *Daemon, depends: []const W.Dependency, resolver: rt.Resolver) void {
    changeForLater(d, .{ .needed = depends }, resolver);
}

pub fn updateForLater(d: *Daemon, id: ?[]const u8, resolver: rt.Resolver) void {
    changeForLater(d, .{ .update = id }, resolver);
}

fn changeForLater(d: *Daemon, what: Change, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const done = change(d, arena.allocator(), what) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| return rt.resolve(resolver, GameChanged.from(asCatalog(e))),
    };
    rt.resolve(resolver, GameChanged.from(changesOf(rt.holding(&resolver), done) catch return resolver.fail(.internal)));
}

pub fn uninstallForLater(d: *Daemon, id: []const u8, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const done = uninstall(d, arena.allocator(), id) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| return rt.resolve(resolver, GameChanged.from(asCatalog(e))),
    };
    rt.resolve(resolver, GameChanged.from(changesOf(rt.holding(&resolver), done) catch return resolver.fail(.internal)));
}

/// Updates `install`'s plugins before it's played. Failures are logged, never stopping the game.
pub fn keep(d: *Daemon, install: W.Install, exe: ?[]const u8) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = d.io();
    d.changing_plugins.lock(io) catch return;
    defer d.changing_plugins.unlock(io);
    d.work.begin(.checking, "", "");
    defer d.work.end();
    var why: Why = .{ .a = a };
    const c = get(d, a, &why) catch {
        log.info("can't keep {s}'s plugins current: {s}", .{ install.id.slice(), why.text });
        return;
    };
    const place = placeOf(d, a) catch return;
    const outcome = installs.keep(a, io, &c, place, hereOf(a, &c, install, exe) catch return, true) catch return;
    for (outcome.changes) |x| log.info("{s} {s}{s}{s}, for {s}", .{ x.id, x.version orelse "taken out", if (x.was != null) ", was " else "", x.was orelse "", install.id.slice() });
    for (outcome.problems) |p| log.warn("{s}", .{p});
    if (outcome.changes.len > 0) {
        d.reload();
        d.changes.mark(.plugins);
    }
}

test "a game has every id it's known by but this PC's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var one = std.mem.zeroes(W.Install);
    one.id = .from("steam.1");
    one.launch.gameExe = .from("C:\\Games\\One\\one.exe");
    one.engine = .from(W.EngineInfo{ .id = .from("unity"), .label = .empty, .variant = .empty, .version = .empty, .file = .empty });
    var mine = std.mem.zeroes(W.Install);
    mine.id = .from("local.mine-1");
    mine.name = .from("Mine");
    const c: catalog.Catalog = .{ .plugins = none.plugins, .games = "{\"games\":{},\"ids\":{\"steam.1\":\"one\",\"gog.2\":\"one\",\"steam.3\":\"other\"}}" };
    const found = (try asPluginGames(a, a, &c, &.{ one, mine }, "local.mine-1")).slice();
    try std.testing.expectEqualStrings("Mine", found[0].name.slice());
    try std.testing.expectEqual(0, found[0].ids.len);
    try std.testing.expectEqualStrings("one", found[1].name.slice());
    try std.testing.expectEqualStrings("one.exe", found[1].exes.slice()[0].slice());
    try std.testing.expectEqualStrings("steam.1", found[1].ids.slice()[0].slice());
    try std.testing.expectEqualStrings("gog.2", found[1].ids.slice()[1].slice());
    try std.testing.expectEqual(2, found[1].ids.len);
    try std.testing.expectEqualStrings("unity", found[1].engine.slice());
}
