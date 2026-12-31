//! Games' own formats, like HCA, by vgmstream.

const std = @import("std");
const c = @import("audio_c");
const root = @import("root.zig");

const Vgmstream = @This();

a: std.mem.Allocator,
stream: *c.libvgmstream_t,

/// Its name, for the files vgmstream opens of it.
name: [:0]const u8,

info: root.Info,

/// The next frame it gives.
at: u64 = 0,

/// `file` has to last until `close`. `format` is the extension its files have, without the dot. vgmstream's own memory is the C library's.
pub fn open(a: std.mem.Allocator, file: []const u8, format: []const u8) root.Error!Vgmstream {
    // It tells most formats by their extension too
    const name = try std.fmt.allocPrintSentinel(a, "sound.{s}", .{format}, 0);
    errdefer a.free(name);
    const of = File.create(a, file, name) orelse return error.OutOfMemory;
    // It opens its own from this one
    defer File.close(&of.vtable);
    // Loops are the player's to do
    var config: c.libvgmstream_config_t = .{ .ignore_loop = true, .disable_config_override = true, .force_sfmt = c.LIBVGMSTREAM_SFMT_FLOAT };
    const stream: *c.libvgmstream_t = c.libvgmstream_create(&of.vtable, 0, &config) orelse return error.Unsupported;
    errdefer c.libvgmstream_free(stream);
    const said = stream.format.*;
    if (said.stream_samples <= 0 or said.sample_rate <= 0) return error.Unreadable;
    const start = std.math.cast(u64, said.loop_start) orelse 0;
    const end = std.math.cast(u64, said.loop_end) orelse 0;
    return .{ .a = a, .stream = stream, .name = name, .info = .{
        .rate = @intCast(said.sample_rate),
        .channels = std.math.cast(u16, said.channels) orelse return error.Unreadable,
        .length = @intCast(said.stream_samples),
        .speakers = said.channel_layout,
        .loop = if (end > start) .{ .start = start, .end = end } else null,
    } };
}

pub fn close(v: *Vgmstream) void {
    c.libvgmstream_free(v.stream);
    v.a.free(v.name);
}

/// As vgmstream calls it.
pub fn codec(v: *const Vgmstream) []const u8 {
    return std.mem.sliceTo(&v.stream.format.*.codec_name, 0);
}

/// As `Decoder.read`.
pub fn read(v: *Vgmstream, at: u64, out: []f32) usize {
    if (at >= v.info.length) return 0;
    if (v.at != at) c.libvgmstream_seek(v.stream, @intCast(at));
    const channels = v.info.channels;
    const most: usize = @intCast(@min(out.len / channels, v.info.length - at));
    var done: usize = 0;
    while (done < most) {
        if (c.libvgmstream_fill(v.stream, out[done * channels ..].ptr, @intCast(@min(most - done, 1 << 24))) < 0) break;
        const n: usize = @intCast(v.stream.decoder.*.buf_samples);
        if (n == 0) break;
        done += n;
    }
    v.at = at + done;
    return done;
}

/// The sound as vgmstream reads it, one for each time it opens it.
const File = struct {
    vtable: c.libstreamfile_t,
    a: std.mem.Allocator,
    bytes: []const u8,
    name: [:0]const u8,

    fn create(a: std.mem.Allocator, bytes: []const u8, name: [:0]const u8) ?*File {
        const f = a.create(File) catch return null;
        f.* = .{ .vtable = .{ .user_data = f, .read = read_, .get_size = size, .get_name = nameOf, .open = again, .close = File.close }, .a = a, .bytes = bytes, .name = name };
        return f;
    }

    fn from(p: ?*anyopaque) *File {
        return @ptrCast(@alignCast(p.?));
    }

    fn read_(p: ?*anyopaque, to: [*c]u8, offset: i64, length: c_int) callconv(.c) c_int {
        const f = from(p);
        if (length <= 0 or offset < 0 or offset >= f.bytes.len) return 0;
        const rest = f.bytes[@intCast(offset)..];
        const n = @min(rest.len, @as(usize, @intCast(length)));
        @memcpy(to[0..n], rest[0..n]);
        return @intCast(n);
    }

    fn size(p: ?*anyopaque) callconv(.c) i64 {
        return @intCast(from(p).bytes.len);
    }

    fn nameOf(p: ?*anyopaque) callconv(.c) [*c]const u8 {
        return from(p).name.ptr;
    }

    /// Null for the files some formats look for beside theirs.
    fn again(p: ?*anyopaque, name: [*c]const u8) callconv(.c) [*c]c.libstreamfile_t {
        const f = from(p);
        if (name == null or !std.mem.eql(u8, std.mem.span(name), f.name)) return null;
        const other = create(f.a, f.bytes, f.name) orelse return null;
        return &other.vtable;
    }

    fn close(vtable: [*c]c.libstreamfile_t) callconv(.c) void {
        const f = from(vtable.*.user_data);
        f.a.destroy(f);
    }
};

const tests = struct {
    const testing = std.testing;

    /// CRI's ADX, one channel at 8000 Hz: `blocks` of 32 samples, whose nibbles are all `nibble`.
    fn adx(comptime blocks: u32, comptime nibble: u8) []const u8 {
        return comptime made: {
            var out: [0x40 + blocks * 18 + 18]u8 = @splat(0);
            const Head = struct {
                fn put(to: []u8, T: type, value: T) void {
                    std.mem.writeInt(T, to[0..@sizeOf(T)], value, .big);
                }
            };
            Head.put(out[0..], u16, 0x8000);
            // Where the samples start, less 4
            Head.put(out[2..], u16, 0x3C);
            out[4] = 3;
            out[5] = 18;
            out[6] = 4;
            out[7] = 1;
            Head.put(out[8..], u32, 8000);
            Head.put(out[12..], u32, blocks * 32);
            Head.put(out[16..], u16, 500);
            out[18] = 4;
            @memcpy(out[0x3A..0x40], "(c)CRI");
            for (0..blocks) |i| {
                const block = out[0x40 + i * 18 ..][0..18];
                Head.put(block, u16, 0x100);
                @memset(block[2..], (nibble << 4) | nibble);
            }
            Head.put(out[0x40 + blocks * 18 ..], u16, 0x8001);
            const done = out;
            break :made &done;
        };
    }

    test "a game's format is read, from anywhere in it" {
        const a = testing.allocator;
        var v = try open(a, adx(64, 1), "adx");
        defer v.close();
        try testing.expectEqual(8000, v.info.rate);
        try testing.expectEqual(1, v.info.channels);
        try testing.expectEqual(64 * 32, v.info.length);
        try testing.expectEqual(null, v.info.loop);
        try testing.expect(std.mem.find(u8, v.codec(), "ADX") != null);
        var whole: [64 * 32]f32 = undefined;
        try testing.expectEqual(whole.len, v.read(0, &whole));
        try testing.expect(whole[100] > 0 and whole[100] <= 1);
        try testing.expectEqual(0, v.read(whole.len, &whole));
        var part: [100]f32 = undefined;
        try testing.expectEqual(part.len, v.read(1000, &part));
        try testing.expectEqualSlices(f32, whole[1000..1100], &part);
        // The end is as much as there is
        try testing.expectEqual(48, v.read(2000, &part));
        try testing.expectEqualSlices(f32, whole[2000..], part[0..48]);
    }

    test "the first sound in an awb is read" {
        const a = testing.allocator;
        const sound = comptime adx(4, 1);
        const file = comptime "AFS2\x02\x04\x02\x00\x01\x00\x00\x00\x20\x00\x34\x12\x00\x00\x20\x00\x00\x00" ++ std.mem.toBytes(std.mem.nativeToLittle(u32, 0x20 + sound.len)) ++ "\x00\x00\x00\x00\x00\x00" ++ sound[0..sound.len].*;
        var v = try open(a, file, "awb");
        defer v.close();
        try testing.expectEqual(4 * 32, v.info.length);
    }

    test "what isn't one isn't opened, and leaves nothing behind" {
        const a = testing.allocator;
        try testing.expectError(error.Unsupported, open(a, "", "hca"));
        try testing.expectError(error.Unsupported, open(a, "HCA\x00 and then nothing", "hca"));
        try testing.expectError(error.Unsupported, open(a, adx(4, 1), "hca"));
    }

    test "running out of memory is said, or it isn't opened" {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(a: std.mem.Allocator) !void {
                var v = open(a, adx(4, 1), "adx") catch |err| switch (err) {
                    // What it can't open again, it takes as not a sound
                    error.Unsupported, error.OutOfMemory => return error.OutOfMemory,
                    else => |e| return e,
                };
                v.close();
            }
        }.run, .{});
    }
};

test {
    _ = tests;
}
