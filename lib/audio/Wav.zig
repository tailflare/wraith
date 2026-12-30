//! A WAV: PCM of 8 to 32 bits, floats of 32 or 64, or Microsoft's ADPCM.

const std = @import("std");
const root = @import("root.zig");

const Wav = @This();

info: root.Info,
sample: Sample,

/// The file's.
data: []const u8,

const Sample = union(enum) {
    u8,
    i16,
    i24,
    i32,
    f32,
    f64,
    adpcm: Adpcm,
};

/// Blocks of 4 bit steps, each of which starts over.
const Adpcm = struct {
    block: u16,

    /// Frames in each.
    frames: u32,

    /// Pairs of `i16`, the file's.
    coefficients: []const u8,

    /// Per channel at the start of a block.
    const head = 7;

    const steps = [16]i32{ 230, 230, 230, 230, 307, 409, 512, 614, 768, 614, 512, 409, 307, 230, 230, 230 };

    const Channel = struct {
        first: i32,
        second: i32,
        delta: i32,

        /// The last sample, and the one before.
        now: i32,
        before: i32,

        fn next(c: *Channel, nibble: u4) i32 {
            const step: i4 = @bitCast(nibble);
            const guess = @divTrunc(c.now *% c.first +% c.before *% c.second, 256);
            const sample = std.math.clamp(guess +% step *% c.delta, -32768, 32767);
            c.before = c.now;
            c.now = sample;
            c.delta = @max(@divTrunc(steps[nibble] *% c.delta, 256), 16);
            return sample;
        }
    };

    /// Frames in a block of `len` bytes.
    fn framesIn(len: usize, channels: usize) usize {
        return if (len < head * channels) 0 else 2 + (len - head * channels) * 2 / channels;
    }

    /// The frames of `block` from `skip`, as many as fit in `out`.
    fn decode(x: *const Adpcm, block: []const u8, channels: usize, skip: usize, out: []f32) usize {
        const there = @min(framesIn(block.len, channels), x.frames);
        if (skip >= there) return 0;
        const n = @min(there - skip, out.len / channels);
        var all: [most_channels]Channel = undefined;
        for (all[0..channels], 0..) |*c, i| {
            const pair = x.coefficients[@as(usize, @min(block[i], x.coefficients.len / 4 - 1)) * 4 ..];
            c.* = .{
                .first = valueOf(pair),
                .second = valueOf(pair[2..]),
                .delta = valueOf(block[channels + 2 * i ..]),
                .now = valueOf(block[3 * channels + 2 * i ..]),
                .before = valueOf(block[5 * channels + 2 * i ..]),
            };
        }
        const nibbles = block[head * channels ..];
        for (0..skip + n) |frame| for (all[0..channels], 0..) |*c, i| {
            const sample = switch (frame) {
                0 => c.before,
                1 => c.now,
                else => value: {
                    const k = (frame - 2) * channels + i;
                    const byte = nibbles[k / 2];
                    break :value c.next(@truncate(if (k % 2 == 0) byte >> 4 else byte));
                },
            };
            if (frame >= skip) out[(frame - skip) * channels + i] = @as(f32, @floatFromInt(sample)) / (1 << 15);
        };
        return n;
    }

    fn valueOf(b: []const u8) i32 {
        return std.mem.readInt(i16, b[0..2], .little);
    }
};

const pcm = 1;
const adpcm = 2;
const float = 3;
const extensible = 0xFFFE;

/// As many as there are speakers to say.
const most_channels = 32;

pub fn parse(file: []const u8) error{ Unreadable, Unsupported }!Wav {
    if (file.len < 12 or !std.mem.eql(u8, file[0..4], "RIFF") or !std.mem.eql(u8, file[8..12], "WAVE")) return error.Unreadable;
    var format: ?Wav = null;
    var rest = file[12..];
    while (rest.len >= 8) {
        const said = std.mem.readInt(u32, rest[4..8], .little);
        // One that was streamed says more than there is
        const body = rest[8..][0..@min(said, rest.len - 8)];
        if (std.mem.eql(u8, rest[0..4], "fmt ")) format = try formatOf(body);
        if (std.mem.eql(u8, rest[0..4], "data")) {
            var w = format orelse return error.Unreadable;
            w.data = body;
            w.info.length = switch (w.sample) {
                .adpcm => |*x| body.len / x.block * @as(u64, x.frames) + @min(Adpcm.framesIn(body.len % x.block, w.info.channels), x.frames),
                else => body.len / w.frameSize(),
            };
            return w;
        }
        // Each starts on an even byte
        rest = rest[@min(8 + body.len + body.len % 2, rest.len)..];
    }
    return error.Unreadable;
}

fn formatOf(f: []const u8) error{ Unreadable, Unsupported }!Wav {
    if (f.len < 16) return error.Unreadable;
    var tag = std.mem.readInt(u16, f[0..2], .little);
    const channels = std.mem.readInt(u16, f[2..4], .little);
    const rate = std.mem.readInt(u32, f[4..8], .little);
    const block = std.mem.readInt(u16, f[12..14], .little);
    const bits = std.mem.readInt(u16, f[14..16], .little);
    var speakers: u32 = 0;
    if (tag == extensible) {
        if (f.len < 40) return error.Unreadable;
        speakers = std.mem.readInt(u32, f[20..24], .little);
        tag = std.mem.readInt(u16, f[24..26], .little);
    }
    if (channels == 0 or channels > most_channels or rate == 0) return error.Unreadable;
    const sample: Sample = switch (tag) {
        pcm => switch (bits) {
            8 => .u8,
            16 => .i16,
            24 => .i24,
            32 => .i32,
            else => return error.Unsupported,
        },
        adpcm => .{ .adpcm = try adpcmOf(f, block, channels) },
        float => switch (bits) {
            32 => .f32,
            64 => .f64,
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    };
    return .{ .info = .{ .channels = channels, .rate = rate, .length = 0, .speakers = speakers }, .sample = sample, .data = &.{} };
}

fn adpcmOf(f: []const u8, block: u16, channels: u16) error{Unreadable}!Adpcm {
    if (f.len < 22) return error.Unreadable;
    const frames = std.mem.readInt(u16, f[18..20], .little);
    const pairs = std.mem.readInt(u16, f[20..22], .little);
    const coefficients = f[22..];
    if (pairs == 0 or coefficients.len < @as(usize, pairs) * 4) return error.Unreadable;
    // It can say there are fewer than fit
    const fit = Adpcm.framesIn(block, channels);
    if (fit == 0 or frames == 0) return error.Unreadable;
    return .{ .block = block, .frames = @intCast(@min(fit, frames)), .coefficients = coefficients[0 .. @as(usize, pairs) * 4] };
}

pub fn codec(w: *const Wav) []const u8 {
    return switch (w.sample) {
        .u8 => "PCM, 8 bit",
        .i16 => "PCM, 16 bit",
        .i24 => "PCM, 24 bit",
        .i32 => "PCM, 32 bit",
        .f32 => "PCM, 32 bit floats",
        .f64 => "PCM, 64 bit floats",
        .adpcm => "Microsoft ADPCM",
    };
}

fn sampleSize(w: *const Wav) usize {
    return switch (w.sample) {
        .u8 => 1,
        .i16 => 2,
        .i24 => 3,
        .i32, .f32 => 4,
        .f64 => 8,
        .adpcm => unreachable,
    };
}

fn frameSize(w: *const Wav) usize {
    return w.sampleSize() * w.info.channels;
}

/// As `Decoder.read`.
pub fn read(w: *const Wav, at: u64, out: []f32) usize {
    if (at >= w.info.length) return 0;
    const channels = w.info.channels;
    const n: usize = @intCast(@min(w.info.length - at, out.len / channels));
    switch (w.sample) {
        .adpcm => |*x| {
            var done: usize = 0;
            while (done < n) {
                const from: usize = @intCast((at + done) / x.frames);
                const block = w.data[from * x.block ..];
                done += x.decode(block[0..@min(block.len, x.block)], channels, @intCast((at + done) % x.frames), out[done * channels .. n * channels]);
            }
        },
        else => {
            const size = w.sampleSize();
            const from = w.data[@as(usize, @intCast(at)) * w.frameSize() ..];
            for (out[0 .. n * channels], 0..) |*to, i| to.* = w.valueAt(from[i * size ..]);
        },
    }
    return n;
}

fn valueAt(w: *const Wav, b: []const u8) f32 {
    return switch (w.sample) {
        .u8 => (@as(f32, @floatFromInt(b[0])) - 128) / 128,
        .i16 => @as(f32, @floatFromInt(std.mem.readInt(i16, b[0..2], .little))) / (1 << 15),
        .i24 => @as(f32, @floatFromInt(std.mem.readInt(i24, b[0..3], .little))) / (1 << 23),
        .i32 => @as(f32, @floatFromInt(std.mem.readInt(i32, b[0..4], .little))) / (1 << 31),
        .f32 => @bitCast(std.mem.readInt(u32, b[0..4], .little)),
        .f64 => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, b[0..8], .little)))),
        .adpcm => unreachable,
    };
}

// Writing one, of 16 bits

/// How long what's before its samples is.
pub fn headSize(info: root.Info) usize {
    return if (isPlain(info)) 44 else 68;
}

/// Whether Windows' usual speakers for its channels are right.
fn isPlain(info: root.Info) bool {
    return info.channels <= 2 and info.speakers == 0;
}

/// How long all of it is.
pub fn sizeOf(info: root.Info) error{TooBig}!u32 {
    const samples = std.math.mul(u64, info.length, @as(u64, info.channels) * 2) catch return error.TooBig;
    return std.math.cast(u32, samples +| headSize(info)) orelse error.TooBig;
}

/// What goes before its samples. One whose size is too big isn't written.
pub fn writeHead(info: root.Info, out: []u8) void {
    const size = sizeOf(info) catch return;
    const head = headSize(info);
    const frame = info.channels * 2;
    var w: std.Io.Writer = .fixed(out[0..head]);
    writeHeadTo(&w, info, size, @intCast(head), frame) catch unreachable;
}

fn writeHeadTo(w: *std.Io.Writer, info: root.Info, size: u32, head: u32, frame: u16) !void {
    const is_plain = isPlain(info);
    try w.writeAll("RIFF");
    try w.writeInt(u32, size - 8, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, if (is_plain) 16 else 40, .little);
    try w.writeInt(u16, if (is_plain) pcm else extensible, .little);
    try w.writeInt(u16, info.channels, .little);
    try w.writeInt(u32, info.rate, .little);
    try w.writeInt(u32, info.rate *% frame, .little);
    try w.writeInt(u16, frame, .little);
    try w.writeInt(u16, 16, .little);
    if (!is_plain) {
        try w.writeInt(u16, 22, .little);
        try w.writeInt(u16, 16, .little);
        try w.writeInt(u32, info.speakers, .little);
        try w.writeInt(u16, pcm, .little);
        // The rest of Windows' id for PCM
        try w.writeAll("\x00\x00\x00\x00\x10\x00\x80\x00\x00\xAA\x00\x38\x9B\x71");
    }
    try w.writeAll("data");
    try w.writeInt(u32, size - head, .little);
}

/// `floats`, as many as its bytes have, to 16 bits.
pub fn encode(floats: []const u8, out: []u8) void {
    for (0..floats.len / 4) |i| {
        const sample: f32 = @bitCast(std.mem.readInt(u32, floats[i * 4 ..][0..4], .little));
        const value: i16 = if (std.math.isNan(sample)) 0 else @intFromFloat(std.math.clamp(@round(sample * (1 << 15)), -32768, 32767));
        std.mem.writeInt(i16, out[i * 2 ..][0..2], value, .little);
    }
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

    test "each kind of sample, from anywhere, and none past the end" {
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
            try testing.expectEqual(2, w.info.length);
            var out: [4]f32 = undefined;
            try testing.expectEqual(2, w.read(0, &out));
            try testing.expectEqualSlices(f32, &.{ 0.5, -0.5 }, out[0..2]);
            try testing.expectEqual(1, w.read(1, &out));
            try testing.expectEqual(-0.5, out[0]);
            try testing.expectEqual(0, w.read(9, &out));
        }
    }

    test "ADPCM, across its blocks and from inside one" {
        // Its first pair predicts the last sample again, so each step adds to it
        const block = "\x00" ++ "\x10\x00" ++ "\x64\x00" ++ "\x32\x00" ++ "\x1F";
        const format = comptime int(u16, adpcm) ++ int(u16, 1) ++ int(u32, 8000) ++ int(u32, 0) ++ int(u16, 8) ++ int(u16, 4) ++ int(u16, 8) ++ int(u16, 4) ++ int(u16, 1) ++ int(i16, 256) ++ int(i16, 0);
        // The last block's cut short, before its steps
        const data = comptime block ++ block ++ block[0..7];
        const file = comptime "RIFF" ++ int(u32, 0) ++ "WAVE" ++ "fmt " ++ int(u32, format.len) ++ format ++ "data" ++ int(u32, data.len) ++ data;
        const w = try parse(file);
        try testing.expectEqual(10, w.info.length);
        var out: [12]f32 = undefined;
        try testing.expectEqual(10, w.read(0, &out));
        // 50, 100, then a step of 1 and one of -1, each of 16
        const wanted = [_]f32{ 50, 100, 116, 100, 50, 100, 116, 100, 50, 100 };
        for (wanted, out[0..10]) |x, got| try testing.expectEqual(x / 32768, got);
        try testing.expectEqual(4, w.read(3, out[0..4]));
        for (wanted[3..7], out[0..4]) |x, got| try testing.expectEqual(x / 32768, got);
    }

    test "what's written is read back, with its speakers" {
        for ([_]root.Info{ .{ .rate = 8000, .channels = 1, .length = 6 }, .{ .rate = 8000, .channels = 3, .length = 2, .speakers = 7 } }) |info| {
            var file: [80]u8 = undefined;
            const floats = [_]f32{ 0.5, -0.5, 0, 2, -2, 1.0 / 32768.0 };
            const size = try sizeOf(info);
            writeHead(info, &file);
            encode(std.mem.sliceAsBytes(&floats), file[headSize(info)..size]);
            const w = try parse(file[0..size]);
            try testing.expectEqual(info, w.info);
            var out: [6]f32 = undefined;
            _ = w.read(0, &out);
            try testing.expectEqualSlices(f32, &.{ 0.5, -0.5, 0, 32767.0 / 32768.0, -1, 1.0 / 32768.0 }, &out);
        }
        try testing.expectError(error.TooBig, sizeOf(.{ .rate = 8000, .channels = 2, .length = 1 << 30 }));
    }

    test "what isn't one, or is cut short" {
        const good = made(pcm, 16, 8000, &.{ 0, 0x40, 0, 0xC0 });
        for (0..44) |n| try testing.expectError(error.Unreadable, parse(good[0..n]));
        try testing.expectEqual(1, (try parse(good[0 .. good.len - 1])).info.length);
        try testing.expectError(error.Unreadable, parse("not a wav, but long enough to be one"));
        try testing.expectError(error.Unreadable, parse(made(adpcm, 4, 8000, &.{ 1, 2 })));
        try testing.expectError(error.Unsupported, parse(made(0x55, 16, 8000, &.{ 1, 2 })));
    }
};

test {
    _ = tests;
}
