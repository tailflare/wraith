//! Shows bytes as numbers, and turns typed numbers into bytes.

const std = @import("std");

pub const Field = struct {
    as: enum { unsigned, signed, hex, float },
    size: u8,
};

/// Each row of the inspector's boxes, but the pointer's. The long ones have a row to themselves.
pub const rows = [_]struct { label: []const u8, fields: []const Field }{
    .{ .label = "u8 i8 hex", .fields = &integers(1) },
    .{ .label = "u16 i16 hex", .fields = &integers(2) },
    .{ .label = "u32 i32", .fields = integers(4)[0..2] },
    .{ .label = "u32 hex", .fields = integers(4)[2..] },
    .{ .label = "u64", .fields = integers(8)[0..1] },
    .{ .label = "i64", .fields = integers(8)[1..2] },
    .{ .label = "u64 hex", .fields = integers(8)[2..] },
    .{ .label = "f32", .fields = &.{.{ .as = .float, .size = 4 }} },
    .{ .label = "f64", .fields = &.{.{ .as = .float, .size = 8 }} },
};

fn integers(size: u8) [3]Field {
    return .{ .{ .as = .unsigned, .size = size }, .{ .as = .signed, .size = size }, .{ .as = .hex, .size = size } };
}

/// Empty if there aren't enough of them.
pub fn say(f: Field, bytes: []const u8, a: std.mem.Allocator) []const u8 {
    if (bytes.len < f.size) return "";
    const raw = std.mem.readVarInt(u64, bytes[0..f.size], .little);
    return switch (f.as) {
        .unsigned => std.fmt.allocPrint(a, "{d}", .{raw}),
        .signed => std.fmt.allocPrint(a, "{d}", .{signed(raw, f.size)}),
        .hex => std.fmt.allocPrint(a, "0x{X}", .{raw}),
        .float => if (f.size == 4) float(a, f32, @bitCast(@as(u32, @truncate(raw)))) else float(a, f64, @bitCast(raw)),
    } catch "";
}

/// Without its zeros where it's huge or tiny.
fn float(a: std.mem.Allocator, T: type, x: T) error{OutOfMemory}![]const u8 {
    const far = x != 0 and std.math.isFinite(x) and (@abs(x) >= 1e15 or @abs(x) < 1e-6);
    return if (far) std.fmt.allocPrint(a, "{e}", .{x}) else std.fmt.allocPrint(a, "{d}", .{x});
}

/// The low `size` bytes of `raw`, with their sign.
pub fn signed(raw: u64, size: u8) i64 {
    const up: u6 = @intCast(64 - 8 * @as(u7, @intCast(size)));
    return @as(i64, @bitCast(raw << up)) >> up;
}

/// Parses `text` as `f` into the first `f.size` bytes. Integers can be either sign, so signed takes 0xFF and unsigned takes -1.
pub fn read(f: Field, text: []const u8) error{NotOne}![8]u8 {
    const raw: u64 = switch (f.as) {
        .float => if (f.size == 4)
            @as(u32, @bitCast(std.fmt.parseFloat(f32, text) catch return error.NotOne))
        else
            @bitCast(std.fmt.parseFloat(f64, text) catch return error.NotOne),
        else => raw: {
            const bare = f.as == .hex and !std.ascii.startsWithIgnoreCase(text, "0x") and !std.mem.startsWith(u8, text, "-");
            const x = (if (bare) std.fmt.parseInt(i128, std.mem.trimEnd(u8, text, "hH"), 16) else std.fmt.parseInt(i128, text, 0)) catch return error.NotOne;
            const bits: u7 = @intCast(8 * @as(u8, f.size));
            if (x < -(@as(i128, 1) << (bits - 1)) or x >= @as(i128, 1) << bits) return error.NotOne;
            break :raw @truncate(@as(u128, @bitCast(x)));
        },
    };
    var out: [8]u8 = undefined;
    std.mem.writeInt(u64, &out, raw, .little);
    return out;
}

const tests = struct {
    const testing = std.testing;

    test "as each number" {
        const bytes = [_]u8{ 0xFE, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 };
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        for ([_][]const []const u8{ &.{ "254", "-2", "0xFE" }, &.{ "65534", "-2", "0xFFFE" }, &.{ "4294967294", "-2" }, &.{"0xFFFFFFFE"}, &.{"4294967294"}, &.{"4294967294"}, &.{"0xFFFFFFFE"} }, rows[0..7]) |wanted, row| {
            for (wanted, row.fields) |one, f| try testing.expectEqualStrings(one, say(f, &bytes, a));
        }
        try testing.expectEqualStrings("87.5", say(.{ .as = .float, .size = 4 }, &.{ 0, 0, 0xAF, 0x42 }, a));
        try testing.expectEqualStrings("", say(.{ .as = .float, .size = 8 }, bytes[0..4], a));
    }

    test "typed, in range or as their bits" {
        const expect = struct {
            fn expect(f: Field, text: []const u8, wanted: []const u8) !void {
                const got = try read(f, text);
                try testing.expectEqualSlices(u8, wanted, got[0..f.size]);
            }
        }.expect;
        try expect(.{ .as = .unsigned, .size = 4 }, "0x10", &.{ 16, 0, 0, 0 });
        try expect(.{ .as = .unsigned, .size = 1 }, "-1", &.{0xFF});
        try expect(.{ .as = .signed, .size = 2 }, "-2", &.{ 0xFE, 0xFF });
        try expect(.{ .as = .signed, .size = 1 }, "255", &.{0xFF});
        try expect(.{ .as = .hex, .size = 2 }, "1Ah", &.{ 0x1A, 0 });
        try expect(.{ .as = .hex, .size = 8 }, "FFFFFFFFFFFFFFFF", &@as([8]u8, @splat(0xFF)));
        try expect(.{ .as = .float, .size = 4 }, "87.5", &.{ 0, 0, 0xAF, 0x42 });
        for ([_][]const u8{ "256", "-129", "fast", "" }) |text| try testing.expectError(error.NotOne, read(.{ .as = .unsigned, .size = 1 }, text));
    }
};

test {
    _ = tests;
}
