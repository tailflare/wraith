//! Ogg Vorbis, by libvorbis.

const std = @import("std");
const c = @import("audio_c");
const root = @import("root.zig");

const Vorbis = @This();

a: std.mem.Allocator,
stream: *Stream,
info: root.Info,

/// Puts its channels in Windows' order, from Vorbis'.
reorders: bool = true,

/// The next frame it gives, or null after a failed seek.
at: ?u64 = 0,

/// Stays where it is, as libvorbis points into it.
const Stream = struct {
    ogg: c.OggVorbis_File,
    file: []const u8,

    /// Where in `file` it reads next.
    place: usize = 0,

    fn from(p: ?*anyopaque) *Stream {
        return @ptrCast(@alignCast(p.?));
    }

    fn read(to: ?*anyopaque, size: usize, count: usize, p: ?*anyopaque) callconv(.c) usize {
        const s = from(p);
        const rest = s.file[s.place..];
        const n = @min(rest.len, size * count);
        @memcpy(@as([*]u8, @ptrCast(to.?))[0..n], rest[0..n]);
        s.place += n;
        return n / size;
    }

    fn seek(p: ?*anyopaque, offset: i64, whence: c_int) callconv(.c) c_int {
        const s = from(p);
        const base = switch (whence) {
            c.SEEK_SET => 0,
            c.SEEK_CUR => s.place,
            c.SEEK_END => s.file.len,
            else => return -1,
        };
        const to = @as(i64, @intCast(base)) +| offset;
        if (to < 0 or to > s.file.len) return -1;
        s.place = @intCast(to);
        return 0;
    }

    fn tell(p: ?*anyopaque) callconv(.c) c_long {
        return @intCast(from(p).place);
    }
};

/// `file` has to last until `close`. libvorbis' own memory is the C library's.
pub fn open(a: std.mem.Allocator, file: []const u8) root.Error!Vorbis {
    // It tells where it is by a `long`
    if (file.len > std.math.maxInt(c_long)) return error.Unsupported;
    const s = try a.create(Stream);
    errdefer a.destroy(s);
    s.* = .{ .ogg = undefined, .file = file };
    switch (c.ov_open_callbacks(s, &s.ogg, null, 0, .{ .read_func = Stream.read, .seek_func = Stream.seek, .tell_func = Stream.tell })) {
        0 => {},
        // An Ogg of something else, like Opus
        c.OV_ENOTVORBIS => return error.Unsupported,
        else => return error.Unreadable,
    }
    errdefer _ = c.ov_clear(&s.ogg);
    const said: *c.vorbis_info = c.ov_info(&s.ogg, -1) orelse return error.Unreadable;
    const length = c.ov_pcm_total(&s.ogg, -1);
    if (length <= 0 or said.rate <= 0) return error.Unreadable;
    const channels = std.math.cast(u16, said.channels) orelse return error.Unreadable;
    return .{ .a = a, .stream = s, .info = .{ .rate = @intCast(said.rate), .channels = channels, .length = @intCast(length), .speakers = speakersOf(channels) } };
}

pub fn close(v: *Vorbis) void {
    _ = c.ov_clear(&v.stream.ogg);
    v.a.destroy(v.stream);
}

/// As `Decoder.read`.
pub fn read(v: *Vorbis, at: u64, out: []f32) usize {
    if (at >= v.info.length) return 0;
    const ogg = &v.stream.ogg;
    if (v.at != at) {
        v.at = null;
        if (c.ov_pcm_seek(ogg, @intCast(at)) != 0) return 0;
    }
    const channels = v.info.channels;
    const most: usize = @intCast(@min(out.len / channels, v.info.length - at));
    var done: usize = 0;
    while (done < most) {
        var parts: [*c][*c]f32 = undefined;
        var link: c_int = 0;
        const n = c.ov_read_float(ogg, &parts, @intCast(@min(most - done, 1 << 24)), &link);
        // A damaged part is skipped
        if (n == c.OV_HOLE) continue;
        if (n <= 0) break;
        // Another stream after the first can have its own
        const said: *c.vorbis_info = c.ov_info(ogg, link) orelse break;
        if (said.channels != channels) break;
        for (0..@intCast(n)) |i| {
            for (out[(done + i) * channels ..][0..channels], 0..) |*to, ch| to.* = parts[ch][i];
        }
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

/// What `reorder` puts them in, or 0 for the usual.
pub fn speakersOf(channels: u16) u32 {
    return switch (channels) {
        3 => 0x7,
        5 => 0x37,
        7 => 0x70F,
        else => 0,
    };
}

/// To Windows' order.
pub fn reorder(channels: u16, samples: []f32) void {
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
        try testing.expectError(error.Unsupported, open(a, "OggS"));
        try testing.expectError(error.Unsupported, open(a, &(@as([200]u8, @splat(0x4F)))));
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
