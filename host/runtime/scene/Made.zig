//! What `Scene.make` makes a component from: a type's outline in `Types`, as Skry, each field it can show at its offset.

const std = @import("std");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

/// What a made component's unit has of Wraith's API. A test checks it's the API's.
pub const api =
    \\namespace Wraith;
    \\
    \\enum ComponentKind { state, cached, live }
    \\
    \\[On(struct)]
    \\attribute Component { kind: ComponentKind, filters: ?bool }
    \\
;

/// Gives the outline of a type named in another, like a field's struct.
pub const Outlines = struct {
    context: *anyopaque,
    outline: *const fn (context: *anyopaque, a: Allocator, name: []const u8) anyerror!W.TypeOutline,

    fn of(o: Outlines, a: Allocator, name: []const u8) ?W.TypeOutline {
        return o.outline(o.context, a, name) catch null;
    }
};

pub const Error = error{ OutOfMemory, Invalid };

/// The Skry for component `name` laid out as `top`, its bases' fields first. `why` says what's wrong if it's `Invalid`.
pub fn source(a: Allocator, name: []const u8, top: W.TypeOutline, outlines: Outlines, why: *[]const u8) Error![]const u8 {
    if (!isName(name)) {
        why.* = try std.fmt.allocPrint(a, "{s} isn't a name, like Game.Enemy", .{name});
        return error.Invalid;
    }
    const size = top.size.get() orelse {
        why.* = try std.fmt.allocPrint(a, "{s} has no one size, like a generic", .{top.name.slice()});
        return error.Invalid;
    };
    var w: Writer = .{ .a = a, .outlines = outlines };
    // A base's fields come before its own, at offsets from the same start
    var chain: std.ArrayList(W.TypeOutline) = .empty;
    try chain.append(a, top);
    while (top.kind == .object and chain.items[chain.items.len - 1].base.slice().len > 0) {
        const base = outlines.of(a, chain.items[chain.items.len - 1].base.slice()) orelse break;
        try chain.append(a, base);
    }
    var rows: std.ArrayList(W.TypeRow) = .empty;
    var i = chain.items.len;
    while (i > 0) {
        i -= 1;
        try rows.appendSlice(a, chain.items[i].rows.slice());
    }
    const body = try w.fields(rows.items);
    const dot = std.mem.findScalarLast(u8, name, '.');
    var out: std.ArrayList(u8) = .empty;
    if (dot) |at| try out.print(a, "namespace {s};\n\n", .{name[0..at]});
    try out.appendSlice(a, w.helpers.items);
    try out.print(a, "[Wraith.Component(live), Size({d})]\nstruct {s} {{\n{s}}}\n", .{ size, name[if (dot) |at| at + 1 else 0..], body });
    return out.items;
}

/// Whether it's names joined by dots, each Skry's.
fn isName(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |p| if (!isIdentifier(p) or keywords.has(p)) return false;
    return true;
}

fn isIdentifier(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

const keywords = std.StaticStringMap(void).initComptime(.{
    .{"namespace"}, .{"use"},      .{"define"},  .{"struct"}, .{"bitfield"},  .{"union"},    .{"trait"}, .{"enum"},
    .{"error"},     .{"const"},    .{"opaque"},  .{"type"},   .{"attribute"}, .{"targets"},  .{"fn"},    .{"code"},
    .{"public"},    .{"internal"}, .{"private"}, .{"static"}, .{"async"},     .{"volatile"}, .{"true"},  .{"false"},
    .{"null"},      .{"this"},
});

const Writer = struct {
    a: Allocator,
    outlines: Outlines,

    /// Structs and enums fields use, written before the component.
    helpers: std.ArrayList(u8) = .empty,

    /// Each type written as a helper, by its name in `Types`, and what it's called here. Null if it can't be one.
    made: std.StringHashMapUnmanaged(?[]const u8) = .empty,

    /// Each row it can show, as Skry fields. Of ones that overlap, like a C# explicit layout's, the longest.
    fn fields(w: *Writer, rows: []const W.TypeRow) Error![]const u8 {
        const Field = struct { name: []const u8, type: []const u8, offset: u64, end: u64, shown: bool = false };
        var all: std.ArrayList(Field) = .empty;
        for (rows) |r| {
            if (r.kind != .field) continue;
            const offset = r.offset.get() orelse continue;
            const t = try w.typeOf(r) orelse continue;
            try all.append(w.a, .{ .name = r.name.slice(), .type = t, .offset = offset, .end = @as(u64, offset) + @max(r.size, 1) });
        }
        const longest = try w.a.alloc(*Field, all.items.len);
        for (longest, all.items) |*to, *f| to.* = f;
        std.sort.block(*Field, longest, {}, struct {
            fn longer(_: void, x: *Field, y: *Field) bool {
                return x.end - x.offset > y.end - y.offset;
            }
        }.longer);
        for (longest, 0..) |f, i| f.shown = for (longest[0..i]) |x| {
            if (x.shown and f.offset < x.end and x.offset < f.end) break false;
        } else true;
        var out: std.ArrayList(u8) = .empty;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (all.items) |f| if (f.shown) {
            const name = try unique(w.a, &names, try identifier(w.a, f.name));
            try out.print(w.a, "    [Offset({d})] {s}: {s},\n", .{ f.offset, name, f.type });
        };
        return out.items;
    }

    /// The Skry type of a field, or null if it can't be shown.
    fn typeOf(w: *Writer, r: W.TypeRow) Error!?[]const u8 {
        if (r.pointer or r.items.get() != null) return null;
        const opens = r.opens.slice();
        const t: ?[]const u8 = switch (r.holds) {
            .flag => if (r.size == 1) "bool" else null,
            .signed, .unsigned => if (opens.len > 0) try w.helper(opens, r) orelse number(r) else number(r),
            .number => switch (r.size) {
                4 => "f32",
                8 => "f64",
                else => null,
            },
            .character => if (r.size == 2) "u16" else null,
            .structure => if (opens.len > 0) try w.helper(opens, r) else null,
            else => null,
        };
        return if (r.bigEndian) try std.fmt.allocPrint(w.a, "Skry.Big<{s}>", .{t orelse return null}) else t;
    }

    /// A struct or enum for `name`, written once.
    fn helper(w: *Writer, name: []const u8, r: W.TypeRow) Error!?[]const u8 {
        if (w.made.get(name)) |x| return x;
        // Till it's written, so one that has itself isn't
        try w.made.put(w.a, name, null);
        const o = w.outlines.of(w.a, name) orelse return null;
        const helper_name = try w.helperName(name);
        const ok = switch (o.kind) {
            .enumeration => try w.enumeration(helper_name, o, number(r) orelse return null),
            .structure => try w.structure(helper_name, o),
            else => false,
        };
        if (!ok) return null;
        try w.made.put(w.a, name, helper_name);
        return helper_name;
    }

    fn enumeration(w: *Writer, helper_name: []const u8, o: W.TypeOutline, backing: []const u8) Error!bool {
        var body: std.ArrayList(u8) = .empty;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var values: std.AutoHashMapUnmanaged(i64, void) = .empty;
        for (o.rows.slice()) |r| {
            if (r.kind != .member) continue;
            const value = r.value.get() orelse continue;
            // Another name for one that's there
            if ((try values.getOrPut(w.a, value)).found_existing) continue;
            try body.print(w.a, "{s} = {d}, ", .{ try unique(w.a, &names, try identifier(w.a, r.name.slice())), value });
        }
        if (body.items.len == 0) return false;
        try w.helpers.print(w.a, "enum {s}: {s} {{ {s}}}\n\n", .{ helper_name, backing, body.items });
        return true;
    }

    fn structure(w: *Writer, helper_name: []const u8, o: W.TypeOutline) Error!bool {
        const size = o.size.get() orelse return false;
        const body = try w.fields(o.rows.slice());
        if (body.len == 0) return false;
        try w.helpers.print(w.a, "[Size({d})]\nstruct {s} {{\n{s}}}\n\n", .{ size, helper_name, body });
        return true;
    }

    /// `name` as one word, unlike any other helper's.
    fn helperName(w: *Writer, name: []const u8) Error![]const u8 {
        const base = try identifier(w.a, name);
        var it = w.made.valueIterator();
        var n: usize = 1;
        var out = base;
        while (true) : (n += 1) {
            it = w.made.valueIterator();
            const taken = while (it.next()) |x| {
                if (x.*) |y| if (std.mem.eql(u8, y, out)) break true;
            } else false;
            if (!taken) return out;
            out = try std.fmt.allocPrint(w.a, "{s}_{d}", .{ base, n });
        }
    }
};

/// A whole number type of `r`'s size.
fn number(r: W.TypeRow) ?[]const u8 {
    const signed = r.holds == .signed;
    return switch (r.size) {
        1 => if (signed) "i8" else "u8",
        2 => if (signed) "i16" else "u16",
        4 => if (signed) "i32" else "u32",
        8 => if (signed) "i64" else "u64",
        else => null,
    };
}

/// `text` as a Skry name: an auto-property's own name, and anything else that can't be in one as `_`.
fn identifier(a: Allocator, text: []const u8) Error![]const u8 {
    const name = if (std.mem.startsWith(u8, text, "<") and std.mem.endsWith(u8, text, ">k__BackingField")) text[1..std.mem.findScalar(u8, text, '>').?] else text;
    var out: std.ArrayList(u8) = .empty;
    if (name.len == 0 or std.ascii.isDigit(name[0])) try out.append(a, '_');
    for (name) |c| try out.append(a, if (std.ascii.isAlphanumeric(c) or c == '_') c else '_');
    if (keywords.has(out.items)) try out.append(a, '_');
    return out.items;
}

/// `name`, or with a number after if it's in `names` already.
fn unique(a: Allocator, names: *std.StringHashMapUnmanaged(void), name: []const u8) Error![]const u8 {
    var out = name;
    var n: usize = 1;
    while (names.contains(out)) : (n += 1) out = try std.fmt.allocPrint(a, "{s}_{d}", .{ name, n });
    try names.put(a, out, {});
    return out;
}

const tests = struct {
    const testing = std.testing;

    test "names become Skry's" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expectEqualStrings("Health", try identifier(a, "<Health>k__BackingField"));
        try testing.expectEqualStrings("_1st", try identifier(a, "1st"));
        try testing.expectEqualStrings("type_", try identifier(a, "type"));
        try testing.expectEqualStrings("List_1", try identifier(a, "List`1"));
        try testing.expect(isName("Game.Enemy") and !isName("Game.Outer+Inner") and !isName("Game.type") and !isName(""));
    }

    test "of fields that overlap, the longest is shown" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const Row = struct {
            fn of(name: []const u8, offset: u32, size: u32) W.TypeRow {
                return .{ .kind = .field, .name = .from(name), .fullName = .empty, .doc = .empty, .type = .empty, .params = .empty, .offset = .from(offset), .size = size, .holds = .unsigned, .opens = .empty, .pointer = false, .items = .from(null), .bit = 0, .bits = 0, .value = .from(null) };
            }
        };
        var w: Writer = .{ .a = a, .outlines = undefined };
        const body = try w.fields(&.{ Row.of("r", 0, 1), Row.of("a", 3, 1), Row.of("rgba", 0, 4), Row.of("next", 4, 1) });
        try testing.expectEqualStrings("    [Offset(0)] rgba: u32,\n    [Offset(4)] next: u8,\n", body);
    }
};

test {
    _ = tests;
}
