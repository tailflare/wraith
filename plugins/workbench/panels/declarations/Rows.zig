//! A type's members as rows: fields with live values that expand, then statics and functions. Made each frame, as pointers change. Tool thread only.

const std = @import("std");
const asked = @import("asked.zig");
const gaps = @import("gaps.zig");
const values = @import("values.zig");
const words = @import("words.zig");
const keyOf = @import("plugins_shared").Rows.keyOf;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Slot = values.Slot;

const Rows = @This();

pub const Row = struct {
    key: u64,
    what: What,
    name: []const u8,

    /// As written.
    type: []const u8 = "",

    doc: []const u8 = "",
    slot: Slot = .{},

    /// From the start of its parent.
    offset: ?u32 = null,

    /// Where its value is, or a function's code.
    at: ?usize = null,

    /// A static's or function's, to find it by.
    full: []const u8 = "",

    /// What a function takes.
    params: []const W.TypeParam = &.{},

    /// A member's or constant's.
    value: ?i64 = null,

    /// Why it's empty, or how many are in a group.
    note: []const u8 = "",

    /// The full name of the type a field, member or gap is in, with its file, and the key of its rows.
    of: []const u8 = "",
    in: u64 = 0,
    file: []const u8 = "",

    /// Where the field after it in memory is.
    next_at: ?u32 = null,

    /// It adds a member to an enum.
    adds_member: bool = false,

    /// It can be added at any offset, as it's a struct.
    places: bool = false,

    pub const What = enum { field, item, member, variable, function, base, group, range, note, gap, adding };
};

/// A gap up to this is open at first.
const small_gap = 0x100;

/// How many items are shown at once, before they're in ranges of as many.
const most = 1000;

a: std.mem.Allocator,
api: W.Api,
group: W.TaskGroup,
outlines: asked.Outlines,
addresses: asked.Addresses,

/// The source of what's shown.
source: []const u8 = "",

/// Statics' and functions' addresses are looked for unasked, as nothing runs for it.
finds: bool = false,

/// The bytes of structs that no field has are rows too.
shows_gaps: bool = false,

/// There's a row last to add another field or member with.
adding: bool = false,

/// Only rows whose names have this, and what they're in, ignoring case.
filter: []const u8 = "",

/// Rows the player asked for.
wanted: std.hash_map.Auto(u64, void) = .empty,

/// Folded or unfolded by the player, unlike how they first are.
turned: std.hash_map.Auto(u64, void) = .empty,

/// Holds the rows' text until they're rebuilt.
arena: std.heap.ArenaAllocator,
all: std.ArrayList(Row) = .empty,
keys: std.ArrayList(u64) = .empty,
shapes: std.ArrayList(Ui.Shape) = .empty,

/// Its task group has ended.
pub fn deinit(r: *Rows) void {
    r.outlines.deinit();
    r.addresses.deinit();
    r.wanted.deinit(r.a);
    r.turned.deinit(r.a);
    r.all.deinit(r.a);
    r.keys.deinit(r.a);
    r.shapes.deinit(r.a);
    r.arena.deinit();
}

/// `name`'s in `source`, one of which is `at`. Both outlast the rows.
pub fn make(r: *Rows, source: []const u8, name: []const u8, at: ?usize) !void {
    try r.makeAll(source, name, at);
    if (r.filter.len > 0) r.prune();
}

/// Leaves rows that match `filter`, and those they're in.
fn prune(r: *Rows) void {
    var deepest: u32 = std.math.maxInt(u32);
    var first = r.all.items.len;
    var i = r.all.items.len;
    // Backwards, so the nearest row less deep than a match is what it's in
    while (i > 0) {
        i -= 1;
        const depth = r.shapes.items[i].depth;
        const matches = r.all.items[i].what != .adding and std.ascii.findIgnoreCase(r.all.items[i].name, r.filter) != null;
        if (!matches and depth >= deepest) continue;
        deepest = depth;
        first -= 1;
        r.all.items[first] = r.all.items[i];
        r.keys.items[first] = r.keys.items[i];
        r.shapes.items[first] = r.shapes.items[i];
    }
    const n = r.all.items.len - first;
    std.mem.copyForwards(Row, r.all.items[0..n], r.all.items[first..]);
    std.mem.copyForwards(u64, r.keys.items[0..n], r.keys.items[first..]);
    std.mem.copyForwards(Ui.Shape, r.shapes.items[0..n], r.shapes.items[first..]);
    r.all.shrinkRetainingCapacity(n);
    r.keys.shrinkRetainingCapacity(n);
    r.shapes.shrinkRetainingCapacity(n);
}

fn makeAll(r: *Rows, source: []const u8, name: []const u8, at: ?usize) !void {
    r.clear();
    r.source = source;
    const key = keyOf(.{ source, name });
    const o = try r.outlineOf(name, 0, key) orelse return;
    try r.typeRows(o, at, 0, key, false);
    if (r.adding) {
        const fields = words.hasFields(o.kind);
        if (fields or o.kind == .enumeration or o.kind == .errors) try r.add(.{
            .key = keyOf(.{ key, @as([]const u8, "adding") }),
            .what = .adding,
            .name = "Add...",
            .slot = .{ .size = o.size.get() orelse 0 },
            .of = o.name.slice(),
            .in = key,
            .file = o.file.slice(),
            .adds_member = !fields,
            .places = o.kind == .structure,
        }, .{ .depth = 0 });
    }
    // By itself it's the only one
    const alone = o.kind == .variable or o.kind == .function or o.kind == .constant;
    if (alone) {
        for (o.rows.slice()) |*x| try r.placed(x, 0, key, true);
        return;
    }
    try r.grouped(o, .variable, "Statics", true, key);
    try r.grouped(o, .function, "Functions", o.kind == .trait, key);
}

/// Of the field or member called `name` beside `row`.
pub fn beside(row: Row, name: []const u8) u64 {
    return keyOf(.{ row.in, name });
}

pub fn clear(r: *Rows) void {
    r.all.clearRetainingCapacity();
    r.keys.clearRetainingCapacity();
    r.shapes.clearRetainingCapacity();
    _ = r.arena.reset(.retain_capacity);
}

pub fn turn(r: *Rows, key: u64) void {
    if (!r.turned.remove(key)) r.turned.put(r.a, key, {}) catch {};
}

/// Has `full`'s address looked for.
pub fn want(r: *Rows, full: []const u8) void {
    r.wanted.put(r.a, keyOf(.{ r.source, full }), {}) catch {};
}

pub fn find(r: *const Rows, key: u64) ?Row {
    return r.all.items[std.mem.findScalar(u64, r.keys.items, key) orelse return null];
}

const Fold = struct { depth: u32, folds: bool = false, open: bool = false };

fn add(r: *Rows, row: Row, fold: Fold) !void {
    try r.all.append(r.a, row);
    try r.keys.append(r.a, row.key);
    try r.shapes.append(r.a, .{ .depth = fold.depth, .folds = fold.folds, .open = fold.open });
}

/// A foldable row, true if it's open.
fn folded(r: *Rows, row: Row, depth: u32, first: bool) !bool {
    const searched = r.filter.len > 0 and (row.what == .base or row.what == .group);
    const open = searched or r.turned.contains(row.key) != first;
    try r.add(row, .{ .depth = depth, .folds = true, .open = open });
    return open;
}

fn print(r: *Rows, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(r.arena.allocator(), fmt, args);
}

fn say(r: *Rows, depth: u32, key: u64, text: []const u8) !void {
    try r.add(.{ .key = keyOf(.{ key, @as([]const u8, "note") }), .what = .note, .name = text }, .{ .depth = depth });
}

/// Null with a row saying why.
fn outlineOf(r: *Rows, name: []const u8, depth: u32, key: u64) !?W.TypeOutline {
    const x = r.outlines.get(r.group, r.source, name) orelse {
        try r.say(depth, key, "Reading...");
        return null;
    };
    if (x.is == null) try r.say(depth, key, x.problem);
    return x.is;
}

/// Its base, fields and members.
fn typeRows(r: *Rows, o: W.TypeOutline, at: ?usize, depth: u32, key: u64, big: bool) error{OutOfMemory}!void {
    const base = o.base.slice();
    var finder: ?gaps.Finder = if (r.shows_gaps and o.kind == .structure) (if (o.size.get()) |size| .{ .size = size } else null) else null;
    if (finder) |*f| if (base.len > 0) if (r.outlines.get(r.group, r.source, base)) |b| if (b.is) |is| {
        _ = f.before(0, is.size.get() orelse 0);
    };
    if (base.len > 0 and (o.kind == .object or o.kind == .structure)) {
        const k = keyOf(.{ key, @as([]const u8, "base") });
        if (try r.folded(.{ .key = k, .what = .base, .name = base, .type = "base", .at = at, .offset = 0, .slot = .{ .holds = .structure, .opens = base } }, depth, false)) {
            if (try r.outlineOf(base, depth + 1, k)) |b| try r.typeRows(b, at, depth + 1, k, false);
        }
    }
    for (o.rows.slice(), 0..) |*x, i| switch (x.kind) {
        .field => {
            const offset = x.offset.get();
            if (finder) |*f| if (offset) |by| if (f.before(by, x.size)) |g| try r.gapRows(o, g, at, depth, key);
            var slot: Slot = .of(x);
            // A bitfield's bits are in its own bytes
            slot.big = slot.big or big;
            try r.slotRow(.{
                .key = keyOf(.{ key, x.name.slice() }),
                .what = .field,
                .name = x.name.slice(),
                .type = x.type.slice(),
                .doc = x.doc.slice(),
                .slot = slot,
                .offset = offset,
                .at = if (at) |from| (if (offset) |by| from +% by else null) else null,
                .of = o.name.slice(),
                .in = key,
                .file = if (x.extendedIn.len > 0) x.extendedIn.slice() else o.file.slice(),
                .next_at = if (x.extendedIn.len > 0) null else nextAt(o, i),
            }, depth);
        },
        .member => try r.add(.{ .key = keyOf(.{ key, x.name.slice() }), .what = .member, .name = x.name.slice(), .doc = x.doc.slice(), .value = x.value.get(), .of = o.name.slice(), .in = key, .file = o.file.slice() }, .{ .depth = depth }),
        else => {},
    };
    if (finder) |*f| if (f.before(f.size, 0)) |g| try r.gapRows(o, g, at, depth, key);
}

/// Where the field written after `i` is, if they're one after another.
fn nextAt(o: W.TypeOutline, i: usize) ?u32 {
    if (o.kind != .structure) return null;
    for (o.rows.slice()[i + 1 ..]) |x| if (x.kind == .field and x.extendedIn.len == 0) return x.offset.get();
    return null;
}

/// What no field has, 8 bytes to a row.
fn gapRows(r: *Rows, o: W.TypeOutline, g: gaps.Gap, at: ?usize, depth: u32, key: u64) error{OutOfMemory}!void {
    var row: Row = .{
        .key = keyOf(.{ key, @as([]const u8, "gap"), g.at }),
        .what = .gap,
        .name = try r.print("{d} byte{s}", .{ g.len, if (g.len == 1) "" else "s" }),
        .slot = .{ .size = g.len },
        .offset = g.at,
        .at = if (at) |from| from +% g.at else null,
        .of = o.name.slice(),
        .in = key,
        .file = o.file.slice(),
    };
    if (g.piece(g.at).len == g.len) return r.add(row, .{ .depth = depth });
    var under = depth;
    if (g.len > small_gap) {
        row.name = try r.print("0x{X} bytes undefined", .{g.len});
        row.key = keyOf(.{ row.key, g.len });
        if (!try r.folded(row, depth, false)) return;
        under += 1;
    }
    var from = g.at;
    while (from < g.at + g.len) {
        const piece = g.piece(from);
        row.key = keyOf(.{ key, @as([]const u8, "gap"), piece.at });
        row.name = try r.print("{d} byte{s}", .{ piece.len, if (piece.len == 1) "" else "s" });
        row.slot.size = piece.len;
        row.offset = piece.at;
        row.at = if (at) |start| start +% piece.at else null;
        try r.add(row, .{ .depth = under });
        from += piece.len;
    }
}

fn grouped(r: *Rows, o: W.TypeOutline, kind: W.TypeRowKind, name: []const u8, first: bool, key: u64) !void {
    var n: usize = 0;
    for (o.rows.slice()) |x| n += @intFromBool(x.kind == kind);
    if (n == 0) return;
    const k = keyOf(.{ key, name });
    if (!try r.folded(.{ .key = k, .what = .group, .name = name, .note = try r.print("{d}", .{n}) }, 0, first)) return;
    for (o.rows.slice()) |*x| if (x.kind == kind) try r.placed(x, 1, k, false);
}

/// A static or function, with its address if it was found.
fn placed(r: *Rows, x: *const W.TypeRow, depth: u32, key: u64, alone: bool) !void {
    const full = x.fullName.slice();
    const is_function = x.kind == .function;
    var row: Row = .{
        // Functions can share a name
        .key = keyOf(.{ key, if (full.len > 0) full else x.name.slice() }),
        .what = if (is_function) .function else .variable,
        .name = x.name.slice(),
        .type = x.type.slice(),
        .doc = x.doc.slice(),
        .slot = if (is_function) .{} else .of(x),
        .full = full,
        .params = x.params.slice(),
        .value = x.value.get(),
    };
    if (row.value == null and full.len > 0 and (r.wanted.contains(keyOf(.{ r.source, full })) or (r.finds and (alone or !is_function)))) {
        if (r.addresses.get(r.group, r.source, full)) |found| {
            row.at = found.is;
            row.note = found.problem;
        } else row.note = "Looking...";
    }
    if (is_function or row.value != null) return r.add(row, .{ .depth = depth });
    try r.slotRow(row, depth);
}

/// A row with a value, followed by its contents while it's open.
fn slotRow(r: *Rows, row: Row, depth: u32) error{OutOfMemory}!void {
    const s = row.slot;
    const inside = if (s.items) |items| !s.isText() and items.count.tag != .ended else s.holds == .structure and s.opens.len > 0;
    if (!inside) return r.add(row, .{ .depth = depth });
    if (!try r.folded(row, depth, false)) return;
    if (s.items) |items| {
        const run: values.Run = if (row.at) |at| (values.runOf(r.api.memory(), s, at) catch return r.say(depth + 1, row.key, "Can't read it.")) orelse return r.say(depth + 1, row.key, "Null.") else switch (items.count.get() orelse return) {
            .fixed => |n| .{ .count = n, .first = 0 },
            else => return r.say(depth + 1, row.key, "Count is only known in the game."),
        };
        if (run.count == 0) return r.say(depth + 1, row.key, "Empty.");
        return r.itemRows(row, run, 0, run.count, depth + 1);
    }
    var at = row.at;
    if (s.pointer) if (at) |from| {
        at = values.word(r.api.memory(), from) catch return r.say(depth + 1, row.key, "Can't read it.");
        if (at == 0) return r.say(depth + 1, row.key, "Null.");
    };
    if (try r.outlineOf(s.opens, depth + 1, row.key)) |o| try r.typeRows(o, at, depth + 1, row.key, s.big);
}

/// `count` of them from `from`, in ranges if there are too many to see.
fn itemRows(r: *Rows, of: Row, run: values.Run, from: u64, count: u64, depth: u32) error{OutOfMemory}!void {
    const step = stepOf(count);
    const slot = of.slot.item();
    var i = from;
    while (i < from + count) : (i += step) {
        const key = keyOf(.{ of.key, i, step });
        if (step > 1) {
            const n = @min(step, from + count - i);
            if (try r.folded(.{ .key = key, .what = .range, .name = try r.print("[{d}..{d}]", .{ i, i + n - 1 }) }, depth, false)) try r.itemRows(of, run, i, n, depth + 1);
            continue;
        }
        const by = i *% slot.size;
        try r.slotRow(.{
            .key = key,
            .what = .item,
            .name = try r.print("[{d}]", .{i}),
            .type = itemType(of.type),
            .slot = slot,
            .offset = std.math.cast(u32, by),
            .at = if (of.at != null) run.first +% @as(usize, @truncate(by)) else null,
        }, depth);
    }
}

/// How many each row has, out of `count`.
fn stepOf(count: u64) u64 {
    var step: u64 = 1;
    while ((count - 1) / step >= most) step *= most;
    return step;
}

/// What each of `Enemy[]` or `[4]Enemy` is.
fn itemType(text: []const u8) []const u8 {
    if (std.mem.endsWith(u8, text, "[]")) return text[0 .. text.len - 2];
    if (!std.mem.startsWith(u8, text, "[")) return text;
    const end = std.mem.findScalar(u8, text, ']') orelse return text;
    const rest = text[end + 1 ..];
    return if (std.mem.startsWith(u8, rest, "const ")) rest["const ".len..] else rest;
}

// Values

/// `row`'s as text, empty where it has none, in `a`'s memory.
pub fn valueOf(r: *Rows, row: Row, a: std.mem.Allocator) values.Error![]const u8 {
    if (row.value) |x| return r.named(row.slot, x, a);
    const at = row.at orelse return row.note;
    if (row.what == .gap) return r.guess(row, a);
    if (row.what == .function) return std.fmt.allocPrint(a, "0x{X}", .{at}) catch "";
    if (row.what != .field and row.what != .item and row.what != .variable) return "";
    const s = row.slot;
    const memory = r.api.memory();
    if (s.types() and s.opens.len > 0) return r.named(s, @bitCast(try values.raw(memory, s, at)), a);
    return values.say(memory, s, at, a);
}

/// A gap's bytes, 8 at most, or none if they can't be read.
pub fn bytesOf(r: *Rows, row: Row, into: *[8]u8) []const u8 {
    const at = row.at orelse return "";
    if (row.slot.size > into.len) return "";
    const bytes = into[0..row.slot.size];
    r.api.memory().read(at, bytes) catch return "";
    return bytes;
}

/// Types a gap could be, with the names they point to.
fn guess(r: *Rows, row: Row, a: std.mem.Allocator) values.Error![]const u8 {
    if (row.slot.size > 8) return "";
    var into: [8]u8 = undefined;
    const bytes = r.bytesOf(row, &into);
    if (bytes.len == 0) return error.Unreadable;
    const said = gaps.say(a, bytes);
    if (bytes.len < @sizeOf(usize)) return said;
    const name = r.api.addresses().nameOf(std.mem.readInt(usize, bytes[0..@sizeOf(usize)], .little)) orelse return said;
    return std.fmt.allocPrint(a, "{s}  {s}", .{ said, name }) catch said;
}

/// A number, after its name in its enum.
fn named(r: *Rows, s: Slot, x: i64, a: std.mem.Allocator) []const u8 {
    const is: i64 = if (s.holds == .signed) values.signed(s, @bitCast(x)) else x;
    if (s.holds == .flag) return if (x != 0) "true" else "false";
    if (s.opens.len > 0) for (r.members(s.opens)) |m| if (same(m.value.get() orelse continue, is, s)) {
        return std.fmt.allocPrint(a, "{s} ({d})", .{ m.name.slice(), is }) catch m.name.slice();
    };
    return (if (s.holds == .unsigned) std.fmt.allocPrint(a, "{d}", .{@as(u64, @bitCast(is))}) else std.fmt.allocPrint(a, "{d}", .{is})) catch "";
}

/// In as many bits as there are.
fn same(a: i64, b: i64, s: Slot) bool {
    return a == b or (s.size > 0 and values.signed(s, @bitCast(a)) == values.signed(s, @bitCast(b)));
}

/// An enum's, once it's been read.
fn members(r: *Rows, name: []const u8) []const W.TypeRow {
    const x = r.outlines.get(r.group, r.source, name) orelse return &.{};
    return if (x.is) |o| o.rows.slice() else &.{};
}

/// What enum `name`'s can be, in `a`.
pub fn choices(r: *Rows, name: []const u8, a: std.mem.Allocator) error{OutOfMemory}![]const Ui.Choice {
    const all = r.members(name);
    const out = try a.alloc(Ui.Choice, all.len);
    var n: usize = 0;
    for (all) |m| if (m.kind == .member) {
        out[n] = .{ .value = m.value.get() orelse continue, .label = m.name };
        n += 1;
    };
    return out[0..n];
}

/// Its value as a number, which it has if it's named.
pub fn numberOf(r: *Rows, row: Row) values.Error!i64 {
    const x = try values.raw(r.api.memory(), row.slot, row.at.?);
    return if (row.slot.holds == .signed) values.signed(row.slot, x) else @bitCast(x);
}

/// `row`'s value with `typed` over it, in `a`.
pub fn typedOver(r: *Rows, a: std.mem.Allocator, row: Row, typed: []const u8) ![]u8 {
    const Names = struct {
        rows: []const W.TypeRow,

        pub fn valueOf(n: @This(), name: []const u8) ?i64 {
            for (n.rows) |m| if (std.mem.eql(u8, m.name.slice(), name)) return m.value.get();
            return null;
        }
    };
    const named_: Names = .{ .rows = if (row.slot.opens.len > 0) r.members(row.slot.opens) else &.{} };
    return values.typedOver(a, r.api.memory(), row.slot, row.at.?, typed, named_);
}

/// Its value has a name.
pub fn isNamed(row: Row) bool {
    return types(row) and row.slot.opens.len > 0;
}

pub fn types(row: Row) bool {
    return row.at != null and row.value == null and row.what != .function and row.slot.types();
}

const tests = struct {
    const testing = std.testing;

    test "many items are in ranges, and each has their type" {
        for ([_]u64{ 1, 1000, 1001, 1_000_000, 1_000_001, std.math.maxInt(u64) }, [_]u64{ 1, 1, 1000, 1000, 1_000_000, 1_000_000_000_000_000_000 }) |count, step| try testing.expectEqual(step, stepOf(count));
        for ([_][2][]const u8{ .{ "Enemy[]", "Enemy" }, .{ "[4]f32", "f32" }, .{ "[]const *Enemy", "*Enemy" }, .{ "int[][]", "int[]" }, .{ "string", "string" } }) |x| try testing.expectEqualStrings(x[1], itemType(x[0]));
    }
};

test {
    _ = tests;
}
