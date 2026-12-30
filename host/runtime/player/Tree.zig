//! The address list as rows, each group followed by its contents. Saved as JSON without default values.

const std = @import("std");
const mem = @import("host_mem");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const Row = W.ListRow;
const Entry = W.ListEntry;

const Tree = @This();

/// For all of it, as an arena is.
a: std.mem.Allocator,

rows: std.ArrayList(Row) = .empty,

pub const Error = error{ OutOfMemory, NotFound, InvalidName, InvalidValue, InvalidPlace };

/// Bigger than JSON numbers can safely hold elsewhere, so never used as an id.
const most_id = 1 << 53;

const Ids = std.hash_map.Auto(u64, void);

pub fn parse(a: std.mem.Allocator, text: []const u8) error{ OutOfMemory, Broken }!Tree {
    const file = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Broken;
    const entries = try field(file, "entries", .array) orelse return error.Broken;
    var t: Tree = .{ .a = a };
    try t.rows.ensureTotalCapacity(a, entries.items.len);
    for (entries.items) |v| {
        var row: Row = .{ .entry = .{} };
        const names = @typeInfo(Entry).@"struct".field_names;
        inline for (names) |name| if (try read(@FieldType(Entry, name), v, name)) |x| {
            @field(row.entry, name) = x;
        };
        if (try read(u32, v, "depth")) |depth| row.depth = depth;
        t.rows.appendAssumeCapacity(row);
    }
    try t.number();
    try t.settle();
    return t;
}

/// One with no id, or another's, has a new one.
fn number(t: *Tree) error{OutOfMemory}!void {
    var ids: Ids = .empty;
    for (t.rows.items) |*r| {
        const id = &r.entry.id;
        if (id.* >= most_id or (try ids.getOrPut(t.a, id.*)).found_existing) id.* = 0;
    }
    var next = t.top() + 1;
    for (t.rows.items) |*r| if (r.entry.id == 0) {
        r.entry.id = next;
        next += 1;
    };
}

pub fn replace(t: *Tree, rows: []const Row) Error!void {
    t.rows = .empty;
    for (rows) |r| try t.rows.append(t.a, .{ .entry = try copied(t.a, r.entry), .depth = r.depth });
    try t.number();
    try t.check();
}

fn field(v: std.json.Value, name: []const u8, comptime tag: std.meta.Tag(std.json.Value)) error{Broken}!?@FieldType(std.json.Value, @tagName(tag)) {
    if (v != .object) return error.Broken;
    const x = v.object.get(name) orelse return null;
    return if (x == tag) @field(x, @tagName(tag)) else error.Broken;
}

fn read(comptime T: type, v: std.json.Value, name: []const u8) error{Broken}!?T {
    switch (@typeInfo(T)) {
        .bool => return field(v, name, .bool),
        .int => return std.math.cast(T, try field(v, name, .integer) orelse return null) orelse error.Broken,
        .@"enum" => return std.meta.stringToEnum(T, try field(v, name, .string) orelse return null) orelse error.Broken,
        else => return .from(try field(v, name, .string) orelse return null),
    }
}

/// Its text, allocated with its `a`.
pub fn toText(t: *const Tree) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(t.a);
    var s: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    t.write(&s) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(t: *const Tree, s: *std.json.Stringify) !void {
    const plain: Entry = .{};
    try s.beginObject();
    try s.objectField("entries");
    try s.beginArray();
    for (t.rows.items) |r| {
        try s.beginObject();
        if (r.depth > 0) {
            try s.objectField("depth");
            try s.write(r.depth);
        }
        inline for (@typeInfo(Entry).@"struct".field_names) |name| {
            const x = @field(r.entry, name);
            if (comptime std.meta.hasFn(@TypeOf(x), "slice")) {
                if (x.slice().len > 0) {
                    try s.objectField(name);
                    try s.write(x.slice());
                }
            } else if (x != @field(plain, name)) {
                try s.objectField(name);
                try s.write(if (@typeInfo(@TypeOf(x)) == .@"enum") @tagName(x) else x);
            }
        }
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
}

fn top(t: *const Tree) u64 {
    var most: u64 = 0;
    for (t.rows.items) |r| most = @max(most, r.entry.id);
    return most;
}

/// Updates parents and full names from the order and depths.
fn settle(t: *Tree) error{OutOfMemory}!void {
    var groups: std.ArrayList(*const Row) = .empty;
    for (t.rows.items) |*r| {
        r.depth = @min(r.depth, groups.items.len);
        groups.shrinkRetainingCapacity(r.depth);
        const in = groups.getLastOrNull();
        r.parent = if (in) |g| g.entry.id else 0;
        const under = if (in) |g| g.fullName.slice() else "";
        const name = r.entry.name.slice();
        // An unnamed group passes on its parent's prefix
        r.fullName = if (name.len == 0) (if (r.entry.group) .from(under) else .empty) else if (under.len == 0) .from(name) else .from(try std.fmt.allocPrint(t.a, "{s}.{s}", .{ under, name }));
        if (r.entry.group) try groups.append(t.a, r);
    }
}

/// Settled, with every name one it can have, and no other entry's.
fn check(t: *Tree) Error!void {
    try t.settle();
    var taken: std.hash_map.String(void) = .empty;
    for (t.rows.items) |r| {
        if (!mem.values.known(r.entry.kind)) return error.InvalidValue;
        if (r.entry.name.slice().len > 0 and !validName(r.entry.name.slice())) return error.InvalidName;
        if (nameOf(r)) |name| if ((try taken.getOrPut(t.a, name)).found_existing) return error.InvalidName;
    }
}

/// Its name in the game, if it has one.
pub fn nameOf(r: Row) ?[]const u8 {
    const has = !r.entry.group and r.entry.name.slice().len > 0 and r.entry.location.slice().len > 0;
    return if (has) r.fullName.slice() else null;
}

/// Words of letters, digits and `_` with dots between them, none starting with a digit.
fn validName(name: []const u8) bool {
    var words = std.mem.splitScalar(u8, name, '.');
    while (words.next()) |word| {
        if (word.len == 0 or std.ascii.isDigit(word[0])) return false;
        for (word) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

pub fn indexOf(t: *const Tree, id: u64) ?usize {
    for (t.rows.items, 0..) |r, i| if (r.entry.id == id) return i;
    return null;
}

/// The index after `rows[i]` and its contents.
fn endOf(rows: []const Row, i: usize) usize {
    var end = i + 1;
    while (end < rows.len and rows[end].depth > rows[i].depth) end += 1;
    return end;
}

/// Where to add another item at the end of `parent`, and its depth.
fn lastIn(rows: []const Row, parent: u64) Error!struct { usize, u32 } {
    if (parent == 0) return .{ rows.len, 0 };
    for (rows, 0..) |r, i| if (r.entry.id == parent) return if (r.entry.group) .{ endOf(rows, i), r.depth + 1 } else error.InvalidPlace;
    return error.NotFound;
}

/// Returns their ids.
pub fn add(t: *Tree, entries: []const Entry, parent: u64, after: u64) Error![]u64 {
    var at, const depth = try lastIn(t.rows.items, parent);
    if (after != 0) {
        const i = t.indexOf(after) orelse return error.NotFound;
        if (t.rows.items[i].parent != parent) return error.NotFound;
        at = endOf(t.rows.items, i);
    }
    const ids = try t.a.alloc(u64, entries.len);
    const from = t.top() + 1;
    for (try t.rows.addManyAt(t.a, at, entries.len), entries, ids, 0..) |*r, e, *id, n| {
        id.* = from + n;
        r.* = .{ .entry = try copied(t.a, e), .depth = depth };
        r.entry.id = id.*;
    }
    try t.check();
    return ids;
}

/// Adds another's rows in a group called `label`. Returns the names already taken, which the new rows lose.
pub fn merge(t: *Tree, from: []const Row, label: []const u8) Error![]const []const u8 {
    if (from.len == 0) return &.{};
    const before = t.rows.items.len;
    var id = t.top() + 1;
    try t.rows.append(t.a, .{ .entry = .{ .id = id, .group = true, .label = .from(try t.a.dupe(u8, label)) } });
    for (from) |r| {
        id += 1;
        var entry = try copied(t.a, r.entry);
        entry.id = id;
        try t.rows.append(t.a, .{ .entry = entry, .depth = r.depth + 1 });
    }
    try t.settle();
    var names: std.hash_map.String(void) = .empty;
    var taken: std.ArrayList([]const u8) = .empty;
    for (t.rows.items, 0..) |*r, i| {
        const name = nameOf(r.*) orelse continue;
        if (!(try names.getOrPut(t.a, name)).found_existing or i < before) continue;
        try taken.append(t.a, name);
        r.entry.name = .empty;
    }
    try t.check();
    return taken.items;
}

pub fn update(t: *Tree, entry: Entry) Error!void {
    const r = &t.rows.items[t.indexOf(entry.id) orelse return error.NotFound];
    const group = r.entry.group;
    r.entry = try copied(t.a, entry);
    r.entry.group = group;
    try t.check();
}

/// Removes them and their contents. False if none exist.
pub fn remove(t: *Tree, ids: []const u64) Error!bool {
    const rest, const taken = try t.take(ids);
    if (taken.items.len == 0) return false;
    t.rows = rest;
    try t.check();
    return true;
}

pub fn move(t: *Tree, ids: []const u64, parent: u64, before: u64) Error!void {
    for (ids) |id| if (t.indexOf(id) == null) return error.NotFound;
    const next = try t.staying(ids, before);
    var rest, const taken = try t.take(ids);
    for (taken.items) |r| if (r.entry.id == parent) return error.InvalidPlace;
    var at, const depth = try lastIn(rest.items, parent);
    if (next != 0) at = for (rest.items, 0..) |r, i| {
        if (r.entry.id == next and r.parent == parent) break i;
    } else return error.NotFound;
    for (taken.items) |*r| r.depth += depth;
    try rest.insertSlice(t.a, at, taken.items);
    t.rows = rest;
    try t.check();
}

/// Splits off `ids` with their contents, and lowers their depth as if each was at the top.
fn take(t: *const Tree, ids: []const u64) Error!struct { std.ArrayList(Row), std.ArrayList(Row) } {
    var set: Ids = .empty;
    for (ids) |id| try set.put(t.a, id, {});
    var rest: std.ArrayList(Row) = .empty;
    var taken: std.ArrayList(Row) = .empty;
    const rows = t.rows.items;
    var i: usize = 0;
    while (i < rows.len) {
        if (!set.contains(rows[i].entry.id)) {
            try rest.append(t.a, rows[i]);
            i += 1;
            continue;
        }
        const end = endOf(rows, i);
        for (rows[i..end]) |r| {
            var x = r;
            x.depth -= rows[i].depth;
            try taken.append(t.a, x);
        }
        i = end;
    }
    return .{ rest, taken };
}

/// `before`, or the next one after it that isn't being moved. 0 for none.
fn staying(t: *const Tree, ids: []const u64, before: u64) Error!u64 {
    if (before == 0) return 0;
    const rows = t.rows.items;
    var i = t.indexOf(before) orelse return error.NotFound;
    while (std.mem.findScalar(u64, ids, rows[i].entry.id) != null) {
        const end = endOf(rows, i);
        if (end == rows.len or rows[end].parent != rows[i].parent) return 0;
        i = end;
    }
    return rows[i].entry.id;
}

const tests = struct {
    const testing = std.testing;

    fn named(label: []const u8, group: bool) Entry {
        return .{ .label = .from(label), .group = group };
    }

    /// Compares labels, with a dash for each group they're in.
    fn expect(t: *const Tree, want: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        for (t.rows.items, 0..) |r, i| {
            if (i > 0) try out.append(t.a, ' ');
            try out.appendNTimes(t.a, '-', r.depth);
            try out.appendSlice(t.a, r.entry.label.slice());
        }
        try testing.expectEqualStrings(want, out.items);
    }

    test "entries are added in groups, named by them, changed and removed, and read back" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Tree = .{ .a = arena.allocator() };
        const player = (try t.add(&.{.{ .label = .from("Player"), .name = .from("player"), .group = true }}, 0, 0))[0];
        const hp = (try t.add(&.{.{ .label = .from("Health"), .name = .from("hp"), .location = .from("0x1000"), .kind = .f32 }}, player, 0))[0];
        const others = try t.add(&.{ .{ .label = .from("Gold"), .name = .from("gold"), .location = .from("0x2000"), .hex = true, .bigEndian = true }, named("Plain", false) }, 0, 0);
        try expect(&t, "Player -Health Gold Plain");
        try testing.expectEqualStrings("player.hp", nameOf(t.rows.items[1]).?);
        try testing.expectEqual(null, nameOf(t.rows.items[0]));

        const back = try parse(t.a, try t.toText());
        try testing.expectEqual(t.rows.items.len, back.rows.items.len);
        try testing.expectEqualStrings(try t.toText(), try back.toText());
        try testing.expectEqual(.f32, back.rows.items[1].entry.kind);
        try testing.expectEqual(hp, back.rows.items[1].entry.id);
        try testing.expectEqual(player, back.rows.items[1].parent);
        try testing.expect(back.rows.items[2].entry.hex and back.rows.items[2].entry.bigEndian and back.rows.items[1].entry.expanded);

        _ = try t.add(&.{named("Mana", false)}, player, hp);
        try expect(&t, "Player -Health -Mana Gold Plain");
        try t.update(.{ .id = player, .label = .from("Me"), .name = .from("me") });
        try testing.expect(t.rows.items[0].entry.group);
        try testing.expectEqualStrings("me.hp", nameOf(t.rows.items[1]).?);
        try testing.expectError(error.InvalidPlace, t.add(&.{named("X", false)}, hp, 0));
        try testing.expectError(error.NotFound, t.add(&.{named("X", false)}, 0, hp));
        try testing.expect(try t.remove(&.{ player, others[1] }));
        try testing.expect(!try t.remove(&.{player}));
        try expect(&t, "Gold");
        try testing.expectError(error.InvalidName, t.add(&.{.{ .name = .from("gold"), .location = .from("0x3000") }}, 0, 0));
        try testing.expectError(error.InvalidName, t.add(&.{.{ .name = .from("9lives") }}, 0, 0));
    }

    test "several move together in their order, what's in a group with it" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Tree = .{ .a = arena.allocator() };
        const all = try t.add(&.{ named("A", false), named("G", true), named("B", false), named("C", false), named("D", true) }, 0, 0);
        const in = (try t.add(&.{named("g", false)}, all[1], 0))[0];
        try expect(&t, "A G -g B C D");
        // Selected out of order, with a group and its contents, and dropped before one that's moving too
        try testing.expectError(error.NotFound, t.move(&.{ all[3], in, all[1], all[0] }, all[4], all[3]));
        try t.move(&.{ all[3], in, all[1], all[0] }, all[4], 0);
        try expect(&t, "B D -A -G --g -C");
        try t.move(&.{ all[0], all[3] }, 0, all[2]);
        try expect(&t, "A C B D -G --g");
        // It stays before the first that does
        try t.move(&.{ all[0], all[3] }, 0, all[0]);
        try expect(&t, "A C B D -G --g");
        try testing.expectError(error.InvalidPlace, t.move(&.{all[4]}, all[1], 0));
        try testing.expectError(error.InvalidPlace, t.move(&.{all[4]}, all[4], 0));
        try testing.expectError(error.InvalidPlace, t.move(&.{all[0]}, all[2], 0));
        try testing.expectError(error.NotFound, t.move(&.{99}, 0, 0));
    }

    test "what's broken is made whole or refused" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const t = try parse(a,
            \\{ "entries": [{ "depth": 5, "label": "a", "id": 3, "later": [1] }, { "label": "b", "id": 3, "depth": 1 }, { "label": "c", "id": 18446744073709 }, { "id": 99999999999999999 }] }
        );
        try expect(&t, "a b c ");
        var ids: Ids = .empty;
        for (t.rows.items) |r| try ids.putNoClobber(a, r.entry.id, {});
        for ([_][]const u8{ "", "[]", "{}", "{\"entries\": {}}", "{\"entries\": [1]}", "{\"entries\": [{\"kind\": \"i128\"}]}", "{\"entries\": [{\"length\": -1}]}", "{\"entries\": [{\"label\": 1}]}" }) |bad| try testing.expectError(error.Broken, parse(a, bad));
    }
};

test {
    _ = tests;
}
