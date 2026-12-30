//! Fits surround to two speakers. Windows would too, but turns all of it down by 10 dB or more so it can't go over.

const std = @import("std");

const Stereo = @This();

/// How much of each channel goes to the left and the right.
gains: [most][2]f32,

channels: usize,

const most = 32;

/// 3 dB down, as it's heard from two speakers or from behind.
const less = std.math.sqrt1_2;

/// Each of Windows' speakers, by its bit in `dwChannelMask`. The bass one is left out, as is usual.
const speakers = [_][2]f32{
    .{ 1, 0 },
    .{ 0, 1 },
    .{ less, less },
    .{ 0, 0 },
    .{ less, 0 },
    .{ 0, less },
    // Between the middle and each front one
    .{ 0.924, 0.383 },
    .{ 0.383, 0.924 },
    // Behind
    .{ 0.5, 0.5 },
    .{ less, 0 },
    .{ 0, less },
};

/// For channels that are for `mask`'s speakers, as `dwChannelMask`. Null if there's no need, or it has speakers this doesn't know.
pub fn of(channels: usize, mask: u32) ?Stereo {
    if (channels <= 2 or channels > most or @popCount(mask) != channels or mask >> speakers.len != 0) return null;
    var s: Stereo = .{ .gains = undefined, .channels = channels };
    var left = mask;
    for (s.gains[0..channels]) |*g| {
        g.* = speakers[@ctz(left)];
        left &= left - 1;
    }
    return s;
}

/// `out` has two samples for each frame in `samples`.
pub fn fold(s: *const Stereo, samples: []const f32, out: []align(1) f32) void {
    for (0..out.len / 2) |i| {
        var both: [2]f32 = .{ 0, 0 };
        for (samples[i * s.channels ..][0..s.channels], s.gains[0..s.channels]) |x, g| {
            both[0] += x * g[0];
            both[1] += x * g[1];
        }
        out[i * 2 ..][0..2].* = both;
    }
}

const tests = struct {
    const testing = std.testing;

    test "5.1 keeps its front as loud as it was, with the middle and the back 3 dB down and no bass" {
        const s = Stereo.of(6, 0x3F).?;
        var out: [12]f32 = undefined;
        var in: [36]f32 = @splat(0);
        for (0..6) |i| in[i * 6 + i] = 1;
        s.fold(&in, &out);
        try testing.expectEqualSlices(f32, &.{ 1, 0, 0, 1, less, less, 0, 0, less, 0, 0, less }, &out);
        // With its surrounds at the sides
        const sides = Stereo.of(6, 0x60F).?;
        sides.fold(&in, &out);
        try testing.expectEqualSlices(f32, &.{ less, 0, 0, less }, out[8..]);
    }

    test "what's left as it is" {
        try testing.expectEqual(null, Stereo.of(2, 0x3));
        try testing.expectEqual(null, Stereo.of(1, 0x4));
        try testing.expectEqual(null, Stereo.of(6, 0));
        // Speakers above
        try testing.expectEqual(null, Stereo.of(4, 0x5003));
    }
};

test {
    _ = tests;
}
