//! A checked Skry unit as a `Wraith.Types` source, from a plugin, the project or Wraith's API.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const Fibers = @import("host_fibers").Fibers;
const mem = @import("host_mem");
const wraith = @import("wraith");
const said = @import("said.zig");
const Names = @import("../game/Names.zig");
const StandIn = @import("../game/StandIn.zig");
const Checked = @import("../PluginSkry.zig").Checked;
const Unit = lang.Unit;
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Problem = Names.Problem;
const Error = W.TypeError.Error;
const OutOfMemory = error{OutOfMemory};

const SkryTypes = @This();

arena: std.heap.ArenaAllocator,
fibers: *Fibers,
names: *Names,

/// Whose names its statics and functions are found by.
owner: *const Names.Owner,

/// Its unit, unless it's Wraith's own.
checked: ?*Checked = null,

whole: Whole,

const Whole = struct {
    unit: *const Unit,
    variant: usize,
    list: []const W.Declared,

    /// The file whose private declarations it has, which its names refer to first.
    file: ?u32 = null,

    fn find(w: *const Whole, name: []const u8, why: *Problem) Error!*const Unit.Decl {
        const d = w.privateOf(name) orelse w.unit.decl(w.unit.find(name) orelse w.inheritedAs(name) orelse {
            why.print("can't find {s}", .{name});
            return error.NotFound;
        });
        if (d.only.contains(w.variant)) return d;
        why.print("{s} isn't on this platform", .{name});
        return error.NotFound;
    }

    /// A base's function, by the name of a type that comes from it.
    fn inheritedAs(w: *const Whole, name: []const u8) ?Unit.DeclId {
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
        return w.unit.memberOf(w.unit.find(name[0..dot]) orelse return null, name[dot + 1 ..]);
    }

    fn privateOf(w: *const Whole, name: []const u8) ?*const Unit.Decl {
        const file = w.file orelse return null;
        for (w.unit.decls) |*d| if (d.visibility == .private and d.source.file == file and std.mem.eql(u8, d.name, name)) return d;
        return null;
    }

    fn outlineOf(w: *const Whole, a: Allocator, d: *const Unit.Decl) OutOfMemory!W.TypeOutline {
        const u = w.unit;
        var rows: std.ArrayList(W.TypeRow) = .empty;
        var base: []const u8 = "";
        switch (d.kind) {
            .@"struct", .@"union", .bitfield => |x| {
                if (x.base) |b| base = try w.spelled(a, b);
                try w.addFields(a, d, x, &rows);
            },
            .@"enum", .error_set => |x| {
                base = try w.spelled(a, x.backing);
                for (x.members) |*m| if (m.only.contains(w.variant)) {
                    var r = row(.member, m.name, m.doc);
                    r.value = .from(std.math.cast(i64, m.value) orelse @as(i64, @bitCast(@as(u64, @truncate(@as(u128, @bitCast(m.value)))))));
                    try rows.append(a, r);
                };
            },
            .thin => |x| base = try w.spelled(a, x.backing),
            .alias => |x| base = try w.spelled(a, x),
            .trait => |x| {
                var bases: std.Io.Writer.Allocating = .init(a);
                for (x.bases, 0..) |b, i| {
                    if (i > 0) bases.writer.writeAll(", ") catch return error.OutOfMemory;
                    u.spell(&bases.writer, b) catch return error.OutOfMemory;
                }
                base = bases.written();
                for (x.functions) |*m| if (m.only.contains(w.variant)) {
                    var r = row(.function, m.name, m.doc);
                    try w.sign(a, m.signature, &r);
                    try rows.append(a, r);
                };
            },
            .attribute => |x| for (x.fields) |*f| {
                var r = row(.field, f.name, f.doc);
                if (f.type) |t| r.type = .from(try w.spelled(a, t));
                try rows.append(a, r);
            },
            .constant => |x| {
                var r = row(.variable, d.name, d.doc);
                try w.hold(a, x.type, &r);
                switch (x.value) {
                    .int => |n| r.value = .from(std.math.cast(i64, n)),
                    .bool => |b| r.value = .from(@intFromBool(b)),
                    else => {},
                }
                try rows.append(a, r);
            },
            .static => |x| {
                var r = row(.variable, d.name, d.doc);
                r.fullName = .from(d.name);
                try w.hold(a, x.type, &r);
                w.encode(d.attributes, &r);
                try rows.append(a, r);
            },
            .function => |x| {
                var r = row(.function, d.name, d.doc);
                r.fullName = .from(d.name);
                try w.sign(a, x.signature, &r);
                try rows.append(a, r);
            },
            .@"opaque", .table => {},
        }
        return .{
            .name = .from(d.name),
            .kind = kindOf(d) orelse .unsized,
            .doc = .from(d.doc orelse ""),
            .file = fileOf(u, d.source.file),
            .size = .from(sizeOf(d, w.variant)),
            .base = .from(base),
            .rows = .from(rows.items),
            .attributes = try w.attributesOf(a, d.attributes),
        };
    }

    /// In the order they're in memory, or as written without a layout.
    fn addFields(w: *const Whole, a: Allocator, d: *const Unit.Decl, x: Unit.Container, rows: *std.ArrayList(W.TypeRow)) OutOfMemory!void {
        const layout = if (w.variant < d.layout.len) d.layout[w.variant] else null;
        const in = d.source.file;
        const source = w.unit.files[in].source;
        const ast: ?lang.Ast = if (std.mem.find(u8, source, "extend") == null) null else lang.parse(a, source, null) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else null;
        const placed = if (layout) |l| l.fields else {
            for (x.fields) |*f| try w.addField(a, f, rows);
            return;
        };
        for (placed) |p| {
            const f = &x.fields[p.field];
            try w.addField(a, f, rows);
            if (f.source.file != in or (ast != null and isExtended(ast.?.items, f.source.at))) rows.items[rows.items.len - 1].extendedIn = fileOf(w.unit, f.source.file);
            const r = &rows.items[rows.items.len - 1];
            if (d.kind == .bitfield) {
                r.offset = .from(0);
                r.size = std.math.lossyCast(u32, layout.?.size);
                r.bit = @intCast(p.offset);
                r.bits = @intCast(p.size);
            } else {
                r.offset = .from(std.math.lossyCast(u32, p.offset));
                r.size = std.math.lossyCast(u32, p.size);
            }
        }
    }

    /// Whether what's at `at` is in an `extend`.
    fn isExtended(items: []const lang.Ast.Item, at: u32) bool {
        for (items) |item| {
            const inside = switch (item.kind) {
                // `namespace X;` ends before what's in it
                .namespace => |n| n.items orelse continue,
                .container => |x| if (x.extends and at >= item.at and at < item.end) return true else continue,
                else => continue,
            };
            if (at >= item.at and at < item.end) return isExtended(inside, at);
        }
        return false;
    }

    fn addField(w: *const Whole, a: Allocator, f: *const Unit.Field, rows: *std.ArrayList(W.TypeRow)) OutOfMemory!void {
        var r = row(.field, f.name, f.doc);
        if (f.type) |t| try w.hold(a, t, &r);
        w.encode(f.attributes, &r);
        r.attributes = try w.attributesOf(a, f.attributes);
        try rows.append(a, r);
    }

    fn attributesOf(w: *const Whole, a: Allocator, all: []const Unit.Attribute) OutOfMemory!skry.ConstSlice(W.TypeAttribute) {
        const out = try a.alloc(W.TypeAttribute, all.len);
        for (all, out) |*at, *to| {
            var values: std.ArrayList(skry.String) = .empty;
            const decl = w.unit.decl(at.decl);
            for (decl.kind.attribute.fields, 0..) |*f, i| if (at.arg(@intCast(i), w.variant)) |value| try w.addValue(a, &values, f.type, value);
            to.* = .{ .name = .from(decl.name), .values = .from(values.items) };
        }
        return .from(out);
    }

    fn addValue(w: *const Whole, a: Allocator, to: *std.ArrayList(skry.String), t: ?Unit.TypeId, value: Unit.Value) OutOfMemory!void {
        const declared: Unit.Type = if (t) |x| w.unit.types[@backingInt(x)] else .void;
        const text: []const u8 = switch (value) {
            .int => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
            .float => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
            .bool => |b| if (b) "true" else "false",
            .string => |s| s,
            .name => |n| name: {
                var all: std.ArrayList(u8) = .empty;
                try all.appendSlice(a, w.unit.decl(n.decl).name);
                for (n.fields) |f| try all.print(a, ".{s}", .{f});
                break :name all.items;
            },
            .items => |all| {
                for (all) |one| try w.addValue(a, to, if (declared == .slice) declared.slice.child else null, one);
                return;
            },
            .member => |m| if (declared == .decl) w.unit.decl(declared.decl).kind.@"enum".members[m].name else return,
            .null, .fields, .case => return,
        };
        try to.append(a, .from(text));
    }

    fn row(kind: W.TypeRowKind, name: []const u8, doc: ?[]const u8) W.TypeRow {
        return .{
            .kind = kind,
            .name = .from(name),
            .fullName = .empty,
            .doc = .from(doc orelse ""),
            .type = .empty,
            .params = .empty,
            .offset = .from(null),
            .size = 0,
            .holds = .other,
            .opens = .empty,
            .pointer = false,
            .items = .from(null),
            .bit = 0,
            .bits = 0,
            .value = .from(null),
            .bigEndian = false,
        };
    }

    fn spelled(w: *const Whole, a: Allocator, t: Unit.TypeId) OutOfMemory![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        w.unit.spell(&out.writer, t) catch return error.OutOfMemory;
        return out.written();
    }

    /// What function `r` takes and gives, like `(hp: i32) bool`.
    fn sign(w: *const Whole, a: Allocator, s: Unit.Signature, r: *W.TypeRow) OutOfMemory!void {
        var out: std.Io.Writer.Allocating = .init(a);
        w.writeSigned(&out.writer, s) catch return error.OutOfMemory;
        r.type = .from(out.written());
        const params = try a.alloc(W.TypeParam, s.params.len);
        for (s.params, params) |p, *to| {
            var one = row(.field, p.name, null);
            try w.hold(a, p.type, &one);
            to.* = .{ .name = one.name, .type = one.type, .holds = .other, .opens = .empty, .pointer = false, .size = one.size, .items = one.items };
            describe(to, one);
        }
        r.params = .from(params);
        var gives = row(.field, "", null);
        try w.hold(a, s.ret, &gives);
        describe(r, gives);
    }

    /// What one value is, which several aren't.
    fn describe(to: anytype, one: W.TypeRow) void {
        if (one.items.get() != null) return;
        to.holds = one.holds;
        to.opens = one.opens;
        to.pointer = one.pointer;
    }

    fn writeSigned(w: *const Whole, out: *std.Io.Writer, s: Unit.Signature) !void {
        try out.writeByte('(');
        for (s.params, 0..) |p, i| {
            if (i > 0) try out.writeAll(", ");
            if (p.name.len > 0) try out.print("{s}: ", .{p.name});
            try w.unit.spell(out, p.type);
        }
        if (s.variadic) try out.writeAll(if (s.params.len > 0) ", ..." else "...");
        try out.writeAll(") ");
        try w.unit.spell(out, s.ret);
    }

    /// What `r`'s value of type `t` is.
    fn hold(w: *const Whole, a: Allocator, t: Unit.TypeId, r: *W.TypeRow) OutOfMemory!void {
        const u = w.unit;
        const word: u32 = u.variants[w.variant].platform.pointerSize();
        if (u.bigOf(t)) |held| {
            try w.hold(a, held, r);
            r.bigEndian = true;
            return;
        }
        r.type = .from(try w.spelled(a, t));
        r.size = std.math.lossyCast(u32, w.sized(t));
        var at = u.resolved(t);
        // A pointer that's null when empty is the same as without the optional
        if (at == .optional and u.nullable(at.optional)) at = u.resolved(at.optional);
        switch (at) {
            .cstring => r.* = run(r.*, .character, .of(.ended), true, 1),
            .osstring => r.* = run(r.*, .character, .of(.ended), true, if (u.variants[w.variant].platform.os() == .windows) 2 else 1),
            .string => r.* = run(r.*, .character, .of(.{ .beside = word }), true, 1),
            .slice => |s| {
                r.* = run(r.*, .other, .of(.{ .beside = word }), true, std.math.lossyCast(u32, w.sized(s.child)));
                try w.holdItem(a, s.child, r);
            },
            // Its length is in another field, so there's no fixed size
            .array => |s| if (s.count == null and s.len_param == null) {
                r.* = run(r.*, .other, .of(.{ .fixed = std.math.lossyCast(u32, s.len) }), false, std.math.lossyCast(u32, w.sized(s.child)));
                try w.holdItem(a, s.child, r);
            },
            else => w.holdOne(at, r),
        }
    }

    /// Its text's `Encoding`.
    fn encode(w: *const Whole, attributes: []const Unit.Attribute, r: *W.TypeRow) void {
        var items = r.items.get() orelse return;
        const written = w.unit.attribute(attributes, "Wraith.Encoding") orelse return;
        items.encoding = switch (written.arg(0, w.variant) orelse return) {
            .member => |m| @fromBackingInt(@intCast(m)),
            else => return,
        };
        r.items = .from(items);
    }

    fn run(r: W.TypeRow, holds: W.TypeHolds, count: W.TypeCount, pointed: bool, stride: u32) W.TypeRow {
        var out = r;
        out.holds = holds;
        out.items = .from(@as(W.TypeItems, .{ .count = count, .pointed = pointed, .first = 0, .stride = stride }));
        return out;
    }

    /// 0 in a generic, which isn't laid out.
    fn sized(w: *const Whole, t: Unit.TypeId) u64 {
        return switch (w.unit.typeOf(t)) {
            .decl => |d| if (w.unit.decl(d).kind == .alias or w.unit.decl(d).kind == .trait or w.unit.decl(d).kind == .error_set or sizeOf(w.unit.decl(d), w.variant) != null) w.unit.mem(t, w.variant).size else 0,
            .optional => |c| if (w.sized(c) == 0) 0 else w.unit.mem(t, w.variant).size,
            .array => |x| x.len * w.sized(x.child),
            .error_union => |eu| if (w.unit.typeOf(eu.payload) != .void and w.sized(eu.payload) == 0) 0 else w.unit.mem(t, w.variant).size,
            else => w.unit.mem(t, w.variant).size,
        };
    }

    fn holdItem(w: *const Whole, a: Allocator, t: Unit.TypeId, r: *W.TypeRow) OutOfMemory!void {
        const held = w.unit.bigOf(t) orelse return w.holdOne(w.unit.resolved(t), r);
        r.type = .from(try std.mem.replaceOwned(u8, a, r.type.slice(), try w.spelled(a, t), try w.spelled(a, held)));
        r.bigEndian = true;
        w.holdOne(w.unit.resolved(held), r);
    }

    /// One value, which isn't several.
    fn holdOne(w: *const Whole, t: Unit.Type, r: *W.TypeRow) void {
        const u = w.unit;
        switch (t) {
            .bool => r.holds = .flag,
            .int => |i| r.holds = if (i.signed) .signed else .unsigned,
            .usize => r.holds = .unsigned,
            .isize => r.holds = .signed,
            .float => r.holds = .number,
            .utf8, .utf16 => r.holds = .character,
            .pointer => |p| switch (u.resolved(p.child)) {
                .decl => |d| if (opens(u.decl(d))) {
                    r.holds = .structure;
                    r.opens = .from(u.decl(d).name);
                    r.pointer = true;
                },
                else => {},
            },
            .decl => |d| {
                const x = u.decl(d);
                switch (x.kind) {
                    .@"enum", .error_set => |e| {
                        w.holdOne(u.resolved(e.backing), r);
                        r.opens = .from(x.name);
                    },
                    .thin => |thin| w.holdOne(u.resolved(thin.backing), r),
                    else => if (opens(x)) {
                        r.holds = .structure;
                        r.opens = .from(x.name);
                    },
                }
            },
            else => {},
        }
    }

    fn opens(d: *const Unit.Decl) bool {
        return switch (d.kind) {
            .@"struct", .@"union", .bitfield => true,
            else => false,
        };
    }
};

/// Everything in `unit`, libraries' too, which outlasts this.
pub fn of(a: Allocator, fibers: *Fibers, names: *Names, owner: *const Names.Owner, unit: *const Unit, variant: usize) error{OutOfMemory}!SkryTypes {
    var arena: std.heap.ArenaAllocator = .init(a);
    errdefer arena.deinit();
    const all = try listOf(arena.allocator(), unit, variant, .libraries);
    return .{ .arena = arena, .fibers = fibers, .names = names, .owner = owner, .whole = .{ .unit = unit, .variant = variant, .list = all } };
}

/// What `checked` declares itself, without its libraries. With `private`, only its file's private ones.
pub fn ofPlugin(a: Allocator, fibers: *Fibers, names: *Names, owner: *const Names.Owner, checked: *Checked, private: bool) error{OutOfMemory}!SkryTypes {
    var arena: std.heap.ArenaAllocator = .init(a);
    errdefer arena.deinit();
    const unit = &checked.unit.?;
    const variant = checked.variant.?;
    const file = if (private) checked.file() else null;
    const all = try listOf(arena.allocator(), unit, variant, if (file) |f| .{ .private = f } else .local);
    checked.ref();
    return .{ .arena = arena, .fibers = fibers, .names = names, .owner = owner, .checked = checked, .whole = .{ .unit = unit, .variant = variant, .list = all, .file = file } };
}

/// What function `s` takes and gives, as `Wraith.Located` has them, in `a`.
pub fn located(a: Allocator, unit: *const Unit, variant: usize, s: Unit.Signature, to: *W.Located) OutOfMemory!void {
    const w: Whole = .{ .unit = unit, .variant = variant, .list = &.{} };
    var r = Whole.row(.function, "", null);
    try w.sign(a, s, &r);
    to.params = r.params;
    try locatedStatic(a, unit, variant, s.ret, to);
}

/// A static of type `t` as a `Wraith.Located`: no params, `t` as the result.
pub fn locatedStatic(a: Allocator, unit: *const Unit, variant: usize, t: Unit.TypeId, to: *W.Located) OutOfMemory!void {
    const w: Whole = .{ .unit = unit, .variant = variant, .list = &.{} };
    var gives = Whole.row(.field, "", null);
    try w.hold(a, t, &gives);
    to.result = .{ .name = .empty, .type = gives.type, .holds = .other, .opens = .empty, .pointer = false, .size = gives.size, .items = gives.items };
    Whole.describe(&to.result, gives);
}

pub fn deinit(v: *SkryTypes) void {
    v.arena.deinit();
    if (v.checked) |c| c.unref();
}

const Which = union(enum) {
    /// Of no library.
    local,

    /// Every library's but Skry's.
    libraries,

    /// Only a file's private declarations.
    private: u32,

    fn has(w: Which, u: *const Unit, id: Unit.DeclId) bool {
        return switch (w) {
            .local => u.libraryOf(id) == null,
            .libraries => !u.isSkry(id),
            .private => |file| u.decl(id).visibility == .private and u.decl(id).source.file == file,
        };
    }
};

fn listOf(a: Allocator, u: *const Unit, variant: usize, which: Which) error{OutOfMemory}![]const W.Declared {
    var out: std.ArrayList(W.Declared) = .empty;
    for (u.decls, 0..) |*d, i| {
        const id: Unit.DeclId = @fromBackingInt(@intCast(i));
        if (!which.has(u, id)) continue;
        // Generic instances are only made where they're used
        if (d.instance != null or !d.only.contains(variant)) continue;
        const kind = kindOf(d) orelse continue;
        try out.append(a, .{ .name = .from(d.name), .kind = kind, .doc = .from(d.doc orelse ""), .file = fileOf(u, d.source.file), .size = .from(sizeOf(d, variant)) });
    }
    return out.items;
}

fn kindOf(d: *const Unit.Decl) ?W.DeclaredKind {
    return switch (d.kind) {
        .@"struct" => .structure,
        .@"union" => .variant,
        .bitfield => .bitfield,
        .@"enum" => .enumeration,
        .error_set => .errors,
        .thin => .thin,
        .alias => .alias,
        .@"opaque" => .unsized,
        .constant => .constant,
        .function => .function,
        .static => .variable,
        .trait => .trait,
        .attribute => .attribute,
        .table => null,
    };
}

fn fileOf(u: *const Unit, file: u32) skry.String {
    const f = u.files[file];
    // The project's own comes from the project
    return .from(if (f.library == null and !std.fs.path.isAbsolute(f.path)) f.path else std.fs.path.basename(f.path));
}

fn sizeOf(d: *const Unit.Decl, variant: usize) ?u32 {
    if (variant >= d.layout.len) return null;
    return std.math.lossyCast(u32, (d.layout[variant] orelse return null).size);
}

// `Wraith.TypeSource`, with results in `a`

pub fn list(v: *SkryTypes, _: Allocator, _: *Problem) Error![]const W.Declared {
    return v.whole.list;
}

pub fn outline(v: *SkryTypes, a: Allocator, name: []const u8, why: *Problem) Error!W.TypeOutline {
    const w = &v.whole;
    const d = try w.find(name, why);
    return w.outlineOf(a, d) catch error.Failed;
}

pub fn address(v: *SkryTypes, _: Allocator, name: []const u8, why: *Problem) Error!usize {
    const w = &v.whole;
    const d = try w.find(name, why);
    if (w.unit.attribute(d.attributes, "Wraith.At")) |at| if (at.arg(0, w.variant)) |text| {
        return v.names.eval(v.owner, text.string, &.{}, why) catch error.NotFound;
    };
    if (methodOf(w, d)) |method| return v.names.managed.find(method, why) orelse error.NotFound;
    const in_table = d.kind == .function and d.kind.function.found == .slot;
    why.print("{s} {s}", .{ d.name, if (in_table) "is in each object's table, so it has no address of its own" else "has no address in the game" });
    return error.Unsupported;
}

pub fn call(v: *SkryTypes, a: Allocator, name: []const u8, args: []const skry.String, why: *Problem) Error![]const u8 {
    const w = &v.whole;
    const u = w.unit;
    const d = try w.find(name, why);
    if (d.kind != .function or d.kind.function.signature.variadic) {
        why.print("{s} {s}", .{ d.name, if (d.kind == .function) "takes any number of arguments, which text can't give" else "isn't a function" });
        return error.Unsupported;
    }
    const sig = d.kind.function.signature;
    if (args.len != sig.params.len) {
        why.print("{s} takes {d}, not {d}", .{ d.name, sig.params.len, args.len });
        return error.Unsupported;
    }
    const given = a.alloc(dyn.Value, args.len) catch return error.Failed;
    for (given, args, sig.params) |*to, text, p| {
        to.* = dyn.fill.make(a, u, w.variant, p.type) catch return error.Failed;
        var bad: Problem = .init(a);
        said.read(a, to.*, text.slice(), .{ .names = v.names, .owner = v.owner }, &bad) catch |err| {
            if (err == error.OutOfMemory) return error.Failed;
            why.print("{s}: {s}", .{ p.name, bad.message() });
            return error.Unsupported;
        };
    }
    const out = dyn.fill.make(a, u, w.variant, sig.ret) catch return error.Failed;
    if (methodOf(w, d)) |method| {
        _ = StandIn.hasObjects(u, sig) catch |err| {
            why.print("{s} uses types C# doesn't have", .{d.name});
            return err;
        };
        const values = a.alloc(W.ManagedValue, given.len) catch return error.Failed;
        for (values, given) |*to, x| to.* = StandIn.valueOf(a, x) catch return error.Failed;
        StandIn.through(&v.names.managed, d.name, method, values, out, why) catch |err| return switch (err) {
            error.NotFound => error.NotFound,
            error.Unreadable => error.Unreadable,
            error.Unsupported => error.Unsupported,
            else => error.Failed,
        };
    } else {
        const at = switch (d.kind.function.found) {
            .slot => |s| mem.Address.at(@intCast(given[0].address() catch 0)).vtable(s.on(d.*, w.variant) orelse return error.NotFound).unwrap() catch {
                why.print("there's no object at that address", .{});
                return error.Unreadable;
            },
            else => try v.address(a, name, why),
        };
        const plan = dyn.Plan.function(a, u, d.kind.function, w.variant) catch |err| {
            if (err == error.Unsupported) why.print("can't call {s} from here", .{d.name});
            return if (err == error.Unsupported) error.Unsupported else error.Failed;
        };
        const pointers = a.alloc(*const anyopaque, given.len) catch return error.Failed;
        for (pointers, given) |*to, x| to.* = x.ptr;
        const Calling = struct {
            plan: *const dyn.Plan,
            at: usize,
            args: []const *const anyopaque,
            out: *anyopaque,

            fn run(c: *@This()) void {
                dyn.call(c.plan, c.at, c.args, c.out);
            }
        };
        // The game's code wants a whole stack
        var calling: Calling = .{ .plan = &plan, .at = at, .args = pointers, .out = out.ptr };
        v.fibers.runOffFiber(&calling, Calling.run);
    }
    return answer(a, out, v.names, why) catch |err| return if (err == error.Gave) error.Failed else {
        why.set("");
        return error.Failed;
    };
}

/// `out` as text, or if it's an error, `why` says which.
fn answer(a: Allocator, out: dyn.Value, names: *Names, why: *Problem) ![]const u8 {
    const gave = if (out.kind() == .error_union) try out.payload() else out;
    const failure: ?dyn.Value = switch (out.kind()) {
        .error_union => try out.failure(),
        .error_set => out,
        else => null,
    };
    if (failure) |f| if (try f.int() != 0) {
        if (try f.member()) |m| why.print("it returned {s}", .{m}) else why.print("it returned error {d}", .{try f.int()});
        return error.Gave;
    };
    if (failure != null and out.kind() == .error_set) return "";
    var text: std.Io.Writer.Allocating = .init(a);
    try said.write(a, &text.writer, gave, names);
    return text.written();
}

/// The C# method `d` is for, if it's `Managed`.
fn methodOf(w: *const Whole, d: *const Unit.Decl) ?[]const u8 {
    if (d.kind != .function) return null;
    const at = w.unit.attribute(d.attributes, "Wraith.Managed") orelse return null;
    return (at.arg(0, w.variant) orelse return null).string;
}

const tests = struct {
    const testing = std.testing;

    test "text says how it's written, on each target" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        const unit = try lang.check(a, &.{
            .{ .path = "wraith.skry", .source =
            \\namespace Wraith;
            \\enum TextEncoding { utf8, latin1, cp1252, shiftJis }
            \\[On(field, static)] attribute Encoding { encoding: TextEncoding }
            },
            .{ .path = "game.skry", .source =
            \\namespace Game;
            \\use Wraith;
            \\struct Person { [Encoding(shiftJis)] name: [8]utf8, [Encoding(x86: cp1252)] title: cstring, [Encoding(shiftJis)] age: i32 }
            },
        }, .{}, &diagnostics);
        for ([_]Unit.Platform{ .windows_x64, .windows_x86 }, [_]W.TextEncoding{ .utf8, .cp1252 }) |platform, title| {
            const w: Whole = .{ .unit = &unit, .variant = unit.variant(platform, &.{}).?, .list = &.{} };
            const rows = (try w.outlineOf(a, unit.decl(unit.find("Game.Person").?))).rows.slice();
            try testing.expectEqual(.shiftJis, rows[0].items.get().?.encoding);
            try testing.expectEqual(title, rows[1].items.get().?.encoding);
            try testing.expectEqual(null, rows[2].items.get());
        }
    }

    test "a field an extend adds says which file that's in" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        const unit = try lang.check(a, &.{
            .{ .path = "a.skry", .source = "namespace Game { [Size(16)] struct S { a: u8, [Offset(4)] b: u32 } extend struct S { [Offset(8)] c: u32 } }" },
            .{ .path = "b.skry", .source = "namespace Game;\nextend struct S { [Offset(2)] d: u16 }" },
        }, .{}, &diagnostics);
        const w: Whole = .{ .unit = &unit, .variant = unit.variant(.windows_x64, &.{}).?, .list = &.{} };
        const rows = (try w.outlineOf(a, unit.decl(unit.find("Game.S").?))).rows.slice();
        for (rows, [_][2][]const u8{ .{ "a", "" }, .{ "d", "b.skry" }, .{ "b", "" }, .{ "c", "a.skry" } }) |r, want| {
            try testing.expectEqualStrings(want[0], r.name.slice());
            try testing.expectEqualStrings(want[1], r.extendedIn.slice());
        }
    }

    test "types and fields have their attributes" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        const unit = try lang.check(a, &.{.{ .path = "a.skry", .source =
            \\namespace Game;
            \\[On(field)] attribute Link { to: []name }
            \\[On(struct)] attribute Shows { column: name }
            \\[On(field)] attribute Icon {}
            \\enum How { a, b }
            \\[On(field)] attribute Most { most: i32, why: string, how: How }
            \\[Shows(S.b)] struct S { [Link(S, T)] a: u8, [Icon, Most(-3, "it's full", b)] b: u32 }
            \\struct T { x: u8 }
        }}, .{}, &diagnostics);
        const w: Whole = .{ .unit = &unit, .variant = unit.variant(.windows_x64, &.{}).?, .list = &.{} };
        const s = try w.outlineOf(a, unit.decl(unit.find("Game.S").?));
        var text: std.Io.Writer.Allocating = .init(a);
        const rows = s.rows.slice();
        for ([_]skry.ConstSlice(W.TypeAttribute){ s.attributes, rows[0].attributes, rows[1].attributes }) |all| {
            for (all.slice()) |one| {
                try text.writer.writeAll(one.name.slice());
                for (one.values.slice()) |v| try text.writer.print(" {s}", .{v.slice()});
                try text.writer.writeAll("\n");
            }
        }
        try testing.expectEqualStrings("Game.Shows Game.S.b\nGame.Link Game.S Game.T\nGame.Icon\nGame.Most -3 it's full b\n", text.written());
    }

    test "fields, members and functions say where they are and how they're read" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        const unit = try lang.check(a, &.{.{ .path = "some/game.skry", .source =
            \\namespace Game;
            \\enum Side: u8 { left, right = 5 }
            \\bitfield Flags: u32 { alive: bool, level: u8: 7 }
            \\struct Spot { x: f32, y: f32 }
            \\/// Who's played.
            \\struct Player {
            \\    /// Till it's over.
            \\    health: i32,
            \\    side: Side,
            \\    flags: Flags,
            \\    at: Spot,
            \\    trail: [4]Spot,
            \\    name: string,
            \\    title: cstring,
            \\    rivals: []*Player,
            \\    next: ?*Player,
            \\    [Export("game.dll")] fn heal(by: i32) void;
            \\}
            \\struct Boss: Player { rage: f64 }
            \\[BigEndian] struct Saved { id: u32, parts: [2]u16, kind: u8 }
            \\struct Box<T> { value: T, more: []T }
            \\const most: u32 = 100;
            \\[Export("game.dll")] fn spawn(health: i32, side: Side) ?*Player;
        }}, .{}, &diagnostics);
        var w: Whole = .{ .unit = &unit, .variant = unit.variant(.windows_x64, &.{}).?, .list = &.{} };
        w.list = try listOf(a, &unit, w.variant, .local);
        try testing.expectEqual(10, w.list.len);
        for (w.list) |x| try testing.expectEqualStrings("some/game.skry", x.file.slice());

        const player = try w.outlineOf(a, unit.decl(unit.find("Game.Player").?));
        try testing.expectEqualStrings("Who's played.", player.doc.slice());
        const rows = player.rows.slice();
        const Field = struct { []const u8, []const u8, u32, W.TypeHolds, []const u8, bool };
        for ([_]Field{
            .{ "health", "i32", 0, .signed, "", false },
            .{ "side", "Game.Side", 4, .unsigned, "Game.Side", false },
            .{ "flags", "Game.Flags", 8, .structure, "Game.Flags", false },
            .{ "at", "Game.Spot", 12, .structure, "Game.Spot", false },
            .{ "trail", "[4]Game.Spot", 20, .structure, "Game.Spot", false },
            .{ "name", "string", 56, .character, "", false },
            .{ "title", "cstring", 72, .character, "", false },
            .{ "rivals", "[]*Game.Player", 80, .structure, "Game.Player", true },
            .{ "next", "?*Game.Player", 96, .structure, "Game.Player", true },
        }, rows) |wanted, r| {
            errdefer std.debug.print("{s}\n", .{r.name.slice()});
            try testing.expectEqualStrings(wanted[0], r.name.slice());
            try testing.expectEqualStrings(wanted[1], r.type.slice());
            try testing.expectEqual(wanted[2], r.offset.get().?);
            try testing.expectEqual(wanted[3], r.holds);
            try testing.expectEqualStrings(wanted[4], r.opens.slice());
            try testing.expectEqual(wanted[5], r.pointer);
        }
        try testing.expectEqualStrings("Till it's over.", rows[0].doc.slice());
        try testing.expectEqual(null, rows[3].items.get());
        const trail = rows[4].items.get().?;
        try testing.expect(!trail.pointed and trail.stride == 8 and trail.count.get().?.fixed == 4);
        const name = rows[5].items.get().?;
        try testing.expect(name.pointed and name.stride == 1 and name.count.get().?.beside == 8);
        try testing.expectEqual(W.TypeCountKind.ended, rows[6].items.get().?.count.tag);
        try testing.expectEqual(8, rows[7].items.get().?.stride);

        const flags = (try w.outlineOf(a, unit.decl(unit.find("Game.Flags").?))).rows.slice();
        try testing.expect(flags[1].bit == 1 and flags[1].bits == 7 and flags[1].holds == .unsigned);
        try testing.expectEqual(5, (try w.outlineOf(a, unit.decl(unit.find("Game.Side").?))).rows.slice()[1].value.get().?);
        try testing.expectEqualStrings("Game.Player", (try w.outlineOf(a, unit.decl(unit.find("Game.Boss").?))).base.slice());
        try testing.expectEqual(100, (try w.outlineOf(a, unit.decl(unit.find("Game.most").?))).rows.slice()[0].value.get().?);
        const spawn = (try w.outlineOf(a, unit.decl(unit.find("Game.spawn").?))).rows.slice()[0];
        try testing.expectEqualStrings("(health: i32, side: Game.Side) ?*Game.Player", spawn.type.slice());
        try testing.expectEqualStrings("side", spawn.params.slice()[1].name.slice());
        const side = spawn.params.slice()[1];
        try testing.expectEqualStrings("Game.Side", side.type.slice());
        try testing.expect(side.holds == .unsigned and std.mem.eql(u8, side.opens.slice(), "Game.Side"));
        try testing.expect(spawn.pointer and std.mem.eql(u8, spawn.opens.slice(), "Game.Player"));

        // A big-endian one says so, as the type it's written with
        const saved = (try w.outlineOf(a, unit.decl(unit.find("Game.Saved").?))).rows.slice();
        for (saved, [_][]const u8{ "u32", "[2]u16", "u8" }, [_]bool{ true, true, false }) |r, wanted, big| {
            try testing.expectEqualStrings(wanted, r.type.slice());
            try testing.expect(r.bigEndian == big and r.holds == .unsigned);
        }
        var why: Problem = .init(a);
        try testing.expectEqualStrings("Game.Player.heal", (try w.find("Game.Boss.heal", &why)).name);

        // A generic has its fields, nowhere
        const box = try w.outlineOf(a, unit.decl(unit.find("Game.Box").?));
        try testing.expectEqual(null, box.size.get());
        try testing.expectEqual(null, box.rows.slice()[0].offset.get());
        try testing.expectEqualStrings("[]T", box.rows.slice()[1].type.slice());
    }
};

test {
    _ = tests;
}
