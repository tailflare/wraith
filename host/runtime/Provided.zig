//! `Wraith.Plugins` for one plugin. Provided objects are guarded, so dropping one refuses calls and waits out those running.

const std = @import("std");
const os = @import("lib_os");
const skry_rt = @import("skry_rt");
const lang = @import("skry_lang");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const skry = wraith.skry;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Packages = @import("Packages.zig");
const Plugin = @import("Plugin.zig");
const Plugins = @import("Plugins.zig");
const Things = @import("Things.zig");
const Locating = @import("Locating.zig");

const Provided = @This();

const log = std.log.scoped(.plugins);

plugin: *Plugin,

/// The owner of what it provides.
things: *Things,

/// Each provided object's guards, freed with it, as its dependents may hold the object till then.
guarded: std.ArrayList(*Guarded) = .empty,

lock: os.sync.Mutex = .{},

/// A provided object's own owner, under its plugin's, with guards for it.
const Guarded = struct {
    owner: rt.Owner,
    guards: *skry_rt.Guards,
};

/// Once nothing of its dependents' runs.
pub fn deinit(p: *Provided) void {
    const a = p.plugin.host.a;
    for (p.guarded.items) |g| {
        g.guards.drop();
        a.destroy(g);
    }
    p.guarded.deinit(a);
}

/// What one plugin gives, the newest of a trait counting.
pub const List = Things.Newest(Given, unheard);

const Given = struct {
    /// Its trait's. The name's its code's own.
    of: Skry.TypeId,

    it: Skry.Any,
};

fn unheard(_: ?Given) void {}

fn isNamed(name: []const u8, g: Given) bool {
    return std.mem.eql(u8, name, g.of.name.slice());
}

pub fn provide(p: *Provided, T: Skry.TypeId, it: Skry.Any) Skry.Owned {
    if (it.table == null) return .none;
    const g = p.guard(T, it) catch |err| {
        log.warn("{s} can't provide {s}: {t}", .{ p.plugin.id, T.name.slice(), err });
        return .none;
    };
    const said = p.plugin.provided.say(p.things, .{ .of = T, .it = g.it }) catch {
        skry_rt.close(&g.guarded.owner);
        return .none;
    };
    return .from(Provision.create(p.plugin.host.a, p.things, said, g.guarded) catch {
        said.drop();
        skry_rt.close(&g.guarded.owner);
        return .none;
    });
}

/// `it`, wrapped so calls into it stop once its own owner closes.
fn guard(p: *Provided, T: Skry.TypeId, it: Skry.Any) !struct { it: Skry.Any, guarded: *Guarded } {
    const l = &p.plugin.lifetime;
    const a = p.plugin.host.a;
    const seen = l.managed.checked orelse return error.NoSkry;
    const decl = seen.unit.find(T.name.slice()) orelse return error.NotDeclared;
    const g = try a.create(Guarded);
    errdefer a.destroy(g);
    g.* = .{ .owner = .{ .parent = &l.owner }, .guards = undefined };
    g.guards = try skry_rt.Guards.create(a, seen.unit, seen.variant, &g.owner);
    errdefer g.guards.drop();
    g.guards.around = l.guards.around;
    const wrapped = try g.guards.make(.{ .trait = decl }, .{ @intFromPtr(it.self), @intFromPtr(it.table) });
    p.lock.lock();
    defer p.lock.unlock();
    try p.guarded.append(a, g);
    return .{ .it = .{ .self = @ptrFromInt(wrapped[0]), .table = @ptrFromInt(wrapped[1]) }, .guarded = g };
}

/// What `provide` gives: ending it stops what it provided being got, and calls into it.
const Provision = struct {
    thing: Things.Thing,
    a: std.mem.Allocator,
    said: *List.Said,
    guarded: *Guarded,

    fn create(a: std.mem.Allocator, things: *Things, said: *List.Said, guarded: *Guarded) error{ OutOfMemory, Closing }!*Provision {
        const x = try a.create(Provision);
        errdefer a.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .a = a, .said = said, .guarded = guarded };
        try things.add(&x.thing);
        return x;
    }

    pub fn drop(x: *Provision) void {
        x.thing.drop();
    }

    /// Waits out calls into it.
    fn end(t: *Things.Thing) void {
        const x: *Provision = @alignCast(@fieldParentPtr("thing", t));
        x.said.drop();
        skry_rt.close(&x.guarded.owner);
    }

    fn destroy(t: *Things.Thing) void {
        const x: *Provision = @alignCast(@fieldParentPtr("thing", t));
        x.a.destroy(x);
    }
};

pub fn locate(p: *Provided, attribute: skry.String, by: W.DeclFinder) Skry.Owned {
    return .from(Locating.add(p.plugin, p.things, attribute.slice(), by));
}

pub fn get(p: *Provided, T: Skry.TypeId) Skry.Any {
    const name = T.name.slice();
    if (p.in(p.plugin, T, name)) |it| return it;
    for (p.plugin.depends) |d| if (p.in(d, T, name)) |it| return it;
    return .none;
}

fn in(p: *Provided, from: *Plugin, T: Skry.TypeId, name: []const u8) ?Skry.Any {
    const g = from.provided.find(name, isNamed) orelse return null;
    if (g.of.hash == T.hash) return g.it;
    var arena: std.heap.ArenaAllocator = .init(p.plugin.host.a);
    defer arena.deinit();
    var why: []const u8 = "out of memory";
    const b = p.bridgeTo(arena.allocator(), from, .{ T, g.of }, &why) catch |err| {
        if (err == error.OutOfMemory) why = "out of memory";
        log.warn("{s} can't get {s} from {s}: {s}", .{ p.plugin.id, name, from.id, why });
        return null;
    };
    return b.cross(Skry.Any, .new, name, g.it) catch |err| {
        log.warn("{s} can't get {s} from {s}: {t}", .{ p.plugin.id, name, from.id, err });
        return null;
    };
}

/// A library's unit as one plugin sees it.
const Side = struct { name: []const u8, unit: *const lang.Unit, variant: usize };

/// The bridge from the library with trait `of[0]` as `p`'s code was built with it, its old side, to `from`'s `of[1]`.
/// `why` is in `a`.
fn bridgeTo(p: *Provided, a: std.mem.Allocator, from: *Plugin, of: [2]Skry.TypeId, why: *[]const u8) error{ OutOfMemory, Failed }!*skry_rt.Bridge {
    const mine = try sideOf(a, p.plugin, of[0], why);
    const theirs = try sideOf(a, from, of[1], why);
    const found = try p.plugin.host.bridges.between(a, .{ .unit = mine.unit, .variant = mine.variant }, .{ .unit = theirs.unit, .variant = theirs.variant }, why) orelse return error.Failed;
    if (found.first != .old) return fail(a, why, "it needs a newer {s}", .{mine.name});
    return found.bridge;
}

/// The library `plugin`'s code has trait `T` from.
fn sideOf(a: std.mem.Allocator, plugin: *Plugin, T: Skry.TypeId, why: *[]const u8) error{ OutOfMemory, Failed }!Side {
    const name = T.name.slice();
    const c = plugin.checked orelse return fail(a, why, "{s} has no Skry library", .{plugin.id});
    const seen = c.seen() orelse return fail(a, why, "{s} can't run its Skry", .{plugin.id});
    const u = seen.unit;
    const d = u.find(name) orelse return fail(a, why, "{s} has no {s}", .{ plugin.id, name });
    if (u.decl(d).hash != T.hash) return fail(a, why, "{s}'s code wasn't built with the {s} it has", .{ plugin.id, name });
    const library = u.libraries[u.libraryOf(d) orelse return .{ .name = c.sources.name, .unit = u, .variant = seen.variant }].name;
    for (c.sources.libraries) |l| if (std.mem.eql(u8, l.name, library)) {
        const has = l.unit orelse break;
        return .{ .name = l.name, .unit = has, .variant = try variantLike(a, u, seen.variant, has) orelse return fail(a, why, "{s} doesn't support this game", .{library}) };
    };
    return fail(a, why, "{s} can't read {s}", .{ plugin.id, library });
}

/// `to`'s variant with the same platform and tags as `from`'s `v`.
fn variantLike(a: std.mem.Allocator, from: *const lang.Unit, v: usize, to: *const lang.Unit) error{OutOfMemory}!?usize {
    const x = from.variants[v];
    const tags = try a.alloc([]const u8, x.tags.len);
    for (x.tags, from.targets, tags) |t, targets, *name| name.* = targets.tags[t].name;
    return to.variant(x.platform, tags);
}

fn fail(a: std.mem.Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, Failed } {
    why.* = try std.fmt.allocPrint(a, fmt, args);
    return error.Failed;
}

// Everyone's

pub fn list(p: *Provided) Skry.Promise(skry.Slice(W.PluginInfo)) {
    return p.plugin.host.plugins.list();
}

pub fn set(p: *Provided, id: skry.String, on: bool) Skry.Promise(W.PluginError) {
    return p.plugin.host.plugins.set(id, on);
}

pub fn writePackage(p: *Provided, path: skry.String, files: skry.ConstSlice(W.FileData)) Skry.Promise(W.PackageError) {
    return p.plugin.host.plugins.writePackage(path, files);
}

pub fn readPackage(p: *Provided, path: skry.String) Skry.Promise(Packages.Result) {
    return p.plugin.host.plugins.readPackage(path);
}

pub fn installPackage(p: *Provided, path: skry.String) Skry.Promise(W.PackageError) {
    return p.plugin.host.plugins.installPackage(path);
}

pub fn available(p: *Provided) Skry.Promise(Plugins.Control.Listed) {
    return p.plugin.host.plugins.available();
}

pub fn install(p: *Provided, id: skry.String) Skry.Promise(Plugins.Control.Changed) {
    return p.plugin.host.plugins.install(id);
}

pub fn update(p: *Provided, id: skry.String) Skry.Promise(Plugins.Control.Changed) {
    return p.plugin.host.plugins.update(id);
}

pub fn uninstall(p: *Provided, id: skry.String) Skry.Promise(Plugins.Control.Changed) {
    return p.plugin.host.plugins.uninstall(id);
}

pub fn work(p: *Provided) Skry.Promise(W.PluginWork) {
    return p.plugin.host.plugins.work();
}

pub fn changes(p: *Provided, from: u64) Skry.Promise(W.PluginsChanged) {
    return p.plugin.host.plugins.changes(from);
}

pub fn reload(p: *Provided, id: skry.String) Skry.Promise(W.PluginError) {
    return p.plugin.host.plugins.reload(id);
}
