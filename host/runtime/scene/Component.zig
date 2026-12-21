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

/// Has the unit, null for the API's.
checked: ?*const Checked,

/// What another unit's values of it are converted through.
bridges: *Bridges,

/// Its bytes are all of it, with no text or lists.
is_plain: bool,

/// Every `Collections.List` directly in it.
lists: []const list.Field,

/// Contains only plain data and lists of plain data, so it can be live.
can_be_live: bool,

/// Contains an `Entity` somewhere.
names_entities: bool,

/// In full, like `Wraith.HideHud`.
name: []const u8,

label: []const u8,
help: []const u8,
kind: W.ComponentKind,

/// From its `Shown`.
icon: []const u8,

filters: bool,
hidden: bool,

/// Only the newest to apply it does.
by_one: bool,

/// Names of the components an entity with it should also have.
has: []const []const u8,

/// The name and location of the game's value, if it has one.
at: ?struct { name: []const u8, text: []const u8 },

fields: []const Part,

/// Every field, including ones in nested structs, like `position.x`.
leaves: []const Leaf,

pub const Part = struct {
    /// In its struct's fields.
    index: u32,

    as: Field,
};

pub const Leaf = struct {
    /// Each field's index, from its own.
    path: []const u32,

    as: Field,

    fn in(l: *const Leaf, x: dyn.Value) ?dyn.Value {
        var at = x;
        for (l.path) |i| at = (if (at.unit.resolved(at.type) == .array) at.element(i) else at.field(i)) catch return null;
        return at;
    }
};

pub const Error = error{ OutOfMemory, Invalid };

/// Whether anything can have one: it's all in itself, or it's live, with lists that are Wraith's.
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

/// What a type's in, as a struct can have a list of itself.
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
                    for (x.fields) |f| if (f.type) |ft| if (reaches(u, ft, is, &here)) return true;
                    return false;
                },
                .thin => |x| reaches(u, x.backing, is, &here),
                else => false,
            };
        },
        else => false,
    };
}

/// Where a library's are.
pub const Source = struct { unit: *const Unit, variant: usize, checked: ?*const Checked = null, bridges: *Bridges };

/// Null if `t` isn't a component. Allocated in `a`, or part of the unit.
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
        .is_plain = dyn.copy.plain(u, t),
        .lists = lists,
        .can_be_live = can_be_live,
        .names_entities = reaches(u, t, Field.isEntity, null),
        .name = d.name,
        .label = try Field.labelOf(a, u, d.attributes, d.name[if (std.mem.findScalarLast(u8, d.name, '.')) |at| at + 1 else 0..]),
        .help = d.doc orelse "",
        .kind = kind,
        .icon = if (u.attribute(d.attributes, "Wraith.Icon")) |x| Field.string(x, 0) orelse "" else "",
        .filters = isSaid(said, 1),
        .hidden = u.attribute(d.attributes, "Wraith.Hidden") != null,
        .by_one = u.attribute(d.attributes, "Wraith.AppliedByOne") != null,
        .has = try Field.componentsOf(a, u, d.attributes, "Wraith.Needs"),
        .at = if (u.attribute(d.attributes, "Wraith.At")) |x| if (x.arg(0, variant)) |text| .{ .name = try std.mem.concat(a, u8, &.{ d.name, ".instance" }), .text = text.string } else null else null,
        .fields = parts.items,
        .leaves = leaves.items,
    };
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
        if (!f.only.contains(variant)) continue;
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
    if (as.kind == null) switch (u.resolved(t)) {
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

/// What it starts as, in `a`.
pub fn start(c: *const Component, a: Allocator) error{OutOfMemory}!dyn.Value {
    const x = try dyn.fill.make(a, c.unit, c.variant, c.type);
    for (c.leaves) |*l| try l.as.fill(a, l.in(x) orelse continue, null);
    // A default on a whole struct replaces its fields' own
    for (c.fields) |*f| try f.as.fill(a, x.field(f.index) catch continue, null);
    return x;
}

/// `x` with one of its leaves edited, in `a`, the rest still its.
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

/// `now`, a value of it, for showing and editing. All in `a`.
pub fn info(c: *const Component, a: Allocator, now: dyn.Value, applied: W.Applied, can_set: bool, generation: u64) error{OutOfMemory}!W.ComponentInfo {
    const first = try c.start(a);
    var values: std.ArrayList(W.SettingInfo) = .empty;
    for (c.leaves) |*l| {
        if (l.as.hidden) continue;
        const x = l.in(now) orelse continue;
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
        .generation = generation,
    };
}

fn isSaid(x: *const Unit.Attribute, field: u32) bool {
    return switch (Field.argument(x, field) orelse return false) {
        .bool => |on| on,
        else => false,
    };
}
