//! A field's or static's value in the game, as text and typed over.

const std = @import("std");
const W = @import("wraith").Wraith;
const units = @import("plugins_shared").units;

/// The layout of one value, or several in a row.
pub const Slot = struct {
    holds: W.TypeHolds = .other,

    /// Bytes.
    size: u32 = 0,

    /// The name of its type, if it can be expanded.
    opens: []const u8 = "",
    pointer: bool = false,
    items: ?W.TypeItems = null,

    /// Which of its bits, if it isn't all of them.
    bit: u32 = 0,
    bits: u32 = 0,

    /// Its bytes, or each item's, are the other way round.
    big: bool = false,

    pub fn of(r: *const W.TypeRow) Slot {
        return .{ .holds = r.holds, .size = r.size, .opens = r.opens.slice(), .pointer = r.pointer, .items = r.items.get(), .bit = r.bit, .bits = r.bits, .big = r.bigEndian };
    }

    /// One of its items.
    pub fn item(s: Slot) Slot {
        var one = s;
        one.size = s.items.?.stride;
        one.items = null;
        return one;
    }

    /// The kind to use in the address list.
    pub fn kind(s: Slot) W.ValueKind {
        if (s.isText()) return if (s.items.?.stride == 2) .utf16 else .text;
        if (s.items != null) return .bytes;
        return switch (s.holds) {
            .number => switch (s.size) {
                4 => .f32,
                8 => .f64,
                else => .bytes,
            },
            .signed => switch (s.size) {
                1 => .i8,
                2 => .i16,
                4 => .i32,
                8 => .i64,
                else => .bytes,
            },
            .structure => .bytes,
            else => switch (s.size) {
                1 => .u8,
                2 => .u16,
                4 => .u32,
                8 => .u64,
                else => .bytes,
            },
        };
    }

    pub fn isText(s: Slot) bool {
        return s.items != null and s.holds == .character;
    }

    /// It's one number, or a name for one.
    pub fn isNumber(s: Slot) bool {
        if (s.items != null or s.pointer) return false;
        return switch (s.holds) {
            .flag, .signed, .unsigned, .number => true,
            else => false,
        };
    }

    /// It's one value, which can be typed, or text in the field itself.
    pub fn types(s: Slot) bool {
        if (s.isText()) return s.items.?.count.tag == .fixed and s.items.?.stride <= 2;
        if (s.items != null or s.pointer or s.size == 0 or s.size > 8) return false;
        return switch (s.holds) {
            .flag, .signed, .unsigned => true,
            .number => s.bits == 0 and (s.size == 4 or s.size == 8),
            else => false,
        };
    }
};

pub const Error = error{Unreadable};

/// Items, and where the first is.
pub const Run = struct { count: u64, first: usize };

/// Null if it points to nothing. Text ending in a zero isn't counted.
pub fn runOf(memory: W.Memory, s: Slot, at: usize) Error!?Run {
    const items = s.items.?;
    const start = if (items.pointed) try word(memory, at) else at;
    if (start == 0) return null;
    const count: u64 = switch (items.count.get() orelse return error.Unreadable) {
        .fixed => |n| n,
        .ended => 0,
        .behind => |offset| try small(memory, start +% offset),
        .beside => |offset| try word(memory, at +% offset),
    };
    return .{ .count = count, .first = start +% items.first };
}

pub fn word(memory: W.Memory, at: usize) Error!usize {
    return memory.readPointer(at) catch error.Unreadable;
}

fn small(memory: W.Memory, at: usize) Error!u32 {
    return memory.readU32(at) catch error.Unreadable;
}

/// The value at `at`, without a number's enum name.
pub fn say(memory: W.Memory, s: Slot, at: usize, a: std.mem.Allocator) Error![]const u8 {
    if (s.items != null) return if (s.isText()) text(memory, s, at, a) else many(memory, s, at, a);
    if (s.pointer) {
        const to = try word(memory, at);
        return if (to == 0) "null" else units.say(a, "0x{X}", .{to});
    }
    // Its contents are in the rows under it
    if (s.holds == .structure or s.size == 0 or s.size > 8) return "";
    return sayRaw(s, try raw(memory, s, at), a);
}

/// Its bits alone.
pub fn raw(memory: W.Memory, s: Slot, at: usize) Error!u64 {
    return bitsOf(try whole(memory, s, at), s);
}

/// All `s.size` bytes, 8 at most, as a number.
fn whole(memory: W.Memory, s: Slot, at: usize) Error!u64 {
    var bytes: [8]u8 = @splat(0);
    const its = bytes[0..@min(s.size, 8)];
    memory.read(at, its) catch return error.Unreadable;
    if (s.big) std.mem.reverse(u8, its);
    return std.mem.readInt(u64, &bytes, .little);
}

fn maskOf(s: Slot) u64 {
    const n = if (s.bits > 0) s.bits else s.size * 8;
    return if (n >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(n)) - 1;
}

fn bitsOf(all: u64, s: Slot) u64 {
    return (all >> @intCast(@min(s.bit, 63))) & maskOf(s);
}

/// `x`, as many bits as `s` has, with its sign.
pub fn signed(s: Slot, x: u64) i64 {
    const n = if (s.bits > 0) s.bits else s.size * 8;
    if (n == 0 or n >= 64) return @bitCast(x);
    const by: u6 = @intCast(64 - n);
    return @as(i64, @bitCast(x << by)) >> by;
}

fn sayRaw(s: Slot, x: u64, a: std.mem.Allocator) []const u8 {
    return switch (s.holds) {
        .flag => if (x != 0) "true" else "false",
        .signed => units.say(a, "{d}", .{signed(s, x)}),
        .unsigned => units.say(a, "{d}", .{x}),
        .number => switch (s.size) {
            2 => real(@as(f16, @bitCast(@as(u16, @truncate(x)))), a),
            4 => real(@as(f32, @bitCast(@as(u32, @truncate(x)))), a),
            else => real(@as(f64, @bitCast(x)), a),
        },
        .character => character(x, a),
        else => units.say(a, "0x{X}", .{x}),
    };
}

/// With an exponent where there'd be a long run of zeros.
fn real(x: anytype, a: std.mem.Allocator) []const u8 {
    const size = @abs(x);
    const plain = size == 0 or (size >= 1e-4 and size < 1e15) or !std.math.isFinite(x);
    return if (plain) units.say(a, "{d}", .{x}) else units.say(a, "{e}", .{x});
}

fn character(x: u64, a: std.mem.Allocator) []const u8 {
    const point = std.math.cast(u21, x) orelse return units.say(a, "0x{X}", .{x});
    if (point < 0x20 or !std.unicode.utf8ValidCodepoint(point)) return units.say(a, "0x{X}", .{x});
    return units.say(a, "'{u}'", .{point});
}

fn many(memory: W.Memory, s: Slot, at: usize, a: std.mem.Allocator) Error![]const u8 {
    const run = try runOf(memory, s, at) orelse return "null";
    if (s.items.?.count.tag == .ended) return units.say(a, "0x{X}", .{run.first});
    return units.say(a, "{s} item{s}", .{ units.count(a, run.count), if (run.count == 1) "" else "s" });
}

fn text(memory: W.Memory, s: Slot, at: usize, a: std.mem.Allocator) Error![]const u8 {
    const items = s.items.?;
    const run = try runOf(memory, s, at) orelse return "null";
    const wide = items.stride == 2;
    if (items.count.tag == .ended) {
        const most = std.math.maxInt(u32);
        const got = if (wide) memory.readText16(run.first, most) else memory.readText(run.first, most);
        const is = got catch return error.Unreadable;
        return quoted(if (wide) is else try decoded(memory, items, is), a);
    }
    if (run.count == 0) return quoted("", a);
    const size = std.math.cast(u32, run.count *| @min(items.stride, 2)) orelse std.math.maxInt(u32);
    const bytes = memory.readAvailable(run.first, size, .live);
    if (bytes.len == 0) return error.Unreadable;
    // One with room for more than it has
    const fixed = items.count.tag == .fixed;
    if (!wide) return quoted(try decoded(memory, items, if (fixed) std.mem.sliceTo(bytes, 0) else bytes), a);
    const units16 = a.alloc(u16, bytes.len / 2) catch return "";
    @memcpy(std.mem.sliceAsBytes(units16), bytes[0 .. units16.len * 2]);
    return quoted(std.unicode.wtf16LeToWtf8Alloc(a, if (fixed) std.mem.sliceTo(units16, 0) else units16) catch return "", a);
}

fn decoded(memory: W.Memory, items: W.TypeItems, bytes: []const u8) Error![]const u8 {
    return if (items.encoding == .utf8) bytes else memory.decode(bytes, items.encoding) catch error.Unreadable;
}

/// On one line.
fn quoted(of: []const u8, a: std.mem.Allocator) []const u8 {
    const out = a.alloc(u8, of.len + 2) catch return "";
    out[0] = '"';
    for (out[1..][0..of.len], of) |*to, b| to.* = if (b < 0x20) ' ' else b;
    out[out.len - 1] = '"';
    return out;
}

/// The current value with `typed` written over it, in `a`. `names` turns a member's name into its value.
pub fn typedOver(a: std.mem.Allocator, memory: W.Memory, s: Slot, at: usize, typed: []const u8, names: anytype) ![]u8 {
    if (s.isText()) return textOf(a, memory, s, typed);
    const x = try parse(s, std.mem.trim(u8, typed, " "), names);
    var all = try whole(memory, s, at);
    const by: u6 = @intCast(@min(s.bit, 63));
    all = (all & ~(maskOf(s) << by)) | ((x & maskOf(s)) << by);
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, all, .little);
    if (s.big) std.mem.reverse(u8, bytes[0..s.size]);
    return a.dupe(u8, bytes[0..s.size]);
}

/// All the room there is, with zeros after it.
fn textOf(a: std.mem.Allocator, memory: W.Memory, s: Slot, typed: []const u8) ![]u8 {
    const room = try a.alloc(u8, s.size);
    errdefer a.free(room);
    @memset(room, 0);
    if (s.items.?.stride == 2) {
        const wide = std.unicode.wtf8ToWtf16LeAlloc(a, typed) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.NotOne;
        defer a.free(wide);
        try put(room, std.mem.sliceAsBytes(wide));
    } else try put(room, if (s.items.?.encoding == .utf8) typed else memory.encode(typed, s.items.?.encoding) catch return error.NotOne);
    return room;
}

fn put(room: []u8, bytes: []const u8) error{TooBig}!void {
    if (bytes.len > room.len) return error.TooBig;
    @memcpy(room[0..bytes.len], bytes);
}

fn parse(s: Slot, typed: []const u8, names: anytype) error{ NotOne, TooBig }!u64 {
    switch (s.holds) {
        .flag => {
            if (std.ascii.eqlIgnoreCase(typed, "true")) return 1;
            if (std.ascii.eqlIgnoreCase(typed, "false")) return 0;
            const x = std.fmt.parseInt(u8, typed, 0) catch return error.NotOne;
            return if (x > 1) error.TooBig else x;
        },
        .number => {
            const x = std.fmt.parseFloat(f64, typed) catch return error.NotOne;
            return if (s.size == 4) @as(u32, @bitCast(@as(f32, @floatCast(x)))) else @bitCast(x);
        },
        else => {
            if (names.valueOf(typed)) |x| return @bitCast(x);
            const x = std.fmt.parseInt(i128, typed, 0) catch |err| return if (err == error.Overflow) error.TooBig else error.NotOne;
            const most = @as(i128, maskOf(s));
            // Either way it's written, as a flag's top bit is in a signed enum
            if (x > most or x < -@divFloor(most, 2) - 1 or (x < 0 and s.holds == .unsigned)) return error.TooBig;
            return @truncate(@as(u128, @bitCast(x)));
        },
    }
}

const tests = struct {
    const testing = std.testing;

    const NoNames = struct {
        fn valueOf(_: NoNames, name: []const u8) ?i64 {
            return if (std.mem.eql(u8, name, "right")) 5 else null;
        }
    };

    test "numbers as they're read, and typed back" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const Case = struct { Slot, u64, []const u8 };
        for ([_]Case{
            .{ .{ .holds = .signed, .size = 4 }, 0xFFFF_FFFE, "-2" },
            .{ .{ .holds = .unsigned, .size = 4 }, 0xFFFF_FFFE, "4294967294" },
            .{ .{ .holds = .signed, .size = 8 }, 1 << 63, "-9223372036854775808" },
            .{ .{ .holds = .unsigned, .size = 8 }, std.math.maxInt(u64), "18446744073709551615" },
            .{ .{ .holds = .number, .size = 4 }, 0x3FC0_0000, "1.5" },
            .{ .{ .holds = .number, .size = 8 }, 0x3FB9_9999_9999_999A, "0.1" },
            .{ .{ .holds = .number, .size = 4 }, 0x40, "9e-44" },
            .{ .{ .holds = .flag, .size = 1 }, 1, "true" },
            .{ .{ .holds = .signed, .size = 4, .bit = 3, .bits = 3 }, 7, "-1" },
        }) |case| {
            try testing.expectEqualStrings(case[2], sayRaw(case[0], case[1], a));
            try testing.expectEqual(case[1], try parse(case[0], case[2], NoNames{}) & maskOf(case[0]));
        }
        const byte: Slot = .{ .holds = .unsigned, .size = 1 };
        try testing.expectEqual(5, try parse(byte, "right", NoNames{}));
        try testing.expectEqual(255, try parse(byte, "0xFF", NoNames{}));
        for ([_][]const u8{ "256", "-1" }) |typed| try testing.expectError(error.TooBig, parse(byte, typed, NoNames{}));
        try testing.expectError(error.NotOne, parse(byte, "left over", NoNames{}));
        const swapped: Slot = .{ .holds = .number, .size = 4, .big = true };
        try testing.expectEqual(.f32, swapped.kind());
        try testing.expectEqual(0b101, bitsOf(0b1101_1010, .{ .size = 1, .bit = 1, .bits = 3 }));
        try testing.expectEqualStrings("'a'", sayRaw(.{ .holds = .character, .size = 2 }, 'a', a));
        try testing.expectEqualStrings("\"a b\"", quoted("a\nb", a));
    }
};

test {
    _ = tests;
}
