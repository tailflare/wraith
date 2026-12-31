//! CRI's `.awb`: sounds by number. One's also in an `.acb`, for those it doesn't stream.

const std = @import("std");
const reading = @import("../reading.zig");
const int = reading.int;

const Awb = @This();

sounds: []const Sound,

/// Part of the key of those that are encrypted. 0 for none.
key: u16,

pub const Sound = struct { id: u32, at: u64, size: u64 };

/// `file` is a `W.ByteReader` or bytes. `deinit` it.
pub fn read(a: std.mem.Allocator, file: anytype) reading.Error!Awb {
    const head = try reading.read(a, file, 0, 16);
    defer a.free(head);
    if (!std.mem.eql(u8, head[0..4], "AFS2")) return error.Unreadable;
    const wide = head[5];
    const id_wide = int(u16, head, 6);
    const count: u64 = int(u32, head, 8);
    const alignment = @max(1, int(u16, head, 12));
    if (wide == 0 or wide > 8 or id_wide == 0 or id_wide > 4) return error.Unreadable;
    // Their ids, then where each starts, and the last ends
    const table = try reading.read(a, file, 16, count * id_wide + (count + 1) * wide);
    defer a.free(table);
    const sounds = try a.alloc(Sound, @intCast(count));
    errdefer a.free(sounds);
    const places = table[sounds.len * id_wide ..];
    for (sounds, 0..) |*s, i| {
        // Only the starts are aligned
        const at = std.mem.alignForwardAnyAlign(u64, small(places[i * wide ..][0..wide]), alignment);
        const end = small(places[(i + 1) * wide ..][0..wide]);
        if (at > end or end > reading.sizeOf(file)) return error.Unreadable;
        s.* = .{ .id = @intCast(small(table[i * id_wide ..][0..id_wide])), .at = at, .size = end - at };
    }
    return .{ .sounds = sounds, .key = int(u16, head, 14) };
}

pub fn deinit(w: *Awb, a: std.mem.Allocator) void {
    a.free(w.sounds);
}

pub fn of(w: *const Awb, id: u32) ?Sound {
    for (w.sounds) |s| if (s.id == id) return s;
    return null;
}

fn small(bytes: []const u8) u64 {
    return std.mem.readVarInt(u64, bytes, .little);
}

const head_size: u32 = 32;

/// What's before the sound in an `.awb` with only it, whose key is `key`.
pub fn headFor(size: u32, key: u16) [head_size]u8 {
    var out: [head_size]u8 = @splat(0);
    out[0..8].* = "AFS2".* ++ .{ 2, 4, 2, 0 };
    std.mem.writeInt(u32, out[8..12], 1, .little);
    std.mem.writeInt(u16, out[12..14], head_size, .little);
    std.mem.writeInt(u16, out[14..16], key, .little);
    std.mem.writeInt(u32, out[18..22], head_size, .little);
    std.mem.writeInt(u32, out[22..26], size +| head_size, .little);
    return out;
}

const tests = struct {
    const testing = std.testing;

    test "an awb's sounds are found, past what aligns them" {
        const a = testing.allocator;
        // Ids of 2 bytes and places of 4: sound 5, `abc`, and sound 6, `de`
        const file: []const u8 = "AFS2\x02\x04\x02\x00" ++ "\x02\x00\x00\x00\x10\x00\x34\x12" ++ "\x05\x00\x06\x00" ++ "\x20\x00\x00\x00" ++ "\x23\x00\x00\x00" ++ "\x32\x00\x00\x00" ++ "abc" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "de";
        var awb: Awb = try .read(a, file);
        defer awb.deinit(a);
        try testing.expectEqual(0x1234, awb.key);
        try testing.expectEqualSlices(Sound, &.{ .{ .id = 5, .at = 0x20, .size = 3 }, .{ .id = 6, .at = 0x30, .size = 2 } }, awb.sounds);
        try testing.expectEqual(null, awb.of(7));
        for ([_][]const u8{ "", "AFS2", file[0 .. file.len - 1] }) |bad| try testing.expectError(error.Unreadable, read(a, bad));
    }

    test "one made for a sound has it, and its key" {
        const a = testing.allocator;
        const file: []const u8 = &(headFor(4, 77) ++ "abcd".*);
        var awb: Awb = try .read(a, file);
        defer awb.deinit(a);
        try testing.expectEqual(77, awb.key);
        try testing.expectEqualSlices(Sound, &.{.{ .id = 0, .at = 32, .size = 4 }}, awb.sounds);
    }
};

test {
    _ = tests;
}
