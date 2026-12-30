//! Commands for adding, changing and removing fields and members of the project's types. Tool thread only.

const std = @import("std");
const wraith = @import("wraith");
const gaps = @import("gaps.zig");
const words = @import("words.zig");
const Building = @import("Building.zig");
const Inspector = @import("Inspector.zig");
const NewField = @import("NewField.zig");
const Rows = @import("Rows.zig");
const W = wraith.Wraith;
const Row = Rows.Row;

const plain = [_][]const u8{ "i32", "u32", "f32", "usize", "u8", "bool", "u16", "i16", "u64", "i64", "f64", "[16]utf8" };

/// Types for a field: the basic ones, and the ones in `known` with pointers to them.
pub fn types(a: std.mem.Allocator, known: []const []const W.Declared) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &plain);
    for (known) |some| for (some) |*one| {
        const fields = words.hasFields(one.kind);
        if (!fields and one.kind != .enumeration and one.kind != .alias) continue;
        try out.append(a, one.name.slice());
        if (fields) try out.append(a, try std.fmt.allocPrint(a, "*{s}", .{one.name.slice()}));
    };
    return out.items;
}

fn ofRow(row: Row) Building.Of {
    return .{
        .file = row.file,
        .type = row.of,
        .name = if (row.what == .field or row.what == .member) row.name else "",
        .offset = if (row.what == .adding) null else row.offset,
        .next_at = row.next_at,
    };
}

/// What a field's called until it has a name.
fn unnamed(a: std.mem.Allocator, row: Row) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "unk_{X}", .{row.offset orelse row.slot.size});
}

/// Resizes it to the typed size.
pub fn resize(x: *Inspector) void {
    const o = x.outlined() orelse return;
    x.problem = "";
    x.building.setSize(.{ .file = o.file.slice(), .type = o.name.slice() }, x.typed.get()) catch |err| failed(x, err);
}

/// True if `row` adds something or is a member, which start by typing.
pub fn opened(x: *Inspector, row: Row) bool {
    if (!x.builds() or row.file.len == 0) return false;
    switch (row.what) {
        .gap => define(x, row),
        .adding => add(x, row),
        .member => member(x, row),
        else => return false,
    }
    return true;
}

/// Asks for another field or member.
pub fn another(x: *Inspector) void {
    for (x.rows.all.items) |one| if (one.what == .adding) return add(x, one);
}

/// Asks for another, after the last.
fn add(x: *Inspector, row: Row) void {
    const what: NewField.What = if (row.adds_member) .member else .field;
    x.new.ask(what, row, ofRow(row), if (row.adds_member) "" else unnamed(x.arena.allocator(), row) catch return, if (row.adds_member) "" else "i32") catch {};
}

/// Asks for a field in a gap, from what its bytes look like.
fn define(x: *Inspector, row: Row) void {
    const Names = struct {
        in: W.Addresses,

        pub fn has(n: @This(), at: usize) bool {
            return n.in.nameOf(at) != null;
        }
    };
    const a = x.arena.allocator();
    var bytes: [8]u8 = @splat(0);
    const read = x.rows.bytesOf(row, &bytes);
    const is = gaps.typeOf(if (read.len > 0) read else bytes[0..@min(row.slot.size, bytes.len)], Names{ .in = x.shared.api.addresses() });
    x.new.ask(.field, row, ofRow(row), unnamed(a, row) catch return, is) catch {};
}

fn member(x: *Inspector, row: Row) void {
    var buf: [24]u8 = undefined;
    x.begin(row.key, .member, if (row.value) |value| std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable else "");
}

/// A name for a new struct, from the field's.
fn structure(x: *Inspector, row: Row) void {
    const a = x.arena.allocator();
    const name = a.dupe(u8, if (row.what == .gap) unnamed(a, row) catch return else row.name) catch return;
    name[0] = std.ascii.toUpper(name[0]);
    x.begin(row.key, .structure, name);
}

/// Actions for `row`.
pub fn offers(x: *Inspector, a: std.mem.Allocator, all: *std.ArrayList(Inspector.Offer), row: Row) !void {
    const is_there = row.file.len > 0;
    const gap = is_there and row.what == .gap;
    const field = is_there and row.what == .field;
    const enumerated = is_there and row.what == .member;
    if (gap) try all.append(a, .{ .does = .define, .label = "Define field...", .tip = "Guess the type from its bytes" });
    for (x.rows.all.items) |one| if (one.what == .adding) {
        try all.append(a, .{ .does = .add, .label = if (one.adds_member) "Add member..." else "Add field..." });
        break;
    };
    if (field or enumerated) try all.append(a, .{ .does = .rename, .label = "Rename", .keys = x.shared.keys.panel.now.change });
    if (enumerated) try all.append(a, .{ .does = .member, .label = "Change value" });
    if (field) {
        try all.append(a, .{ .does = .retype, .label = "Change type..." });
        if (asText(row.type) != null) try all.append(a, .{ .does = .as_text, .label = "Show as text" });
    }
    if (field or (gap and row.slot.size >= @sizeOf(usize))) try all.append(a, .{ .does = .structure, .label = "Point to new struct", .tip = "Creates an empty struct for this pointer" });
    if (field or enumerated) try all.append(a, .{ .does = .remove, .label = "Delete", .keys = x.shared.keys.panel.now.delete, .danger = true });
    inline for (.{ .undo, .redo }) |way| {
        const one = x.shared.undoing(a, way);
        try all.append(a, .{ .does = way, .label = one.label, .keys = one.keys, .enabled = one.any });
    }
    try all.append(a, .line);
}

pub fn do(x: *Inspector, does: Inspector.Does, row: Row) void {
    switch (does) {
        .define => define(x, row),
        .rename => x.begin(row.key, .name, row.name),
        .member => member(x, row),
        .retype => x.new.ask(.type, row, ofRow(row), row.name, row.type) catch {},
        .as_text => retype(x, row, asText(row.type) orelse return),
        .structure => structure(x, row),
        .remove => remove(x),
        else => unreachable,
    }
}

/// `[16]u8` as `[16]utf8`, or null if it isn't one.
fn asText(is: []const u8) ?[]const u8 {
    if (is.len == 0 or is[0] != '[') return null;
    return if (std.mem.endsWith(u8, is, "]u8")) "utf8" else if (std.mem.endsWith(u8, is, "]u16")) "utf16" else null;
}

fn retype(x: *Inspector, row: Row, item: []const u8) void {
    x.problem = "";
    const to = std.mem.concat(x.shared.a, u8, &.{ row.type[0 .. std.mem.findScalar(u8, row.type, ']').? + 1], item }) catch return;
    defer x.shared.a.free(to);
    x.building.retype(ofRow(row), to) catch |err| failed(x, err);
}

/// Deletes everything selected.
fn remove(x: *Inspector) void {
    x.problem = "";
    var gone: usize = 0;
    var name: []const u8 = "";
    defer if (gone > 0) x.building.step("Delete", if (gone == 1) name else "fields");
    for (x.rows.keys.items, x.rows.all.items) |key, row| {
        if (!x.has(key) or row.file.len == 0) continue;
        if (row.what != .field and row.what != .member) continue;
        x.building.remove(ofRow(row)) catch |err| return failed(x, err);
        gone += 1;
        name = row.name;
    }
}

/// Applies the text typed for `row`.
pub fn accept(x: *Inspector, row: Row) void {
    x.problem = "";
    take(x, row, std.mem.trim(u8, x.typed.get(), " ")) catch |err| failed(x, err);
}

fn take(x: *Inspector, row: Row, typed: []const u8) !void {
    const b = &x.building;
    const a = x.arena.allocator();
    var of = ofRow(row);
    // A member with nothing for its value is one past the last
    if (typed.len == 0 and x.cell != .member) return;
    switch (x.cell) {
        .value, .size => unreachable,
        .name => {
            if (std.mem.eql(u8, typed, row.name)) return;
            try b.rename(of, typed);
            x.pick(Rows.beside(row, typed));
        },
        .structure => {
            const adds = row.what == .gap;
            if (adds) of.name = try unnamed(a, row);
            try b.newStruct(of, typed, adds);
            x.pick(Rows.beside(row, of.name));
        },
        .member => try b.setMember(of, typed),
    }
}

fn failed(x: *Inspector, err: anyerror) void {
    x.refused.set(x.shared.a, x.building.why(err)) catch return;
    x.problem = x.refused.get();
}

const tests = struct {
    test "arrays of bytes can be text" {
        try std.testing.expectEqualStrings("utf8", asText("[16]u8").?);
        try std.testing.expectEqualStrings("utf16", asText("[16]u16").?);
        for ([_][]const u8{ "u8", "[4]*u8", "[4]utf8", "" }) |is| try std.testing.expectEqual(null, asText(is));
    }
};

test {
    _ = tests;
}
