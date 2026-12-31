//! CRI's `@UTF` tables: rows of numbers, text and data, big-endian. It keeps nothing but the bytes it's of.

const std = @import("std");
const reading = @import("../reading.zig");

const Table = @This();

/// All but its magic and size, which everything in it counts from.
bytes: []const u8,

rows: usize,
rows_at: usize,
row_size: usize,
texts_at: usize,
data_at: usize,
columns: usize,

const head_size = 24;

/// Where a column's values are.
pub const Column = struct {
    type: Type,

    /// Null for the same in each, which is at `at`, or nothing if that's null too.
    in_row: ?usize,

    at: ?usize,
};

const Type = enum(u4) {
    u8,
    i8,
    u16,
    i16,
    u32,
    i32,
    u64,
    i64,
    f32,
    f64,
    text,
    data,
    _,

    fn size(t: Type) ?usize {
        return switch (t) {
            .u8, .i8 => 1,
            .u16, .i16 => 2,
            .u32, .i32, .f32, .text => 4,
            .u64, .i64, .f64, .data => 8,
            _ => null,
        };
    }
};

pub fn isOne(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "@UTF");
}

pub fn parse(all: []const u8) error{Unreadable}!Table {
    if (!isOne(all) or all.len < 8 + head_size) return error.Unreadable;
    const size = big(u32, all, 4) orelse return error.Unreadable;
    if (size < head_size or size > all.len - 8) return error.Unreadable;
    const b = all[8..][0..size];
    const t: Table = .{
        .bytes = b,
        .rows_at = big(u16, b, 2).?,
        .texts_at = big(u32, b, 4).?,
        .data_at = big(u32, b, 8).?,
        .columns = big(u16, b, 16).?,
        .row_size = big(u16, b, 18).?,
        .rows = big(u32, b, 20).?,
    };
    if (t.rows_at > b.len or t.texts_at > b.len or t.data_at > b.len) return error.Unreadable;
    if (t.row_size > 0 and t.rows > (b.len - t.rows_at) / t.row_size) return error.Unreadable;
    return t;
}

/// Null if it has none by that name.
pub fn column(t: *const Table, name: []const u8) ?Column {
    var at: usize = head_size;
    var in_row: usize = 0;
    for (0..t.columns) |_| {
        const flags = big(u8, t.bytes, at) orelse return null;
        const named = big(u32, t.bytes, at + 1) orelse return null;
        at += 5;
        const kind: Type = @fromBackingInt(@as(u4, @truncate(flags)));
        const size = kind.size() orelse return null;
        const is_same = flags & 0x20 != 0;
        const is_in_row = flags & 0x40 != 0;
        if (std.mem.eql(u8, t.textAt(named) orelse "", name)) return .{ .type = kind, .in_row = if (is_in_row) in_row else null, .at = if (is_same) at else null };
        if (is_same) at += size;
        if (is_in_row) in_row += size;
    }
    return null;
}

fn place(t: *const Table, row: usize, c: Column) ?usize {
    if (row >= t.rows) return null;
    return if (c.in_row) |in| t.rows_at + row * t.row_size + in else c.at;
}

/// Null if there's none, or it isn't a whole number.
pub fn int(t: *const Table, row: usize, of: ?Column) ?u32 {
    const c = of orelse return null;
    const at = t.place(row, c) orelse return null;
    return switch (c.type) {
        .u8 => big(u8, t.bytes, at) orelse return null,
        .u16 => big(u16, t.bytes, at) orelse return null,
        .u32 => big(u32, t.bytes, at),
        else => null,
    };
}

/// Empty if there's none.
pub fn text(t: *const Table, row: usize, of: ?Column) []const u8 {
    const c = of orelse return "";
    const at = t.place(row, c) orelse return "";
    if (c.type != .text) return "";
    return t.textAt(big(u32, t.bytes, at) orelse return "") orelse "";
}

/// Empty if there's none.
pub fn data(t: *const Table, row: usize, of: ?Column) []const u8 {
    const c = of orelse return "";
    const at = t.place(row, c) orelse return "";
    if (c.type != .data) return "";
    const from = t.data_at + (big(u32, t.bytes, at) orelse return "");
    const size = big(u32, t.bytes, at + 4) orelse return "";
    if (from > t.bytes.len or size > t.bytes.len - from) return "";
    return t.bytes[from..][0..size];
}

/// The table in the first row's `name`, or null.
pub fn inside(t: *const Table, name: []const u8) ?Table {
    return parse(t.data(0, t.column(name))) catch null;
}

fn textAt(t: *const Table, at: usize) ?[]const u8 {
    if (at >= t.bytes.len - t.texts_at) return null;
    return std.mem.sliceTo(t.bytes[t.texts_at + at ..], 0);
}

/// Null past the end.
pub fn big(T: type, bytes: []const u8, at: usize) ?T {
    if (at > bytes.len or bytes.len - at < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .big);
}

pub const tests = struct {
    const testing = std.testing;

    pub const Value = union(enum) { int: u32, text: []const u8, data: []const u8 };

    /// A table with these columns in every row, in `a`.
    pub fn made(a: std.mem.Allocator, names: []const []const u8, rows: []const []const Value) ![]const u8 {
        var head: std.ArrayList(u8) = .empty;
        var body: std.ArrayList(u8) = .empty;
        var texts: std.ArrayList(u8) = .empty;
        var datas: std.ArrayList(u8) = .empty;
        for (names, rows[0]) |name, first| {
            try head.append(a, @as(u8, 0x50) | @as(u8, switch (first) {
                .int => 4,
                .text => 10,
                .data => 11,
            }));
            try number(a, &head, texts.items.len);
            try texts.appendSlice(a, name);
            try texts.append(a, 0);
        }
        for (rows) |row| for (row) |value| switch (value) {
            .int => |n| try number(a, &body, n),
            .text => |s| {
                try number(a, &body, texts.items.len);
                try texts.appendSlice(a, s);
                try texts.append(a, 0);
            },
            .data => |s| {
                try number(a, &body, datas.items.len);
                try number(a, &body, s.len);
                try datas.appendSlice(a, s);
            },
        };
        const rows_at = head_size + head.items.len;
        const texts_at = rows_at + body.items.len;
        const data_at = texts_at + texts.items.len;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "@UTF");
        for ([_]usize{ data_at + datas.items.len, rows_at, texts_at, data_at, 0, (names.len << 16) | (body.items.len / rows.len), rows.len }) |n| try number(a, &out, n);
        for ([_][]const u8{ head.items, body.items, texts.items, datas.items }) |part| try out.appendSlice(a, part);
        return out.items;
    }

    fn number(a: std.mem.Allocator, to: *std.ArrayList(u8), n: usize) !void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @intCast(n), .big);
        try to.appendSlice(a, &bytes);
    }

    test "a table's values are read by row and column" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const bytes = try made(arena.allocator(), &.{ "Id", "Name", "Data" }, &.{
            &.{ .{ .int = 7 }, .{ .text = "one" }, .{ .data = "abc" } },
            &.{ .{ .int = 9 }, .{ .text = "two" }, .{ .data = "" } },
        });
        const t: Table = try .parse(bytes);
        try testing.expectEqual(2, t.rows);
        try testing.expectEqual(9, t.int(1, t.column("Id")).?);
        try testing.expectEqualStrings("two", t.text(1, t.column("Name")));
        try testing.expectEqualStrings("abc", t.data(0, t.column("Data")));
        try testing.expectEqualStrings("", t.data(1, t.column("Data")));
        try testing.expectEqual(null, t.int(2, t.column("Id")));
        try testing.expectEqual(null, t.column("Other"));
        for (0..bytes.len) |n| try testing.expectError(error.Unreadable, parse(bytes[0..n]));
    }
};

test {
    _ = tests;
}
