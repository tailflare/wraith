//! Value types for searches, parsing and printing them, and comparing many at once with vectors.

const std = @import("std");
const pattern = @import("pattern.zig");
const W = @import("wraith").Wraith;

pub const Kind = W.ValueKind;
pub const Compare = W.SearchCompare;

/// Whether it's a valid value, as the functions here need one.
pub fn known(x: anytype) bool {
    return std.enums.tagName(@TypeOf(x), x) != null;
}

/// A number's size. Text and bytes depend on what's searched for.
pub fn sizeOf(kind: Kind) ?usize {
    return switch (kind) {
        .i8, .u8 => 1,
        .i16, .u16 => 2,
        .i32, .u32, .f32 => 4,
        .i64, .u64, .f64 => 8,
        else => null,
    };
}

fn isFloat(kind: Kind) bool {
    return kind == .f32 or kind == .f64;
}

/// Its alignment in memory.
pub fn alignmentOf(kind: Kind) usize {
    return sizeOf(kind) orelse if (kind == .utf16) 2 else 1;
}

fn Type(comptime kind: Kind) type {
    return switch (kind) {
        .i8 => i8,
        .u8 => u8,
        .i16 => i16,
        .u16 => u16,
        .i32 => i32,
        .u32 => u32,
        .i64 => i64,
        .u64 => u64,
        .f32 => f32,
        .f64 => f64,
        else => unreachable,
    };
}

/// How many values it takes.
pub fn given(c: Compare) u2 {
    return switch (c) {
        .equal, .notEqual, .bigger, .smaller, .increasedBy, .decreasedBy => 1,
        .between => 2,
        else => 0,
    };
}

/// Whether it compares with the value from the last pass.
pub fn needsBefore(c: Compare) bool {
    return switch (c) {
        .changed, .unchanged, .increased, .decreased, .increasedBy, .decreasedBy => true,
        else => false,
    };
}

pub fn suits(c: Compare, kind: Kind) bool {
    return sizeOf(kind) != null or switch (c) {
        .equal, .notEqual, .changed, .unchanged => true,
        else => false,
    };
}

pub const Error = error{ InvalidValue, Overflow, TooLong, Empty };

/// A number parsed from text. Floats match by the decimals given, so `1.5` matches what shows as `1.5`.
pub const Operand = struct {
    int: i128 = 0,
    value: f64 = 0,
    lo: f64 = 0,
    hi: f64 = 0,
};

pub fn parseOperand(kind: Kind, text: []const u8) Error!Operand {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len == 0) return error.Empty;
    if (isFloat(kind)) {
        const v = std.fmt.parseFloat(f64, t) catch return error.InvalidValue;
        // Half of the last decimal typed, either way
        const has_exponent = std.mem.indexOfAny(u8, t, "eE") != null;
        const dot = std.mem.indexOfScalar(u8, t, '.');
        const decimals: f64 = if (dot) |d| @floatFromInt(t.len - d - 1) else 0;
        const half = if (has_exponent) @abs(v) * 1e-6 else 0.5 * std.math.pow(f64, 10, -decimals);
        return .{ .value = v, .lo = v - half, .hi = v + half };
    }
    const n = std.fmt.parseInt(i128, t, 0) catch |err| return switch (err) {
        error.Overflow => error.Overflow,
        error.InvalidCharacter => error.InvalidValue,
    };
    const bits: u7 = @intCast(sizeOf(kind).? * 8);
    // As the type or as its bits, so -1 is a u32's 0xFFFFFFFF
    if (n < -(@as(i128, 1) << (bits - 1)) or n > (@as(i128, 1) << bits) - 1) return error.Overflow;
    return .{ .int = n, .value = @floatFromInt(n) };
}

/// The most bytes `text` can be found as, for sizing buffers before it's parsed.
pub fn sizeBound(kind: Kind, text: []const u8) usize {
    return sizeOf(kind) orelse @max(1, text.len * 2);
}

/// Parses text or a pattern into bytes, `null` for a wildcard, allocated with `a`.
pub fn parsePattern(a: std.mem.Allocator, kind: Kind, text: []const u8) (Error || std.mem.Allocator.Error)![]?u8 {
    switch (kind) {
        .text => {
            if (text.len == 0) return error.Empty;
            const buf = try a.alloc(?u8, text.len);
            for (text, buf) |b, *o| o.* = b;
            return buf;
        },
        .utf16 => {
            const wide = try a.alloc(u16, text.len);
            defer a.free(wide);
            const n = std.unicode.wtf8ToWtf16Le(wide, text) catch return error.InvalidValue;
            if (n == 0) return error.Empty;
            const buf = try a.alloc(?u8, n * 2);
            for (wide[0..n], 0..) |w, i| {
                buf[i * 2] = @truncate(w);
                buf[i * 2 + 1] = @truncate(w >> 8);
            }
            return buf;
        },
        .bytes => {
            const buf = try a.alloc(?u8, text.len);
            errdefer a.free(buf);
            const got = pattern.parseInto(text, buf) catch return error.InvalidValue;
            if (got.len == 0) return error.Empty;
            return a.realloc(buf, got.len);
        },
        else => unreachable,
    }
}

/// `bytes` with a big endian number's turned round, in `room`.
pub fn turned(kind: Kind, big: bool, bytes: []const u8, room: *[8]u8) []const u8 {
    const size = sizeOf(kind) orelse return bytes;
    if (!big or bytes.len < size) return bytes;
    @memcpy(room[0..size], bytes[0..size]);
    std.mem.reverse(u8, room[0..size]);
    return room[0..size];
}

/// `bytes` as `kind` shows them.
pub fn format(kind: Kind, bytes: []const u8, buf: []u8) []const u8 {
    switch (kind) {
        inline .i8, .u8, .i16, .u16, .i32, .u32, .i64, .u64 => |k| {
            const T = Type(k);
            if (bytes.len < @sizeOf(T)) return "?";
            return std.fmt.bufPrint(buf, "{d}", .{std.mem.readInt(T, bytes[0..@sizeOf(T)], .little)}) catch "?";
        },
        inline .f32, .f64 => |k| {
            const T = Type(k);
            if (bytes.len < @sizeOf(T)) return "?";
            const Bits = @Int(.unsigned, @bitSizeOf(T));
            const v: T = @bitCast(std.mem.readInt(Bits, bytes[0..@sizeOf(T)], .little));
            // All its digits are no use to anyone past these
            const size = @abs(v);
            if (size != 0 and (size < 1e-5 or size >= 1e15)) return std.fmt.bufPrint(buf, "{e}", .{v}) catch "?";
            return std.fmt.bufPrint(buf, "{d}", .{v}) catch "?";
        },
        .text => {
            var n: usize = 0;
            for (bytes) |b| {
                if (n == buf.len) break;
                buf[n] = if (b >= 0x20 and b < 0x7F) b else '.';
                n += 1;
            }
            return buf[0..n];
        },
        .utf16 => {
            var n: usize = 0;
            var i: usize = 0;
            while (i + 1 < bytes.len and n < buf.len) : (i += 2) {
                const c = std.mem.readInt(u16, bytes[i..][0..2], .little);
                buf[n] = if (c >= 0x20 and c < 0x7F) @intCast(c) else '.';
                n += 1;
            }
            return buf[0..n];
        },
        .bytes => {
            var n: usize = 0;
            for (bytes, 0..) |b, i| {
                const s = std.fmt.bufPrint(buf[n..], "{s}{X:0>2}", .{ if (i == 0) "" else " ", b }) catch break;
                n += s.len;
            }
            return buf[0..n];
        },
        _ => return "?",
    }
}

/// One compare, its operands parsed.
pub const Test = struct {
    kind: Kind,
    compare: Compare,
    a: Operand = .{},
    b: Operand = .{},

    /// For text and bytes.
    pattern: []const ?u8 = &.{},

    ignore_case: bool = false,

    /// Numbers are stored big endian.
    big: bool = false,

    /// How many bytes a value takes.
    pub fn size(t: Test) usize {
        return sizeOf(t.kind) orelse t.pattern.len;
    }
};

/// Clears the bits of values in `now` that don't match `t`. Value `i` is bit `i % 64` of `bits[i / 64]`. Returns how many are left.
pub fn narrow(t: Test, now: []const u8, before: []const u8, stride: usize, bits: []u64) usize {
    return switch (t.kind) {
        inline .i8, .u8, .i16, .u16, .i32, .u32, .i64, .u64, .f32, .f64 => |k| switch (t.compare) {
            inline .equal, .notEqual, .bigger, .smaller, .between, .unknown, .changed, .unchanged, .increased, .decreased, .increasedBy, .decreasedBy => |c| if (t.big and Type(k) != i8 and Type(k) != u8) narrowAs(Type(k), c, true, t, now, before, stride, bits) else narrowAs(Type(k), c, false, t, now, before, stride, bits),
            _ => unreachable,
        },
        .text, .utf16, .bytes => narrowPattern(t, now, before, stride, bits),
        _ => unreachable,
    };
}

/// Values `now` holds at `stride`, a whole one each.
pub fn slots(now_len: usize, size: usize, stride: usize) usize {
    return if (now_len < size) 0 else (now_len - size) / stride + 1;
}

/// The words `bits` needs for `n` values.
pub fn words(n: usize) usize {
    return (n + 63) / 64;
}

fn lanes(comptime T: type) comptime_int {
    // A power of two up to 64, so a word's 64 values are whole vectors
    const suggested = std.simd.suggestVectorLength(T) orelse 4;
    return @min(64, std.math.floorPowerOfTwo(usize, suggested));
}

/// Values as they are in memory, turned round if they're `big`.
fn load(comptime T: type, comptime L: usize, comptime big: bool, bytes: *const [L * @sizeOf(T)]u8) @Vector(L, T) {
    const raw: @Vector(L, @Int(.unsigned, @bitSizeOf(T))) = @bitCast(bytes.*);
    return @bitCast(if (big) @byteSwap(raw) else raw);
}

fn narrowAs(comptime T: type, comptime c: Compare, comptime big: bool, t: Test, now: []const u8, before: []const u8, stride: usize, bits: []u64) usize {
    const size = @sizeOf(T);
    const n = slots(now.len, size, stride);
    const ops = Ops(T).of(t);
    var found: usize = 0;
    for (0..words(n)) |w| {
        if (bits[w] == 0) continue;
        var mask: u64 = 0;
        const from = w * 64;
        if (stride == size and from + 64 <= n) {
            // A word of packed values, a vector at a time
            const L = lanes(T);
            inline for (0..64 / L) |g| {
                const at = (from + g * L) * size;
                const a = load(T, L, big, now[at..][0 .. L * size]);
                const b = if (needsBefore(c)) load(T, L, big, before[at..][0 .. L * size]) else a;
                const holds = Ops(T).holds(L, c, a, b, ops);
                const Mask = @Int(.unsigned, L);
                mask |= @as(u64, @as(Mask, @bitCast(holds))) << (g * L);
            }
        } else {
            for (from..@min(from + 64, n)) |i| {
                const at = i * stride;
                const a = load(T, 1, big, now[at..][0..size]);
                const b = if (needsBefore(c)) load(T, 1, big, before[at..][0..size]) else a;
                if (Ops(T).holds(1, c, a, b, ops)[0]) mask |= @as(u64, 1) << @intCast(i - from);
            }
        }
        bits[w] &= mask;
        found += @popCount(bits[w]);
    }
    return found;
}

/// Like `pattern.matches`, with letters matched in either case.
fn matchAt(p: []const ?u8, bytes: []const u8, ignore_case: bool) bool {
    if (!ignore_case) return pattern.matches(bytes[0..p.len], p);
    for (p, bytes[0..p.len]) |want, got| if (want) |w| {
        if (std.ascii.toLower(w) != std.ascii.toLower(got)) return false;
    };
    return true;
}

/// Where `t.pattern` is next at or after `pos`: the sig scan's `pattern.find`, unless case is ignored.
fn findFrom(t: Test, now: []const u8, pos: usize) ?usize {
    if (!t.ignore_case) return pattern.find(now, t.pattern, pos);
    const a = for (t.pattern, 0..) |b, i| {
        if (b != null) break i;
    } else return if (pos + t.pattern.len <= now.len) pos else null;
    const b = t.pattern[a].?;
    const either = [2]u8{ std.ascii.toLower(b), std.ascii.toUpper(b) };
    var at = pos;
    while (at + t.pattern.len <= now.len) {
        const hit = std.mem.indexOfAnyPos(u8, now, at + a, &either) orelse return null;
        const candidate = hit - a;
        if (candidate + t.pattern.len > now.len) return null;
        if (matchAt(t.pattern, now[candidate..], true)) return candidate;
        at = candidate + 1;
    }
    return null;
}

fn narrowPattern(t: Test, now: []const u8, before: []const u8, stride: usize, bits: []u64) usize {
    const size = t.pattern.len;
    const n = slots(now.len, size, stride);
    if (t.compare == .equal) return findPattern(t, now, stride, n, bits);
    var found: usize = 0;
    for (0..words(n)) |w| {
        var left = bits[w];
        var mask: u64 = 0;
        while (left != 0) : (left &= left - 1) {
            const bit: u6 = @intCast(@ctz(left));
            const at = (w * 64 + bit) * stride;
            if (w * 64 + bit >= n) break;
            const value = now[at..][0..size];
            const holds = switch (t.compare) {
                .equal => matchAt(t.pattern, value, t.ignore_case),
                .notEqual => !matchAt(t.pattern, value, t.ignore_case),
                .changed => !std.mem.eql(u8, value, before[at..][0..size]),
                .unchanged => std.mem.eql(u8, value, before[at..][0..size]),
                else => true,
            };
            if (holds) mask |= @as(u64, 1) << bit;
        }
        bits[w] &= mask;
        found += @popCount(bits[w]);
    }
    return found;
}

/// Jumps between hits rather than testing every value.
fn findPattern(t: Test, now: []const u8, stride: usize, n: usize, bits: []u64) usize {
    var hits: u64 = 0;
    var word: usize = 0;
    var found: usize = 0;
    var pos: usize = 0;
    while (findFrom(t, now, pos)) |hit| {
        pos = hit + 1;
        if (hit % stride != 0) continue;
        const i = hit / stride;
        if (i >= n) break;
        // Words before this one are done
        while (word < i / 64) : (word += 1) {
            bits[word] &= hits;
            found += @popCount(bits[word]);
            hits = 0;
        }
        hits |= @as(u64, 1) << @intCast(i % 64);
    }
    while (word < words(n)) : (word += 1) {
        bits[word] &= hits;
        found += @popCount(bits[word]);
        hits = 0;
    }
    return found;
}

/// A compare's operands as `T`, and the compare itself on vectors of them.
fn Ops(comptime T: type) type {
    const float = @typeInfo(T) == .float;
    const Bits = @Int(.unsigned, @bitSizeOf(T));
    return struct {
        a: T,
        a_lo: T,
        a_hi: T,
        b: T,
        b_hi: T,

        fn of(t: Test) @This() {
            if (float) return .{ .a = @floatCast(t.a.value), .a_lo = @floatCast(t.a.lo), .a_hi = @floatCast(t.a.hi), .b = @floatCast(t.b.lo), .b_hi = @floatCast(t.b.hi) };
            // An integer's bits, so -1 and 0xFF are the same u8
            const a: T = @bitCast(@as(Bits, @truncate(@as(u128, @bitCast(t.a.int)))));
            const b: T = @bitCast(@as(Bits, @truncate(@as(u128, @bitCast(t.b.int)))));
            return .{ .a = a, .a_lo = a, .a_hi = a, .b = b, .b_hi = b };
        }

        fn both(comptime L: usize, x: @Vector(L, bool), y: @Vector(L, bool)) @Vector(L, bool) {
            return @select(bool, x, y, @as(@Vector(L, bool), @splat(false)));
        }

        /// Whether `x` matches the typed value as displayed. If it has fewer digits than that, it must be equal.
        fn same(comptime L: usize, x: @Vector(L, T), o: @This()) @Vector(L, bool) {
            const V = @Vector(L, T);
            const exact = x == @as(V, @splat(o.a));
            if (!float) return exact;
            return @select(bool, exact, exact, both(L, x >= @as(V, @splat(o.a_lo)), x < @as(V, @splat(o.a_hi))));
        }

        fn holds(comptime L: usize, comptime c: Compare, now: @Vector(L, T), before: @Vector(L, T), o: @This()) @Vector(L, bool) {
            const V = @Vector(L, T);
            const lo: V = @splat(o.a_lo);
            const hi: V = @splat(o.a_hi);
            return switch (c) {
                .unknown => @splat(true),
                .equal => same(L, now, o),
                .notEqual => !same(L, now, o),
                .bigger => now > hi,
                .smaller => now < lo,
                .between => both(L, now >= @min(lo, @as(V, @splat(o.b))), now <= @max(hi, @as(V, @splat(o.b_hi)))),
                // By bits, so a NaN that stays is unchanged
                .changed => @as(@Vector(L, Bits), @bitCast(now)) != @as(@Vector(L, Bits), @bitCast(before)),
                .unchanged => @as(@Vector(L, Bits), @bitCast(now)) == @as(@Vector(L, Bits), @bitCast(before)),
                .increased => now > before,
                .decreased => now < before,
                .increasedBy => same(L, if (float) now - before else now -% before, o),
                .decreasedBy => same(L, if (float) before - now else before -% now, o),
                _ => unreachable,
            };
        }
    };
}

const tests = struct {
    const testing = std.testing;

    test "integers parse as the type or its bits, floats to the decimals typed" {
        try testing.expectEqual(-1, (try parseOperand(.u32, "-1")).int);
        try testing.expectEqual(0xFF, (try parseOperand(.u8, "0xff")).int);
        try testing.expectError(error.Overflow, parseOperand(.u8, "256"));
        const f = try parseOperand(.f32, "1.5");
        try testing.expect(f.lo <= 1.46 and f.hi >= 1.54 and f.hi < 1.56);
        try testing.expectError(error.Empty, parseOperand(.i32, " "));
    }

    test "values are compared a vector at a time, or one" {
        // 70 u32s: a whole word as vectors, then a tail
        var now: [70]u32 = undefined;
        var before: [70]u32 = undefined;
        for (&now, &before, 0..) |*n, *b, i| {
            n.* = @intCast(i);
            b.* = @intCast(if (i % 2 == 0) i else i + 1);
        }
        const now_bytes = std.mem.sliceAsBytes(&now);
        const before_bytes = std.mem.sliceAsBytes(&before);
        var bits: [2]u64 = .{ ~@as(u64, 0), ~@as(u64, 0) };
        try testing.expectEqual(1, narrow(.{ .kind = .u32, .compare = .equal, .a = try parseOperand(.u32, "66") }, now_bytes, before_bytes, 4, &bits));
        try testing.expectEqual(@as(u64, 1) << 2, bits[1]);

        bits = .{ ~@as(u64, 0), ~@as(u64, 0) };
        // Odd ones went down by one
        try testing.expectEqual(35, narrow(.{ .kind = .u32, .compare = .decreased }, now_bytes, before_bytes, 4, &bits));
        try testing.expectEqual(35, narrow(.{ .kind = .u32, .compare = .decreasedBy, .a = try parseOperand(.u32, "1") }, now_bytes, before_bytes, 4, &bits));
        try testing.expectEqual(0, narrow(.{ .kind = .u32, .compare = .unchanged }, now_bytes, before_bytes, 4, &bits));
    }

    test "floats match what they show as, and unaligned values are found too" {
        const now = [_]f32{ 1.0, 1.49, 1.5, 1.54, 1.56, 2.0 };
        var bits: [1]u64 = .{~@as(u64, 0)};
        try testing.expectEqual(3, narrow(.{ .kind = .f32, .compare = .equal, .a = try parseOperand(.f32, "1.5") }, std.mem.sliceAsBytes(&now), &.{}, 4, &bits));
        try testing.expectEqual(0b1110, bits[0]);

        // Past where an f32 has every whole number
        const big = [_]f32{ 100_000_000, 100_000_008 };
        bits = .{~@as(u64, 0)};
        try testing.expectEqual(1, narrow(.{ .kind = .f32, .compare = .equal, .a = try parseOperand(.f32, "100000000") }, std.mem.sliceAsBytes(&big), &.{}, 4, &bits));

        // A u16 at every byte
        const raw = [_]u8{ 0x34, 0x12, 0x34, 0x12 };
        var at_bytes: [1]u64 = .{~@as(u64, 0)};
        try testing.expectEqual(2, narrow(.{ .kind = .u16, .compare = .equal, .a = try parseOperand(.u16, "0x1234") }, &raw, &.{}, 1, &at_bytes));
        try testing.expectEqual(0b101, at_bytes[0]);
    }

    test "big endian values are compared as numbers, a vector at a time or one" {
        inline for (.{ .u16, .i32, .f32, .i64, .f64 }) |kind| {
            const T = Type(kind);
            const Bits = @Int(.unsigned, @bitSizeOf(T));
            // A whole word as vectors, then a tail
            var now: [70]Bits = undefined;
            var before: [70]Bits = undefined;
            for (&now, &before, 0..) |*n, *b, i| {
                const x: T = if (@typeInfo(T) == .float) @floatFromInt(i + 250) else @intCast(i + 250);
                n.* = @byteSwap(@as(Bits, @bitCast(x)));
                b.* = @byteSwap(@as(Bits, @bitCast(if (i % 2 == 0) x else x + 10)));
            }
            const now_bytes = std.mem.sliceAsBytes(&now);
            const before_bytes = std.mem.sliceAsBytes(&before);
            const all: [2]u64 = @splat(~@as(u64, 0));
            for ([_]struct { Compare, []const u8, []const u8, usize }{
                .{ .equal, "256", "", 1 },
                .{ .bigger, "255", "", 64 },
                .{ .between, "255", "258", 4 },
                .{ .decreased, "", "", 35 },
                .{ .increased, "", "", 0 },
                .{ .decreasedBy, "10", "", 35 },
                .{ .unchanged, "", "", 35 },
            }) |x| {
                var t: Test = .{ .kind = kind, .compare = x[0], .big = true };
                if (given(x[0]) >= 1) t.a = try parseOperand(kind, x[1]);
                if (given(x[0]) == 2) t.b = try parseOperand(kind, x[2]);
                var bits = all;
                try testing.expectEqual(x[3], narrow(t, now_bytes, before_bytes, @sizeOf(T), &bits));
            }
        }
        var room: [8]u8 = undefined;
        try testing.expectEqualSlices(u8, &.{ 2, 1 }, turned(.u16, true, &.{ 1, 2, 3 }, &room));
        for ([_]Kind{ .u8, .bytes, .u32 }) |kind| try testing.expectEqualSlices(u8, &.{1}, turned(kind, true, &.{1}, &room));
    }

    test "text is found with case ignored, and a pattern's wildcards match anything" {
        const pat = try parsePattern(testing.allocator, .text, "hello");
        defer testing.allocator.free(pat);
        const hay = "xHeLLo hello help";
        var bits: [1]u64 = .{~@as(u64, 0)};
        const t: Test = .{ .kind = .text, .compare = .equal, .pattern = pat, .ignore_case = true };
        try testing.expectEqual(2, narrow(t, hay, &.{}, 1, &bits));
        try testing.expectEqual((@as(u64, 1) << 1) | (@as(u64, 1) << 7), bits[0]);

        const pat2 = try parsePattern(testing.allocator, .bytes, "?? 65 6C");
        defer testing.allocator.free(pat2);
        var bits2: [1]u64 = .{~@as(u64, 0)};
        const wild: Test = .{ .kind = .bytes, .compare = .equal, .pattern = pat2 };
        try testing.expectEqual(2, narrow(wild, hay, &.{}, 1, &bits2));
    }

    test "values show as their kind" {
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings("-2", format(.i16, &.{ 0xFE, 0xFF }, &buf));
        try testing.expectEqualStrings("0.1", format(.f32, std.mem.asBytes(&@as(f32, 0.1)), &buf));
        try testing.expectEqualStrings("1e300", format(.f64, std.mem.asBytes(&@as(f64, 1e300)), &buf));
        try testing.expectEqualStrings("hi.", format(.text, "hi\x01", &buf));
        try testing.expectEqualStrings("48 8B", format(.bytes, &.{ 0x48, 0x8B }, &buf));
        const pat = try parsePattern(testing.allocator, .utf16, "ab");
        defer testing.allocator.free(pat);
        try testing.expectEqual(4, pat.len);
        // Longer than any fixed buffer
        const long = try testing.allocator.alloc(u8, 5000);
        defer testing.allocator.free(long);
        @memset(long, 'x');
        const big = try parsePattern(testing.allocator, .text, long);
        defer testing.allocator.free(big);
        try testing.expectEqual(5000, big.len);
    }
};

test {
    _ = tests;
}
