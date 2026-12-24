//! Every plugin's settings, saved in `Chosen`. Changes are sent to listeners and key bindings.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const lib = @import("host_input");
const wraith = @import("wraith");
const Input = @import("../input/Input.zig");
const Log = @import("shared_log");
const Chosen = @import("../player/Chosen.zig");
const Declared = @import("Declared.zig");
const Field = @import("Field.zig");
const PluginSettings = @import("PluginSettings.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Scope = Declared.Scope;

const Store = @This();

a: std.mem.Allocator,

log: *Log,

/// Has the bindings that follow keys.
input: *Input,

/// Where they're saved.
chosen: *Chosen,

/// Guards everything below. Never calls anything while held.
lock: os.sync.Mutex = .{},

/// Running plugins' that have any.
all: std.ArrayList(*Entry) = .empty,
watches: Things.Watches(PluginSettings.Heard) = .{},

/// Settings plugins say don't work here, the newest last.
disabled: std.ArrayList(*Disabled) = .empty,

/// One plugin's.
pub const Entry = struct {
    declared: *Declared,
};

/// A `[]Chord` one, good while its plugin is.
pub const Key = struct {
    group: *const Declared.Group,
    field: *const Declared.Field,
};

/// Once no plugin's left.
pub fn deinit(s: *Store) void {
    std.debug.assert(s.all.items.len == 0);
    s.all.deinit(s.a);
    s.watches.deinit(s.a);
    s.disabled.deinit(s.a);
}

/// One plugin's word that a setting doesn't work in this game.
const Disabled = struct {
    thing: Things.Thing,
    store: *Store,

    /// Has its text.
    arena: std.heap.ArenaAllocator,
    name: W.SettingName,
    why: []const u8,

    pub fn drop(d: *Disabled) void {
        d.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const d = t.as(Disabled);
        const s = d.store;
        const g = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            _ = s.disabled.orderedRemove(std.mem.findScalar(*Disabled, s.disabled.items, d).?);
            break :blk s.redo(d.name);
        };
        if (g) |x| s.changed(x);
    }

    fn destroy(t: *Things.Thing) void {
        const d = t.as(Disabled);
        const a = d.store.a;
        d.arena.deinit();
        a.destroy(d);
    }

    fn isOf(d: *const Disabled, plugin: []const u8, group: []const u8, setting: []const u8) bool {
        return std.mem.eql(u8, d.name.plugin.slice(), plugin) and std.mem.eql(u8, d.name.group.slice(), group) and std.mem.eql(u8, d.name.setting.slice(), setting);
    }
};

/// Until it's dropped.
pub fn disable(s: *Store, things: *Things, name: W.SettingName, why: []const u8) error{ OutOfMemory, Closing }!*Disabled {
    const d = try s.a.create(Disabled);
    d.* = .{ .thing = .{ .things = things, .end = Disabled.end, .destroy = Disabled.destroy }, .store = s, .arena = .init(s.a), .name = undefined, .why = "" };
    errdefer Disabled.destroy(&d.thing);
    const a = d.arena.allocator();
    d.name = .{ .plugin = .from(try a.dupe(u8, name.plugin.slice())), .group = .from(try a.dupe(u8, name.group.slice())), .setting = .from(try a.dupe(u8, name.setting.slice())) };
    d.why = try a.dupe(u8, why);
    const g = blk: {
        s.lock.lock();
        defer s.lock.unlock();
        try s.disabled.ensureUnusedCapacity(s.a, 1);
        try things.add(&d.thing);
        s.disabled.appendAssumeCapacity(d);
        break :blk s.redo(d.name);
    };
    if (g) |x| s.changed(x);
    return d;
}

/// The newest reason `plugin`'s setting can't be used. Under the lock.
fn whyNot(s: *const Store, plugin: []const u8, group: []const u8, setting: []const u8) ?[]const u8 {
    var i = s.disabled.items.len;
    while (i > 0) {
        i -= 1;
        const d = s.disabled.items[i];
        if (d.isOf(plugin, group, setting)) return d.why;
    }
    return null;
}

/// Its value again, as whether it's disabled changed. Its group, if it's loaded. Under the lock.
fn redo(s: *Store, name: W.SettingName) ?*Declared.Group {
    const e = s.entryOf(name.plugin.slice()) orelse return null;
    const g = e.declared.group(name.group.slice()) orelse return null;
    const f = g.field(name.setting.slice()) orelse return null;
    f.disabled = s.whyNot(e.declared.id, g.name, f.as.name);
    g.rebuild() catch s.log.print(.err, e.declared.id, "out of memory for {s}", .{g.name});
    return g;
}

/// Adds a plugin with its saved settings. Takes over `declared`.
pub fn add(s: *Store, declared: *Declared) error{OutOfMemory}!*Entry {
    errdefer declared.destroy();
    try s.load(declared);
    const e = try s.a.create(Entry);
    errdefer s.a.destroy(e);
    e.* = .{ .declared = declared };
    {
        s.lock.lock();
        defer s.lock.unlock();
        try s.all.ensureUnusedCapacity(s.a, 1);
        for (declared.groups) |*g| {
            var any = false;
            for (g.fields) |*f| {
                f.disabled = s.whyNot(declared.id, g.name, f.as.name);
                any = any or f.disabled != null;
            }
            if (any) try g.rebuild();
        }
        s.all.appendAssumeCapacity(e);
    }
    s.told(null);
    return e;
}

/// Removes it and its dependents.
pub fn remove(s: *Store, e: *Entry) void {
    {
        s.lock.lock();
        defer s.lock.unlock();
        _ = s.all.orderedRemove(std.mem.indexOfScalar(*Entry, s.all.items, e).?);
    }
    e.declared.destroy();
    s.a.destroy(e);
    s.told(null);
}

/// Under the lock.
fn entryOf(s: *Store, plugin: []const u8) ?*Entry {
    for (s.all.items) |e| if (std.mem.eql(u8, e.declared.id, plugin)) return e;
    return null;
}

// Changes

pub const Change = union(enum) { value: W.SettingValue, reset, scope: Scope };

pub const Error = error{ OutOfMemory, NotFound, Invalid };

/// One setting, as anyone may.
pub fn change(s: *Store, at: W.SettingName, to: Change) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.a);
    defer arena.deinit();
    const g = blk: {
        s.lock.lock();
        defer s.lock.unlock();
        const e = s.entryOf(at.plugin.slice()) orelse return error.NotFound;
        const g = e.declared.group(at.group.slice()) orelse return error.NotFound;
        const f = g.field(at.setting.slice()) orelse return error.NotFound;
        switch (to) {
            .value => |v| try s.put(e, g, f, try Declared.edited(g, arena.allocator(), f, v)),
            .reset => try s.put(e, g, f, null),
            .scope => |x| {
                if (x != .global and x != .game) return error.Invalid;
                if (f.scope() == x) return;
                try s.chosen.write(.{ .in = .all, .path = &.{ "settings", e.declared.id, "scopes", g.name, f.as.name } }, if (x == .game) "\"game\"" else "\"global\"");
                f.picked = x;
            },
        }
        try g.rebuild();
        break :blk g;
    };
    s.changed(g);
}

/// All of `g` that differs from how it is, from its plugin's own code.
pub fn set(s: *Store, e: *Entry, g: *Declared.Group, to: dyn.Value) Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.a);
    defer arena.deinit();
    const a = arena.allocator();
    {
        s.lock.lock();
        defer s.lock.unlock();
        var any = false;
        for (g.fields) |*f| {
            const now = try Field.textOf(a, g.value.value.field(f.index) catch continue);
            const next = try Field.textOf(a, to.field(f.index) catch continue);
            if (std.mem.eql(u8, now, next)) continue;
            try s.put(e, g, f, next);
            any = true;
        }
        if (!any) return;
        try g.rebuild();
    }
    s.changed(g);
}

/// Under the lock.
fn put(s: *Store, e: *Entry, g: *const Declared.Group, f: *Declared.Field, text: ?[]const u8) error{OutOfMemory}!void {
    const game = f.scope() == .game;
    try f.put(game, text);
    try s.chosen.write(.{ .in = if (game) .game else .all, .path = &.{ "settings", e.declared.id, "values", g.name, f.as.name } }, text);
}

fn changed(s: *Store, g: *const Declared.Group) void {
    s.input.keysChanged();
    s.told(g);
}

/// Notifies listeners of `g`, or every listener for null, when plugins are added or removed.
fn told(s: *Store, g: ?*const Declared.Group) void {
    s.watches.tell(g, PluginSettings.Heard.isOf);
}

/// The keys it is now, in `a`.
pub fn keysOf(s: *Store, a: std.mem.Allocator, k: Key) error{OutOfMemory}![]const lib.Chord {
    s.lock.lock();
    defer s.lock.unlock();
    return Declared.keysOf(a, k.group, k.field);
}

/// Reads the saved values for `d`.
fn load(s: *Store, d: *Declared) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(s.a);
    defer arena.deinit();
    const a = arena.allocator();
    for (d.groups) |*g| {
        for (g.fields) |*f| {
            const values = [_][]const u8{ "settings", d.id, "values", g.name, f.as.name };
            try f.put(false, try s.chosen.read(a, .{ .in = .all, .path = &values }));
            try f.put(true, try s.chosen.read(a, .{ .in = .game, .path = &values }));
            const picked = try s.chosen.read(a, .{ .in = .all, .path = &.{ "settings", d.id, "scopes", g.name, f.as.name } }) orelse continue;
            f.picked = std.meta.stringToEnum(Scope, std.mem.trim(u8, picked, "\""));
        }
        try g.rebuild();
    }
}

/// Every plugin's, as they're shown, in `a`.
pub fn list(s: *Store, a: std.mem.Allocator) error{OutOfMemory}![]W.SettingGroup {
    var out: std.ArrayList(W.SettingGroup) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    const all = try a.dupe(*Entry, s.all.items);
    std.mem.sort(*Entry, all, {}, struct {
        fn before(_: void, x: *Entry, y: *Entry) bool {
            const order = std.ascii.orderIgnoreCase(x.declared.title, y.declared.title);
            return if (order == .eq) std.mem.lessThan(u8, x.declared.id, y.declared.id) else order == .lt;
        }
    }.before);
    for (all) |e| try e.declared.shown(a, &out);
    return out.items;
}

test {
    _ = PluginSettings;
    _ = @import("tests.zig");
}
