//! Every plugin's settings, saved in `Chosen`. Changes are sent to listeners and key bindings.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const lib = @import("host_input");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Input = @import("../input/Input.zig");
const Log = @import("shared_log");
const Chosen = @import("../player/Chosen.zig");
const Declared = @import("Declared.zig");
const Field = @import("Field.zig");
const PluginSettings = @import("PluginSettings.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Scope = Declared.Scope;

const Store = @This();

a: std.mem.Allocator,

/// Makes `control`'s promises.
runtime: rt.Runtime,
log: *Log,

/// Has the bindings that follow keys.
input: *Input,

/// Where they're saved.
chosen: *Chosen,

/// Guards everything below. Never calls anything while held.
lock: os.sync.Mutex = .{},

/// Running plugins' that have any.
all: std.ArrayList(*Entry) = .empty,
watches: std.ArrayList(*PluginSettings.Watch) = .empty,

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
    std.debug.assert(s.all.items.len == 0 and s.watches.items.len == 0);
    s.all.deinit(s.a);
    s.watches.deinit(s.a);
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
        try s.all.append(s.a, e);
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
    s.lock.lock();
    defer s.lock.unlock();
    for (s.watches.items) |w| if (w.of == null or w.of.?.group == g) w.tell();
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

// `Wraith.SettingsControl`, except `changed`

fn listed(s: *Store, a: std.mem.Allocator) error{OutOfMemory}![]W.SettingGroup {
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

pub fn list(s: *Store) Skry.Promise(skry.Slice(W.SettingGroup)) {
    const pair = rt.make(s.runtime, Skry.Promise(skry.Slice(W.SettingGroup))) catch return .none;
    const groups = s.listed(rt.holding(&pair.resolver)) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    rt.resolve(pair.resolver, skry.Slice(W.SettingGroup).from(groups));
    return pair.promise;
}

pub fn changing(s: *Store, at: W.SettingName, to: Change) Skry.Promise(W.SettingError) {
    const P = Skry.Promise(W.SettingError);
    s.change(at, to) catch |err| return switch (err) {
        error.NotFound => rt.settled(s.runtime, P, .NotFound),
        error.Invalid => rt.settled(s.runtime, P, .Invalid),
        error.OutOfMemory => rt.failed(s.runtime, P, .internal),
    } catch .none;
    return rt.settled(s.runtime, P, @fromBackingInt(0)) catch .none;
}

test {
    _ = PluginSettings;
    _ = @import("tests.zig");
}
