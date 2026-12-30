//! Shows an SSE register as the numbers it most likely holds, and parses typed ones.

const std = @import("std");
const W = @import("wraith").Wraith;

/// How one is shown, and parsed.
pub const Form = enum {
    /// Only its first lane. The rest are leftovers.
    f32,

    f64,

    /// All its lanes.
    f32s,

    f64s,
    hex,
};

pub fn formOf(x: *const W.Xmm) Form {
    const bits = x.u32x4;
    const halves = x.u64x2;
    if (halves[0] == 0 and halves[1] == 0) return .f32;
    if (bits[0] == 0 and halves[1] == 0 and seems(x.f64x2[0])) return .f64;
    const all = for (x.f32x4) |lane| {
        if (!seems(lane)) break false;
    } else true;
    if (all and (bits[1] | bits[2] | bits[3]) != 0) return .f32s;
    if (bits[0] != 0 and seems(x.f32x4[0])) return .f32;
    if (halves[0] != 0 and seems(x.f64x2[0])) return if (halves[1] != 0 and seems(x.f64x2[1])) .f64s else .f64;
    return .hex;
}

/// 0, or one a game would have.
fn seems(x: anytype) bool {
    return x == 0 or (std.math.isFinite(x) and @abs(x) >= 1e-6 and @abs(x) < 1e9);
}

pub fn say(a: std.mem.Allocator, x: *const W.Xmm, form: Form) []const u8 {
    const f = x.f32x4;
    return switch (form) {
        .f32 => std.fmt.allocPrint(a, "{d}", .{f[0]}),
        .f32s => std.fmt.allocPrint(a, "{d}, {d}, {d}, {d}", .{ f[0], f[1], f[2], f[3] }),
        .f64 => std.fmt.allocPrint(a, "{d}", .{x.f64x2[0]}),
        .f64s => std.fmt.allocPrint(a, "{d}, {d}", .{ x.f64x2[0], x.f64x2[1] }),
        .hex => std.fmt.allocPrint(a, "0x{X}", .{@as(u128, @bitCast(x.u64x2))}),
    } catch "";
}

/// Parses lanes in `form`: one number sets the first lane, two are f64s, four are f32s, and hex is the whole register.
pub fn read(text: []const u8, form: Form, x: *W.Xmm) error{NotOne}!void {
    const word = std.mem.trim(u8, text, " ");
    if (std.ascii.startsWithIgnoreCase(word, "0x")) {
        const all = std.fmt.parseInt(u128, word[2..], 16) catch return error.NotOne;
        x.u64x2 = @bitCast(all);
        return;
    }
    var lanes: [4]f64 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, word, ',');
    while (it.next()) |one| : (n += 1) {
        if (n == lanes.len) return error.NotOne;
        lanes[n] = std.fmt.parseFloat(f64, std.mem.trim(u8, one, " ")) catch return error.NotOne;
    }
    switch (n) {
        1 => switch (form) {
            .f64, .f64s => x.f64x2[0] = lanes[0],
            else => x.f32x4[0] = @floatCast(lanes[0]),
        },
        2 => x.f64x2 = lanes[0..2].*,
        4 => for (&x.f32x4, lanes) |*to, lane| {
            to.* = @floatCast(lane);
        },
        else => return error.NotOne,
    }
}

const tests = struct {
    test "shown as what it most likely is, and typed back the same" {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        for ([_]W.Xmm{
            .{ .u64x2 = .{ 0, 0 } },
            .{ .f32x4 = .{ 87.91, 0, 0, 0 } },
            .{ .f32x4 = .{ 1, 2.5, -3, 1 } },
            .{ .f64x2 = .{ 1.5, 0 } },
            .{ .f64x2 = .{ 0.1, 0.2 } },
            .{ .u64x2 = .{ 0xFFFFFFFFFFFFFFFF, 0x10 } },
        }, [_][]const u8{ "0", "87.91", "1, 2.5, -3, 1", "1.5", "0.1, 0.2", "0x10FFFFFFFFFFFFFFFF" }) |x, said| {
            const form = formOf(&x);
            try testing.expectEqualStrings(said, say(a, &x, form));
            var back = x;
            try read(said, form, &back);
            try testing.expectEqual(x.u64x2, back.u64x2);
        }
        // The other lanes don't change
        var x: W.Xmm = .{ .u32x4 = .{ 0x3F800000, 0xFFFFFFFF, 7, 0 } };
        try testing.expectEqual(.f32, formOf(&x));
        try read("2", .f32, &x);
        try testing.expectEqual([4]u32{ 0x40000000, 0xFFFFFFFF, 7, 0 }, x.u32x4);
        for ([_][]const u8{ "", "a", "1, 2, 3", "1, 2, 3, 4, 5", "0xZ" }) |text| try testing.expectError(error.NotOne, read(text, .f32, &x));
    }
};

test {
    _ = tests;
}
