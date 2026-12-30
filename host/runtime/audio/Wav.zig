//! A WAV that's read while it plays: PCM of 8 to 32 bits, or floats of 32 or 64.

const std = @import("std");

const Wav = @This();

channels: u16,
rate: u32,

/// Which speakers they're for, 0 if it doesn't say.
speakers: u32,

sample: Sample,

/// The file's.
data: []const u8,

const Sample = enum {
    u8,
    i16,
    i24,
    i32,
    f32,
    f64,

    fn size(s: Sample) usize {
        return switch (s) {
            .u8 => 1,
            .i16 => 2,
            .i24 => 3,
            .i32, .f32 => 4,
            .f64 => 8,
        };
    }
};

const pcm = 1;
const float = 3;
const extensible = 0xFFFE;

pub fn parse(file: []const u8) error{InvalidSound}!Wav {
    if (file.len < 12 or !std.mem.eql(u8, file[0..4], "RIFF") or !std.mem.eql(u8, file[8..12], "WAVE")) return error.InvalidSound;
    var format: ?Wav = null;
    var rest = file[12..];
    while (rest.len >= 8) {
        const said = std.mem.readInt(u32, rest[4..8], .little);
        // One that was streamed says more than there is
        const body = rest[8..][0..@min(said, rest.len - 8)];
        if (std.mem.eql(u8, rest[0..4], "fmt ")) format = try formatOf(body);
        if (std.mem.eql(u8, rest[0..4], "data")) {
            var w = format orelse return error.InvalidSound;
            w.data = body[0 .. body.len - body.len % w.frameSize()];
            return w;
        }
        // Each starts on an even byte
        rest = rest[@min(8 + body.len + body.len % 2, rest.len)..];
    }
    return error.InvalidSound;
}

fn formatOf(f: []const u8) error{InvalidSound}!Wav {
    if (f.len < 16) return error.InvalidSound;
    var tag = std.mem.readInt(u16, f[0..2], .little);
    const channels = std.mem.readInt(u16, f[2..4], .little);
    const rate = std.mem.readInt(u32, f[4..8], .little);
    const bits = std.mem.readInt(u16, f[14..16], .little);
    var speakers: u32 = 0;
    if (tag == extensible) {
        if (f.len < 40) return error.InvalidSound;
        speakers = std.mem.readInt(u32, f[20..24], .little);
        tag = std.mem.readInt(u16, f[24..26], .little);
    }
    // As many as there are speakers to say
    if (channels == 0 or channels > 32 or rate == 0) return error.InvalidSound;
    const sample: Sample = switch (tag) {
        pcm => switch (bits) {
            8 => .u8,
            16 => .i16,
            24 => .i24,
            32 => .i32,
            else => return error.InvalidSound,
        },
        float => switch (bits) {
            32 => .f32,
            64 => .f64,
            else => return error.InvalidSound,
        },
        else => return error.InvalidSound,
    };
    return .{ .channels = channels, .rate = rate, .speakers = speakers, .sample = sample, .data = &.{} };
}

fn frameSize(w: *const Wav) usize {
    return w.sample.size() * w.channels;
}

pub fn frames(w: *const Wav) usize {
    return w.data.len / w.frameSize();
}

/// Reads from frame `at`, at `volume`, then silence past the end. `out` has whole frames.
pub fn read(w: *const Wav, at: usize, volume: f32, out: []align(1) f32) void {
    const size = w.sample.size();
    const from = @min(at * w.frameSize(), w.data.len);
    const there = @min((w.data.len - from) / size, out.len);
    for (out[0..there], 0..) |*to, i| to.* = volume * w.valueAt(w.data[from + i * size ..]);
    @memset(out[there..], 0);
}

fn valueAt(w: *const Wav, b: []const u8) f32 {
    return switch (w.sample) {
        .u8 => (@as(f32, @floatFromInt(b[0])) - 128) / 128,
        .i16 => @as(f32, @floatFromInt(std.mem.readInt(i16, b[0..2], .little))) / (1 << 15),
        .i24 => @as(f32, @floatFromInt(std.mem.readInt(i24, b[0..3], .little))) / (1 << 23),
        .i32 => @as(f32, @floatFromInt(std.mem.readInt(i32, b[0..4], .little))) / (1 << 31),
        .f32 => @bitCast(std.mem.readInt(u32, b[0..4], .little)),
        .f64 => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, b[0..8], .little)))),
    };
}

/// A mono one's bytes, for tests.
pub fn made(comptime tag: u16, comptime bits: u16, comptime rate: u32, comptime data: []const u8) []const u8 {
    return comptime "RIFF" ++ int(u32, 36 + data.len) ++ "WAVE" ++ "fmt " ++ int(u32, 16) ++ int(u16, tag) ++ int(u16, 1) ++ int(u32, rate) ++ int(u32, rate * bits / 8) ++ int(u16, bits / 8) ++ int(u16, bits) ++ "data" ++ int(u32, data.len) ++ data;
}

fn int(comptime T: type, comptime v: T) *const [@sizeOf(T)]u8 {
    comptime {
        var out: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &out, v, .little);
        const copy = out;
        return &copy;
    }
}

const tests = struct {
    const testing = std.testing;

    test "each kind of sample, at a volume, and silence past the end" {
        const all = [_][]const u8{
            made(pcm, 8, 8000, &.{ 192, 64 }),
            made(pcm, 16, 8000, &.{ 0, 0x40, 0, 0xC0 }),
            made(pcm, 24, 8000, &.{ 0, 0, 0x40, 0, 0, 0xC0 }),
            made(pcm, 32, 8000, &.{ 0, 0, 0, 0x40, 0, 0, 0, 0xC0 }),
            made(float, 32, 8000, &.{ 0, 0, 0, 0x3F, 0, 0, 0, 0xBF }),
            made(float, 64, 8000, &.{ 0, 0, 0, 0, 0, 0, 0xE0, 0x3F, 0, 0, 0, 0, 0, 0, 0xE0, 0xBF }),
        };
        for (all) |file| {
            const w = try parse(file);
            try testing.expectEqual(2, w.frames());
            var out: [4]f32 = undefined;
            w.read(0, 0.5, &out);
            try testing.expectEqualSlices(f32, &.{ 0.25, -0.25, 0, 0 }, &out);
            w.read(1, 1, out[0..2]);
            try testing.expectEqualSlices(f32, &.{ -0.5, 0 }, out[0..2]);
            w.read(9, 1, out[0..1]);
            try testing.expectEqual(0, out[0]);
        }
    }

    test "what isn't one, or is cut short" {
        const good = made(pcm, 16, 8000, &.{ 0, 0x40, 0, 0xC0 });
        for (0..44) |n| try testing.expectError(error.InvalidSound, parse(good[0..n]));
        try testing.expectEqual(1, (try parse(good[0 .. good.len - 1])).frames());
        try testing.expectError(error.InvalidSound, parse("not a wav, but long enough to be one"));
        try testing.expectError(error.InvalidSound, parse(made(2, 4, 8000, &.{ 1, 2 })));
    }
};

test {
    _ = tests;
}
