//! FMOD's sounds: an `.fsb`, or those in a `.bank`, which has events too. Versions 2 to 5.

const std = @import("std");
const reading = @import("../reading.zig");
const int = reading.int;

const Fsb = @This();

arena: std.heap.ArenaAllocator.State,
sounds: []const Sound,

pub const Loop = struct { start: u32, end: u32 };

pub const Sound = struct {
    /// Empty if it isn't known.
    name: []const u8,

    /// An `.fsb`'s start, for one with only this sound. Its data comes next.
    head: []const u8,

    /// Where its data is in the file.
    at: u64,

    size: u32,
    channels: u32,

    /// Null if it plays once. Only set for MPEG, as vgmstream reads it itself.
    loop: ?Loop = null,

    is_mpeg: bool,
};

/// Those in `file`, a `W.ByteReader` or bytes. `deinit` it.
pub fn read(a: std.mem.Allocator, file: anytype) reading.Error!Fsb {
    var arena: std.heap.ArenaAllocator = .init(a);
    errdefer arena.deinit();
    var r: Reader(@TypeOf(file)) = .{ .a = arena.allocator(), .file = file };
    try r.all();
    return .{ .sounds = r.sounds.items, .arena = arena.state };
}

pub fn deinit(f: *Fsb, a: std.mem.Allocator) void {
    f.arena.promote(a).deinit();
}

/// A version 2 to 4's `mode`, for each sound.
const mode = struct {
    const once = 0x1;
    const repeats = 0x2;
    const mpeg = 0x200;

    /// It's the data of the one before.
    const same = 0x8000;

    const xma = 0x100_0000;
    const gc_adpcm = 0x200_0000;
};

/// Their `flags`, for all.
const short_heads = 0x2;
const encrypted = 0x4;
const padded_to_4 = 0x40;

/// Samples in a frame of MPEG, which loops can be off by.
const mpeg_frame = 1152;

fn Reader(comptime File: type) type {
    return struct {
        a: std.mem.Allocator,
        file: File,
        sounds: std.ArrayList(Sound) = .empty,

        const Self = @This();

        fn get(r: *Self, at: u64, size: u64) reading.Error![]u8 {
            return reading.read(r.a, r.file, at, size);
        }

        fn all(r: *Self) reading.Error!void {
            const start = try r.get(0, 12);
            if (!std.mem.eql(u8, start[0..4], "RIFF")) return r.fsb(0);
            if (!std.mem.eql(u8, start[8..12], "FEV ")) return error.Unreadable;
            const size = @as(u64, int(u32, start, 4)) + 8;
            var at: u64 = 12;
            while (at + 8 <= size) {
                const head = try r.get(at, 8);
                const length = int(u32, head, 4);
                at += 8;
                if (length > size - at) return error.Unreadable;
                if (std.mem.eql(u8, head[0..4], "SND ")) try r.inBank(at, length);
                at += length + (length & 1);
            }
        }

        /// A bank aligns its sounds, so they start a bit in.
        fn inBank(r: *Self, at: u64, length: u32) reading.Error!void {
            const start = try r.get(at, @min(length, 64));
            const into = std.mem.indexOfNone(u8, start, "\x00") orelse return;
            return r.fsb(at + into);
        }

        fn fsb(r: *Self, at: u64) reading.Error!void {
            const start = try r.get(at, 0x18);
            if (!std.mem.eql(u8, start[0..3], "FSB")) return error.Unreadable;
            switch (start[3]) {
                '2'...'4' => try r.old(at, start),
                '5' => try r.new(at, start),
                else => return error.Unreadable,
            }
        }

        fn new(r: *Self, at: u64, start: []const u8) reading.Error!void {
            const version = int(u32, start, 4);
            if (version > 1) return error.Unreadable;
            const base = try r.get(at, if (version == 1) 0x3C else 0x40);
            const count = int(u32, start, 8);
            const heads = try r.get(at + base.len, int(u32, start, 0xC));
            const names = try r.get(at + base.len + heads.len, int(u32, start, 0x10));
            const data = at + base.len + heads.len + names.len;
            const data_size = int(u32, start, 0x14);
            const first = r.sounds.items.len;
            var p: usize = 0;
            for (0..count) |i| {
                const from = p;
                if (heads.len - p < 8) return error.Unreadable;
                const bits = int(u64, heads, p);
                p += 8;
                var s: Sound = .{
                    .name = nameAt(names, i),
                    .head = undefined,
                    .at = @as(u32, @truncate((bits >> 7) << 5)),
                    .size = undefined,
                    .channels = switch (@as(u2, @truncate(bits >> 5))) {
                        0 => 1,
                        1 => 2,
                        2 => 6,
                        3 => 8,
                    },
                    .is_mpeg = int(u32, base, 0x18) == 0xB,
                };
                const length: u32 = @intCast(bits >> 34);
                var has_more = bits & 1 != 0;
                while (has_more) {
                    if (heads.len - p < 4) return error.Unreadable;
                    const about: bitpack struct(u32) { has_more: bool, size: u24, kind: u7 } = @bitCast(int(u32, heads, p));
                    p += 4;
                    if (about.size > heads.len - p) return error.Unreadable;
                    const more = heads[p..][0..about.size];
                    if (about.kind == 1 and more.len >= 1) s.channels = more[0];
                    if (about.kind == 3 and more.len >= 8 and s.is_mpeg) {
                        const loop: Loop = .{ .start = int(u32, more, 0), .end = int(u32, more, 4) +| 1 };
                        // It says so of many that play once
                        if (loop.start > 0 or loop.end +| mpeg_frame < length) s.loop = loop;
                    }
                    p += about.size;
                    has_more = about.has_more;
                }
                const head = try std.mem.concat(r.a, u8, &.{ base, heads[from..p] });
                put(head, 8, 1);
                put(head, 0xC, @intCast(p - from));
                put(head, 0x10, 0);
                // Its data comes first now
                std.mem.writeInt(u64, head[base.len..][0..8], bits & ~@as(u64, 0x7FF_FFFF << 7), .little);
                s.head = head;
                try r.sounds.append(r.a, s);
            }
            const sounds = r.sounds.items[first..];
            for (sounds, 0..) |*s, i| {
                const end = if (i + 1 < sounds.len) sounds[i + 1].at else data_size;
                if (end < s.at or end > data_size) return error.Unreadable;
                s.size = @intCast(end - s.at);
                put(@constCast(s.head), 0x14, s.size);
            }
            for (sounds) |*s| s.at += data;
        }

        fn nameAt(names: []const u8, i: usize) []const u8 {
            if (names.len / 4 <= i) return "";
            const at = int(u32, names, i * 4);
            return if (at < names.len) std.mem.sliceTo(names[at..], 0) else "";
        }

        fn old(r: *Self, at: u64, start: []const u8) reading.Error!void {
            const version = if (start[3] == '2') 0 else int(u32, start, 0x10);
            const flags = if (start[3] == '2') 0 else int(u32, start, 0x14);
            if (flags & encrypted != 0) return error.Unreadable;
            const base = try r.get(at, switch (start[3]) {
                '2' => 0x10,
                '3' => 0x18,
                else => 0x30,
            });
            // What a sound's has at least, before what its codec needs
            const least: usize = if (start[3] == '4' or version == 0x30001) 0x50 else 0x40;
            const count = int(u32, start, 4);
            const heads = try r.get(at + base.len, int(u32, start, 8));
            const data = base.len + heads.len;
            var next: u64 = data;
            var before: u64 = next;
            var p: usize = 0;
            var full: []const u8 = "";
            for (0..count) |i| {
                const rest = heads[p..];
                var own: []u8 = undefined;
                const is_short = i > 0 and flags & short_heads != 0;
                if (is_short) {
                    if (rest.len < 8) return error.Unreadable;
                    // Like the first but for these, and what its codec needs
                    const m = int(u32, full, 0x30);
                    const more: usize = if (m & mode.gc_adpcm != 0)
                        0x2E * @as(usize, int(u16, full, 0x3E))
                    else if (m & mode.xma != 0) 0x10 + @as(usize, if (rest.len < 0x18) return error.Unreadable else int(u32, rest, 0x14)) else 0;
                    if (more > rest.len - 8) return error.Unreadable;
                    own = try std.mem.concat(r.a, u8, &.{ full[0..least], rest[8..][0..more] });
                    @memset(own[2..0x20], 0);
                    put(own, 0x20, int(u32, rest, 0));
                    put(own, 0x24, int(u32, rest, 4));
                    put(own, 0x28, 0);
                    put(own, 0x2C, 0);
                    std.mem.writeInt(u16, own[0..2], std.math.cast(u16, own.len) orelse return error.Unreadable, .little);
                    p += 8 + more;
                } else {
                    const size: usize = if (rest.len < least) return error.Unreadable else int(u16, rest, 0);
                    if (size < least or size > rest.len) return error.Unreadable;
                    own = try r.a.dupe(u8, rest[0..size]);
                    if (i == 0) full = own;
                    p += size;
                }
                const m = int(u32, own, 0x30);
                const size = int(u32, own, 0x24);
                if (m & mode.same == 0) {
                    before = next;
                    next += size;
                    if (flags & padded_to_4 != 0) next = std.mem.alignForward(u64, next, 0x20);
                }
                const head = try std.mem.concat(r.a, u8, &.{ base, own });
                put(head, 4, 1);
                put(head, 8, @intCast(own.len));
                put(head, 0xC, size);
                const is_mpeg = m & mode.mpeg != 0;
                try r.sounds.append(r.a, .{
                    .name = if (is_short) "" else withoutEnding(std.mem.sliceTo(own[2..0x20], 0)),
                    .head = head,
                    .at = at + before,
                    .size = size,
                    .channels = int(u16, own, 0x3E),
                    .loop = if (is_mpeg) loopOf(own, m) else null,
                    .is_mpeg = is_mpeg,
                });
            }
        }

        /// FMOD's tools make a loop of all of each sound unless told not to, so one that's all of a short sound isn't meant.
        fn loopOf(own: []const u8, m: u32) ?Loop {
            const length = int(u32, own, 0x20);
            const loop: Loop = .{ .start = int(u32, own, 0x28), .end = int(u32, own, 0x2C) +| 1 };
            if (m & mode.once != 0 or loop.end <= 1) return null;
            const is_all = loop.start <= mpeg_frame and loop.end +| mpeg_frame >= length;
            const is_short = length / 20 < int(u32, own, 0x34);
            return if (m & mode.repeats == 0 and is_all and is_short) null else loop;
        }

        /// They're named by the file they were made from.
        fn withoutEnding(name: []const u8) []const u8 {
            return if (std.fs.path.extension(name).len == 4) std.fs.path.stem(name) else name;
        }

        fn put(to: []u8, at: usize, value: u32) void {
            std.mem.writeInt(u32, to[at..][0..4], value, .little);
        }
    };
}

pub const tests = struct {
    const testing = std.testing;

    fn number(comptime T: type, comptime n: T) *const [@sizeOf(T)]u8 {
        return comptime &std.mem.toBytes(std.mem.nativeToLittle(T, n));
    }

    fn of(comptime bytes: []const u8, comptime count: usize) []const u8 {
        comptime var all: []const u8 = "";
        inline for (0..count) |_| all = all ++ bytes;
        return all;
    }

    /// PCM16, `a`, 32 bytes of 1, and `b`, 4 of 2 with 2 channels said on their own.
    const new = "FSB5" ++ number(u32, 1) ++ number(u32, 2) ++ number(u32, 21) ++ number(u32, 12) ++ number(u32, 36) ++ number(u32, 2) ++ of("\x00", 32) ++
        number(u64, (16 << 34) | (9 << 1)) ++
        number(u64, (1 << 34) | (1 << 7) | (9 << 1) | 1) ++ number(u32, (1 << 25) | (1 << 1)) ++ "\x02" ++
        number(u32, 8) ++ number(u32, 10) ++ "a\x00b\x00" ++ of("\x01", 32) ++ of("\x02", 4);

    const bank = "RIFF" ++ number(u32, 4 + 8 + 2 + 8 + 6 + new.len) ++ "FEV FMT " ++ number(u32, 1) ++ "x\x00SND " ++ number(u32, new.len + 6) ++ of("\x00", 6) ++ new;

    fn oldHead(comptime name: []const u8, comptime size: u32) []const u8 {
        return number(u16, 0x50) ++ name ++ of("\x00", 30 - name.len) ++ number(u32, size / 2) ++ number(u32, size) ++ number(u32, 0) ++ number(u32, size / 2 - 1) ++
            number(u32, 0x230) ++ number(u32, 44100) ++ of("\x00", 6) ++ number(u16, 1) ++ of("\x00", 16);
    }

    fn old(comptime flags: u32, comptime heads: []const u8) []const u8 {
        return "FSB4" ++ number(u32, 2) ++ number(u32, heads.len) ++ number(u32, 6) ++ number(u32, 0x40000) ++ number(u32, flags) ++ of("\x00", 24) ++ heads ++ "\x01\x01\x01\x01\x02\x02";
    }

    fn expectSounds(file: []const u8, names: [2][]const u8, data: [2][]const u8) !void {
        const a = testing.allocator;
        var f = try read(a, file);
        defer f.deinit(a);
        try testing.expectEqual(2, f.sounds.len);
        for (f.sounds, names, data) |s, name, bytes| {
            try testing.expectEqualStrings(name, s.name);
            try testing.expectEqualStrings(bytes, file[@intCast(s.at)..][0..s.size]);
            // Alone, it's the same
            const alone = try std.mem.concat(a, u8, &.{ s.head, bytes });
            defer a.free(alone);
            var one = try read(a, @as([]const u8, alone));
            defer one.deinit(a);
            try testing.expectEqual(1, one.sounds.len);
            try testing.expectEqual(s.head.len, one.sounds[0].at);
            try testing.expectEqual(s.size, one.sounds[0].size);
            try testing.expectEqual(s.channels, one.sounds[0].channels);
            try testing.expectEqualStrings(s.head, one.sounds[0].head);
        }
    }

    test "each sound's found, and stands alone" {
        const data = [2][]const u8{ of("\x01", 32), of("\x02", 4) };
        try expectSounds(new, .{ "a", "b" }, data);
        try expectSounds(bank, .{ "a", "b" }, data);
        const shorter = [2][]const u8{ of("\x01", 4), of("\x02", 2) };
        try expectSounds(comptime old(0, oldHead("one.wav", 4) ++ oldHead("two.v1", 2)), .{ "one", "two.v1" }, shorter);
        try expectSounds(comptime old(short_heads, oldHead("one.wav", 4) ++ number(u32, 1) ++ number(u32, 2)), .{ "one", "" }, shorter);
    }

    test "a bank with only events has none, and a damaged one isn't read" {
        const a = testing.allocator;
        const events: []const u8 = comptime "RIFF" ++ number(u32, 12) ++ "FEV LIST" ++ number(u32, 0);
        var f = try read(a, events);
        defer f.deinit(a);
        try testing.expectEqual(0, f.sounds.len);
        const whole: []const u8 = new;
        for ([_][]const u8{ "", "OggS and what comes after", "RIFF\x00\x00\x00\x00WAVE....", whole[0..70] }) |bad| try testing.expectError(error.Unreadable, read(a, bad));
    }
};

test {
    _ = tests;
}
