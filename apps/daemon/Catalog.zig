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

fn changesOf(a: std.mem.Allocator, from: []const installs.Change) error{OutOfMemory}!skry.Slice(C.PluginChange) {
    const out = try a.alloc(C.PluginChange, from.len);
    for (from, out) |x, *o| o.* = .{ .id = .from(try a.dupe(u8, x.id)), .version = .from(if (x.version) |v| try a.dupe(u8, v) else null), .was = .from(if (x.was) |v| try a.dupe(u8, v) else null) };
    return .from(out);
}

pub const Available = skry.Result(C.BootError, skry.Slice(C.CatalogPlugin));

pub fn availableLater(d: *Daemon, game: ?[]const u8, resolver: rt.Resolver) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    rt.resolve(resolver, Available.from(available(d, arena.allocator(), rt.holding(&resolver), game) catch |err| switch (err) {
        error.OutOfMemory => return resolver.fail(.internal),
        else => |e| e,
    }));
}

fn available(d: *Daemon, a: std.mem.Allocator, out_a: std.mem.Allocator, game: ?[]const u8) (Error || error{OutOfMemory})!skry.Slice(C.CatalogPlugin) {
    var why: Why = .{ .a = a };
    const c = get(d, a, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(d, &why);
    const here: ?Here = if (game) |id| try hereOf(a, &c, try d.installOf(a, id), null) else null;
    const place = placeOf(d, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    const have = try installs.installed(a, d.io(), place.plugins);
    var out: std.ArrayList(C.CatalogPlugin) = .empty;
    for (c.plugins.plugins.slice()) |*p| {
        const r = plugins.Index.pick(p, null) orelse continue;
        if (here) |h| if (try catalog.essentials.fit(a, &r.manifest, h) == null) continue;
        const m = &r.manifest;
        const installed: ?[]const u8 = for (have) |i| {
            if (std.mem.eql(u8, i.id, p.id.slice())) break try out_a.dupe(u8, i.version);
        } else null;
        try out.append(out_a, .{
            .id = .from(try out_a.dupe(u8, p.id.slice())),
            .title = .from(try out_a.dupe(u8, m.plugin.title.slice())),
            .summary = .from(if (m.plugin.summary.optional()) |s| try out_a.dupe(u8, s) else null),
            .version = .from(try out_a.dupe(u8, m.version.slice())),
            .installed = .from(installed),
            .essential = p.essential,
        });
    }
    return .from(out.items);
}

pub const Changed = skry.Result(C.BootError, skry.Slice(C.PluginChange));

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
    rt.resolve(resolver, C.BootError.from(uninstall(d, arena.allocator(), id)));
}

fn uninstall(d: *Daemon, a: std.mem.Allocator, id: []const u8) Error!void {
    const io = d.io();
    d.changing_plugins.lock(io) catch return error.Failed;
    defer d.changing_plugins.unlock(io);
    var why: Why = .{ .a = a };
    const place = placeOf(d, a) catch return error.Failed;
    installs.remove(a, io, place, id, &why) catch |err| return if (err == error.OutOfMemory) error.Failed else refuse(d, &why);
    log.info("{s} uninstalled", .{id});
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
}
