//! A component's value with its text and lists. Never changes. Reference counted.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const memory = @import("lib_memory");
const lang = @import("skry_lang");
const Checked = @import("../PluginSkry.zig").Checked;
const Component = @import("Component.zig");
const Answers = @import("../game/Answers.zig");
const Bridges = @import("../Bridges.zig");
const list = @import("../collections/list.zig");
const Field = @import("../settings/Field.zig");
const W = @import("wraith").Wraith;
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Stored = @This();

a: Allocator,
refs: os.atomic.Value(u32) = .init(1),

/// Holds what `value` points at.
arena: std.heap.ArenaAllocator,

value: dyn.Value,

/// Owns its type's unit, which outlasts the plugin. Null for the API's.
checked: ?*const Checked,

/// Entities it names, once per use, each with a reference.
entities: []const W.EntityId = &.{},

/// The parts a cached value lists or names.
parts: []const W.PartId = &.{},

pool: ?*Pool = null,

/// `x` is a value of `c`.
pub fn create(a: Allocator, c: *const Component, x: dyn.Value) error{ OutOfMemory, Invalid }!*Stored {
    return createFor(a, c.checked, .of(c), x);
}

/// The type is from `checked`.
pub fn createOf(a: Allocator, checked: ?*const Checked, x: dyn.Value) error{ OutOfMemory, Invalid }!*Stored {
    return createFor(a, checked, .{}, x);
}

const Names = struct {
    entities: bool = false,
    parts: bool = false,

    fn of(c: *const Component) Names {
        return .{ .entities = c.names_entities, .parts = c.names_parts and c.kind == .cached };
    }
};

fn createFor(a: Allocator, checked: ?*const Checked, names: Names, x: dyn.Value) error{ OutOfMemory, Invalid }!*Stored {
    const s = try a.create(Stored);
    errdefer a.destroy(s);
    s.* = .{ .a = a, .arena = .init(a), .value = undefined, .checked = null };
    errdefer s.arena.deinit();
    var scratch: dyn.copy.Scratch = .{};
    defer scratch.deinit(a);
    try s.fill(checked, names, x, &scratch);
    return s;
}

fn fill(s: *Stored, checked: ?*const Checked, names: Names, x: dyn.Value, scratch: *dyn.copy.Scratch) error{ OutOfMemory, Invalid }!void {
    const a = s.arena.allocator();
    s.value = dyn.copy.copyIn(s.a, a, x, .{}, scratch) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    s.entities = if (names.entities) try listed(W.EntityId, a, s.value) else &.{};
    s.parts = if (names.parts) try listed(W.PartId, a, s.value) else &.{};
    s.checked = checked;
    if (checked) |k| k.ref();
}

fn listed(comptime Id: type, a: Allocator, x: dyn.Value) error{ OutOfMemory, Invalid }![]const Id {
    var all: std.ArrayList(Id) = .empty;
    gather(Id, a, x, &all) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    return all.items;
}

/// Adds every `Id` in `x` to `all`, for entities or parts.
pub fn gather(comptime Id: type, a: Allocator, x: dyn.Value, all: *std.ArrayList(Id)) (Allocator.Error || dyn.Value.Error)!void {
    const is = if (Id == W.EntityId) Field.isEntity else if (Id == W.PartId) Field.isPart else @compileError("not an id");
    if (is(x.unit, x.type)) return all.append(a, @as(*const Id, @ptrCast(@alignCast(x.ptr))).*);
    switch (x.kind()) {
        .optional => if (try x.some()) |y| try gather(Id, a, y, all),
        .slice, .array => for (0..@intCast(try x.len())) |i| try gather(Id, a, try x.element(i), all),
        .@"struct" => {
            if (try x.base()) |b| try gather(Id, a, b, all);
            for (try x.fields(), 0..) |f, i| if (f.only.contains(x.variant) and f.type != null) try gather(Id, a, try x.field(@intCast(i)), all);
        },
        .@"union" => {
            const i = try x.fieldIndex(try (try x.base() orelse return).member() orelse return) orelse return;
            if ((try x.fields())[i].type != null) try gather(Id, a, try x.field(i), all);
        },
        .any => if (try x.held()) |y| try gather(Id, a, y, all),
        else => {},
    }
}

pub fn ref(s: *Stored) void {
    _ = s.refs.fetchAdd(1, .monotonic);
}

pub fn unref(s: *Stored) void {
    if (s.refs.fetchSub(1, .acq_rel) != 1) return;
    if (s.pool) |p| return p.put(s);
    s.destroy();
}

fn destroy(s: *Stored) void {
    s.arena.deinit();
    if (s.checked) |k| k.unref();
    s.a.destroy(s);
}

/// Whether its type is `c`, from `c`'s own unit.
pub fn isOf(s: *const Stored, c: *const Component) bool {
    return s.value.unit == c.unit and s.value.type == c.type and s.value.variant == c.variant;
}

/// Unused values to reuse, as values can be set every frame. Any thread.
pub const Pool = struct {
    a: Allocator,
    spare: memory.Pool(Stored),

    /// Guards `scratch`.
    lock: os.sync.Mutex = .{},

    scratch: dyn.copy.Scratch = .{},

    pub fn init(a: Allocator) Pool {
        return .{ .a = a, .spare = .init(a) };
    }

    /// Like `create`, but prefers reusing a value of `c`, as it's probably the same size.
    pub fn make(p: *Pool, c: *const Component, x: dyn.Value) error{ OutOfMemory, Invalid }!*Stored {
        const s = try p.spare.takeLike(c, struct {
            fn like(of: *const Component, one: *const Stored) bool {
                return one.isOf(of);
            }
        }.like);
        s.a = p.a;
        s.refs = .init(1);
        s.checked = null;
        s.pool = p;
        errdefer p.spare.give(s);
        p.lock.lock();
        defer p.lock.unlock();
        try s.fill(c.checked, .of(c), x, &p.scratch);
        return s;
    }

    fn put(p: *Pool, s: *Stored) void {
        if (s.checked) |k| k.unref();
        p.spare.give(s);
    }

    pub fn deinit(p: *Pool) void {
        p.spare.deinit();
        p.scratch.deinit(p.a);
    }
};

/// Values of two versions of a type are never the same.
pub fn same(x: ?*const Stored, y: ?*const Stored) bool {
    const a = (x orelse return y == null).value;
    const b = (y orelse return false).value;
    return a.ptr == b.ptr or (alike(.of(a), .of(b)) and (dyn.equal(a, b) catch false));
}

pub fn holds(s: *const Stored, x: dyn.Value) bool {
    const a = s.value;
    return alike(.of(a), .of(x)) and (dyn.equal(a, x) catch false);
}

pub fn as(s: *const Stored, a: Allocator, c: *const Component) error{OutOfMemory}!?dyn.Value {
    return converted(a, s.value, c);
}

/// `x` as `c`'s type, converted in `a`, or `x` if it's the same. Null if it can't be converted, which `Bridges` logs.
pub fn converted(a: Allocator, x: dyn.Value, c: *const Component) error{OutOfMemory}!?dyn.Value {
    return convertedFrom(a, c.bridges, x, .{ .unit = c.unit, .variant = c.variant, .type = c.type }, c);
}

/// Like `converted`, for a type that isn't a component.
pub fn convertedTo(a: Allocator, bridges: *Bridges, x: dyn.Value, T: Type) error{OutOfMemory}!?dyn.Value {
    return convertedFrom(a, bridges, x, T, null);
}

/// Fields `x` lacks start as `c`'s.
fn convertedFrom(a: Allocator, bridges: *Bridges, x: dyn.Value, T: Type, c: ?*const Component) error{OutOfMemory}!?dyn.Value {
    if (x.unit == T.unit and x.type == T.type and x.variant == T.variant) return x;
    var why: []const u8 = "";
    const found = try bridges.between(a, .{ .unit = x.unit, .variant = x.variant }, .{ .unit = T.unit, .variant = T.variant }, &why) orelse return null;
    if (found.bridge.isAlike(found.first, x.type)) return .at(T.unit, T.variant, T.type, x.ptr);
    const out = if (c) |y| try y.start(a) else try dyn.fill.make(a, T.unit, T.variant, T.type);
    found.bridge.convertValue(found.first, x, out) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return out;
}

/// Copies `x` to `to` as `T`. Text and lists stay `x`'s, or go in this task's answers if converted. False if it can't be, which `Bridges` logs.
pub fn copyAs(bridges: *Bridges, x: dyn.Value, T: Type, to: [*]u8) error{OutOfMemory}!bool {
    const n: usize = @intCast(T.unit.mem(T.type, T.variant).size);
    const is_same = x.unit == T.unit and x.type == T.type and x.variant == T.variant;
    const out = if (is_same) x else try convertedTo(try Answers.fresh(), bridges, x, T) orelse return false;
    @memcpy(to[0..n], out.ptr[0..n]);
    return true;
}

pub const Type = struct {
    unit: *const Unit,
    variant: usize,
    type: Unit.TypeId,

    pub fn of(x: dyn.Value) Type {
        return .{ .unit = x.unit, .variant = x.variant, .type = x.type };
    }

    fn with(x: Type, t: Unit.TypeId) Type {
        return .{ .unit = x.unit, .variant = x.variant, .type = t };
    }
};

/// The structs being compared, as one can have a list of itself.
const In = struct { decl: Unit.DeclId, next: ?*const In };

/// Whether two units' types match on this variant. Hashes cover every variant, so they can differ.
pub fn alike(x: Type, y: Type) bool {
    return alikeIn(x, y, null);
}

/// Whether two types have the same plain fields in the same places, ignoring names.
pub fn sameLayout(x: Type, y: Type) bool {
    var a: Spread = .{};
    var b: Spread = .{};
    a.add(x, 0);
    b.add(y, 0);
    return a.n > 0 and a.is_plain and b.is_plain and a.n == b.n and a.hash == b.hash and x.unit.mem(x.type, x.variant).size == y.unit.mem(y.type, y.variant).size;
}

/// Each number in a type and where it is, in order.
const Spread = struct {
    n: usize = 0,
    hash: u64 = 0,
    is_plain: bool = true,

    fn add(s: *Spread, t: Type, at: u64) void {
        const u = t.unit;
        switch (u.resolved(t.type)) {
            .bool, .int, .usize, .isize, .float => {
                s.n += 1;
                s.hash = std.hash.Wyhash.hash(s.hash, std.mem.asBytes(&[_]u64{ at, u.mem(t.type, t.variant).size, @intFromBool(u.resolved(t.type) == .float) }));
            },
            .array => |l| for (0..@intCast(l.len)) |i| s.add(t.with(l.child), at + i * u.mem(l.child, t.variant).size),
            .decl => |d| switch (u.decl(d).kind) {
                .@"struct" => |x| {
                    if (x.base) |b| s.add(t.with(b), at);
                    const layout = u.decl(d).layout[t.variant] orelse return s.fail();
                    for (layout.fields) |f| s.add(t.with(x.fields[f.field].type orelse continue), at + f.offset);
                },
                .thin => |x| s.add(t.with(x.backing), at),
                else => s.fail(),
            },
            else => s.fail(),
        }
    }

    fn fail(s: *Spread) void {
        s.is_plain = false;
    }
};

fn alikeIn(x: Type, y: Type, in: ?*const In) bool {
    const t = x.unit.resolved(x.type);
    const s = y.unit.resolved(y.type);
    if (std.meta.activeTag(t) != std.meta.activeTag(s)) return false;
    return switch (t) {
        .decl => |d| {
            var at = in;
            while (at) |one| : (at = one.next) if (one.decl == d) return true;
            return sameDecl(x, x.unit.decl(d), y, y.unit.decl(s.decl), &.{ .decl = d, .next = in });
        },
        .int => |i| std.meta.eql(i, s.int),
        .float => |bits| bits == s.float,
        .optional => |child| alikeIn(x.with(child), y.with(s.optional), in),
        .slice => |l| alikeIn(x.with(l.child), y.with(s.slice.child), in),
        .array => |l| l.len == s.array.len and alikeIn(x.with(l.child), y.with(s.array.child), in),
        .pointer => |p| p.many == s.pointer.many and sameName(x.with(p.child), y.with(s.pointer.child)),
        .function, .error_union, .param, .of, .name => false,
        else => true,
    };
}

/// Compares only names, as what a pointer leads to can be laid out differently.
fn sameName(x: Type, y: Type) bool {
    const t = x.unit.resolved(x.type);
    const s = y.unit.resolved(y.type);
    if (std.meta.activeTag(t) != std.meta.activeTag(s)) return false;
    return t != .decl or std.mem.eql(u8, x.unit.decl(t.decl).name, y.unit.decl(s.decl).name);
}

fn sameDecl(x: Type, d: *const Unit.Decl, y: Type, e: *const Unit.Decl, in: *const In) bool {
    if (d.hash == e.hash) return true;
    if (!std.mem.eql(u8, d.name, e.name) or std.meta.activeTag(d.kind) != std.meta.activeTag(e.kind)) return false;
    switch (d.kind) {
        .@"enum", .error_set => |members| {
            const others = switch (e.kind) {
                .@"enum", .error_set => |o| o,
                else => unreachable,
            };
            if (!alikeIn(x.with(members.backing), y.with(others.backing), in) or members.members.len != others.members.len) return false;
            for (members.members, others.members) |m, n| if (m.value != n.value or !std.mem.eql(u8, m.name, n.name)) return false;
            return true;
        },
        .thin => |thin| return alikeIn(x.with(thin.backing), y.with(e.kind.thin.backing), in),
        inline .@"struct", .@"union", .bitfield => |have, tag| {
            const other = @field(e.kind, @tagName(tag));
            if ((have.base == null) != (other.base == null) or have.fields.len != other.fields.len) return false;
            if (have.base) |b| if (!alikeIn(x.with(b), y.with(other.base.?), in)) return false;
            for (have.fields, other.fields) |f, g| {
                if (!std.mem.eql(u8, f.name, g.name) or (f.type == null) != (g.type == null)) return false;
                if (f.type) |ft| if (!alikeIn(x.with(ft), y.with(g.type.?), in)) return false;
            }
            const l = d.layout[x.variant] orelse return false;
            const m = e.layout[y.variant] orelse return false;
            if (l.size != m.size or l.payload != m.payload or l.fields.len != m.fields.len) return false;
            for (l.fields, m.fields) |f, g| if (f.field != g.field or f.offset != g.offset or f.size != g.size) return false;
            return true;
        },
        .trait => {
            const item = list.itemOfDecl(x.unit, d) orelse return false;
            return alikeIn(x.with(item), y.with(list.itemOfDecl(y.unit, e) orelse return false), in);
        },
        else => return false,
    }
}

const tests = struct {
    test "a type's the same one for one game as for every platform, unless it's another here" {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const place = "namespace Example; enum Way { up, down } type Id: u64; struct Place { id: Id, way: Way, name: string, in: []const Place }";
        const sources = [_][]const u8{
            place,
            place ++ " targets Shop { One: windows }",
            "namespace Example; enum Way { down, up } type Id: u64; struct Place { id: Id, way: Way, name: string, in: []const Place }",
            "namespace Example; enum Way { up, down } type Id: u32; struct Place { id: Id, way: Way, name: string, in: []const Place }",
        };
        var units: [sources.len]Unit = undefined;
        var all: [sources.len]Type = undefined;
        for (sources, &units, &all) |source, *u, *t| {
            var problems: std.ArrayList(lang.CheckDiagnostic) = .empty;
            u.* = try lang.check(a, &.{.{ .path = "example.skry", .source = source }}, .{}, &problems);
            const variant = for (u.variants, 0..) |v, i| {
                if (v.platform == dyn.platform.?) break i;
            } else unreachable;
            t.* = .{ .unit = u, .variant = variant, .type = u.decl(u.find("Example.Place").?).type.? };
        }
        try testing.expect(units[0].variants.len != units[1].variants.len);
        try testing.expect(alike(all[0], all[1]) and alike(all[1], all[0]));
        try testing.expect(!alike(all[0], all[2]) and !alike(all[0], all[3]));
    }
};

test {
    _ = tests;
}
