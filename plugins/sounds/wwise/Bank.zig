//! Wwise's `.bnk`: events, and the sounds they play. Some only have the start here, with all of it in a `.wem` or `.pck`.

const std = @import("std");
const reading = @import("../reading.zig");
const int = reading.int;

const Bank = @This();

sounds: []const Sound,

/// `at` is from its file's start.
pub const Sound = struct { id: u32, at: u64, size: u32 };

/// The bank `size` long at `start` of `file`, a `W.ByteReader` or bytes. `deinit` it.
pub fn read(a: std.mem.Allocator, file: anytype, start: u64, size: u64) reading.Error!Bank {
    var index: []const u8 = "";
    defer a.free(index);
    var data: ?struct { at: u64, size: u32 } = null;
    var at: u64 = 0;
    while (at + 8 <= size) {
        const head = try reading.read(a, file, start + at, 8);
        defer a.free(head);
        const length = int(u32, head, 4);
        if (at == 0 and !std.mem.eql(u8, head[0..4], "BKHD")) return error.Unreadable;
        at += 8;
        if (length > size - at) return error.Unreadable;
        if (std.mem.eql(u8, head[0..4], "DIDX") and index.len == 0) index = try reading.read(a, file, start + at, length);
        if (std.mem.eql(u8, head[0..4], "DATA")) data = .{ .at = start + at, .size = length };
        at += length;
        if (index.len > 0 and data != null) break;
    }
    if (at == 0) return error.Unreadable;
    const sounds = try a.alloc(Sound, if (data == null) 0 else index.len / 12);
    errdefer a.free(sounds);
    for (sounds, 0..) |*s, i| {
        const from = int(u32, index, i * 12 + 4);
        s.* = .{ .id = int(u32, index, i * 12), .at = data.?.at + from, .size = int(u32, index, i * 12 + 8) };
        if (from > data.?.size or s.size > data.?.size - from) return error.Unreadable;
    }
    return .{ .sounds = sounds };
}

pub fn deinit(b: *Bank, a: std.mem.Allocator) void {
    a.free(b.sounds);
}

/// Whether a `.wem` that starts with `bytes` goes on past them.
pub fn isCut(bytes: []const u8) bool {
    return bytes.len >= 8 and std.mem.eql(u8, bytes[0..4], "RIFF") and int(u32, bytes, 4) > bytes.len - 8;
}

pub const tests = struct {
    const testing = std.testing;

    fn number(comptime n: u32) *const [4]u8 {
        return comptime &std.mem.toBytes(std.mem.nativeToLittle(u32, n));
    }

    /// Sound 7, `abc`, and sound 9, `defgh`.
    pub const example = "BKHD" ++ number(4) ++ number(150) ++
        "DIDX" ++ number(24) ++ number(7) ++ number(0) ++ number(3) ++ number(9) ++ number(4) ++ number(5) ++
        "DATA" ++ number(9) ++ "abc\x00defgh" ++ "HIRC" ++ number(4) ++ number(0);

    test "a bank's sounds are found, wherever it is in its file" {
        const a = testing.allocator;
        const file: []const u8 = "????" ++ example ++ "????";
        var bank: Bank = try .read(a, file, 4, example.len);
        defer bank.deinit(a);
        try testing.expectEqual(2, bank.sounds.len);
        for (bank.sounds, [_]u32{ 7, 9 }, [_][]const u8{ "abc", "defgh" }) |s, id, bytes| {
            try testing.expectEqual(id, s.id);
            try testing.expectEqualStrings(bytes, file[@intCast(s.at)..][0..s.size]);
        }
    }

    test "a bank with only events has none, and a damaged one isn't read" {
        const a = testing.allocator;
        const events: []const u8 = "BKHD" ++ comptime number(4) ++ number(150) ++ "HIRC" ++ number(4) ++ number(0);
        var bank: Bank = try .read(a, events, 0, events.len);
        defer bank.deinit(a);
        try testing.expectEqual(0, bank.sounds.len);
        const whole: []const u8 = example;
        for ([_][]const u8{ "", "OggS and more", whole[0 .. whole.len - 14] }) |bad| try testing.expectError(error.Unreadable, read(a, bad, 0, bad.len));
    }

    test "a sound says if there's more of it than its bank has" {
        try testing.expect(isCut("RIFF" ++ comptime number(100) ++ "WAVE"));
        try testing.expect(!isCut("RIFF" ++ comptime number(4) ++ "WAVE"));
        try testing.expect(!isCut("RIF"));
    }
};

test {
    _ = tests;
}
