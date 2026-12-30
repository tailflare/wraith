//! Edits a type's fields and members, leaving the rest of the text alone.

const std = @import("std");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const Text = @import("Syntax.zig").Text;
const W = wraith.Wraith;
const Ast = lang.Ast;
const Error = Text.Error;
const Span = Text.Span;

pub const Change = union(enum) {
    add: W.SyntaxField,
    retype: struct { field: []const u8, to: []const u8, next_at: ?u32 = null },
    rename: struct { name: []const u8, to: []const u8 },
    remove: struct { name: []const u8, next_at: ?u32 = null },
    add_member: struct { name: []const u8, value: []const u8 = "" },
    set_member: struct { name: []const u8, value: []const u8 = "" },
    size: u32,
    add_struct: struct { name: []const u8, size: u32 },
};

/// What makes `change` to the type called `name` in full.
pub fn edit(t: *Text, name: []const u8, change: Change) Error!W.SyntaxEdit {
    const ast = try t.parse(t.source);
    const field = switch (change) {
        .retype => |x| x.field,
        .rename => |x| x.name,
        .remove => |x| x.name,
        else => null,
    };
    const extends = if (field) |f| try find(t, ast.items, "", name, .{ .extends = f }) else null;
    const declared = extends orelse try find(t, ast.items, "", name, .declared);
    // A new struct can go beside an `extend` too
    const item, const siblings = declared orelse (if (change == .add_struct) try find(t, ast.items, "", name, .{ .extends = null }) else null) orelse return missing(t, "no {s} in it", .{name});
    const out = try switch (change) {
        .add => |x| add(t, item, x),
        .retype => |x| retype(t, item, x.field, x.to, x.next_at),
        .rename => |x| rename(t, item, x.name, x.to),
        .remove => |x| remove(t, item, x.name, x.next_at),
        .add_member => |x| addMember(t, item, x.name, x.value),
        .set_member => |x| setMember(t, item, x.name, x.value),
        .size => |x| t.attributed(item, .{ .name = .from("Size"), .arguments = .from(&[_]W.SyntaxArgument{.{ .value = .{ .text = .from(try t.print("0x{X}", .{x})) } }}) }),
        .add_struct => |x| addStruct(t, item, x.name, x.size),
    };
    // The typed text could close it early
    const after = try std.mem.concat(t.a, u8, &.{ t.source[0..out.start], out.text.slice(), t.source[out.end..] });
    const then = t.parse(after) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
    const now, const beside = try find(t, then.items, "", name, .{ .at = item.at }) orelse return invalid(t);
    const more: isize = @as(isize, @intCast(countOf(now))) - @as(isize, @intCast(countOf(item)));
    const wanted: isize = switch (change) {
        .add, .add_member => 1,
        .remove => -1,
        else => 0,
    };
    if (more != wanted or beside != siblings + @intFromBool(change == .add_struct)) return invalid(t);
    return out;
}

fn missing(t: *Text, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, NotFound } {
    t.why = try t.print(fmt, args);
    return error.NotFound;
}

fn invalid(t: *Text) error{InvalidValue} {
    t.why = "it's more than one thing";
    return error.InvalidValue;
}

const Which = union(enum) {
    declared,

    /// The `extend` with this field, or for null, any.
    extends: ?[]const u8,

    /// The one that starts here.
    at: u32,
};

/// It, and how many things are beside it.
fn find(t: *const Text, items: []const Ast.Item, outer: []const u8, name: []const u8, which: Which) error{OutOfMemory}!?struct { *const Ast.Item, usize } {
    var in = outer;
    for (items) |*item| {
        const full: Ast.Path = switch (item.kind) {
            .namespace => |n| {
                const inner = try t.join(in, n.name);
                if (n.items) |inside| {
                    if (try find(t, inside, inner, name, which)) |found| return found;
                } else in = inner;
                continue;
            },
            .container => |x| x.name,
            .enumeration => |x| x.name,
            else => continue,
        };
        const extends = item.kind == .container and item.kind.container.extends;
        const is = switch (which) {
            .declared => !extends,
            .extends => |field| extends and for (item.kind.container.members) |m| {
                if (field == null or (m.kind == .field and std.mem.eql(u8, m.kind.field.name, field.?))) break true;
            } else false,
            .at => |at| item.at == at,
        };
        if (is and std.mem.eql(u8, try t.join(in, full), name)) return .{ item, items.len };
    }
    return null;
}

fn countOf(item: *const Ast.Item) usize {
    return switch (item.kind) {
        .container => |x| x.members.len,
        .enumeration => |x| x.members.len,
        else => 0,
    };
}

fn container(t: *Text, item: *const Ast.Item) Error!*const Ast.Container {
    return if (item.kind == .container) &item.kind.container else missing(t, "it has no fields", .{});
}

fn enumeration(t: *Text, item: *const Ast.Item) Error!*const Ast.Enumeration {
    return if (item.kind == .enumeration) &item.kind.enumeration else missing(t, "it has no members", .{});
}

fn fieldOf(t: *Text, x: *const Ast.Container, name: []const u8) Error!usize {
    for (x.members, 0..) |m, i| if (m.kind == .field and std.mem.eql(u8, m.kind.field.name, name)) return i;
    return missing(t, "no field {s} of its full", .{name});
}

fn memberOf(t: *Text, x: *const Ast.Enumeration, name: []const u8) Error!*const Ast.Enumeration.Member {
    for (x.members) |*m| if (std.mem.eql(u8, m.name, name)) return m;
    return missing(t, "no member {s}", .{name});
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn add(t: *Text, item: *const Ast.Item, f: W.SyntaxField) Error!W.SyntaxEdit {
    const x = try container(t, item);
    const name = trimmed(f.name.slice());
    const type_ = trimmed(f.type.slice());
    const at = if (x.keyword == .struct_) f.offset.get() else null;
    const written = if (at) |offset| try t.print("[Offset(0x{X})] {s}: {s}", .{ offset, name, type_ }) else try t.print("{s}: {s}", .{ name, type_ });
    // Before the first one that has to come after it
    if (at) |offset| for (x.members) |*m| if (m.kind == .field) {
        if ((offsetOf(m) orelse continue) <= offset) continue;
        const between = if (startsLine(t.source, m.at)) try t.print(",\n{s}", .{marginAt(t.source, m.at)}) else ", ";
        return t.putting(.{ .start = m.at, .end = m.at }, try t.print("{s}{s}", .{ written, between }));
    };
    return append(t, item, x.members, written);
}

/// Adds `written` after the last of `members`, on a new line or the same one, like the others.
fn append(t: *Text, item: *const Ast.Item, members: anytype, written: []const u8) Error!W.SyntaxEdit {
    if (members.len == 0) {
        const open: u32 = @intCast(std.mem.trimEnd(u8, t.source[0 .. item.end - 1], " \t\r\n").len);
        const margin = marginAt(t.source, item.at);
        return t.putting(.{ .start = open, .end = item.end - 1 }, try t.print("\n{s}    {s},\n{s}", .{ margin, written, margin }));
    }
    const last = members[members.len - 1];
    if (!startsLine(t.source, last.at)) return t.putting(.{ .start = last.end, .end = last.end }, try t.print(", {s}", .{written}));
    return t.putting(.{ .start = last.end, .end = last.end }, try t.print(",\n{s}{s}", .{ marginAt(t.source, last.at), written }));
}

fn retype(t: *Text, item: *const Ast.Item, field: []const u8, to: []const u8, next_at: ?u32) Error!W.SyntaxEdit {
    const x = try container(t, item);
    const i = try fieldOf(t, x, field);
    const f = x.members[i].kind.field;
    const type_ = f.type orelse return missing(t, "{s} has no type", .{field});
    // With a bitfield's bits, if they're typed
    const colon = std.mem.findScalar(u8, to, ':') != null;
    const end = if (f.width != null and colon) try widthEnd(t, &x.members[i]) else type_.end;
    return pinned(t, x, i, next_at, .{ .start = type_.at, .end = end }, trimmed(to));
}

/// Past a bitfield's field's width.
fn widthEnd(t: *const Text, m: *const Ast.Item) Error!u32 {
    const f = m.kind.field;
    const until = if (f.default) |d| std.mem.findScalarLast(u8, t.source[0..d.at], '=').? else m.end;
    return @intCast(std.mem.trimEnd(u8, t.source[0..until], " \t\r\n").len);
}

fn rename(t: *Text, item: *const Ast.Item, name: []const u8, to: []const u8) Error!W.SyntaxEdit {
    const written = if (item.kind == .enumeration) (try memberOf(t, &item.kind.enumeration, name)).name else blk: {
        const x = try container(t, item);
        break :blk x.members[try fieldOf(t, x, name)].kind.field.name;
    };
    const at: u32 = @intCast(@intFromPtr(written.ptr) - @intFromPtr(t.source.ptr));
    return t.putting(.{ .start = at, .end = at + @as(u32, @intCast(written.len)) }, trimmed(to));
}

fn remove(t: *Text, item: *const Ast.Item, name: []const u8, next_at: ?u32) Error!W.SyntaxEdit {
    if (item.kind == .enumeration) {
        const m = try memberOf(t, &item.kind.enumeration, name);
        return t.putting(withComma(t.source, .{ .start = m.at, .end = m.end }), "");
    }
    const x = try container(t, item);
    const i = try fieldOf(t, x, name);
    const m = &x.members[i];
    return pinned(t, x, i, next_at, withComma(t.source, .{ .start = m.at, .end = m.end }), "");
}

/// Replaces `span` of member `i` with `text`, and pins the next field to `next_at` if it has no offset.
fn pinned(t: *Text, x: *const Ast.Container, i: usize, next_at: ?u32, span: Span, text: []const u8) Error!W.SyntaxEdit {
    const just = t.putting(span, text);
    const at = next_at orelse return just;
    const next = for (x.members[i + 1 ..]) |*m| {
        if (m.kind == .field) break m;
    } else return just;
    if (hasOffset(next)) return just;
    const pin = try t.attributed(next, .{ .name = .from("Offset"), .arguments = .from(&[_]W.SyntaxArgument{.{ .value = .{ .text = .from(try t.print("0x{X}", .{at})) } }}) });
    return t.putting(.{ .start = span.start, .end = pin.end }, try t.print("{s}{s}{s}", .{ text, t.source[span.end..pin.start], pin.text.slice() }));
}

fn addMember(t: *Text, item: *const Ast.Item, name: []const u8, value: []const u8) Error!W.SyntaxEdit {
    const x = try enumeration(t, item);
    const is = trimmed(value);
    return append(t, item, x.members, if (is.len > 0) try t.print("{s} = {s}", .{ trimmed(name), is }) else trimmed(name));
}

fn setMember(t: *Text, item: *const Ast.Item, name: []const u8, value: []const u8) Error!W.SyntaxEdit {
    const m = try memberOf(t, try enumeration(t, item), name);
    const after: u32 = @intCast(@intFromPtr(m.name.ptr) - @intFromPtr(t.source.ptr) + m.name.len);
    const is = trimmed(value);
    return t.putting(.{ .start = after, .end = m.end }, if (is.len > 0) try t.print(" = {s}", .{is}) else "");
}

fn addStruct(t: *Text, item: *const Ast.Item, name: []const u8, size: u32) Error!W.SyntaxEdit {
    const margin = marginAt(t.source, item.at);
    const word: []const u8 = if (item.visibility) |v| switch (v) {
        .public => "public ",
        .internal => "internal ",
        .private => "private ",
    } else "";
    return t.putting(.{ .start = item.end, .end = item.end }, try t.print("\n\n{s}[Size(0x{X})] {s}struct {s} {{}}", .{ margin, size, word, trimmed(name) }));
}

fn hasOffset(m: *const Ast.Item) bool {
    for (m.attributes) |x| if (std.mem.eql(u8, x.name[x.name.len - 1], "Offset")) return true;
    return false;
}

/// Null without one, or if it isn't the same everywhere.
fn offsetOf(m: *const Ast.Item) ?u32 {
    for (m.attributes) |x| {
        if (!std.mem.eql(u8, x.name[x.name.len - 1], "Offset")) continue;
        const args = x.args orelse return null;
        if (args.len != 1 or args[0].key != null or args[0].value.kind != .number) return null;
        return std.fmt.parseInt(u32, args[0].value.kind.number, 0) catch null;
    }
    return null;
}

/// Expands `span` to include its comma, and its lines if nothing else is on them.
pub fn withComma(source: []const u8, span: Span) Span {
    var out = span;
    const comma = spaceEnd(source, out.end);
    const has = comma < source.len and source[comma] == ',';
    if (has) out.end = comma + 1;
    const end = spaceEnd(source, out.end);
    if (startsLine(source, out.start) and (end == source.len or source[end] == '\n')) {
        out.start -= @intCast(marginAt(source, out.start).len);
        out.end = @min(end + 1, @as(u32, @intCast(source.len)));
        return out;
    }
    if (has) {
        out.end = end;
        return out;
    }
    const before = std.mem.trimEnd(u8, source[0..out.start], " \t\r\n").len;
    if (before > 0 and source[before - 1] == ',') out.start = @intCast(before - 1);
    return out;
}

/// Past the spaces at `at`, on its line.
fn spaceEnd(source: []const u8, at: u32) u32 {
    return @intCast(std.mem.findNonePos(u8, source, at, " \t\r") orelse source.len);
}

pub fn startsLine(source: []const u8, at: u32) bool {
    const before = std.mem.trimEnd(u8, source[0..at], " \t");
    return before.len == 0 or before[before.len - 1] == '\n';
}

/// What its line starts with.
pub fn marginAt(source: []const u8, at: u32) []const u8 {
    const start = if (std.mem.findScalarLast(u8, source[0..at], '\n')) |n| n + 1 else 0;
    const line = source[start..];
    return line[0 .. std.mem.findNone(u8, line, " \t") orelse line.len];
}

const tests = struct {
    const testing = std.testing;

    fn expectEdit(source: []const u8, name: []const u8, change: Change, want: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Text = .{ .a = arena.allocator(), .source = source };
        const e = edit(&t, name, change) catch |err| {
            std.debug.print("{t}: {s}\n", .{ err, t.why });
            return err;
        };
        try testing.expectEqualStrings(want, try std.mem.concat(t.a, u8, &.{ source[0..e.start], e.text.slice(), source[e.end..] }));
    }

    fn adding(name: []const u8, type_: []const u8, offset: ?u32) Change {
        return .{ .add = .{ .name = .from(name), .type = .from(type_), .offset = .from(offset) } };
    }

    const player =
        \\namespace Game;
        \\struct Player {
        \\    [Offset(0x8)] hp: u32,
        \\    mp: u32 = 1,
        \\    /// How much.
        \\    [Offset(0x20)] gold: u64,
        \\}
        \\
    ;

    test "fields go in by where they are, and as the rest are written" {
        try expectEdit(player, "Game.Player", adding("speed", " f32 ", 0x10),
            \\namespace Game;
            \\struct Player {
            \\    [Offset(0x8)] hp: u32,
            \\    mp: u32 = 1,
            \\    [Offset(0x10)] speed: f32,
            \\    /// How much.
            \\    [Offset(0x20)] gold: u64,
            \\}
            \\
        );
        try expectEdit(player, "Game.Player", adding("last", "*Player", 0x30),
            \\namespace Game;
            \\struct Player {
            \\    [Offset(0x8)] hp: u32,
            \\    mp: u32 = 1,
            \\    /// How much.
            \\    [Offset(0x20)] gold: u64,
            \\    [Offset(0x30)] last: *Player,
            \\}
            \\
        );
        try expectEdit("namespace A {\n    struct E {}\n}", "A.E", adding("x", "u8", 0), "namespace A {\n    struct E {\n        [Offset(0x0)] x: u8,\n    }\n}");
        try expectEdit("union U { a: u32 }", "U", adding("b", "f32", 4), "union U { a: u32, b: f32 }");
        try expectEdit("bitfield B: u8 { a: u8: 3 }", "B", adding("b", "u8: 2", null), "bitfield B: u8 { a: u8: 3, b: u8: 2 }");
    }

    test "an extended struct's fields are changed where they are" {
        const source = "extend struct S { [Offset(4)] b: u8 }\nstruct S { a: u8 }";
        try expectEdit(source, "S", adding("c", "u8", 1), "extend struct S { [Offset(4)] b: u8 }\nstruct S { a: u8, [Offset(0x1)] c: u8 }");
        try expectEdit(source, "S", .{ .retype = .{ .field = "b", .to = "u16" } }, "extend struct S { [Offset(4)] b: u16 }\nstruct S { a: u8 }");
        try expectEdit(source, "S", .{ .rename = .{ .name = "a", .to = "x" } }, "extend struct S { [Offset(4)] b: u8 }\nstruct S { x: u8 }");
        try expectEdit(source, "S", .{ .remove = .{ .name = "b" } }, "extend struct S {  }\nstruct S { a: u8 }");
        try expectEdit("extend struct S { [Offset(4)] b: u8 }", "S", .{ .add_struct = .{ .name = "New", .size = 8 } }, "extend struct S { [Offset(4)] b: u8 }\n\n[Size(0x8)] struct New {}");
    }

    test "a field's changed or removed, and what's after it stays put" {
        try expectEdit(player, "Game.Player", .{ .retype = .{ .field = "hp", .to = "u8", .next_at = 0xC } }, "namespace Game;\nstruct Player {\n    [Offset(0x8)] hp: u8,\n    [Offset(0xC)] mp: u32 = 1,\n    /// How much.\n    [Offset(0x20)] gold: u64,\n}\n");
        try expectEdit(player, "Game.Player", .{ .remove = .{ .name = "hp", .next_at = 0xC } }, "namespace Game;\nstruct Player {\n    [Offset(0xC)] mp: u32 = 1,\n    /// How much.\n    [Offset(0x20)] gold: u64,\n}\n");
        try expectEdit(player, "Game.Player", .{ .remove = .{ .name = "gold" } }, "namespace Game;\nstruct Player {\n    [Offset(0x8)] hp: u32,\n    mp: u32 = 1,\n}\n");
        try expectEdit(player, "Game.Player", .{ .rename = .{ .name = "mp", .to = "mana" } }, "namespace Game;\nstruct Player {\n    [Offset(0x8)] hp: u32,\n    mana: u32 = 1,\n    /// How much.\n    [Offset(0x20)] gold: u64,\n}\n");
        try expectEdit("struct S { a: u8, b: u8 }", "S", .{ .remove = .{ .name = "a", .next_at = 1 } }, "struct S { [Offset(0x1)] b: u8 }");
        try expectEdit("struct S { a: u8, b: u8 }", "S", .{ .remove = .{ .name = "b" } }, "struct S { a: u8 }");
        try expectEdit("struct S { a: u8, [Hex] b: u8 }", "S", .{ .retype = .{ .field = "a", .to = "u16", .next_at = 1 } }, "struct S { a: u16, [Hex, Offset(0x1)] b: u8 }");
        try expectEdit("bitfield B: u8 { a: u8: 3 = 1, c: bool }", "B", .{ .retype = .{ .field = "a", .to = "i8: 4" } }, "bitfield B: u8 { a: i8: 4 = 1, c: bool }");
    }

    test "sizes, members, and a struct beside one" {
        try expectEdit("struct S { a: u8 }", "S", .{ .size = 0x40 }, "[Size(0x40)] struct S { a: u8 }");
        try expectEdit("/// Doc\n[Size(8), Hex] struct S { a: u8 }", "S", .{ .size = 0x40 }, "/// Doc\n[Size(0x40), Hex] struct S { a: u8 }");
        try expectEdit("enum E { a, b = 4 }", "E", .{ .add_member = .{ .name = "c" } }, "enum E { a, b = 4, c }");
        try expectEdit("enum E {\n    a,\n}", "E", .{ .add_member = .{ .name = "c", .value = "9" } }, "enum E {\n    a,\n    c = 9,\n}");
        try expectEdit("enum E { a, b = 4 }", "E", .{ .set_member = .{ .name = "b", .value = "5" } }, "enum E { a, b = 5 }");
        try expectEdit("enum E { a, b = 4 }", "E", .{ .set_member = .{ .name = "b" } }, "enum E { a, b }");
        try expectEdit("enum E { a, b = 4 }", "E", .{ .remove = .{ .name = "a" } }, "enum E { b = 4 }");
        try expectEdit("namespace A {\n    public struct S { a: u8 }\n}", "A.S", .{ .add_struct = .{ .name = "T", .size = 0x40 } }, "namespace A {\n    public struct S { a: u8 }\n\n    [Size(0x40)] public struct T {}\n}");
    }

    test "what can't be written isn't, and says why" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Text = .{ .a = arena.allocator(), .source = player };
        for ([_]struct { []const u8, Change, Error }{
            .{ "Game.Nobody", .{ .size = 8 }, error.NotFound },
            .{ "Game.Player", .{ .rename = .{ .name = "xp", .to = "x" } }, error.NotFound },
            .{ "Game.Player", .{ .add_member = .{ .name = "x" } }, error.NotFound },
            .{ "Game.Player", .{ .rename = .{ .name = "hp", .to = "a b" } }, error.InvalidValue },
            .{ "Game.Player", .{ .rename = .{ .name = "hp", .to = "a: u8, b" } }, error.InvalidValue },
            .{ "Game.Player", adding("a", "u8, b: u8", 0), error.InvalidValue },
            .{ "Game.Player", .{ .add_struct = .{ .name = "T {} struct U", .size = 8 } }, error.InvalidValue },
        }) |x| {
            t.why = "";
            try testing.expectError(x[2], edit(&t, x[0], x[1]));
            try testing.expect(t.why.len > 0);
        }
    }
};

test {
    _ = tests;
}
