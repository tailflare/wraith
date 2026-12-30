//! Ogg Vorbis, by stb_vorbis.

const std = @import("std");
const root = @import("root.zig");

const Vorbis = @This();

a: std.mem.Allocator,
stream: *Stream,
info: root.Info,

/// Puts its channels in Windows' order, from Vorbis'.
reorders: bool = true,

/// All the memory it uses.
memory: []align(16) u8,

/// The next frame it gives, or null after a failed seek.
at: ?u64 = 0,

const Stream = opaque {};

const Memory = extern struct { buffer: [*]u8, len: c_int };

const StreamInfo = extern struct {
    rate: c_uint,
    channels: c_int,
    setup_memory: c_uint,
    setup_temporary: c_uint,
    temporary: c_uint,
    biggest_frame: c_int,
};

extern fn stb_vorbis_open_memory(data: [*]const u8, len: c_int, err: *c_int, memory: *const Memory) ?*Stream;
extern fn stb_vorbis_get_info(s: *Stream) StreamInfo;
extern fn stb_vorbis_stream_length_in_samples64(s: *Stream) i64;
extern fn stb_vorbis_seek64(s: *Stream, to: i64) c_int;
extern fn stb_vorbis_get_samples_float_interleaved(s: *Stream, channels: c_int, out: [*]f32, floats: c_int) c_int;
extern fn stb_vorbis_close(s: *Stream) void;

/// Its error for a buffer that's too small.
const out_of_memory = 3;

/// `file` has to last until `close`.
pub fn open(a: std.mem.Allocator, file: []const u8) root.Error!Vorbis {
    const len = std.math.cast(c_int, file.len) orelse return error.Unsupported;
    // It only says how much it needs once it has it
    var size: usize = 256 << 10;
    while (true) : (size *= 2) {
        const memory = try a.alignedAlloc(u8, .@"16", size);
        errdefer a.free(memory);
        var err: c_int = 0;
        const stream = stb_vorbis_open_memory(file.ptr, len, &err, &.{ .buffer = memory.ptr, .len = @intCast(size) }) orelse {
            if (err != out_of_memory) return error.Unreadable;
            // No sound needs as much
            if (size >= 256 << 20) return error.Unreadable;
            a.free(memory);
            continue;
        };
        const said = stb_vorbis_get_info(stream);
        const length = stb_vorbis_stream_length_in_samples64(stream);
        if (length <= 0) return error.Unreadable;
        const channels: u16 = @intCast(said.channels);
        return .{ .a = a, .stream = stream, .memory = memory, .info = .{ .rate = said.rate, .channels = channels, .length = @intCast(length), .speakers = speakersOf(channels) } };
    }
}

pub fn close(v: *Vorbis) void {
    stb_vorbis_close(v.stream);
    v.a.free(v.memory);
}

/// As `Decoder.read`.
pub fn read(v: *Vorbis, at: u64, out: []f32) usize {
    if (at >= v.info.length) return 0;
    if (v.at != at) {
        v.at = null;
        if (stb_vorbis_seek64(v.stream, @intCast(at)) == 0) return 0;
    }
    const channels = v.info.channels;
    const most = @min(out.len / channels, v.info.length - at);
    var done: usize = 0;
    while (done < most) {
        const n = stb_vorbis_get_samples_float_interleaved(v.stream, channels, out[done * channels ..].ptr, @intCast(@min((most - done) * channels, 1 << 24)));
        if (n <= 0) break;
        done += @intCast(n);
    }
    if (v.reorders) reorder(channels, out[0 .. done * channels]);
    v.at = at + done;
    return done;
}

/// Where each of Windows' channels is in Vorbis' order, which puts the middle one second. Null where they're the same.
fn orderOf(channels: u16) ?[]const u8 {
    return switch (channels) {
        3 => &.{ 0, 2, 1 },
        5 => &.{ 0, 2, 1, 3, 4 },
        6 => &.{ 0, 2, 1, 5, 3, 4 },
        7 => &.{ 0, 2, 1, 6, 5, 3, 4 },
        8 => &.{ 0, 2, 1, 7, 5, 6, 3, 4 },
        else => null,
    };
}

fn speakersOf(channels: u16) u32 {
    return switch (channels) {
        3 => 0x7,
        5 => 0x37,
        7 => 0x70F,
        else => 0,
    };
}

fn reorder(channels: u16, samples: []f32) void {
    const order = orderOf(channels) orelse return;
    var at: usize = 0;
    while (at < samples.len) : (at += channels) {
        var was: [8]f32 = undefined;
        @memcpy(was[0..channels], samples[at..][0..channels]);
        for (order, samples[at..][0..channels]) |from, *to| to.* = was[from];
    }
}

const tests = struct {
    const testing = std.testing;

    test "one that's damaged isn't opened" {
        const a = testing.allocator;
        try testing.expectError(error.Unreadable, open(a, "OggS"));
        try testing.expectError(error.Unreadable, open(a, &(@as([200]u8, @splat(0x4F)))));
    }

    test "6 channels are put in Windows' order" {
        var samples = [_]f32{ 0, 1, 2, 3, 4, 5, 10, 11, 12, 13, 14, 15 };
        reorder(6, &samples);
        try testing.expectEqualSlices(f32, &.{ 0, 2, 1, 5, 3, 4, 10, 12, 11, 15, 13, 14 }, &samples);
        var stereo = [_]f32{ 0, 1 };
        reorder(2, &stereo);
        try testing.expectEqualSlices(f32, &.{ 0, 1 }, &stereo);
    }
};

test {
    _ = tests;
}
