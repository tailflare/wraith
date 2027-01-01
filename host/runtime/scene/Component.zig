//! A component type in one Skry library. The same type in other plugins is matched by hash, see `Stored`.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Checked = @import("../PluginSkry.zig").Checked;
const Bridges = @import("../Bridges.zig");
const Field = @import("../settings/Field.zig");
const list = @import("../collections/list.zig");
const W = wraith.Wraith;
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Component = @This();

unit: *const Unit,
variant: usize,
type: Unit.TypeId,

/// Null for the API's own.
checked: ?*const Checked,

/// Converts other units' versions of it.
bridges: *Bridges,

/// No text or lists.
is_plain: bool,

lists: []const list.Field,

/// Contains only plain data and lists of plain data, so it can be live.
can_be_live: bool,

/// No padding, in list items either, so equal values have equal bytes.
is_tight: bool,

names_entities: bool,

/// Parts belong to one entity.
names_parts: bool,

names_places: bool,

/// It says what its entity is made from.
is_made_from: bool,

/// In full, like `Wraith.HideHud`.
name: []const u8,

label: []const u8,
help: []const u8,
kind: W.ComponentKind,

icon: []const u8,

filters: bool,

/// Its group in Studio, if it's `Listed`. Can be empty.
listed: ?[]const u8,

order: i32,
hidden: bool,

/// Only the newest applier applies it.
by_one: bool,

/// Names of the components an entity with it should also have.
has: []const []const u8,

at: ?struct { name: []const u8, text: []const u8 },

fields: []const Part,

/// Whether any field's `how` isn't `newest`.
combines: bool,

/// Nested fields too, like `position.x`.
leaves: []const Leaf,

pub const Part = struct {
    index: u32,

    as: Field,

    how: W.Combining,
};

pub const Leaf = struct {
    /// Each field's index, from the component down.
    path: []const u32,

    as: Field,

    fn in(l: *const Leaf, x: dyn.Value) ?dyn.Value {
        var at = x;
        for (l.path) |i| at = (if (at.unit.resolved(at.type) == .array) at.element(i) else at.field(i)) catch return null;
        return at;
    }
};

pub const Error = error{ OutOfMemory, Invalid };

/// Whether it holds all its data, or is live with Wraith's lists.
pub fn canBe(c: *const Component) bool {
    return isWhole(c.unit, c.type) or (c.kind == .live and c.can_be_live);
}

/// Whether `t` has no pointers, functions or objects, which could break when the plugin unloads.
pub fn isWhole(u: *const Unit, t: Unit.TypeId) bool {
    return !reaches(u, t, isOutside, null);
}

fn isOutside(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .pointer, .function, .param, .of, .name => true,
        .decl => |d| switch (u.decl(d).kind) {
            .trait, .@"opaque" => true,
            else => false,
        },
        else => false,
    };
}

/// Whether a `t` can contain a `Place`.
pub fn reachesPlace(u: *const Unit, t: Unit.TypeId) bool {
    return reaches(u, t, Field.isPlace, null);
}

/// The types it's nested in, as a struct can have a list of itself.
const In = struct { decl: Unit.DeclId, next: ?*const In };

/// Whether `t` matches `is`, or contains one that does.
fn reaches(u: *const Unit, t: Unit.TypeId, is: *const fn (*const Unit, Unit.TypeId) bool, in: ?*const In) bool {
    if (is(u, t)) return true;
    return switch (u.resolved(t)) {
        .optional => |child| reaches(u, child, is, in),
        .slice => |l| reaches(u, l.child, is, in),
        .array => |l| reaches(u, l.child, is, in),
        .error_union => |x| reaches(u, x.payload, is, in),
        .decl => |d| {
            var at = in;
            while (at) |x| : (at = x.next) if (x.decl == d) return false;
            const here: In = .{ .decl = d, .next = in };
            return switch (u.decl(d).kind) {
                .@"struct", .@"union" => |x| {
                    if (x.base) |b| if (reaches(u, b, is, &here)) return true;
                    for (x.fields) |f| {
                        // An `any` only holds whole structs, and they can name anything
                        if (f.any != null) {
                            if (is == &isOutside) continue;
                            return true;
                        }
                        if (f.type) |ft| if (reaches(u, ft, is, &here)) return true;
                    }
                    return false;
                },
                .thin => |x| reaches(u, x.backing, is, &here),
                else => false,
            };
        },
        else => false,
    };
}

pub const Source = struct { unit: *const Unit, variant: usize, checked: ?*const Checked = null, bridges: *Bridges };

/// Null if `t` isn't a component. In `a`, or part of the unit.
pub fn of(a: Allocator, from: Source, t: Unit.TypeId) error{OutOfMemory}!?Component {
    const u = from.unit;
    const variant = from.variant;
    const d = switch (u.resolved(t)) {
        .decl => |d| u.decl(d),
        else => return null,
    };
    if (d.kind != .@"struct" or !d.only.contains(variant)) return null;
    const said = u.attribute(d.attributes, "Wraith.Component") orelse return null;
    const kind: W.ComponentKind = switch (Field.argument(said, 0) orelse return null) {
        .member => |m| @fromBackingInt(@intCast(m)),
        else => return null,
    };
    var parts: std.ArrayList(Part) = .empty;
    for (d.kind.@"struct".fields, 0..) |*f, i| if (f.only.contains(variant) and f.type != null) try parts.append(a, .{
        .index = @intCast(i),
        .as = try .of(a, u, variant, .{ .name = f.name, .doc = f.doc, .attributes = f.attributes, .type = f.type.?, .default = f.default, .entities = true }),
        .how = howOf(u, f.attributes, f.type.?),
    });
    var leaves: std.ArrayList(Leaf) = .empty;
    try gather(a, u, variant, d.kind.@"struct".fields, &.{}, null, &leaves);
    const lists, const can_be_live = try listsIn(a, u, variant, d);
    return .{
        .unit = u,
        .variant = variant,
        .type = t,
        .checked = from.checked,
        .bridges = from.bridges,
        .is_plain = lists.len == 0 and dyn.copy.plain(u, t),
        .lists = lists,
        .can_be_live = can_be_live,
        .is_tight = isTight(u, variant, t),
        .names_entities = reaches(u, t, Field.isEntity, null),
        .names_parts = reaches(u, t, Field.isPart, null),
        .names_places = reachesPlace(u, t),
        .is_made_from = kind == .state and u.attribute(d.attributes, "Wraith.MadeFrom") != null,
        .name = d.name,
        .label = try Field.labelOf(a, u, d.attributes, d.name[if (std.mem.findScalarLast(u8, d.name, '.')) |at| at + 1 else 0..]),
        .help = d.doc orelse "",
        .kind = kind,
        .icon = if (u.attribute(d.attributes, "Wraith.Icon")) |x| Field.string(x, 0) orelse "" else "",
        .filters = isSaid(said, 1),
        .listed = if (u.attribute(d.attributes, "Wraith.Listed")) |x| Field.string(x, 0) orelse "" else null,
        .order = Field.orderOf(u, d.attributes),
        .hidden = u.attribute(d.attributes, "Wraith.Hidden") != null,
        .by_one = u.attribute(d.attributes, "Wraith.AppliedByOne") != null,
        .has = try Field.namesOf(a, u, d.attributes, "Wraith.Needs"),
        .at = if (u.attribute(d.attributes, "Wraith.At")) |x| if (x.arg(0, variant)) |text| .{ .name = try std.mem.concat(a, u8, &.{ d.name, ".instance" }), .text = text.string } else null else null,
        .fields = parts.items,
        .combines = for (parts.items) |p| {
            if (p.how != .newest) break true;
        } else false,
        .leaves = leaves.items,
    };
}

/// The first name in a `Needs` or `Has` that isn't a component.
pub fn wrongName(c: *const Component) ?[]const u8 {
    if (c.wrongIn(c.has)) |name| return name;
    return for (c.fields) |*p| {
        if (c.wrongIn(p.as.has)) |name| break name;
    } else null;
}

fn wrongIn(c: *const Component, names: []const []const u8) ?[]const u8 {
    return for (names) |name| {
        const d = c.unit.find(name) orelse break name;
        if (c.unit.attribute(c.unit.decl(d).attributes, "Wraith.Component") == null) break name;
    } else null;
}

/// `newest` if the type can't be combined another way.
fn howOf(u: *const Unit, attributes: []const Unit.Attribute, t: Unit.TypeId) W.Combining {
    const said = Field.argument(u.attribute(attributes, "Wraith.Combine") orelse return .newest, 0) orelse return .newest;
    const how: W.Combining = switch (said) {
        .member => |m| @fromBackingInt(@intCast(m)),
        else => return .newest,
    };
    const can = switch (how) {
        .multiply => u.resolved(t) == .float,
        .any => u.resolved(t) == .bool,
        else => false,
    };
    return if (can) how else .newest;
}

pub fn combine(c: *const Component, to: dyn.Value, over: dyn.Value) void {
    for (c.fields) |*p| {
        const x = to.field(p.index) catch continue;
        const y = over.field(p.index) catch continue;
        const n: usize = @intCast(x.size());
        switch (p.how) {
            .multiply => if (n == 8) multiply(f64, x, y) else multiply(f32, x, y),
            .any => x.ptr[0] |= y.ptr[0],
            else => @memcpy(x.ptr[0..n], y.ptr[0..n]),
        }
    }
}

fn multiply(comptime F: type, to: dyn.Value, by: dyn.Value) void {
    const x: *align(1) F = @ptrCast(to.ptr);
    const y: *align(1) const F = @ptrCast(by.ptr);
    x.* *= y.*;
}

/// Whether a drive's `x` changes field `p`. `is_newest` if no drive over it has a value.
pub fn changes(p: *const Part, x: dyn.Value, is_newest: bool) bool {
    const y = x.field(p.index) catch return false;
    return switch (p.how) {
        .multiply => if (y.size() == 8) @as(*align(1) const f64, @ptrCast(y.ptr)).* != 1 else @as(*align(1) const f32, @ptrCast(y.ptr)).* != 1,
        .any => y.ptr[0] != 0,
        else => is_newest,
    };
}

/// Whether it has no padding, or bytes only some values use.
fn isTight(u: *const Unit, variant: usize, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .int, .usize, .isize, .utf8, .utf16, .float, .bool => true,
        .array => |x| isTight(u, variant, x.child),
        .decl => |id| {
            const d = u.decl(id);
            if (list.itemOfDecl(u, d)) |item| return isTight(u, variant, item);
            if (d.kind == .@"enum") return true;
            if (d.kind != .@"struct" or d.kind.@"struct".base != null) return false;
            var used: u64 = 0;
            for ((d.layout[variant] orelse return false).fields) |f| {
                const in = d.kind.@"struct".fields[f.field].type orelse return false;
                if (!isTight(u, variant, in)) return false;
                used += u.mem(in, variant).size;
            }
            return used == u.mem(t, variant).size;
        },
        else => false,
    };
}

/// Compares lists' contents too.
pub fn same(c: *const Component, x: dyn.Value, y: dyn.Value) bool {
    if (x.unit != y.unit or x.type != y.type or x.variant != y.variant) return false;
    if (c.lists.len == 0) return alike(c, x, y);
    return (sameFields(c, x, y) catch false);
}

fn sameFields(c: *const Component, x: dyn.Value, y: dyn.Value) !bool {
    if (try x.base()) |b| if (!alike(c, b, (try y.base()).?)) return false;
    for (try x.fields(), 0..) |f, i| {
        if (!f.only.contains(x.variant) or f.type == null) continue;
        const a = try x.field(@intCast(i));
        const b = try y.field(@intCast(i));
        const n = list.lenOf(a) orelse {
            if (!alike(c, a, b)) return false;
            continue;
        };
        if (n != list.lenOf(b).?) return false;
        if (n == 0) continue;
        const first = list.elementOf(a, 0).?;
        const other = list.elementOf(b, 0).?;
        const size = n * @as(usize, @intCast(first.size()));
        if (std.mem.eql(u8, first.ptr[0..size], other.ptr[0..size])) continue;
        if (c.is_tight) return false;
        for (0..n) |at| if (!try dyn.equal(list.elementOf(a, at).?, list.elementOf(b, at).?)) return false;
    }
    return true;
}

fn alike(c: *const Component, x: dyn.Value, y: dyn.Value) bool {
    const n: usize = @intCast(x.size());
    return std.mem.eql(u8, x.ptr[0..n], y.ptr[0..n]) or (!c.is_tight and (dyn.equal(x, y) catch false));
}

/// The lists directly in `d`, and whether everything else is plain data.
fn listsIn(a: Allocator, u: *const Unit, variant: usize, d: *const Unit.Decl) error{OutOfMemory}!struct { []const list.Field, bool } {
    const s = d.kind.@"struct";
    var out: std.ArrayList(list.Field) = .empty;
    var only = if (s.base) |b| dyn.copy.plain(u, b) else true;
    const layout = d.layout[variant] orelse return .{ &.{}, false };
    for (layout.fields) |f| {
        const t = s.fields[f.field].type orelse continue;
        const item = list.itemOf(u, t) orelse {
            if (!dyn.copy.plain(u, t)) only = false;
            continue;
        };
        const m = u.mem(item, variant);
        if (!dyn.copy.plain(u, item) or m.alignment > list.alignment.toByteUnits()) only = false;
        try out.append(a, .{ .offset = @intCast(f.offset), .size = @intCast(m.size) });
    }
    return .{ out.items, only };
}

fn gather(a: Allocator, u: *const Unit, variant: usize, fields: anytype, path: []const u32, under: ?*const Field, out: *std.ArrayList(Leaf)) error{OutOfMemory}!void {
    for (fields, 0..) |*f, i| {
        const t = f.type orelse continue;
        if (!f.only.contains(variant) or f.any != null) continue;
        const here = try std.mem.concat(a, u32, &.{ path, &.{@intCast(i)} });
        var as: Field = try .of(a, u, variant, .{ .name = f.name, .doc = f.doc, .attributes = f.attributes, .type = t, .default = f.default, .entities = true });
        if (under) |x| {
            as.name = try std.fmt.allocPrint(a, "{s}.{s}", .{ x.name, as.name });
            as.label = try std.fmt.allocPrint(a, "{s} {s}", .{ x.label, as.label });
            as.hidden = as.hidden or x.hidden;
            if (as.help.len == 0) as.help = x.help;
        }
        try spread(a, u, variant, t, f.attributes, here, as, out);
    }
}

/// Adds `as`, or every field in it if it's a struct or array, like `groups[1].rate`.
fn spread(a: Allocator, u: *const Unit, variant: usize, t: Unit.TypeId, attributes: []const Unit.Attribute, path: []const u32, as: Field, out: *std.ArrayList(Leaf)) error{OutOfMemory}!void {
    if (as.kind == null) switch (u.resolved(u.bigOf(t) orelse t)) {
        .decl => |d| if (u.decl(d).kind == .@"struct") return gather(a, u, variant, u.decl(d).kind.@"struct".fields, path, &as, out),
        .array => |l| {
            for (0..@intCast(l.len)) |i| {
                var one: Field = try .of(a, u, variant, .{ .name = try std.fmt.allocPrint(a, "{s}[{d}]", .{ as.name, i }), .doc = null, .attributes = attributes, .type = l.child, .default = null, .entities = true });
                one.label = try std.fmt.allocPrint(a, "{s} {d}", .{ as.label, i });
                one.help = as.help;
                one.hidden = as.hidden;
                try spread(a, u, variant, l.child, attributes, try std.mem.concat(a, u32, &.{ path, &.{@intCast(i)} }), one, out);
            }
            return;
        },
        else => {},
    };
    try out.append(a, .{ .path = path, .as = as });
}

/// Its starting value, in `a`.
pub fn start(c: *const Component, a: Allocator) error{OutOfMemory}!dyn.Value {
    const x = try dyn.fill.make(a, c.unit, c.variant, c.type);
    for (c.leaves) |*l| try l.as.fill(a, l.in(x) orelse continue, null);
    // A default on a whole struct replaces its fields' own
    for (c.fields) |*f| try f.as.fill(a, x.field(f.index) catch continue, null);
    return x;
}

/// `x` with one leaf changed, in `a`. The rest still points into `x`.
pub fn edited(c: *const Component, a: Allocator, x: dyn.Value, name: []const u8, to: W.SettingValue) (Error || error{NotFound})!dyn.Value {
    const l = for (c.leaves) |*l| {
        if (std.mem.eql(u8, l.as.name, name)) break l;
    } else return error.NotFound;
    const out = try dyn.fill.make(a, c.unit, c.variant, c.type);
    const n: usize = @intCast(x.size());
    @memcpy(out.ptr[0..n], x.ptr[0..n]);
    const part = l.in(out) orelse return error.Invalid;
    @memset(part.ptr[0..@intCast(part.size())], 0);
    try l.as.edit(a, part, to);
    return out;
}

/// `now` for showing and editing, without the fields it `lacks`. All in `a`.
pub fn info(c: *const Component, a: Allocator, now: ?dyn.Value, applied: W.Applied, can_set: bool, generation: u64, lacks: []const []const u8) error{OutOfMemory}!W.ComponentInfo {
    const first = try c.start(a);
    var values: std.ArrayList(W.SettingInfo) = .empty;
    if (now) |all| for (c.leaves) |*l| {
        if (l.as.hidden or isIn(l.as.name, lacks)) continue;
        const x = l.in(all) orelse continue;
        const value = l.as.shown(x) orelse continue;
        const is_default = if (l.in(first)) |was| dyn.equal(x, was) catch false else false;
        try values.append(a, try l.as.info(a, value, is_default, .game));
    }
    return .{
        .name = try Field.copied(a, c.name),
        .label = try Field.copied(a, c.label),
        .help = try Field.copied(a, c.help),
        .kind = c.kind,
        .applied = applied,
        .canSet = can_set,
        .has = try Field.listed(a, c.has),
        .values = .from(values.items),
        .changes = generation,
    };
}

/// Whether `name`, or a struct it's in, is one of `names`.
fn isIn(name: []const u8, names: []const []const u8) bool {
    for (names) |x| if (std.mem.startsWith(u8, name, x) and (name.len == x.len or name[x.len] == '.')) return true;
    return false;
}

fn isSaid(x: *const Unit.Attribute, field: u32) bool {
    return switch (Field.argument(x, field) orelse return false) {
        .bool => |on| on,
        else => false,
    };
}
