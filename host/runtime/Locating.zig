//! Where what a plugin's Skry declares is: its given functions, `At`, `Managed`, and plugins' own `[Locates]` attributes.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Addresses = @import("Addresses.zig");
const Calls = @import("game/Calls.zig");
const conversions = @import("scene/conversions.zig");
const Game = @import("game/Game.zig");
const Lifetime = @import("Lifetime.zig");
const Plugin = @import("Plugin.zig");
const PluginManaged = @import("game/PluginManaged.zig");
const Seen = @import("PluginSkry.zig").Checked.Seen;
const SkryTypes = @import("types/SkryTypes.zig");
const Things = @import("Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Unit = lang.Unit;

const Locating = @This();

const gpa = usage.heap.named("locating");

/// Null in tests, which only have `given`.
lifetime: ?*Lifetime,

/// Its library's functions for those declared without code.
given: std.hash_map.Auto(Unit.DeclId, usize) = .empty,

/// Each attribute it uses that a plugin finds, under `lock`.
asked: std.ArrayList(*Asked) = .empty,

/// Every plugin finding an attribute, and everything asking, under `lock`. There's only one game.
var lock: os.sync.Mutex = .{};
var finders: std.ArrayList(*Finder) = .empty;
var asking: std.ArrayList(*Locating) = .empty;

/// What a `[Locates]` attribute's generated `setLocator` takes, in every language.
const Locate = *const fn (context: ?*anyopaque, name: [*:0]const u8, where: *const anyopaque, slot: *usize) callconv(.c) usize;

const SetLocator = *const fn (context: ?*anyopaque, locate: Locate) callconv(.c) void;

/// An attribute a plugin finds, as one other uses it. The context of its generated code's locator.
const Asked = struct {
    by: *Locating,

    /// Its full name, held by the unit using it.
    attribute: []const u8,

    /// Already logged that nothing finds it.
    said: os.atomic.Value(bool) = .init(false),
};

/// A plugin finding one of its own attributes, until it drops it or stops.
const Finder = struct {
    thing: Things.Thing,
    plugin: *Plugin,

    /// Its full name, a copy.
    attribute: []const u8,

    by: Things.Callback(W.DeclFinder),

    /// What it found that's ours to hold, by `keyOf`, under `lock`.
    found: std.array_hash_map.String(Held) = .empty,

    pub fn drop(f: *Finder) void {
        f.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const f = t.as(Finder);
        // First, as a running call can add to `found`
        f.by.end();
        {
            lock.lock();
            defer lock.unlock();
            _ = finders.orderedRemove(std.mem.indexOfScalar(*Finder, finders.items, f).?);
            f.plugin.lifetime.game.names.addresses.clear(f, .all);
        }
        for (f.found.keys(), f.found.values()) |key, h| {
            gpa.free(key);
            h.drop();
        }
        f.found.clearAndFree(gpa);
    }

    fn destroy(t: *Things.Thing) void {
        const f = t.as(Finder);
        gpa.free(f.attribute);
        gpa.destroy(f);
    }
};

/// Something found, until its finder or what uses it goes.
const Held = struct {
    user: *Locating,
    what: union(enum) { place: *Skry.FieldPlace, stub: *Calls.Stub },

    fn at(h: Held) usize {
        return switch (h.what) {
            .place => |p| @intFromPtr(p),
            .stub => |s| s.address(),
        };
    }

    fn drop(h: Held) void {
        switch (h.what) {
            .place => |p| gpa.destroy(p),
            .stub => |s| s.drop(),
        }
    }
};

/// `Plugins.locate`: has `plugin` find `attribute` for every plugin using it. It has to be its own, and found by nobody else.
pub fn add(plugin: *Plugin, things: *Things, attribute: []const u8, by: W.DeclFinder) ?*Finder {
    if (by.table == null or !declares(plugin, attribute)) return null;
    const f = gpa.create(Finder) catch return null;
    f.* = .{ .thing = .{ .things = things, .end = Finder.end, .destroy = Finder.destroy }, .plugin = plugin, .attribute = undefined, .by = .init(things, by) };
    f.attribute = gpa.dupe(u8, attribute) catch {
        f.by.forget();
        gpa.destroy(f);
        return null;
    };
    lock.lock();
    defer lock.unlock();
    const taken = for (finders.items) |x| {
        if (std.mem.eql(u8, x.attribute, attribute)) break true;
    } else false;
    if (taken) {
        plugin.host.log.print(.warn, plugin.id, "can't find {s}, as another plugin does", .{attribute});
    } else if (finders.ensureUnusedCapacity(gpa, 1)) |_| {
        if (things.add(&f.thing)) |_| {
            finders.appendAssumeCapacity(f);
            // What was missed is looked for again
            for (asking.items) |l| for (l.asked.items) |x| {
                if (!std.mem.eql(u8, x.attribute, attribute) or !uses(l, plugin)) continue;
                l.addresses().clear(x, .all);
                x.said.store(false, .monotonic);
            };
            return f;
        } else |_| {}
    } else |_| {}
    f.by.forget();
    gpa.free(f.attribute);
    gpa.destroy(f);
    return null;
}

/// Whether `l` can use what `finder` finds: it's the same plugin or one it depends on.
fn uses(l: *const Locating, finder: *Plugin) bool {
    const user = l.lifetime.?.provided.plugin;
    return user == finder or std.mem.indexOfScalar(*Plugin, user.depends, finder) != null;
}

/// Whether `attribute` is a `[Locates]` attribute in `plugin`'s own Skry, not a library's.
fn declares(plugin: *Plugin, attribute: []const u8) bool {
    const seen = plugin.lifetime.managed.checked orelse return false;
    const u = seen.unit;
    const d = u.decl(u.find(attribute) orelse return false);
    if (d.kind != .attribute or !d.kind.attribute.locates) return false;
    return u.files[d.source.file].library == null;
}

fn addresses(l: *Locating) *Addresses {
    return &l.lifetime.?.game.names.addresses;
}

/// Its library has loaded, whatever its language. What its generated code looks up is found here.
pub fn see(l: *Locating, library: anytype) void {
    const x = l.lifetime.?;
    if (library.find(*const @TypeOf(W.At.setLocator), W.At.set_locator_symbol)) |set| set(&x.game, Game.locate);
    if (library.find(*const @TypeOf(W.Managed.setLocator), W.Managed.set_locator_symbol)) |set| set(&x.managed, PluginManaged.locate);
    if (library.find(*const @TypeOf(W.InHost.setLocator), W.InHost.set_locator_symbol)) |set| set(null, conversions.locate);
    const seen = x.managed.checked orelse return;
    for (seen.unit.decls, 0..) |*d, i| l.seeOne(library, @fromBackingInt(@intCast(i)), d) catch return;
}

fn seeOne(l: *Locating, library: anytype, id: Unit.DeclId, d: *const Unit.Decl) error{OutOfMemory}!void {
    switch (d.kind) {
        .function => |k| if (k.found == .given) {
            const symbol = try gpa.dupeSentinel(u8, k.found.given, 0);
            defer gpa.free(symbol);
            if (library.find(*const anyopaque, symbol)) |at| try l.give(id, @intFromPtr(at));
        },
        .attribute => |k| if (k.locates and !isWraiths(d.name)) {
            const symbol = try std.fmt.allocPrintSentinel(gpa, "{s}_set_locator", .{d.name}, 0);
            defer gpa.free(symbol);
            std.mem.replaceScalar(u8, symbol, '.', '_');
            if (library.find(SetLocator, symbol)) |set| set(try l.askedFor(d.name), located);
        },
        else => {},
    }
}

fn isWraiths(name: []const u8) bool {
    return for ([_][]const u8{ "Wraith.At", "Wraith.Managed", "Wraith.InHost" }) |x| {
        if (std.mem.eql(u8, name, x)) break true;
    } else false;
}

/// Declared function `d` is at `at`.
pub fn give(l: *Locating, d: Unit.DeclId, at: usize) error{OutOfMemory}!void {
    try l.given.put(gpa, d, at);
}

/// Its code's going, with what it keeps addresses in.
pub fn forget(l: *Locating) void {
    l.given.clearRetainingCapacity();
    const x = l.lifetime orelse return;
    l.addresses().forget(&x.game.owner);
    while (l.takeHeld()) |h| {
        const f, const held = h;
        held.drop();
        const things = f.thing.things;
        f.thing.unref();
        things.finish();
    }
    lock.lock();
    defer lock.unlock();
    if (std.mem.indexOfScalar(*Locating, asking.items, l)) |i| _ = asking.swapRemove(i);
    if (asking.items.len == 0) asking.clearAndFree(gpa);
    if (finders.items.len == 0) finders.clearAndFree(gpa);
    for (l.asked.items) |a| gpa.destroy(a);
    l.asked.clearAndFree(gpa);
}

/// One thing found for it, and its finder, which stays till that's let go.
fn takeHeld(l: *Locating) ?struct { *Finder, Held } {
    lock.lock();
    defer lock.unlock();
    for (finders.items) |f| for (f.found.values(), 0..) |h, i| if (h.user == l) {
        gpa.free(f.found.keys()[i]);
        f.found.swapRemoveAt(i);
        f.thing.ref();
        f.thing.things.begin();
        return .{ f, h };
    };
    return null;
}

pub fn deinit(l: *Locating) void {
    l.forget();
    l.given.deinit(gpa);
}

/// The Skry of what has `id`, if it uses an attribute a plugin finds. Held till `unref`.
pub fn checkedOf(id: []const u8) ?Seen {
    lock.lock();
    defer lock.unlock();
    for (asking.items) |l| if (std.mem.eql(u8, l.lifetime.?.id, id)) {
        const seen = l.lifetime.?.managed.checked orelse return null;
        seen.checked.ref();
        return seen;
    };
    return null;
}

/// Where function or static `d` of `seen` is, or 0. Null while that can't be known. Saved in `slot`, which lasts as long as what it's for.
pub fn address(l: *Locating, seen: Seen, d: Unit.DeclId, slot: ?*usize) ?usize {
    if (slot) |s| switch (os.atomic.load(usize, s, .monotonic)) {
        0 => {},
        Addresses.missing => return 0,
        else => |at| return at,
    };
    const u = seen.unit;
    const x = u.decl(d);
    const attribute = &x.attributes[
        switch (switch (x.kind) {
            .function => |k| k.found,
            .static => |k| k.found,
            else => return 0,
        }) {
            .given => return l.given.get(d) orelse 0,
            .located => |i| i,
            else => return 0,
        }
    ];
    const scheme = u.decl(attribute.decl).name;
    if (std.mem.eql(u8, scheme, "Wraith.InHost")) return conversions.find(x.name) orelse 0;
    const its = l.lifetime orelse return 0;
    if (std.mem.eql(u8, scheme, "Wraith.At")) return its.game.find(x.name, (attribute.arg(0, seen.variant) orelse return 0).string, slot);
    if (std.mem.eql(u8, scheme, "Wraith.Managed")) return its.managed.find(x.name, (attribute.arg(0, seen.variant) orelse return 0).string, slot);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const where = (native(arena.allocator(), u, attribute, seen.variant) catch null) orelse return 0;
    return find(l.askedFor(scheme) catch return 0, seen, d, attribute, where, slot);
}

/// Where function or static `name` of `seen` is, as `address`.
pub fn addressNamed(l: *Locating, seen: Seen, name: []const u8) ?usize {
    return l.address(seen, seen.unit.find(name) orelse return 0, null);
}

/// Has one for each attribute, made as it's first asked for. `attribute` is held by the unit using it.
fn askedFor(l: *Locating, attribute: []const u8) error{OutOfMemory}!*Asked {
    lock.lock();
    defer lock.unlock();
    for (l.asked.items) |x| if (std.mem.eql(u8, x.attribute, attribute)) return x;
    try l.asked.ensureUnusedCapacity(gpa, 1);
    if (std.mem.indexOfScalar(*Locating, asking.items, l) == null) try asking.append(gpa, l);
    const x = try gpa.create(Asked);
    x.* = .{ .by = l, .attribute = attribute };
    l.asked.appendAssumeCapacity(x);
    return x;
}

/// The generated code's locator, on whatever thread first calls `name`.
fn located(context: ?*anyopaque, name: [*:0]const u8, where: *const anyopaque, slot: *usize) callconv(.c) usize {
    const x: *Asked = @ptrCast(@alignCast(context.?));
    const l = x.by.lifetime.?;
    const log = l.plugin.host.log;
    const decl = std.mem.span(name);
    const seen = l.managed.checked orelse {
        log.print(.err, l.id, "can't find {s}, as its Skry isn't checked", .{decl});
        return 0;
    };
    const d = seen.unit.find(decl) orelse {
        log.print(.err, l.id, "can't find {s}, as it's private to its file", .{decl});
        return 0;
    };
    const attribute = seen.unit.attribute(seen.unit.decl(d).attributes, x.attribute) orelse return 0;
    return find(x, seen, d, attribute, where, slot) orelse 0;
}

/// Has the plugin finding `x`'s attribute find `d`, or gives what it found before.
fn find(x: *Asked, seen: Seen, d: Unit.DeclId, attribute: *const Unit.Attribute, where: *const anyopaque, slot: ?*usize) ?usize {
    const l = x.by;
    const its = l.lifetime.?;
    const log = its.plugin.host.log;
    const name = seen.unit.decl(d).name;
    const f = finderFor(x, slot) orelse {
        if (!x.said.swap(true, .monotonic)) log.print(.warn, its.id, "can't find {s} yet, as no plugin it depends on finds {s}", .{ name, x.attribute });
        return 0;
    };
    defer f.thing.unref();
    // It ends once this has left
    if (!f.by.enter()) return null;
    defer f.by.leave();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const key = keyOf(arena.allocator(), its.id, name, attribute, seen.variant) catch return 0;
    {
        lock.lock();
        defer lock.unlock();
        if (f.found.get(key)) |h| return l.know(f, slot, h.at());
    }
    const at = blk: {
        const gave = ask(f, arena.allocator(), its, seen, d, where) orelse return null;
        const held: Held = .{ .user = l, .what = switch (gave) {
            .address => |at| break :blk at,
            .place => |p| .{ .place = p },
            .stub => |s| .{ .stub = s },
        } };
        lock.lock();
        // Another thread may have found it meanwhile
        const old = f.found.get(key);
        const is_added = old == null and if (addTo(f, key, held)) |_| true else |_| false;
        if (is_added) _ = l.know(f, slot, held.at());
        lock.unlock();
        if (is_added) return held.at();
        held.drop();
        break :blk if (old) |h| h.at() else 0;
    };
    lock.lock();
    defer lock.unlock();
    return l.know(if (at == 0) x else f, slot, at);
}

fn addTo(f: *Finder, key: []const u8, held: Held) error{OutOfMemory}!void {
    const copy = try gpa.dupe(u8, key);
    errdefer gpa.free(copy);
    try f.found.put(gpa, copy, held);
}

/// Under the lock.
fn know(l: *Locating, by: *const anyopaque, slot: ?*usize, at: usize) usize {
    if (slot) |s| l.addresses().put(s, .{ .user = &l.lifetime.?.game.owner, .by = by }, at);
    return at;
}

/// The plugin finding `x`'s attribute, if `x` can use it, with a reference. With none, `slot` is missed till one starts.
fn finderFor(x: *Asked, slot: ?*usize) ?*Finder {
    lock.lock();
    defer lock.unlock();
    for (finders.items) |f| {
        if (!std.mem.eql(u8, f.attribute, x.attribute) or !uses(x.by, f.plugin)) continue;
        f.thing.ref();
        return f;
    }
    _ = x.by.know(x, slot, 0);
    return null;
}

/// Tells apart what's found: what it's for, its name, and where, as a script can be edited to move it.
fn keyOf(a: std.mem.Allocator, id: []const u8, name: []const u8, attribute: *const Unit.Attribute, v: usize) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}\x00{s}", .{ id, name });
    for (0..attribute.args.len) |i| {
        try out.append(a, 0);
        if (attribute.arg(@intCast(i), v)) |value| try addTexts(a, &out, value);
    }
    return out.items;
}

fn addTexts(a: std.mem.Allocator, out: *std.ArrayList(u8), value: Unit.Value) error{OutOfMemory}!void {
    switch (value) {
        .string => |s| try out.print(a, "{s}\x00", .{s}),
        .items => |all| for (all) |x| try addTexts(a, out, x),
        else => {},
    }
}

/// What a finder gave, as it's held.
const Gave = union(enum) {
    /// 0 for nowhere.
    address: usize,

    place: *Skry.FieldPlace,
    stub: *Calls.Stub,
};

/// Null to ask again later. Once entered.
fn ask(f: *Finder, a: std.mem.Allocator, user: *Lifetime, seen: Seen, id: Unit.DeclId, where: *const anyopaque) ?Gave {
    const log = user.plugin.host.log;
    const u = seen.unit;
    const d = u.decl(id);
    const nowhere: Gave = .{ .address = 0 };
    var found: W.Located = .{ .plugin = .from(user.id), .decl = .from(d.name), .params = .empty, .result = undefined };
    (switch (d.kind) {
        .function => |x| SkryTypes.located(a, u, seen.variant, x.signature, &found),
        .static => |x| SkryTypes.locatedStatic(a, u, seen.variant, x.type, &found),
        else => unreachable,
    }) catch |err| {
        log.print(.err, user.id, "can't find {s}, as its types can't be described: {t}", .{ d.name, err });
        return nowhere;
    };
    const gave = f.by.invokeMethod("locate", .{ found, where }) orelse return null;
    switch (gave.get() orelse return nowhere) {
        .nowhere => log.print(.debug, user.id, "{s} can't find {s}", .{ f.plugin.id, d.name }),
        .address => |at| return .{ .address = at },
        .place => |x| {
            if (d.kind != .static) {
                log.print(.err, user.id, "can't find {s}, as {s} gave a field's place for a function", .{ d.name, f.plugin.id });
                return nowhere;
            }
            const p = gpa.create(Skry.FieldPlace) catch return nowhere;
            p.* = x;
            return .{ .place = p };
        },
        .call => |to| {
            var why: Game.Names.Problem = .init(a);
            const stub = f.plugin.lifetime.calls.stub(seen, id, to.run, &why) catch |err| {
                log.print(.err, user.id, "can't call {s}: {s}", .{ d.name, if (why.message().len > 0) why.message() else @errorName(err) });
                return nowhere;
            };
            return .{ .stub = stub };
        },
    }
    return nowhere;
}

/// `x`'s values as generated code has them, in `a`. Null if it isn't on variant `v`.
fn native(a: std.mem.Allocator, u: *const Unit, x: *const Unit.Attribute, v: usize) error{OutOfMemory}!?*const anyopaque {
    const fields = u.decl(x.decl).kind.attribute.fields;
    var size: usize = 0;
    const offsets = try a.alloc(usize, fields.len);
    for (fields, offsets) |f, *to| {
        const m = u.mem(f.type.?, v);
        to.* = std.mem.alignForward(usize, size, @intCast(m.alignment));
        size = to.* + @as(usize, @intCast(m.size));
    }
    const out = try a.alignedAlloc(u8, .@"16", @max(size, 1));
    @memset(out, 0);
    for (fields, offsets, 0..) |f, offset, i| {
        const value = x.arg(@intCast(i), v) orelse f.default orelse {
            if (u.resolved(f.type.?) == .optional) continue;
            return null;
        };
        dyn.fill.fill(a, .at(u, v, f.type.?, out.ptr + offset), value) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    }
    return out.ptr;
}

/// Calls `at`, a function of `plan`, as the plugin's own code if it `is_given`.
pub fn call(l: *Locating, is_given: bool, plan: *const dyn.Plan, at: usize, args: []const *const anyopaque, result: *anyopaque) void {
    const C = struct {
        plan: *const dyn.Plan,
        at: usize,
        args: []const *const anyopaque,
        result: *anyopaque,

        fn run(p: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(p));
            dyn.call(c.plan, c.at, c.args, c.result);
        }
    };
    var c: C = .{ .plan = plan, .at = at, .args = args, .result = result };
    if (is_given) if (l.lifetime) |x| if (x.guards.around) |g| return g.run(g.context, .{ .context = &c, .function = C.run });
    C.run(&c);
}
