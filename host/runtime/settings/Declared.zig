//! A plugin's `Saved` structs, with their fields and values. Guarded by `Store`.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const Api = @import("shared_units");
const lib = @import("host_input");
const wraith = @import("wraith");
const Checked = @import("../PluginSkry.zig").Checked;
const As = @import("Field.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Declared = @This();

pub const Scope = W.SettingScope;

gpa: Allocator,

/// Owns everything except set values.
arena: std.heap.ArenaAllocator,
id: []const u8,
title: []const u8,
checked: *Checked,
unit: *const Unit,
variant: usize,
groups: []Group,

pub const Error = error{ OutOfMemory, Failed };

pub const Group = struct {
    declared: *const Declared,

    /// In full, like `Example.Look`.
    name: []const u8,
    label: []const u8,
    help: []const u8,
    hidden: bool,
    order: i32,
    type: Unit.TypeId,

    fields: []Field,

    /// The current value.
    value: *Snapshot,

    pub fn field(g: *Group, name: []const u8) ?*Field {
        for (g.fields) |*f| if (std.mem.eql(u8, f.as.name, name)) return f;
        return null;
    }

    /// Updates its value from what's set.
    pub fn rebuild(g: *Group) error{OutOfMemory}!void {
        const made = try g.build(false);
        g.value.unref();
        g.value = made;
    }

    /// The value of each field, or with `defaults` as if nothing was set.
    fn build(g: *const Group, defaults: bool) error{OutOfMemory}!*Snapshot {
        const d = g.declared;
        const s = try d.gpa.create(Snapshot);
        s.* = .{ .arena = .init(d.gpa), .value = undefined };
        errdefer s.unref();
        const a = s.arena.allocator();
        s.value = try dyn.fill.make(a, d.unit, d.variant, g.type);
        for (g.fields) |*f| try f.as.fill(a, s.value.field(f.index) catch continue, if (defaults) null else f.text());
        return s;
    }
};

/// A group's value, held while it's read.
pub const Snapshot = struct {
    refs: @import("lib_os").atomic.Value(u32) = .init(1),
    arena: std.heap.ArenaAllocator,
    value: dyn.Value,

    pub fn ref(s: *Snapshot) void {
        _ = s.refs.fetchAdd(1, .monotonic);
    }

    pub fn unref(s: *Snapshot) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = s.arena.child_allocator;
        s.arena.deinit();
        gpa.destroy(s);
    }
};

pub const Field = struct {
    gpa: Allocator,

    /// In its struct's fields.
    index: u32,
    as: As,

    /// The plugin's own scope, and the player's.
    declared: Scope,
    picked: ?Scope = null,

    /// JSON.
    for_all: ?[]const u8 = null,
    for_game: ?[]const u8 = null,

    /// Why it's its default whatever's set. The `Store`'s.
    disabled: ?[]const u8 = null,

    pub fn scope(f: *const Field) Scope {
        return f.picked orelse f.declared;
    }

    /// The text its value comes from, or null for its default.
    pub fn text(f: *const Field) ?[]const u8 {
        if (f.disabled != null) return null;
        if (f.scope() == .game) if (f.for_game) |t| return t;
        return f.for_all;
    }

    /// A copy of `to`, or nothing, for this game or all.
    pub fn put(f: *Field, game: bool, to: ?[]const u8) error{OutOfMemory}!void {
        const copy = if (to) |t| try f.gpa.dupe(u8, t) else null;
        const in = if (game) &f.for_game else &f.for_all;
        if (in.*) |was| f.gpa.free(was);
        in.* = copy;
    }
};

/// The `Saved` structs in `checked`, or in `library` if given. Null if there are none.
pub fn create(gpa: Allocator, id: []const u8, title: []const u8, checked: *Checked, library: ?[]const u8, problem_a: Allocator, problem: *[]const u8) Error!?*Declared {
    const seen = checked.seen() orelse return null;
    const d = try gpa.create(Declared);
    checked.ref();
    d.* = .{ .gpa = gpa, .arena = .init(gpa), .id = "", .title = "", .checked = checked, .unit = seen.unit, .variant = seen.variant, .groups = &.{} };
    errdefer d.destroy();
    const a = d.arena.allocator();
    d.id = try a.dupe(u8, id);
    d.title = try a.dupe(u8, title);
    try d.read(a, library, problem_a, problem);
    if (d.groups.len > 0) return d;
    d.destroy();
    return null;
}

/// Once nothing has a group of it.
pub fn destroy(d: *Declared) void {
    for (d.groups) |*g| {
        g.value.unref();
        for (g.fields) |*f| for ([_]?[]const u8{ f.for_all, f.for_game }) |text| if (text) |t| d.gpa.free(t);
    }
    const gpa = d.gpa;
    d.arena.deinit();
    d.checked.unref();
    gpa.destroy(d);
}

/// The keys `g`'s `f`, a `keys` field, is now, in `a`.
pub fn keysOf(a: std.mem.Allocator, g: *const Group, f: *const Field) error{OutOfMemory}![]const lib.Chord {
    return As.keysOf(a, g.value.value.field(f.index) catch return &.{});
}

fn read(d: *Declared, a: Allocator, library: ?[]const u8, problem_a: Allocator, problem: *[]const u8) Error!void {
    var groups: std.ArrayList(Group) = .empty;
    for (d.unit.decls) |*x| {
        if (x.kind != .@"struct") continue;
        const of = if (d.unit.files[x.source.file].library) |i| d.unit.libraries[i].name else null;
        if (if (library) |l| of == null or !std.mem.eql(u8, of.?, l) else of != null) continue;
        if (d.unit.attribute(x.attributes, "Wraith.Saved") == null) continue;
        try groups.append(a, try d.groupOf(a, x) orelse {
            problem.* = try std.fmt.allocPrint(problem_a, "{s} is Saved, but it's generic", .{x.name});
            return error.Failed;
        });
    }
    std.mem.sort(Group, groups.items, {}, struct {
        fn before(_: void, x: Group, y: Group) bool {
            return x.order < y.order;
        }
    }.before);
    // Where they stay, then their values
    var built: usize = 0;
    errdefer for (groups.items[0..built]) |*g| g.value.unref();
    for (groups.items) |*g| {
        g.value = try g.build(true);
        built += 1;
    }
    d.groups = groups.items;
}

/// Its value's still to build.
fn groupOf(d: *Declared, a: Allocator, x: *const Unit.Decl) error{OutOfMemory}!?Group {
    const u = d.unit;
    const of = x.type orelse return null;
    const fields = x.kind.@"struct".fields;
    const shared = scopeOf(u, x.attributes) orelse .global;
    var out: std.ArrayList(Field) = .empty;
    for (fields, 0..) |*f, i| if (f.only.contains(d.variant) and f.type != null) try out.append(a, .{
        .gpa = d.gpa,
        .index = @intCast(i),
        .as = try As.of(a, u, d.variant, .{ .name = f.name, .doc = f.doc, .attributes = f.attributes, .type = f.type.?, .default = f.default }),
        .declared = scopeOf(u, f.attributes) orelse shared,
    });
    std.mem.sort(Field, out.items, {}, struct {
        fn before(_: void, one: Field, other: Field) bool {
            return one.as.order < other.as.order;
        }
    }.before);
    return .{
        .declared = d,
        .name = x.name,
        .label = try As.labelOf(a, u, x.attributes, x.name[if (std.mem.lastIndexOfScalar(u8, x.name, '.')) |i| i + 1 else 0..]),
        .help = x.doc orelse "",
        .hidden = u.attribute(x.attributes, "Wraith.Hidden") != null,
        .order = As.orderOf(u, x.attributes),
        .type = of,
        .fields = out.items,
        .value = undefined,
    };
}

pub fn scopeOf(u: *const Unit, attributes: []const Unit.Attribute) ?Scope {
    const x = u.attribute(attributes, "Wraith.Scope") orelse return null;
    return switch (As.argument(x, 0) orelse return null) {
        .member => |m| @fromBackingInt(@intCast(m)),
        else => null,
    };
}

pub fn group(d: *Declared, name: []const u8) ?*Group {
    for (d.groups) |*g| if (std.mem.eql(u8, g.name, name)) return g;
    return null;
}

/// The JSON of `g`'s `f` set to `to`, in `a`.
pub fn edited(g: *const Group, a: Allocator, f: *const Field, to: W.SettingValue) error{ OutOfMemory, Invalid }![]const u8 {
    const d = g.declared;
    const x = try dyn.fill.make(a, d.unit, d.variant, g.type);
    const part = x.field(f.index) catch return error.Invalid;
    try f.as.edit(a, part, to);
    return As.textOf(a, part);
}

/// For showing and editing, all in `a`.
pub fn shown(d: *const Declared, a: Allocator, out: *std.ArrayList(W.SettingGroup)) error{OutOfMemory}!void {
    for (d.groups) |*g| {
        if (g.hidden) continue;
        var infos: std.ArrayList(W.SettingInfo) = .empty;
        for (g.fields) |*f| {
            if (f.as.hidden) continue;
            const value = f.as.shown(g.value.value.field(f.index) catch continue) orelse continue;
            var info = try f.as.info(a, value, f.text() == null, f.scope());
            if (f.disabled) |why| info.disabled = try As.copied(a, why);
            try infos.append(a, info);
        }
        if (infos.items.len == 0) continue;
        try out.append(a, .{
            .plugin = try As.copied(a, d.id),
            .pluginTitle = try As.copied(a, d.title),
            .name = try As.copied(a, g.name),
            .label = try As.copied(a, g.label),
            .help = try As.copied(a, g.help),
            .order = g.order,
            .settings = .from(infos.items),
        });
    }
}
