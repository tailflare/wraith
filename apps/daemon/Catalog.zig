//! The site's catalog for the daemon: what it has, installing from it, and keeping a game's plugins current before
//! it's played.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const catalog = @import("shared_catalog");
const plugins = @import("shared_plugins");
const installing = @import("shared_install");
const C = @import("shared_commands").Commands;
const Daemon = @import("Daemon.zig");

const W = wraith.Wraith;
const skry = wraith.skry;
const installs = catalog.installs;
const Why = installing.Why;
const Here = plugins.games.Here;

const log = std.log.scoped(.daemon);

const Error = C.BootError.Error;

/// The site's, or the copy saved last if it can't be had.
fn get(d: *Daemon, a: std.mem.Allocator, why: *Why) Why.Error!catalog.Catalog {
    const c = try catalog.get(a, d.io(), d.options.catalog, d.options.roots.catalog(a) catch |err| return why.fail("can't find where the catalog's saved: {t}", .{err}), why);
    if (c.offline) |reason| log.info("using the catalog saved last, as {s}", .{reason});
    return c;
}

/// The saved catalog's plugins, to tell what it disabled, or null if none is saved. Never asks the site.
pub fn savedIndex(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}!?W.PluginIndex {
    var why: Why = .{ .a = a };
    const folder = d.options.roots.catalog(a) catch return null;
    const c = catalog.getSaved(a, d.io(), d.options.catalog, folder, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return c.plugins;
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
    try plugins.scan(a, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &found);
    var builtins: std.ArrayList([]const u8) = .empty;
    for (found.items) |f| if (f.read == .ok) try builtins.append(a, f.read.ok.id);
    return .{
        .plugins = try d.options.roots.plugins(a),
        .downloads = try std.fs.path.join(a, &.{ try d.options.roots.catalog(a), "downloads" }),
        .builtins = builtins.items,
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
        .engine = if (install.engine.get()) |e| std.meta.stringToEnum(W.GameEngine, e.id.slice()) else null,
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

/// The catalog's plugins this Wraith loads, then those installed without it, then built-ins, all for `game` if
/// given. Without the catalog, only the last two.
fn available(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator, game: ?[]const u8) (Error || error{OutOfMemory})!skry.Slice(W.PluginListing) {
    var why: Why = .{ .a = a };
    const got: ?catalog.Catalog = get(d, a, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            log.info("listing plugins without the catalog: {s}", .{why.text});
            break :blk null;
        },
    };
    const empty: catalog.Catalog = .{ .plugins = .{ .plugins = .empty, .disabled = .empty, .pulled = .empty }, .games = "" };
    const c = if (got) |*x| x else &empty;
    const here: ?Here = if (game) |id| try hereOf(a, c, try d.installOf(a, id), null) else null;
    const yours = try heresOf(d, a, c);
    const off: []const []const u8 = if (game) |id| try d.settings.offIn(a, id) else &.{};
    const place = placeOf(d, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const have = try installs.installed(a, d.io(), place.plugins);
    var local: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(a, d.io(), place.plugins, false, &local);
    var built: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(a, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &built);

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
        var games: std.ArrayList(skry.String) = .empty;
        var engines: std.ArrayList(W.GameEngine) = .empty;
        for (m.games.slice()) |g| if (g.engine.get()) |e| try engines.append(out_a, e) else try games.append(out_a, .from(try out_a.dupe(u8, g.name.slice())));
        try out.append(out_a, .{
            .id = .from(try out_a.dupe(u8, p.id.slice())),
            .title = .from(try out_a.dupe(u8, m.plugin.title.slice())),
            .summary = .from(try dupeOpt(out_a, m.plugin.summary.optional())),
            .author = .from(try dupeOpt(out_a, m.plugin.author.optional())),
            .version = .from(try out_a.dupe(u8, m.version.slice())),
            .installed = .from(if (installed) |i| try out_a.dupe(u8, i.version) else null),
            .builtin = false,
            .byHand = if (installed) |i| i.record == null else false,
            .essential = p.essential,
            .games = .from(games.items),
            .engines = .from(engines.items),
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
        var games: std.ArrayList(skry.String) = .empty;
        var engines: std.ArrayList(W.GameEngine) = .empty;
        for (def.games) |set| for (set.tags) |t| if (t.engine) |e| try engines.append(out_a, e) else try games.append(out_a, .from(try out_a.dupe(u8, set.name)));
        try out.append(out_a, .{
            .id = .from(try out_a.dupe(u8, def.id)),
            .title = .from(try out_a.dupe(u8, def.plugin.title.slice())),
            .summary = .from(try dupeOpt(out_a, def.plugin.summary.optional())),
            .author = .from(try dupeOpt(out_a, def.plugin.author.optional())),
            .version = .from(try out_a.dupe(u8, def.version)),
            .installed = .from(try out_a.dupe(u8, def.version)),
            .builtin = builtin,
            .byHand = !builtin,
            .essential = false,
            .games = .from(games.items),
            .engines = .from(engines.items),
            .yours = count,
            .page = .from(null),
            .off = contains(off, def.id),
            .neededBy = try neededBy(a, out_a, have, def.id),
            .disabled = .from(null),
        });
    };
    return .from(out.items);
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

fn dupeOpt(a: std.mem.Allocator, s: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    return if (s) |x| try a.dupe(u8, x) else null;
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

pub fn updateLater(d: *Daemon, id: ?[]const u8, resolver: rt.Resolver) void {
    changeLater(d, .{ .update = id }, resolver);
}

const Change = union(enum) {
    install: struct { []const u8, ?[]const u8 },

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
    var why: Why = .{ .a = a };
    const c = get(d, a, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(d, &why);
    const place = placeOf(d, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const done = switch (what) {
        .install => |x| installs.add(a, io, &c, place, x[0], x[1], false, &why),
        .update => |one| update(a, io, &c, place, one, &why),
    } catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(d, &why);
    for (done) |x| log.info("{s} {s}{s}{s}", .{ x.id, x.version orelse "taken out", if (x.was != null) ", was " else "", x.was orelse "" });
    if (done.len > 0) d.reload();
    return done;
}

/// `one`, or every plugin the catalog installed, to its newest. Stops at the first that can't be.
fn update(a: std.mem.Allocator, io: std.Io, c: *const catalog.Catalog, place: installs.Place, one: ?[]const u8, why: *Why) Why.Error![]const installs.Change {
    var done: std.ArrayList(installs.Change) = .empty;
    for (try installs.installed(a, io, place.plugins)) |have| {
        if (one) |id| if (!std.mem.eql(u8, have.id, id)) continue;
        const record = have.record orelse if (one != null) return why.fail("{s} wasn't installed from the catalog", .{have.id}) else continue;
        const newest = plugins.Index.pick(plugins.Index.find(&c.plugins, have.id) orelse continue, null) orelse continue;
        if (!plugins.older(have.version, newest.manifest.version.slice())) continue;
        try done.appendSlice(a, try installs.add(a, io, c, place, have.id, null, record.essential, why));
    }
    if (one) |id| if (done.items.len == 0 and try plugins.Package.installed(a, io, place.plugins, id) == null) return why.fail("{s} isn't installed", .{id});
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
    var why: Why = .{ .a = a };
    const place = placeOf(d, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const done = installs.remove(a, io, place, id, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(d, &why);
    for (done) |x| log.info("{s} uninstalled", .{x.id});
    d.reload();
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

pub const GameChanged = skry.Result(W.CatalogError, skry.Slice(W.PluginChange));

pub fn installForLater(d: *Daemon, id: []const u8, resolver: rt.Resolver) void {
    changeForLater(d, .{ .install = .{ id, null } }, resolver);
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

/// Before `install` is played from `exe`: its essentials got or updated, taken down releases taken out, and its
/// other plugins updated. What can't be done is logged, so it never stops the game.
pub fn keep(d: *Daemon, install: W.Install, exe: ?[]const u8) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = d.io();
    d.changing_plugins.lock(io) catch return;
    defer d.changing_plugins.unlock(io);
    var why: Why = .{ .a = a };
    const c = get(d, a, &why) catch {
        log.info("can't keep {s}'s plugins current: {s}", .{ install.id.slice(), why.text });
        return;
    };
    const place = placeOf(d, a) catch return;
    const kept = installs.keep(a, io, &c, place, hereOf(a, &c, install, exe) catch return, true) catch return;
    for (kept.changes) |x| log.info("{s} {s}{s}{s}, for {s}", .{ x.id, x.version orelse "taken out", if (x.was != null) ", was " else "", x.was orelse "", install.id.slice() });
    for (kept.problems) |p| log.warn("{s}", .{p});
    if (kept.changes.len > 0) d.reload();
}
