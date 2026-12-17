//! Blocks of one colour, for tiles that are only that.

const std = @import("std");

/// The bytes in a block, in every format here.
pub const size = 16;

/// Exact alpha, with the color rounded to 5, 6 and 5 bits.
pub fn bc3(value: [4]u8) [size]u8 {
    var out: [size]u8 = @splat(0);
    @memset(out[0..2], value[3]);
    const near = struct {
        fn near(v: u8, most: u32) u16 {
            return @intCast((v * most + 127) / 255);
        }
    }.near;
    const colour = (near(value[0], 31) << 11) | (near(value[1], 63) << 5) | near(value[2], 31);
    for ([_]usize{ 8, 10 }) |at| std.mem.writeInt(u16, out[at..][0..2], colour, .little);
    return out;
}

/// Two exact channels.
pub fn bc5(value: [2]u8) [size]u8 {
    var out: [size]u8 = @splat(0);
    for (value, 0..) |v, i| @memset(out[i * 8 ..][0..2], v);
    return out;
}

/// Mode 5, with every index 1: 7 bits a channel at each end, where some place between is any of 256.
pub fn bc7(value: [4]u8) [size]u8 {
    var bits: u128 = 1 << 5;
    var at: u7 = 8;
    for (value[0..3]) |v| for (endsOf(v)) |e| {
        bits |= @as(u128, e) << at;
        at += 7;
    };
    // Alpha's ends have all 8, so both are it
    for (0..2) |_| {
        bits |= @as(u128, value[3]) << at;
        at += 8;
    }
    // The first has fewer bits, as it's always in the lower half
    bits |= @as(u128, (0x55555555 >> 1) | 1) << at;
    return @bitCast(std.mem.nativeToLittle(u128, bits));
}

/// The endpoints whose index 1 is `v`, or closest to it.
fn endsOf(v: u8) [2]u7 {
    var best: [2]u7 = @splat(@intCast(v >> 1));
    var off: u32 = 256;
    const near: u32 = v >> 1;
    for (near -| 2..@min(near + 3, 128)) |low| for (near -| 4..@min(near + 5, 128)) |high| {
        const is = between(@intCast(low), @intCast(high));
        const by = @max(is, v) - @min(is, v);
        if (by < off) {
            off = by;
            best = .{ @intCast(low), @intCast(high) };
        }
    };
    return best;
}

/// Index 1 of 4 between two ends.
fn between(low: u7, high: u7) u32 {
    const wide = struct {
        fn of(e: u7) u32 {
            return (@as(u32, e) << 1) | (e >> 6);
        }
    }.of;
    return (43 * wide(low) + 21 * wide(high) + 32) >> 6;
}

test bc3 {
    try std.testing.expectEqual([size]u8{ 9, 9, 0, 0, 0, 0, 0, 0, 0x1F, 0xF8, 0x1F, 0xF8, 0, 0, 0, 0 }, bc3(.{ 255, 0, 255, 9 }));
}

test endsOf {
    for (0..256) |v| {
        const ends = endsOf(@intCast(v));
        try std.testing.expectEqual(v, between(ends[0], ends[1]));
    }
}
