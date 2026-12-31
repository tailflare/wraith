//! Sound files decoded a part at a time, to floats with their channels next to each other.

const std = @import("std");

pub const Media = @import("Media.zig");
pub const Stereo = @import("Stereo.zig");
pub const Vgmstream = @import("Vgmstream.zig");
pub const Opus = @import("Opus.zig");
pub const Vorbis = @import("Vorbis.zig");
pub const Wav = @import("Wav.zig");

/// A frame is one sample for each channel.
pub const Info = struct {
    rate: u32,
    channels: u16,

    /// In frames.
    length: u64,

    /// Which speakers its channels are for, as Windows' `dwChannelMask`. 0 if it doesn't say.
    speakers: u32 = 0,

    /// How many recordings are side by side in its channels.
    layers: u16 = 1,

    /// The part that repeats, if its file says.
    loop: ?Loop = null,

    /// In frames. `end` is after its last.
    pub const Loop = struct { start: u64, end: u64 };

    /// Once its layers are mixed.
    pub fn mixed(i: Info) Info {
        var out = i;
        out.channels = @divExact(i.channels, i.layers);
        out.layers = 1;
        return out;
    }
};

/// Adds up the layers of `samples`, `channels` in all, into `out`, each going from its volume in `from` to that in `to`.
pub fn mix(samples: []align(1) const f32, channels: usize, from: []const f32, to: []const f32, out: []align(1) f32) void {
    const wide = channels / from.len;
    const frames = out.len / wide;
    for (0..frames) |i| {
        const part = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(frames));
        for (0..wide) |c| {
            var sum: f32 = 0;
            for (from, to, 0..) |a, b, l| sum += samples[i * channels + l * wide + c] * (a + (b - a) * part);
            out[i * wide + c] = sum;
        }
    }
}

pub const Error = error{
    OutOfMemory,

    /// Damaged, cut short, or not a sound.
    Unreadable,

    /// A format there's no decoder for.
    Unsupported,
};

/// A file that's decoded as it's read. One thread at a time.
pub const Decoder = union(enum) {
    wav: Wav,
    vorbis: Vorbis,
    opus: Opus,
    vgmstream: Vgmstream,
    media: Media,

    /// What a file doesn't say. With either, its channels stay in the file's order.
    pub const Options = struct {
        layers: u32 = 1,

        /// 0 for its format's.
        speakers: u32 = 0,
    };

    /// What decodes a file.
    pub const Kind = union(enum) {
        /// Windows' too, for a codec we don't have.
        wav,

        vorbis,
        opus,

        /// FMOD's.
        fsb,

        /// Windows' Media Foundation.
        media,

        /// Its format, as `Vgmstream.open` takes it.
        vgmstream: []const u8,
    };

    /// `file` has to last until `close`.
    pub fn open(a: std.mem.Allocator, file: []const u8, kind: Kind, options: Options) Error!Decoder {
        var d: Decoder = switch (kind) {
            .wav => if (Wav.parse(file)) |wav| .{ .wav = wav } else |err| if (err == error.Unsupported) .{ .media = try .open(a, file) } else return err,
            .vorbis => .{ .vorbis = try .open(a, file) },
            .opus => .{ .opus = try .open(a, file) },
            .media => .{ .media = try .open(a, file) },
            .fsb => if (Opus.isFmod(file)) .{ .opus = try .open(a, file) } else .{ .vgmstream = try .open(a, file, "fsb") },
            .vgmstream => |format| .{ .vgmstream = try .open(a, file, format) },
        };
        errdefer d.close();
        switch (d) {
            inline else => |*x| {
                if (options.layers == 0 or x.info.channels % options.layers != 0) return error.Unsupported;
                x.info.layers = @intCast(options.layers);
                if (options.layers > 1 or options.speakers != 0) x.info.speakers = options.speakers;
            },
        }
        if (options.layers > 1 or options.speakers != 0) switch (d) {
            inline .vorbis, .opus => |*x| x.reorders = false,
            else => {},
        };
        return d;
    }

    pub fn close(d: *Decoder) void {
        switch (d.*) {
            .wav => {},
            inline else => |*x| x.close(),
        }
    }

    pub fn info(d: *const Decoder) Info {
        return switch (d.*) {
            inline else => |*x| x.info,
        };
    }

    /// What its samples are in, like `Ogg Vorbis`. It lasts until `close`.
    pub fn codec(d: *const Decoder) []const u8 {
        return switch (d.*) {
            .vorbis => "Ogg Vorbis",
            .opus => "Opus",
            .media => |*x| x.codec,
            inline .wav, .vgmstream => |*x| x.codec(),
        };
    }

    /// Reads from frame `at` and returns how many there were. `out` has room for whole frames.
    pub fn read(d: *Decoder, at: u64, out: []f32) usize {
        return switch (d.*) {
            inline else => |*x| x.read(at, out),
        };
    }
};

const tests = struct {
    test "a file is opened as what it's said to be" {
        const a = std.testing.allocator;
        var d: Decoder = try .open(a, Wav.made(1, 16, 8000, &.{ 0, 0x40, 0, 0xC0 }), .wav, .{});
        defer d.close();
        try std.testing.expectEqual(Info{ .rate = 8000, .channels = 1, .length = 2 }, d.info());
        try std.testing.expectEqualStrings("PCM, 16 bit", d.codec());
        var told: Decoder = try .open(a, Wav.made(1, 16, 8000, &.{ 0, 0 }), .wav, .{ .speakers = 0x4 });
        defer told.close();
        try std.testing.expectEqual(0x4, told.info().speakers);
        try std.testing.expectError(error.Unreadable, Decoder.open(a, "SEDB and so on", .wav, .{}));
        try std.testing.expectError(error.Unsupported, Decoder.open(a, Wav.made(1, 16, 8000, &.{ 0, 0 }), .{ .vgmstream = "hca" }, .{}));
        try std.testing.expectError(error.Unsupported, Decoder.open(a, Wav.made(1, 16, 8000, &.{ 0, 0 }), .wav, .{ .layers = 2 }));
    }

    test "layers add up, each fading to its volume" {
        // Two stereo ones, over two frames
        const samples = [_]f32{ 1, 2, 10, 20, 1, 2, 10, 20 };
        var out: [4]f32 = undefined;
        mix(&samples, 4, &.{ 1, 0 }, &.{ 1, 0 }, &out);
        try std.testing.expectEqualSlices(f32, &.{ 1, 2, 1, 2 }, &out);
        mix(&samples, 4, &.{ 1, 0 }, &.{ 0, 1 }, &out);
        try std.testing.expectEqualSlices(f32, &.{ 1, 2, 5.5, 11 }, &out);
        const info: Info = .{ .rate = 8000, .channels = 6, .length = 1, .layers = 3 };
        try std.testing.expectEqual(2, info.mixed().channels);
    }
};

test {
    _ = tests;
    _ = Media;
    _ = Opus;
    _ = Stereo;
    _ = Vgmstream;
    _ = Vorbis;
    _ = Wav;
}
