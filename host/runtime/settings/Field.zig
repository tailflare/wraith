//! A value shown for editing, by its type and attributes. Used for settings and tweaks.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const lib = @import("host_input");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Field = @This();

name: []const u8,
label: []const u8,
help: []const u8,
hidden: bool,

/// Lowest first, among those beside it.
order: i32 = 0,
default: ?Unit.Value,

/// Null if it can't be shown.
kind: ?std.meta.Tag(W.SettingValue.Value) = null,
/// The default keys.
keys: []const lib.Chord = &.{},
min: ?f64 = null,
max: ?f64 = null,
step: ?f64 = null,
whole: bool = false,
control: ?W.ControlLook = null,
unit: []const u8 = "",

/// Each choice's value in memory, and its label.
values: []const i128 = &.{},

/// Can be empty, like an entity, text or a choice. A choice then has an extra first option that isn't in `values`.
optional: bool = false,

/// An optional number's value when its box is ticked, before clamping.
starts_at: f64 = 0,

/// The label for empty, if it has one.
nothing: []const u8 = "",
choices: []const []const u8 = &.{},
path: ?W.PathKind = null,
extensions: []const []const u8 = &.{},

/// Components the entity must have.
has: []const []const u8 = &.{},

pub const Said = struct {
    name: []const u8,
    doc: ?[]const u8,
    attributes: []const Unit.Attribute,
    type: Unit.TypeId,
    default: ?Unit.Value,

    /// Whether entities are allowed, as they can't be saved.
    entities: bool = false,
};

/// In `a`, or part of the unit.
pub fn of(a: Allocator, u: *const Unit, variant: usize, x: Said) error{OutOfMemory}!Field {
    var out: Field = .{
        .name = x.name,
        .label = try labelOf(a, u, x.attributes, x.name),
        .help = try plain(a, x.doc orelse ""),
        .hidden = u.attribute(x.attributes, "Wraith.Hidden") != null,
        .order = orderOf(u, x.attributes),
        .default = x.default,
    };
    const t = u.bigOf(x.type) orelse x.type;
    switch (u.resolved(t)) {
        .bool => out.kind = .toggle,
        .int, .usize, .isize, .float => {
            const is_float = u.resolved(t) == .float;
            out.whole = !is_float;
            if (!is_float) if (u.attribute(x.attributes, "Wraith.Choices")) |c| {
                try out.numbered(a, c);
                return out;
            }
            out.kind = .number;
            if (u.attribute(x.attributes, "Wraith.Range")) |r| {
                out.min = number(r, 0);
                out.max = number(r, 1);
            }
            if (u.attribute(x.attributes, "Wraith.Step")) |s| out.step = number(s, 0);
            if (u.attribute(x.attributes, "Wraith.Control")) |said| out.control = switch (argument(said, 0) orelse .null) {
                .member => |m| @fromBackingInt(@intCast(m)),
                else => null,
            };
            if (u.attribute(x.attributes, "Wraith.Unit")) |s| out.unit = string(s, 0) orelse "";
        },
        .string => {
            out.kind = .text;
            if (u.attribute(x.attributes, "Wraith.Folder") != null) out.path = .folder;
            if (u.attribute(x.attributes, "Wraith.File")) |f| {
                out.path = .file;
                var list: std.ArrayList([]const u8) = .empty;
                var each = std.mem.tokenizeAny(u8, string(f, 0) orelse "", " ,");
                while (each.next()) |e| try list.append(a, std.mem.trimStart(u8, e, "."));
                out.extensions = list.items;
            }
        },
        .slice => |sl| if (isChord(u, sl.child)) {
            out.kind = .keys;
            if (u.attribute(x.attributes, "Wraith.Key")) |k| {
                var list: std.ArrayList(lib.Chord) = .empty;
                var each = std.mem.tokenizeScalar(u8, string(k, 0) orelse "", ',');
                while (each.next()) |text| if (lib.Chord.parse(text)) |c| try list.append(a, c);
                out.keys = list.items;
            }
        },
        .optional => |child| if (x.entities and isEntity(u, child)) {
            out.optional = true;
            out.kind = .entity;
            out.has = try namesOf(a, u, x.attributes, "Wraith.Has");
        } else {
            out = try .of(a, u, variant, .{ .name = x.name, .doc = x.doc, .attributes = x.attributes, .type = child, .default = x.default });
            // Keys can be empty already
            if (out.kind == .keys) out.kind = null;
            out.optional = true;
            if (u.attribute(x.attributes, "Wraith.StartsAt")) |s| out.starts_at = number(s, 0) orelse 0;
            if (u.attribute(x.attributes, "Wraith.Nothing")) |n| out.nothing = string(n, 0) orelse "";
            if (out.kind == .choice) out.choices = try out.withNothing(a, out.choices);
        },
        .decl => if (x.entities and isEntity(u, t)) {
            out.kind = .entity;
            out.has = try namesOf(a, u, x.attributes, "Wraith.Has");
        } else if (enumOf(u, t)) |e| try out.members(a, u, variant, e),
        else => {},
    }
    return out;
}

/// Without backticks, in `a` if there were any.
fn plain(a: Allocator, doc: []const u8) error{OutOfMemory}![]const u8 {
    return if (std.mem.findScalar(u8, doc, '`') == null) doc else std.mem.replaceOwned(u8, a, doc, "`", "");
}

/// Full names of what attribute `name` lists, like the components in `Has`.
pub fn namesOf(a: Allocator, u: *const Unit, attributes: []const Unit.Attribute, name: []const u8) error{OutOfMemory}![]const []const u8 {
    const items = switch (argument(u.attribute(attributes, name) orelse return &.{}, 0) orelse return &.{}) {
        .items => |i| i,
        else => return &.{},
    };
    var list: std.ArrayList([]const u8) = .empty;
    for (items) |item| if (item == .name) try list.append(a, u.decl(item.name.decl).name);
    return list.items;
}

/// `labels` after an extra first choice for none.
fn withNothing(f: *const Field, a: Allocator, labels: []const []const u8) error{OutOfMemory}![]const []const u8 {
    return std.mem.concat(a, []const u8, &.{ &.{if (f.nothing.len > 0) f.nothing else "None"}, labels });
}

fn members(f: *Field, a: Allocator, u: *const Unit, variant: usize, e: Unit.Enum) error{OutOfMemory}!void {
    var values: std.ArrayList(i128) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    for (e.members) |m| {
        if (!m.only.contains(variant)) continue;
        try values.append(a, m.value);
        try labels.append(a, try labelOf(a, u, m.attributes, m.name));
    }
    f.kind = .choice;
    f.values = values.items;
    f.choices = labels.items;
}

/// `Choices("1: Potion", "2: Elixir")`. Ones without a number count on from the last.
fn numbered(f: *Field, a: Allocator, x: *const Unit.Attribute) error{OutOfMemory}!void {
    const items = switch (argument(x, 0) orelse return) {
        .items => |i| i,
        else => return,
    };
    const texts = try a.alloc([]const u8, items.len);
    for (items, texts) |item, *t| t.* = if (item == .string) item.string else "";
    try f.choose(a, texts);
}

/// `texts` are like `Choices`' arguments. Results in `a` may point into them.
pub fn choose(f: *Field, a: Allocator, texts: []const []const u8) error{OutOfMemory}!void {
    const values = try a.alloc(i128, texts.len);
    const labels = try a.alloc([]const u8, texts.len);
    var next: i128 = 0;
    for (texts, values, labels) |text, *v, *l| {
        const colon = std.mem.findScalar(u8, text, ':');
        const said = if (colon) |at| std.fmt.parseInt(i128, std.mem.trim(u8, text[0..at], " "), 0) catch null else null;
        v.* = said orelse next;
        l.* = std.mem.trim(u8, if (said != null) text[colon.? + 1 ..] else text, " ");
        next = v.* + 1;
    }
    f.kind = .choice;
    f.values = values;
    f.choices = if (f.optional) try f.withNothing(a, labels) else labels;
}

/// Sets zeroed `x` from JSON, ignoring fields it doesn't have, or to its default if `text` is null or invalid.
pub fn fill(f: *const Field, a: Allocator, x: dyn.Value, text: ?[]const u8) error{OutOfMemory}!void {
    if (text) |t| {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, t, .{})) |tree| {
            if (dyn.json.readKnown(a, x, tree, null)) return else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        @memset(x.ptr[0..@intCast(x.size())], 0);
    }
    if (f.kind == .keys) return setKeys(a, x, f.keys) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    dyn.fill.fill(a, x, f.default orelse return) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
}

/// `is_ranged` if it has both a minimum and maximum.
pub fn lookOf(said: ?W.ControlLook, is_ranged: bool) W.ControlLook {
    const it = said orelse .slider;
    return if (it == .slider and !is_ranged) .drag else it;
}

/// Sets `x` to the first choice if it isn't a valid one.
pub fn settle(f: *const Field, x: dyn.Value) void {
    if (f.kind != .choice or f.values.len == 0 or f.shown(x) != null) return;
    if (f.optional) return x.setNone() catch {};
    x.setInt(f.values[0]) catch {};
}

/// `x` for editing. Its text still points into `x`.
pub fn shown(f: *const Field, x: dyn.Value) ?W.SettingValue {
    const kind = f.kind orelse return null;
    const in = if (!f.optional) x else (x.some() catch return null) orelse return switch (kind) {
        .choice => .of(.{ .choice = 0 }),
        .text => .of(.{ .text = .empty }),
        .entity => .of(.{ .entity = .none }),
        else => .of(.none),
    };
    return switch (kind) {
        .toggle => .of(.{ .toggle = in.boolean() catch return null }),
        .number => .of(.{ .number = if (in.kind() == .float) in.decimal() catch return null else @floatFromInt(in.int() catch return null) }),
        .choice => blk: {
            const n = in.int() catch return null;
            break :blk for (f.values, @intFromBool(f.optional)..) |v, i| {
                if (v == n) break .of(.{ .choice = @intCast(i) });
            } else null;
        },
        .text => .of(.{ .text = .from(in.text() catch return null) }),
        .keys => .of(.{ .keys = .from(keysAt(in) catch return null) }),
        .entity => blk: {
            const n = in.int() catch return null;
            // Not set yet
            break :blk .of(.{ .entity = if (n == 0) .none else .from(@as(W.EntityId, @fromBackingInt(@intCast(n)))) });
        },
        .none => null,
    };
}

/// The value when an optional number's or toggle's box is ticked. Null for other kinds.
pub fn start(f: *const Field) ?W.SettingValue {
    if (!f.optional) return null;
    return switch (f.kind orelse return null) {
        .toggle => .of(.{ .toggle = false }),
        .number => .of(.{ .number = f.within(f.starts_at) }),
        else => null,
    };
}

fn within(f: *const Field, n: f64) f64 {
    return @min(@max(n, f.min orelse n), f.max orelse std.math.inf(f64));
}

/// Sets zeroed `x` to `to`, with numbers clamped to the range.
pub fn edit(f: *const Field, a: Allocator, x: dyn.Value, to: W.SettingValue) error{ OutOfMemory, Invalid }!void {
    const v = to.get() orelse return error.Invalid;
    if (v == .none) return if (f.optional) x.setNone() catch error.Invalid else error.Invalid;
    if (f.kind != std.meta.activeTag(v)) return error.Invalid;
    // Kinds with their own empty value
    if (f.optional) switch (v) {
        .choice => |i| if (i == 0) return x.setNone() catch error.Invalid,
        .text => |t| if (t.len == 0) return x.setNone() catch error.Invalid,
        .entity => |e| if (e.get() == null) return x.setNone() catch error.Invalid,
        else => {},
    };
    const in = if (f.optional) x.setSome() catch return error.Invalid else x;
    switch (v) {
        .toggle => |b| in.setBool(b) catch return error.Invalid,
        .number => |given| {
            if (!std.math.isFinite(given)) return error.Invalid;
            const n = f.within(given);
            (if (f.whole) in.setInt(@trunc(@round(std.math.clamp(n, -1e30, 1e30)))) else in.setFloat(n)) catch return error.Invalid;
        },
        .choice => |i| {
            const n = i - @intFromBool(f.optional);
            if (n >= f.values.len) return error.Invalid;
            in.setInt(f.values[n]) catch return error.Invalid;
        },
        .text => |t| {
            dyn.fill.text(a, in, t.slice()) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
        },
        .keys => |given| {
            const keys = try a.alloc(lib.Chord, given.slice().len);
            for (given.slice(), keys) |c, *k| k.* = lib.Chord.held(c) orelse return error.Invalid;
            setKeys(a, in, keys) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
        },
        .entity => |given| {
            // A required one is 0 until it's set
            const entity = given.get() orelse return;
            in.setInt(@backingInt(entity)) catch return error.Invalid;
        },
        .none => unreachable,
    }
}

/// With `value`, all in `a`.
pub fn info(f: *const Field, a: Allocator, value: W.SettingValue, is_default: bool, scope: W.SettingScope) error{OutOfMemory}!W.SettingInfo {
    return .{
        .name = try copied(a, f.name),
        .label = try copied(a, f.label),
        .help = try copied(a, f.help),
        .value = if (f.kind == .text) .of(.{ .text = try copied(a, value.get().?.text.slice()) }) else value,
        .isDefault = is_default,
        .scope = scope,
        .min = .from(f.min),
        .max = .from(f.max),
        .step = .from(f.step),
        .whole = f.whole,
        .control = .from(f.control),
        .unit = try copied(a, f.unit),
        .choices = try listed(a, f.choices),
        .path = .from(f.path),
        .extensions = try listed(a, f.extensions),
        .has = try listed(a, f.has),
        .optional = f.optional,
        .start = .from(f.start()),
        .nothing = try copied(a, f.nothing),
        .disabled = .empty,
    };
}

pub fn textOf(a: Allocator, x: dyn.Value) error{ OutOfMemory, Invalid }![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    dyn.json.write(&out.writer, x, .{}) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else error.Invalid;
    return out.written();
}

/// Works as the unit's `Wraith.Chord` has the API's layout.
fn keysAt(x: dyn.Value) dyn.Value.Error![]const Ui.Chord {
    const n = try x.len();
    if (n == 0) return &.{};
    return @as([*]const Ui.Chord, @ptrCast(@alignCast((try x.element(0)).ptr)))[0..@intCast(n)];
}

/// Sets `x` to a copy of `keys` in `a`.
fn setKeys(a: Allocator, x: dyn.Value, keys: []const lib.Chord) (dyn.Value.Error || error{OutOfMemory})!void {
    const copy = try a.alloc(Ui.Chord, keys.len);
    for (keys, copy) |k, *c| c.* = k.api();
    try x.setSlice(@intFromPtr(copy.ptr), copy.len);
}

/// The valid keys in a key field. Free it with `a`.
pub fn keysOf(a: Allocator, x: dyn.Value) error{OutOfMemory}![]const lib.Chord {
    var out: std.ArrayList(lib.Chord) = .empty;
    errdefer out.deinit(a);
    for (keysAt(x) catch return &.{}) |c| if (lib.Chord.held(c)) |k| try out.append(a, k);
    return out.toOwnedSlice(a);
}

fn enumOf(u: *const Unit, t: Unit.TypeId) ?Unit.Enum {
    return switch (u.resolved(t)) {
        .decl => |d| switch (u.decl(d).kind) {
            .@"enum" => |e| e,
            else => null,
        },
        else => null,
    };
}

pub fn isEntity(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .decl => |d| std.mem.eql(u8, u.decl(d).name, "Wraith.EntityId"),
        else => false,
    };
}

pub fn isPlace(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .decl => |d| std.mem.eql(u8, u.decl(d).name, "Wraith.Place"),
        else => false,
    };
}

pub fn isPart(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .decl => |d| std.mem.eql(u8, u.decl(d).name, "Wraith.PartId"),
        else => false,
    };
}

fn isChord(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .decl => |d| std.mem.eql(u8, u.decl(d).name, "Wraith.Ui.Chord"),
        else => false,
    };
}

pub fn argument(x: *const Unit.Attribute, field: u32) ?Unit.Value {
    for (x.args) |g| if (g.field == field and g.when == null) return g.value;
    return null;
}

pub fn number(x: *const Unit.Attribute, field: u32) ?f64 {
    return switch (argument(x, field) orelse return null) {
        .float => |f| f,
        .int => |n| @floatFromInt(n),
        else => null,
    };
}

pub fn string(x: *const Unit.Attribute, field: u32) ?[]const u8 {
    return switch (argument(x, field) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

pub fn orderOf(u: *const Unit, attributes: []const Unit.Attribute) i32 {
    const n = number(u.attribute(attributes, "Wraith.Order") orelse return 0, 0) orelse return 0;
    return @intFromFloat(n);
}

/// Its `Label`, or `name` as words.
pub fn labelOf(a: Allocator, u: *const Unit, attributes: []const Unit.Attribute, name: []const u8) error{OutOfMemory}![]const u8 {
    if (u.attribute(attributes, "Wraith.Label")) |x| if (string(x, 0)) |t| return t;
    return words(a, name);
}

/// `barPlace` is `Bar place`.
pub fn words(a: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        if (i == 0) {
            try out.append(a, std.ascii.toUpper(c));
        } else if (c == '_') {
            try out.append(a, ' ');
        } else if (std.ascii.isUpper(c) and !std.ascii.isUpper(name[i - 1])) {
            // Keeps capitals together, like in `useHDR`
            const run = i + 1 == name.len or std.ascii.isUpper(name[i + 1]);
            try out.appendSlice(a, &.{ ' ', if (run) c else std.ascii.toLower(c) });
        } else try out.append(a, c);
    }
    return out.items;
}

pub fn copied(a: Allocator, text: []const u8) error{OutOfMemory}!skry.String {
    return .from(try a.dupe(u8, text));
}

pub fn listed(a: Allocator, list: []const []const u8) error{OutOfMemory}!skry.Slice(skry.String) {
    const out = try a.alloc(skry.String, list.len);
    for (list, out) |from, *to| to.* = try copied(a, from);
    return .from(out);
}
