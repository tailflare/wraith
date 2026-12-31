//! MPEG as FMOD has it: frames with padding after them, and those of each two channels in turn if there are more than two.

const std = @import("std");

/// The channels of `bytes` as files any decoder reads, a mono or stereo one each. In `a`, an arena. Empty if there's no MPEG in it.
pub fn split(a: std.mem.Allocator, bytes: []const u8, channels: u32) error{OutOfMemory}![]const []const u8 {
    var files: std.ArrayList(std.ArrayList(u8)) = .empty;
    var first: ?[4]u8 = null;
    var covered: u32 = 0;
    var turn: usize = 0;
    var at: usize = 0;
    while (at + 4 <= bytes.len) {
        const head = bytes[at..][0..4].*;
        const frame = sizeOf(head) orelse 0;
        if (frame == 0 or frame > bytes.len - at or (first != null and !isAlike(first.?, head))) {
            at += 1;
            continue;
        }
        if (first == null) first = head;
        if (covered < channels) {
            covered += if (head[3] >> 6 == 3) 1 else 2;
            try files.append(a, .empty);
        }
        try files.items[turn].appendSlice(a, bytes[at..][0..frame]);
        at += frame;
        // What's left over in it can look like a frame
        if (channels > 2) at = std.mem.alignForward(usize, at, 16);
        turn += 1;
        if (turn == files.items.len and covered >= channels) turn = 0;
    }
    const out = try a.alloc([]const u8, files.items.len);
    for (files.items, out) |f, *to| to.* = f.items;
    return out;
}

/// Of the same version, layer and rate.
fn isAlike(x: [4]u8, y: [4]u8) bool {
    return (x[1] ^ y[1]) & 0xFE == 0 and (x[2] ^ y[2]) & 0x0C == 0;
}

/// A layer 2 or 3 frame's, in bytes. Null if it isn't one.
fn sizeOf(head: [4]u8) ?usize {
    if (head[0] != 0xFF or head[1] & 0xE0 != 0xE0) return null;
    const version = (head[1] >> 3) & 3;
    const layer = 4 - ((head[1] >> 1) & 3);
    const rate = (head[2] >> 2) & 3;
    if (version == 1 or layer < 2 or layer > 3 or rate == 3) return null;
    const is_1 = version == 3;
    // In kbit/s
    const bits: [16]u32 = if (!is_1)
        .{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0 }
    else if (layer == 2)
        .{ 0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0 }
    else
        .{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0 };
    const speed = bits[head[2] >> 4] * 1000;
    if (speed == 0) return null;
    const hertz = ([3]u32{ 44100, 48000, 32000 })[rate] >> @as(u2, if (is_1) 0 else if (version == 2) 1 else 2);
    const eighth: u32 = if (layer == 3 and !is_1) 72 else 144;
    return eighth * speed / hertz + ((head[2] >> 1) & 1);
}

const tests = struct {
    const testing = std.testing;

    fn of(comptime bytes: []const u8, comptime count: usize) []const u8 {
        comptime var all: []const u8 = "";
        inline for (0..count) |_| all = all ++ bytes;
        return all;
    }

    /// Layer 3 at 40 kbit/s and 48000 Hz, so 120 bytes.
    fn frame(comptime is_mono: bool, comptime fill: u8) []const u8 {
        return "\xFF\xFB\x24" ++ (if (is_mono) "\xC0" else "\x00") ++ of(&.{fill}, 116);
    }

    test "padding's left out" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const x = comptime frame(false, 1);
        const y = comptime frame(false, 2);
        const files = try split(arena.allocator(), x ++ "\x00\x00" ++ y ++ "\x00", 2);
        try testing.expectEqual(1, files.len);
        try testing.expectEqualStrings(x ++ y, files[0]);
    }

    test "more than two channels are split" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        // Each to 16 bytes, with a header left in there
        const pad = "\xFF\xFB\x24\x00\x00\x00\x00\x00";
        const x = comptime frame(false, 1);
        const y = comptime frame(true, 2);
        const files = try split(arena.allocator(), comptime of(x ++ pad ++ y ++ pad, 3), 3);
        try testing.expectEqual(2, files.len);
        try testing.expectEqualStrings(comptime of(x, 3), files[0]);
        try testing.expectEqualStrings(comptime of(y, 3), files[1]);
    }

    test "frames are as long as their header says" {
        try testing.expectEqual(417, sizeOf("\xFF\xFB\x90\x64".*).?);
        try testing.expectEqual(418, sizeOf("\xFF\xFB\x92\x40".*).?);
        try testing.expectEqual(208, sizeOf("\xFF\xF3\x80\x00".*).?);
        try testing.expectEqual(null, sizeOf("\xFF\xFB\xF0\x00".*));
        try testing.expectEqual(null, sizeOf("RIFF".*));
    }

    test "what has none gives none" {
        try testing.expectEqual(0, (try split(testing.failing_allocator, "nothing of the kind", 2)).len);
    }
};

test {
    _ = tests;
}
