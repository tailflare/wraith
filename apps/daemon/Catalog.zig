//! Lists and installs the site's plugins, and updates a game's.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const catalog = @import("shared_catalog");
const plugins = @import("shared_plugins");
const listing = @import("shared_plugin_listing");
const rules = @import("shared_games").detect.rules;
const stores = @import("shared_games").stores;
const installing = @import("shared_install");
const C = @import("shared_commands").Commands;
const Daemon = @import("Daemon.zig");
const Names = @import("Names.zig");

const W = wraith.Wraith;
const skry = wraith.skry;
const installs = catalog.installs;
const Repository = catalog.Repository;
const Why = installing.Why;
const Here = plugins.games.Here;

const log = std.log.scoped(.daemon);

const Error = C.BootError.Error;

/// Gets each catalog, or its last saved copy if that fails.
fn get(d: *Daemon, a: std.mem.Allocator, others: []const Repository.Added) error{OutOfMemory}!catalog.Catalog {
    const folder = d.options.roots.catalog(a) catch |err| {
        var c: catalog.Catalog = .none;
        c.missing = try std.fmt.allocPrint(a, "can't find where the catalog's saved: {t}", .{err});
        return c;
    };
    // In parallel, as it's mostly waiting
    var got = d.io().async(Repository.getAll, .{ a, &d.unit, d.io(), others, folder });
    var why: Why = .{ .a = a };
    const site = catalog.get(a, &d.unit, d.io(), d.options.catalog, folder, &why);
    const loaded = got.await(d.io());
    var c = site catch |err| blk: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var c: catalog.Catalog = .none;
        c.missing = why.text;
        log.info("there's no catalog: {s}", .{why.text});
        break :blk c;
    };
    if (c.offline) |reason| log.info("using the catalog saved last, as {s}", .{reason});
    c.others = try loaded;
    // The catalog's games say their engines
    const now = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, c.games), c.engines);
    if (d.catalog_seen.swap(now, .acq_rel) != now) d.changes.mark(.games);
    for (c.others) |*o| if (o.problem) |reason| log.info("{s} is as it was last, as {s}", .{ o.added.address, reason });
    return c;
}

/// Sets each install's engine: the site's, else a plugin tag's, else the detected one. Also names added games.
pub fn stateGames(d: *Daemon, a: std.mem.Allocator, list: []W.Install) error{OutOfMemory}!void {
    const saved = try getSaved(d, a);
    const tags = try engineTags(d, a, if (saved) |*c| &c.plugins else null);
    for (list) |*install| try stateEngine(a, tags, if (saved) |c| c.games else null, install);
    const c = if (saved) |*c| c else return;
    for (list) |*install| if (install.added) if (install.game.optional()) |game| if (try stores.catalog.nameOf(a, c.games, game)) |name| {
        install.name = .from(name);
    }
    const names: Names = try .of(a, c);
    for (list) |*install| {
        var engine = install.engine.get() orelse continue;
        engine.label = .from(names.engine(engine.id.slice()) orelse continue);
        install.engine = .from(engine);
    }
}

fn siteEngine(a: std.mem.Allocator, text: []const u8, install: *const W.Install) error{OutOfMemory}!?[]const u8 {
    for ([_]?[]const u8{ install.id.slice(), install.game.optional() }) |id| if (try stores.catalog.engineOf(a, text, id orelse continue)) |engine| return engine;
    return null;
}

fn engineNamed(id: []const u8) W.EngineInfo {
    return .{ .id = .from(id), .label = .from(rules.labelOfId(id)), .variant = .from(null), .version = .from(null), .file = .from(null) };
}

/// `text` is the saved catalog's games, if any.
fn stateEngine(a: std.mem.Allocator, tags: []const plugins.games.Tag, text: ?[]const u8, install: *W.Install) error{OutOfMemory}!void {
    const said = (if (text) |t| try siteEngine(a, t, install) else null) orelse try taggedEngine(a, tags, text, install) orelse return;
    // Detection knows more about the same engine
    if (install.engine.get()) |found| if (std.ascii.eqlIgnoreCase(found.id.slice(), said)) return;
    install.engine = .from(engineNamed(said));
}

fn taggedEngine(a: std.mem.Allocator, tags: []const plugins.games.Tag, text: ?[]const u8, install: *const W.Install) error{OutOfMemory}!?[]const u8 {
    if (tags.len == 0) return null;
    var ids: std.ArrayList([]const u8) = .empty;
    for ([_]?[]const u8{ install.id.slice(), install.game.optional() }) |id| try ids.appendSlice(a, try stores.catalog.idsOf(a, text, id orelse continue));
    const exe = if (install.launch.gameExe.optional()) |x| std.fs.path.basename(x) else "";
    return plugins.games.statedEngine(tags, .{ .exe = exe, .ids = ids.items });
}

/// Every plugin tag with an engine, built-ins included.
fn engineTags(d: *Daemon, a: std.mem.Allocator, saved: ?*const W.PluginIndex) error{OutOfMemory}![]const plugins.games.Tag {
    var out: std.ArrayList(plugins.games.Tag) = .empty;
    if (saved) |index| for (index.plugins.slice()) |*p| {
        const r = plugins.Index.pick(p, null) orelse continue;
        for (r.manifest.games.slice()) |*g| if (g.engine.optional() != null) try out.append(a, try catalog.essentials.tagOf(a, g));
    }
    var found: std.ArrayList(plugins.Found) = .empty;
    if (placeOf(d, a)) |place| try plugins.scan(a, &d.unit, d.io(), place.plugins, false, &found) else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    try plugins.scan(a, &d.unit, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &found);
    for (found.items) |f| switch (f.read) {
        .ok => |def| for (def.games) |set| for (set.tags) |t| if (t.engine != null) try out.append(a, t),
        .bad => {},
    };
    return out.items;
}

/// Never contacts the site.
fn getSaved(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}!?catalog.Catalog {
    var why: Why = .{ .a = a };
    const folder = d.options.roots.catalog(a) catch return null;
    return catalog.getSaved(a, &d.unit, d.io(), d.options.catalog, folder, &why) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

/// Includes other repositories. Never fetches.
pub fn allSaved(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}!catalog.Catalog {
    var c = try getSaved(d, a) orelse catalog.Catalog.none;
    const folder = d.options.roots.catalog(a) catch return c;
    c.others = try Repository.getAllSaved(a, &d.unit, d.io(), try d.settings.repositories(a), folder);
    return c;
}

pub const Repositories = skry.Result(C.BootError, skry.Slice(C.Repository));

pub fn repositoriesLater(d: *Daemon, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    rt.resolve(resolver, Repositories.from(repositories(d, arena.allocator(), rt.holding(&resolver)) catch return resolver.fail(.internal)));
}

fn repositories(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator) error{OutOfMemory}!skry.Slice(C.Repository) {
    const c = try get(d, a, try d.settings.repositories(a));
    const out = try out_a.alloc(C.Repository, c.others.len + 1);
    out[0] = try asListed(out_a, Repository.site, true, &c.plugins, c.problemOf(Repository.site));
    for (c.others, out[1..]) |*o, *to| to.* = try asListed(out_a, o.added.address, o.added.key != null, &o.plugins, o.problem);
    return .from(out);
}

fn asListed(out_a: std.mem.Allocator, address: []const u8, is_signed: bool, index: *const W.PluginIndex, problem: ?[]const u8) error{OutOfMemory}!C.Repository {
    var count: u32 = 0;
    for (index.plugins.slice()) |*p| count += @intFromBool(plugins.Index.pick(p, null) != null);
    return .{
        .address = .from(try out_a.dupe(u8, address)),
        .builtin = std.mem.eql(u8, address, Repository.site),
        .isSigned = is_signed,
        .plugins = count,
        .problem = .from(if (problem) |x| try out_a.dupe(u8, x) else null),
    };
}

pub const Added = skry.Result(C.BootError, C.Repository);

pub fn addRepositoryLater(d: *Daemon, address: []const u8, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    rt.resolve(resolver, Added.from(addRepository(d, arena.allocator(), rt.holding(&resolver), address) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| e,
    }));
}

fn addRepository(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator, text: []const u8) (Error || error{OutOfMemory})!C.Repository {
    var why: Why = .{ .a = a };
    const found = lookAt(d, a, text, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(d, &why);
    d.settings.addRepository(found.added) catch |err| return d.refuse(error.Failed, "can't save the repositories: {t}", .{err});
    d.changes.mark(.plugins);
    log.info("repository {s} added{s}", .{ found.added.address, if (found.added.key == null) ", which isn't signed" else "" });
    return asListed(out_a, found.added.address, found.added.key != null, &found.plugins, null);
}

fn lookAt(d: *Daemon, a: std.mem.Allocator, text: []const u8, why: *Why) Why.Error!Repository {
    const address = try Repository.addressOf(a, text, why);
    if (std.mem.eql(u8, address, d.options.catalog.url) or std.mem.eql(u8, address, d.options.catalog.site)) return why.fail("wraith.io is one already", .{});
    for (try d.settings.repositories(a)) |r| if (Repository.same(r.address, address)) return why.fail("{s} is one already", .{address});
    return Repository.look(a, &d.unit, d.io(), address, why);
}

pub fn removeRepository(d: *Daemon, address: []const u8) Error!void {
    if (std.mem.eql(u8, address, Repository.site)) return d.refuse(error.Failed, "wraith.io comes with Wraith, so it stays", .{});
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    var why: Why = .{ .a = arena.allocator() };
    // Use its saved form, or the text if it's invalid
    const at = Repository.addressOf(arena.allocator(), address, &why) catch address;
    const had = d.settings.removeRepository(at) catch |err| return d.refuse(error.Failed, "can't save the repositories: {t}", .{err});
    if (!had) return d.refuse(error.NotFound, "{s} isn't one of your repositories", .{at});
    log.info("repository {s} removed", .{at});
    d.changes.mark(.plugins);
}

pub fn namesLater(d: *Daemon, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    rt.resolve(resolver, namesOf(d, arena.allocator(), rt.holding(&resolver)) catch return resolver.fail(.internal));
}

fn namesOf(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator) error{OutOfMemory}!C.Names {
    const names: Names = try .of(a, &(try getSaved(d, a) orelse .none));
    return names.answer(out_a);
}

/// The plugin installed in `folder` came from wraith.io.
pub fn isFromSite(d: *Daemon, a: std.mem.Allocator, folder: []const u8) error{OutOfMemory}!bool {
    const record = try installs.recordIn(a, d.io(), folder) orelse return false;
    return record.isFrom(Repository.site);
}

/// Null if it came from a file.
pub fn repositoryOf(d: *Daemon, a: std.mem.Allocator, folder: []const u8) error{OutOfMemory}!?[]const u8 {
    const record = try installs.recordIn(a, d.io(), folder) orelse return null;
    return record.repository;
}

/// Why its repository disabled the plugin.
pub fn disabledWhy(d: *Daemon, a: std.mem.Allocator, saved: *const catalog.Catalog, folder: []const u8) error{OutOfMemory}!?[]const u8 {
    const record = try installs.recordIn(a, d.io(), folder) orelse return null;
    const in = saved.stockOf(record.repository orelse return null) orelse return null;
    return if (plugins.Index.disabled(in, record.sha256)) |t| t.why.slice() else null;
}

/// The plugins folder, and ids of built-ins and dev builds to skip.
fn placeOf(d: *Daemon, a: std.mem.Allocator) error{ OutOfMemory, Unexpected }!installs.Place {
    var found: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(a, &d.unit, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &found);
    var builtins: std.ArrayList([]const u8) = .empty;
    for (found.items) |f| if (f.read == .ok) try builtins.append(a, f.read.ok.id);
    var dev: std.ArrayList([]const u8) = .empty;
    for (try d.devBuilds(a, try d.settings.devFoldersOn(a))) |b| if (b.twin == null) try dev.append(a, b.id orelse continue);
    return .{
        .api = &d.unit,
        .plugins = try d.options.roots.plugins(a),
        .downloads = try std.fs.path.join(a, &.{ try d.options.roots.catalog(a), "downloads" }),
        .builtins = builtins.items,
        .dev = dev.items,
        .report = d.work.report(),
    };
}

/// What plugins match against `install`: ids, engine and exe.
pub fn hereOf(a: std.mem.Allocator, c: *const catalog.Catalog, install: W.Install, exe: ?[]const u8) error{OutOfMemory}!Here {
    var ids: std.ArrayList([]const u8) = .empty;
    try ids.appendSlice(a, try c.idsOf(a, install.id.slice()));
    if (install.game.optional()) |g| for (try c.idsOf(a, g)) |id| {
        for (ids.items) |x| {
            if (std.mem.eql(u8, x, id)) break;
        } else try ids.append(a, id);
    }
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

/// Every plugin, in listing order. For a game, only libraries it loads.
fn available(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator, game: ?[]const u8) (Error || error{OutOfMemory})!skry.Slice(W.PluginListing) {
    const got = try get(d, a, try d.settings.repositories(a));
    const c = &got;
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
    var seen: std.ArrayList([]const u8) = .empty;
    for (try c.stocks(a, Repository.site)) |first| for (first.plugins.plugins.slice()) |*each| {
        const id = each.id.slice();
        // Listed with the built-ins below
        if (contains(place.builtins, id) or contains(seen.items, id)) continue;
        const installed = installs.find(have, id);
        const record = if (installed) |i| i.record else null;
        // Use the repository it came from
        const from = if (record) |r| r.repository orelse continue else first.address;
        const stock = c.stockOf(from) orelse continue;
        const p = plugins.Index.find(stock, id) orelse continue;
        const r = plugins.Index.pick(p, null) orelse continue;
        try seen.append(a, id);
        const m = &r.manifest;
        const is_library = m.plugin.library;
        if (here) |h| {
            if (try catalog.essentials.fit(a, m, h) == null) continue;
            if (is_library and !(installed != null and try installs.loadsIn(a, have, installed.?, h, off))) continue;
        }
        var count: u32 = 0;
        for (yours) |h| count += @intFromBool(if (is_library) installed != null and try installs.loadsIn(a, have, installed.?, h, &.{}) else try catalog.essentials.fit(a, m, h) != null);
        const is_site = std.mem.eql(u8, from, Repository.site);
        try out.append(out_a, .{
            .id = .from(try out_a.dupe(u8, id)),
            .manifest = try manifestCopy(d, out_a, m),
            .installed = .from(if (installed) |i| try out_a.dupe(u8, i.version) else null),
            .builtin = false,
            .byHand = installed != null and record == null,
            .essential = is_site and p.essential,
            .tags = if (is_site) try names.tagsOf(out_a, p.tags.slice()) else .empty,
            .yours = count,
            .repository = .from(if (installed != null and record == null) null else try out_a.dupe(u8, from)),
            .repositories = try havingIt(a, out_a, c, from, id),
            .page = .from(if (is_site) try std.fmt.allocPrint(out_a, "{s}/plugins/{s}", .{ d.options.catalog.site, id }) else null),
            .off = contains(off, id),
            .neededBy = try neededBy(a, out_a, have, id),
            .disabled = .from(if (record) |x| if (plugins.Index.disabled(stock, x.sha256)) |t| try out_a.dupe(u8, t.why.slice()) else null else null),
            .supersededBy = .from(null),
            .hasLicenses = if (installed) |i| try plugins.licenses.has(a, d.io(), i.folder) else false,
            .otherLevel = .from(try otherLevel(d, a, installed)),
        });
    }
    for ([_][]const plugins.Found{ local.items, built.items }, [_]bool{ false, true }) |found, builtin| for (found) |f| {
        const def = switch (f.read) {
            .ok => |x| x,
            .bad => continue,
        };
        // Listed already, or not for this game
        if (!builtin and contains(seen.items, def.id)) continue;
        const record = if (builtin) null else try installs.recordIn(a, d.io(), f.folder);
        const installed = if (builtin) null else installs.find(have, def.id);
        if (here) |h| if (!try loadsIn(a, have, installed, &def, h, off)) continue;
        var count: u32 = 0;
        for (yours) |h| count += @intFromBool(try loadsIn(a, have, installed, &def, h, &.{}));
        try out.append(out_a, .{
            .id = .from(try out_a.dupe(u8, def.id)),
            .manifest = try manifestCopy(d, out_a, &try plugins.Manifest.of(a, &def, &.{})),
            .installed = .from(try out_a.dupe(u8, def.version)),
            .builtin = builtin,
            .byHand = !builtin and record == null,
            .essential = false,
            .tags = .empty,
            .yours = count,
            .repository = .from(if (record) |r| if (r.repository) |x| try out_a.dupe(u8, x) else null else null),
            .repositories = .empty,
            .page = .from(null),
            .off = contains(off, def.id),
            .neededBy = try neededBy(a, out_a, have, def.id),
            .disabled = .from(null),
            .supersededBy = .from(null),
            .hasLicenses = try plugins.licenses.has(a, d.io(), f.folder),
            .otherLevel = .from(try otherLevel(d, a, installed)),
        });
    }
    // No game, so find which games it's for
    if (here == null) for (have) |*i| {
        if (!i.unread) continue;
        const level = try otherLevel(d, a, i) orelse continue;
        const record = i.record.?;
        const plugin: W.Plugin = .{ .title = .from(i.id), .version = .from(i.version), .id = .from(i.id) };
        try out.append(out_a, .{
            .id = .from(try out_a.dupe(u8, i.id)),
            .manifest = try manifestCopy(d, out_a, &try plugins.Manifest.of(a, &.{ .id = i.id, .name = i.id, .version = i.version, .plugin = &plugin }, &.{})),
            .installed = .from(try out_a.dupe(u8, i.version)),
            .builtin = false,
            .byHand = false,
            .essential = false,
            .tags = .empty,
            .yours = 0,
            .repository = .from(if (record.repository) |r| try out_a.dupe(u8, r) else null),
            .repositories = .empty,
            .page = .from(null),
            .off = false,
            .neededBy = .empty,
            .disabled = .from(null),
            .supersededBy = .from(null),
            .hasLicenses = try plugins.licenses.has(a, d.io(), i.folder),
            .otherLevel = .from(level),
        });
    }
    if (here != null) for (out.items) |*l| {
        l.supersededBy = .from(if (listing.standIn(out.items, l)) |by| try out_a.dupe(u8, by.manifest.plugin.title.slice()) else null);
    }
    std.mem.sort(W.PluginListing, out.items, {}, listing.isBefore);
    return .from(out.items);
}

/// The API level it was built for, if different from ours.
fn otherLevel(d: *Daemon, a: std.mem.Allocator, installed: ?*const installs.Installed) error{OutOfMemory}!?u32 {
    const level = try plugins.levels.levelIn(a, d.io(), (installed orelse return null).folder) orelse return null;
    return if (level == W.api_level) null else level;
}

/// The plugin at `def` loads in `h`'s game.
fn loadsIn(a: std.mem.Allocator, have: []const installs.Installed, installed: ?*const installs.Installed, def: *const plugins.Definition, h: Here, off: []const []const u8) error{OutOfMemory}!bool {
    return if (installed) |i| installs.loadsIn(a, have, i, h, off) else plugins.games.fits(def.games, h);
}

/// Every repository with `id` for this Wraith, `first` first. In `out_a`.
fn havingIt(a: std.mem.Allocator, out_a: std.mem.Allocator, c: *const catalog.Catalog, first: []const u8, id: []const u8) error{OutOfMemory}!skry.Slice(skry.String) {
    var out: std.ArrayList(skry.String) = .empty;
    for (try c.stocks(a, first)) |s| {
        const p = plugins.Index.find(s.plugins, id) orelse continue;
        if (plugins.Index.pick(p, null) != null) try out.append(out_a, .from(try out_a.dupe(u8, s.address)));
    }
    return .from(out.items);
}

/// In `out_a`, without the files.
fn manifestCopy(d: *Daemon, out_a: std.mem.Allocator, m: *const W.PluginManifest) error{OutOfMemory}!W.PluginManifest {
    var bare = m.*;
    bare.files = .empty;
    const copy = d.unit.copyOf("Wraith.PluginManifest", &bare, out_a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else unreachable;
    return @as(*const W.PluginManifest, @ptrCast(@alignCast(copy.value.ptr))).*;
}

/// Plugins that depend on `id`, directly or not. In `out_a`.
fn neededBy(a: std.mem.Allocator, out_a: std.mem.Allocator, have: []const installs.Installed, id: []const u8) error{OutOfMemory}!skry.Slice(skry.String) {
    const by = try installs.needing(a, have, id);
    const out = try out_a.alloc(skry.String, by.len);
    for (by, out) |x, *o| o.* = .from(try out_a.dupe(u8, x.id));
    return .from(out);
}

pub fn contains(list: []const []const u8, id: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

/// What plugins match, for each of the player's games.
fn heresOf(d: *Daemon, a: std.mem.Allocator, c: *const catalog.Catalog) error{OutOfMemory}![]Here {
    const games = try d.knownGames(a);
    const out = try a.alloc(Here, games.len);
    for (games, out) |g, *h| h.* = try hereOf(a, c, g, null);
    return out;
}

pub const Changed = skry.Result(C.BootError, skry.Slice(W.PluginChange));

pub fn installLater(d: *Daemon, id: []const u8, version: ?[]const u8, repository: ?[]const u8, resolver: rt.Resolver) void {
    changeLater(d, .{ .install = .{ .id = id, .version = version, .repository = repository } }, resolver);
}

pub fn installPackageLater(d: *Daemon, path: []const u8, resolver: rt.Resolver) void {
    changeLater(d, .{ .package = path }, resolver);
}

pub fn updateLater(d: *Daemon, id: ?[]const u8, resolver: rt.Resolver) void {
    changeLater(d, .{ .update = id }, resolver);
}

const Change = union(enum) {
    install: struct { id: []const u8, version: ?[]const u8 = null, repository: ?[]const u8 = null },

    /// Path of a `.wrp`.
    package: []const u8,

    needed: []const W.Dependency,

    /// A plugin's id. Null for all.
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
        .install => |x| d.work.begin(.installing, x.id, ""),
        .package, .needed => d.work.begin(.installing, "", ""),
        .update => |one| d.work.begin(.updating, one orelse "", ""),
    }
    defer d.work.end();
    var why: Why = .{ .a = a };
    const place = placeOf(d, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const c = try get(d, a, try d.settings.repositories(a));
    const done = switch (what) {
        .package => |path| package(a, io, &c, place, path, &why),
        .needed => |depends| installs.addNeeded(a, io, &c, place, "the project", depends, &why),
        .install => |x| installs.add(a, io, &c, place, x.id, x.version, x.repository, false, &why),
        .update => |one| update(a, io, &c, place, one, &why),
    } catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (c.missing) |text| why.text = try std.fmt.allocPrint(a, "{s}. Wraith can't get the catalog: {s}", .{ why.text, text });
        return refuse(d, &why);
    };
    for (done) |x| log.info("{s} {s}{s}{s}", .{ x.id, x.version orelse "taken out", if (x.was != null) ", was " else "", x.was orelse "" });
    if (done.len > 0) {
        d.reload();
        d.changes.mark(.plugins);
    }
    return done;
}

pub const Licenses = skry.Result(C.BootError, skry.Slice(W.PluginLicense));

pub fn licensesLater(d: *Daemon, id: []const u8, resolver: rt.Resolver) void {
    rt.resolve(resolver, Licenses.from(licenses(d, rt.holding(&resolver), id) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| e,
    }));
}

fn licenses(d: *Daemon, a: std.mem.Allocator, id: []const u8) (Error || error{OutOfMemory})!skry.Slice(W.PluginLicense) {
    const have = try installs.installed(a, &d.unit, d.io(), try d.options.roots.plugins(a));
    const one = installs.find(have, id) orelse return d.refuse(error.NotFound, "{s} isn't installed", .{id});
    const found = plugins.licenses.read(a, d.io(), one.folder, one.title) catch |err| return d.refuse(error.Failed, "{s}'s licences can't be read: {t}", .{ one.title, err });
    return .from(try a.dupe(W.PluginLicense, found));
}

pub const Read = skry.Result(C.BootError, C.PackageFile);

pub fn readPackageLater(d: *Daemon, path: []const u8, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    rt.resolve(resolver, Read.from(readPackage(d, arena.allocator(), rt.holding(&resolver), path) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| e,
    }));
}

fn readPackage(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator, path: []const u8) (Error || error{OutOfMemory})!C.PackageFile {
    var why: Why = .{ .a = a };
    const p = open(a, d.io(), &d.unit, path, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(d, &why);
    const def = &p.definition;
    const c = try get(d, a, try d.settings.repositories(a));
    const from = try installs.havingFile(a, &c, def.id, &p.sha256);
    const off = if (from) |x| plugins.Index.disabled(c.stockOf(x).?, &p.sha256) else null;
    const have = try plugins.Package.installed(a, &d.unit, d.io(), try d.options.roots.plugins(a), def.id);
    return .{
        .manifest = try manifestCopy(d, out_a, &try plugins.Manifest.of(a, def, &.{})),
        .repository = .from(if (from) |x| try out_a.dupe(u8, x) else null),
        .installed = .from(if (have) |x| try out_a.dupe(u8, x) else null),
        .disabled = .from(if (off) |t| try out_a.dupe(u8, t.why.slice()) else null),
    };
}

fn open(a: std.mem.Allocator, io: std.Io, api: *const @import("shared_units"), path: []const u8, why: *Why) Why.Error!plugins.Package {
    if (!std.fs.path.isAbsolute(path)) return why.fail("enter a full path, like C:\\games\\mine.wrp", .{});
    var text: []const u8 = "";
    return plugins.Package.read(a, api, io, path, &text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s}", .{text});
}

fn package(a: std.mem.Allocator, io: std.Io, c: *const catalog.Catalog, place: installs.Place, path: []const u8, why: *Why) Why.Error![]const installs.Change {
    const p = try open(a, io, place.api, path, why);
    return installs.addPackage(a, io, c, place, &p, why);
}

/// Updates `one` or every plugin. Stops at the first failure.
fn update(a: std.mem.Allocator, io: std.Io, c: *const catalog.Catalog, place: installs.Place, one: ?[]const u8, why: *Why) Why.Error![]const installs.Change {
    var done: std.ArrayList(installs.Change) = .empty;
    var problem: ?[]const u8 = null;
    for (try installs.installed(a, place.api, io, place.plugins)) |have| {
        if (one) |id| if (!std.mem.eql(u8, have.id, id)) continue;
        const record = have.record orelse if (one != null) return why.fail("{s} was put there by hand, so it isn't updated", .{have.id}) else continue;
        const from = record.repository orelse if (one != null) return why.fail("{s} was installed from a file, so it isn't updated", .{have.id}) else continue;
        const stock = c.stockOf(from) orelse if (one != null) return why.fail("{s} is from {s}, which isn't one of your repositories", .{ have.id, from }) else continue;
        const newest = plugins.Index.pick(plugins.Index.find(stock, have.id) orelse {
            if (problem == null) problem = c.problemOf(from);
            continue;
        }, null) orelse continue;
        if (!plugins.older(have.version, newest.manifest.plugin.version.slice())) continue;
        try done.appendSlice(a, try installs.add(a, io, c, place, have.id, null, null, record.essential, why));
    }
    if (done.items.len == 0) if (problem) |text| return why.fail("{s}", .{text});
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
    const c = get(d, a, &.{}) catch return resolver.fail(.internal);
    const found = d.knownGames(a) catch return resolver.fail(.internal);
    rt.resolve(resolver, Games.from(asPluginGames(a, rt.holding(&resolver), &c, found, game) catch return resolver.fail(.internal)));
}

/// Adds the site's ids to `list`, which the resolver holds.
pub fn updateIdsLater(d: *Daemon, list: []W.PluginGame, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = get(d, a, &.{}) catch return resolver.fail(.internal);
    if (c.missing) |reason| return rt.resolve(resolver, Games.from(asCatalog(d.refuse(error.Failed, "{s}", .{reason}))));
    for (list) |*g| updateIds(a, rt.holding(&resolver), c.games, g) catch return resolver.fail(.internal);
    rt.resolve(resolver, Games.from(skry.Slice(W.PluginGame).from(list)));
}

fn updateIds(a: std.mem.Allocator, out_a: std.mem.Allocator, text: []const u8, g: *W.PluginGame) error{OutOfMemory}!void {
    const listed = try a.alloc([]const u8, g.ids.len);
    for (g.ids.slice(), listed) |id, *to| to.* = id.slice();
    const ids = try stores.catalog.allIds(a, text, listed);
    const out = try out_a.alloc(skry.String, ids.len);
    for (ids, out) |id, *to| to.* = .from(try out_a.dupe(u8, id));
    g.ids = .from(out);
}

fn asPluginGames(a: std.mem.Allocator, out_a: std.mem.Allocator, c: *const catalog.Catalog, all: []const W.Install, first: []const u8) error{OutOfMemory}!skry.Slice(W.PluginGame) {
    var out: std.ArrayList(W.PluginGame) = .empty;
    for ([_]bool{ true, false }) |is_first| for (all) |install| {
        if (std.mem.eql(u8, install.id.slice(), first) != is_first) continue;
        const here = try hereOf(a, c, install, install.launch.gameExe.optional());
        var listed: std.ArrayList([]const u8) = .empty;
        // Added games have an id only this PC knows
        for (here.ids) |id| if (!std.mem.startsWith(u8, id, "local.")) try listed.append(a, id);
        const all_ids = try stores.catalog.allIds(a, c.games, listed.items);
        const ids = try out_a.alloc(skry.String, all_ids.len);
        for (all_ids, ids) |id, *to| to.* = .from(try out_a.dupe(u8, id));
        const exes = try out_a.alloc(skry.String, @intFromBool(here.exe.len > 0));
        for (exes) |*x| x.* = .from(try out_a.dupe(u8, here.exe));
        try out.append(out_a, .{
            .family = .empty,
            .platforms = .empty,
            .name = .from(try out_a.dupe(u8, install.name.optional() orelse std.fs.path.stem(here.exe))),
            .exes = .from(exes),
            .ids = .from(ids),
            .engine = .from(if (here.engine) |e| try out_a.dupe(u8, e) else null),
            .features = .empty,
            .without = .empty,
        });
    }
    return .from(out.items);
}

pub const GameChanged = skry.Result(W.CatalogError, skry.Slice(W.PluginChange));

pub fn installForLater(d: *Daemon, id: []const u8, resolver: rt.Resolver) void {
    changeForLater(d, .{ .install = .{ .id = id } }, resolver);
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

/// Only repositories in use, so a slow unused one never delays a game.
fn usedOf(d: *Daemon, a: std.mem.Allocator, place: installs.Place) error{OutOfMemory}![]const Repository.Added {
    const have = try installs.installed(a, &d.unit, d.io(), place.plugins);
    var out: std.ArrayList(Repository.Added) = .empty;
    for (try d.settings.repositories(a)) |r| for (have) |i| {
        const record = i.record orelse continue;
        if (!record.isFrom(r.address)) continue;
        try out.append(a, r);
        break;
    }
    return out.items;
}

/// Runs before a game starts. Failures are only logged.
pub fn updateFor(d: *Daemon, install: W.Install, exe: ?[]const u8) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = d.io();
    d.changing_plugins.lock(io) catch return;
    defer d.changing_plugins.unlock(io);
    d.work.begin(.checking, "", "");
    defer d.work.end();
    const place = placeOf(d, a) catch return;
    const c = get(d, a, usedOf(d, a, place) catch return) catch return;
    const outcome = installs.prepare(a, io, &c, place, hereOf(a, &c, install, exe) catch return, true) catch return;
    for (outcome.changes) |x| log.info("{s} {s}{s}{s}, for {s}", .{ x.id, x.version orelse "taken out", if (x.was != null) ", was " else "", x.was orelse "", install.id.slice() });
    for (outcome.problems) |p| log.warn("{s}", .{p});
    if (outcome.changes.len > 0) {
        d.reload();
        d.changes.mark(.plugins);
    }
}

const tests = struct {
    test "a game's engine is the site's, else a tag's, by any of its ids, else the one found" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = "{\"games\":{\"one\":{\"engine\":\"fdk\"},\"two\":{}},\"ids\":{\"steam.1\":\"one\",\"gog.2\":\"one\",\"steam.3\":\"two\",\"gog.4\":\"two\"}}";
        var list = [1]W.Install{std.mem.zeroes(W.Install)};
        list[0].id = .from("gog.2");
        try std.testing.expectEqualStrings("fdk", (try siteEngine(a, text, &list[0])).?);
        list[0].id = .from("local.one-1");
        try std.testing.expectEqual(null, try siteEngine(a, text, &list[0]));
        list[0].game = .from("steam.1");
        try std.testing.expectEqualStrings("fdk", (try siteEngine(a, text, &list[0])).?);
        list[0].id = .from("gog.2");
        list[0].game = .from(null);
        const tags = [_]plugins.games.Tag{.{ .name = "One", .platforms = .full, .ids = &.{ "steam.1", "steam.3" }, .engine = "nts" }};
        const unity: W.EngineInfo = .{ .id = .from("unity"), .label = .empty, .variant = .empty, .version = .from("2021.3"), .file = .empty };
        for ([_][]const u8{ "gog.2", "gog.4", "steam.5" }, [_][]const u8{ "fdk", "nts", "unity" }) |id, engine| {
            list[0].id = .from(id);
            list[0].engine = .from(unity);
            try stateEngine(a, &tags, text, &list[0]);
            try std.testing.expectEqualStrings(engine, list[0].engine.get().?.id.slice());
        }
        try std.testing.expectEqualStrings("2021.3", list[0].engine.get().?.version.optional().?);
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
        const c: catalog.Catalog = .{ .plugins = catalog.Catalog.none.plugins, .games = "{\"games\":{},\"ids\":{\"steam.1\":\"one\",\"gog.2\":\"one\",\"steam.3\":\"other\"}}" };
        const found = (try asPluginGames(a, a, &c, &.{ one, mine }, "local.mine-1")).slice();
        try std.testing.expectEqualStrings("Mine", found[0].name.slice());
        try std.testing.expectEqual(0, found[0].ids.len);
        try std.testing.expectEqualStrings("one", found[1].name.slice());
        try std.testing.expectEqualStrings("one.exe", found[1].exes.slice()[0].slice());
        try std.testing.expectEqualStrings("one", found[1].ids.slice()[0].slice());
        try std.testing.expectEqualStrings("gog.2", found[1].ids.slice()[1].slice());
        try std.testing.expectEqualStrings("steam.1", found[1].ids.slice()[2].slice());
        try std.testing.expectEqual(3, found[1].ids.len);
        try std.testing.expectEqualStrings("unity", found[1].engine.slice());
    }
};

test {
    _ = tests;
}
