//! The tweaks and groups in a file, and any problems with them.

const std = @import("std");
const lang = @import("skry_lang");
const Chord = @import("host_input").Chord;
const wraith = @import("wraith");
const Declared = @import("../settings/Declared.zig");
const Field = @import("../settings/Field.zig");
const W = wraith.Wraith;
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Definition = @This();

/// Each one comes after its parent.
entries: []const Entry,

/// Which part each namespace belongs to. Null for the file itself, and other files.
parts: []const ?u32,

mistakes: []const Mistake,

pub const Entry = struct {
    /// Like `combat.wrs/Combat/MaxBravery`. Groups have no file, like `/Combat`, so files can share them.
    id: []const u8,

    parent: ?u32,
    kind: W.TweakKind,
    mode: W.TweakMode = .toggle,
    title: []const u8,
    help: []const u8,
    line: u32,
    follow: W.ChildrenFollow = .both,
    key: ?Chord,

    /// Where a key the player gives it is saved.
    key_scope: W.SettingScope = .game,

    /// Full names of what has to be provided for it to be listed.
    provided: []const []const u8 = &.{},

    /// Among those beside it, lowest first.
    order: i32 = 0,

    /// Its namespace.
    part: u32,

    /// A struct that a plugin's code attaches to, without code of its own.
    is_handle: bool = false,

    /// What a live one shows on the game.
    component: []const u8 = "",

    /// Its data, hidden or not.
    values: []const Value = &.{},

    pub fn value(e: *const Entry, name: []const u8) ?*const Value {
        for (e.values) |*v| if (std.mem.eql(u8, v.field.name, name)) return v;
        return null;
    }
};

pub const Value = struct {
    /// Null for a handle's, which is only created for each call.
    static: ?Unit.DeclId,

    type: Unit.TypeId,
    field: Field,
};

/// A struct with `Tweak`.
pub const Handle = struct {
    /// It, and its fields that are there.
    type: Unit.TypeId,
    fields: []const HandleField,

    /// Null if it isn't one, or is generic.
    pub fn of(a: Allocator, u: *const Unit, variant: usize, d: *const Unit.Decl) error{OutOfMemory}!?Handle {
        if (d.kind != .@"struct" or u.attribute(d.attributes, "Wraith.Tweak") == null) return null;
        const t = d.type orelse return null;
        const fields = d.kind.@"struct".fields;
        var out: std.ArrayList(HandleField) = .empty;
        for (fields, 0..) |*f, i| if (f.only.contains(variant) and f.type != null) try out.append(a, .{
            .index = @intCast(i),
            .type = f.type.?,
            .field = try .of(a, u, variant, .{ .name = f.name, .doc = f.doc, .attributes = f.attributes, .type = f.type.?, .default = f.default }),
        });
        return .{ .type = t, .fields = out.items };
    }
};

pub const HandleField = struct {
    /// In its struct's fields.
    index: u32,

    type: Unit.TypeId,
    field: Field,
};

pub const Mistake = struct { at: u32, message: []const u8 };

/// Reads the entries of `file`, at `path` with the text `source`. Allocated in `a`, or part of the unit.
pub fn read(a: Allocator, u: *const Unit, variant: usize, file: u32, path: []const u8, source: []const u8) error{OutOfMemory}!Definition {
    var r: Reader = .{ .a = a, .u = u, .variant = variant, .path = path, .source = source, .parts = try a.alloc(?u32, u.namespaces.len) };
    @memset(r.parts, null);
    for (u.namespaces, 0..) |*n, i| if (n.source.file == file and n.only.contains(variant)) try r.namespace(n, @intCast(i));
    // A namespace with only these isn't in the unit
    for (u.decls) |*d| if (d.source.file == file and d.kind == .@"struct") try r.handle(d, null);
    const entries = r.entries.items;
    for (entries, r.values.items) |*e, v| {
        std.mem.sort(Value, v.items, {}, struct {
            fn before(_: void, x: Value, y: Value) bool {
                return x.field.order < y.field.order;
            }
        }.before);
        e.values = v.items;
    }
    return .{ .entries = entries, .parts = r.parts, .mistakes = r.mistakes.items };
}

/// The entry with this id.
pub fn named(d: *const Definition, id: []const u8) ?u32 {
    for (d.entries, 0..) |e, i| if (std.mem.eql(u8, e.id, id)) return @intCast(i);
    return null;
}

/// Whether `inner` is in `outer`, at any depth.
pub fn isIn(d: *const Definition, inner: u32, outer: u32) bool {
    var at = d.entries[inner].parent;
    while (at) |p| : (at = d.entries[p].parent) if (p == outer) return true;
    return false;
}

/// The id of `name` in the file at `path`.
pub fn idOf(a: Allocator, path: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    const out = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, name });
    std.mem.replaceScalar(u8, out[path.len..], '.', '/');
    return out;
}

/// The id of a group `name` in it.
pub fn groupIdOf(a: Allocator, path: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    return Definition.idOf(a, path[0..if (std.mem.findScalar(u8, path, ':')) |at| at + 1 else 0], name);
}

const Reader = struct {
    a: Allocator,
    u: *const Unit,
    variant: usize,
    path: []const u8,
    source: []const u8,
    parts: []?u32,
    entries: std.ArrayList(Entry) = .empty,
    values: std.ArrayList(std.ArrayList(Value)) = .empty,
    mistakes: std.ArrayList(Mistake) = .empty,

    fn wrong(r: *Reader, at: u32, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try r.mistakes.append(r.a, .{ .at = at, .message = try std.fmt.allocPrint(r.a, fmt, args) });
    }

    fn has(r: *const Reader, attributes: []const Unit.Attribute, name: []const u8) ?*const Unit.Attribute {
        return r.u.attribute(attributes, name);
    }

    fn namespace(r: *Reader, n: *const Unit.Namespace, index: u32) error{OutOfMemory}!void {
        const outer = if (n.parent) |p| r.parts[p] else null;
        const at = n.source.at;
        const tweak = r.has(n.attributes, "Wraith.Tweak");
        const group = r.has(n.attributes, "Wraith.Group");
        // One opened again without an attribute is more of it
        const id = try r.idOf(n.name);
        const group_id = try groupIdOf(r.a, r.path, n.name);
        r.parts[index] = for (r.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.id, id) or std.mem.eql(u8, e.id, group_id)) break @intCast(i);
        } else outer;
        if (tweak orelse group) |said| {
            if (tweak != null and modeOf(said) == .live) try r.wrong(at, "{s} is live, which is for a struct that's a Component", .{n.name});
            if (tweak != null and group != null) try r.wrong(at, "{s} is a Tweak or a Group, not both", .{n.name});
            const follow = r.has(n.attributes, "Wraith.Children");
            if (follow != null and group == null) try r.wrong(at, "{s} has Children, which needs a Group", .{n.name});
            r.parts[index] = try r.add(.{
                .id = if (tweak != null) id else group_id,
                .parent = outer,
                .kind = if (tweak != null) .tweak else .group,
                .mode = if (tweak) |x| modeOf(x) else .toggle,
                .title = Field.string(said, 0) orelse try Field.words(r.a, last(n.name)),
                .help = n.doc orelse "",
                .line = r.lineOf(at),
                .follow = if (follow) |f| switch (Field.argument(f, 0) orelse .null) {
                    .member => |m| @fromBackingInt(@intCast(m)),
                    else => .both,
                } else .both,
                .key = try r.keyOf(n.attributes, at),
                .provided = try Field.namesOf(r.a, r.u, n.attributes, "Wraith.Provided"),
                .order = Field.orderOf(r.u, n.attributes),
                .part = index,
            }, at);
        } else {
            for ([_][]const u8{ "Key", "Children", "Provided", "Order" }) |x| {
                if (r.has(n.attributes, try std.fmt.allocPrint(r.a, "Wraith.{s}", .{x})) != null) try r.wrong(at, "{s} needs a Tweak or a Group, which {s} isn't", .{ x, n.name });
            }
        }
        for (n.code) |x| try r.code(x);
        for (n.decls) |d| try r.decl(r.u.decl(d), d, index);
    }

    fn add(r: *Reader, e: Entry, at: u32) error{OutOfMemory}!u32 {
        if (e.parent) |p| if (r.entries.items[p].kind == .tweak) try r.wrong(at, "{s} is in the tweak {s}. Only a Group can contain others", .{ e.title, r.entries.items[p].title });
        try r.entries.append(r.a, e);
        try r.values.append(r.a, .empty);
        return @intCast(r.entries.items.len - 1);
    }

    fn code(r: *Reader, x: Unit.Code) error{OutOfMemory}!void {
        if (!x.only.contains(r.variant)) return;
        const patch = r.has(x.attributes, "Wraith.Patch") != null;
        const inject = r.has(x.attributes, "Wraith.Inject") != null;
        const at = x.source.at;
        if (std.mem.eql(u8, x.language, "asm")) {
            if (patch == inject) try r.wrong(at, "asm needs Patch or Inject, like [Patch(\"game.exe+0x10\")] code asm", .{});
        } else if (std.mem.eql(u8, x.language, "bytes")) {
            if (!patch or inject) try r.wrong(at, "bytes need Patch, like [Patch(\"game.exe+0x10\")] code bytes", .{});
        } else if (patch or inject) try r.wrong(at, "{s} is for asm, not {s}", .{ if (patch) "Patch" else "Inject", x.language });
    }

    fn decl(r: *Reader, d: *const Unit.Decl, id: Unit.DeclId, part: u32) error{OutOfMemory}!void {
        if (!d.only.contains(r.variant)) return;
        const owner = r.parts[part];
        const at = d.source.at;
        switch (d.kind) {
            .static => |s| {
                if (s.found != .made) return;
                const e = owner orelse return;
                const outer = r.u.namespaces[r.entries.items[e].part].name;
                // Use the full name in nested namespaces
                const name = if (d.name.len > outer.len + 1 and std.mem.startsWith(u8, d.name, outer)) d.name[outer.len + 1 ..] else d.name;
                const list = &r.values.items[e];
                try list.append(r.a, .{ .static = id, .type = s.type, .field = try .of(r.a, r.u, r.variant, .{ .name = name, .doc = d.doc, .attributes = d.attributes, .type = s.type, .default = s.default }) });
                list.items[list.items.len - 1].field.label = try Field.labelOf(r.a, r.u, d.attributes, last(d.name));
            },
            .function => |f| {
                if (f.code) |c| if (std.mem.eql(u8, c.language, "asm") or std.mem.eql(u8, c.language, "bytes")) try r.wrong(at, "{s} isn't a function, so use a code block with Patch", .{c.language});
            },
            .@"struct" => try r.handle(d, part),
            else => {},
        }
    }

    /// `d` if a plugin's code does it, in the namespace `part`, or null for one that isn't in the unit.
    fn handle(r: *Reader, d: *const Unit.Decl, part: ?u32) error{OutOfMemory}!void {
        if (!d.only.contains(r.variant)) return;
        const at = d.source.at;
        const said = r.has(d.attributes, "Wraith.Tweak") orelse {
            if (part != null and r.has(d.attributes, "Wraith.Key") != null) try r.wrong(at, "Key needs a Tweak, which {s} isn't", .{d.name});
            return;
        };
        const id = try r.idOf(d.name);
        for (r.entries.items) |e| if (std.mem.eql(u8, e.id, id)) return;
        for (r.mistakes.items) |m| if (m.at == at) return;
        const made = try Handle.of(r.a, r.u, r.variant, d) orelse return r.wrong(at, "{s} is generic, so it can't be a Tweak", .{d.name});
        const live = modeOf(said) == .live;
        if (live and r.has(d.attributes, "Wraith.Component") == null) return r.wrong(at, "{s} is live, so it has to be a Component too", .{d.name});
        if (live and r.has(d.attributes, "Wraith.Key") != null) try r.wrong(at, "{s} is live, so there's nothing for a Key to do", .{d.name});
        const i = try r.add(.{
            .id = id,
            .parent = if (part) |p| r.parts[p] else null,
            .kind = .tweak,
            .mode = modeOf(said),
            .title = Field.string(said, 0) orelse try Field.words(r.a, last(d.name)),
            .help = d.doc orelse "",
            .line = r.lineOf(at),
            .key = try r.keyOf(d.attributes, at),
            .provided = try Field.namesOf(r.a, r.u, d.attributes, "Wraith.Provided"),
            .key_scope = Declared.scopeOf(r.u, d.attributes) orelse .game,
            .order = Field.orderOf(r.u, d.attributes),
            .part = part orelse 0,
            .is_handle = !live,
            .component = if (live) d.name else "",
        }, at);
        if (live) return;
        for (made.fields) |f| try r.values.items[i].append(r.a, .{ .static = null, .type = f.type, .field = f.field });
    }

    fn keyOf(r: *Reader, attributes: []const Unit.Attribute, at: u32) error{OutOfMemory}!?Chord {
        const text = Field.string(r.has(attributes, "Wraith.Key") orelse return null, 0) orelse return null;
        return Chord.parse(text) orelse {
            try r.wrong(at, "{s} isn't a valid key. Use one like Ctrl+F8", .{text});
            return null;
        };
    }

    fn idOf(r: *const Reader, name: []const u8) error{OutOfMemory}![]const u8 {
        return Definition.idOf(r.a, r.path, name);
    }

    fn lineOf(r: *const Reader, at: u32) u32 {
        return @intCast(lang.location(r.source, at).line);
    }
};

fn modeOf(tweak: *const Unit.Attribute) W.TweakMode {
    return switch (Field.argument(tweak, 1) orelse .null) {
        .member => |m| @fromBackingInt(@intCast(m)),
        else => .toggle,
    };
}

fn last(name: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, name, '.')) |i| name[i + 1 ..] else name;
}
