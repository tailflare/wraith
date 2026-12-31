//! Opus, by libopus, in an Ogg, or as Unreal or FMOD has it.

const std = @import("std");
const c = @import("audio_c");
const root = @import("root.zig");
const Vorbis = @import("Vorbis.zig");

const Opus = @This();

/// Holds the packets, and `pcm`.
arena: std.heap.ArenaAllocator,

decoder: *c.OpusMSDecoder,
info: root.Info,
packets: []const Packet,

/// Frames before the first that's heard.
skip: u64,

/// What samples are multiplied by.
gain: f32,

/// Puts its channels in Windows' order, from Vorbis', as an Ogg's are.
reorders: bool,

/// The packet that's in `pcm`, `held` frames of it.
pcm: []f32,

at: ?usize = null,
held: usize = 0,

const Packet = struct {
    data: []const u8,

    /// Its first frame, with those skipped.
    first: u64,
};

/// The longest a packet can be, in milliseconds.
const longest = 120;

/// How far before a seek it decodes from, in milliseconds. What's off halves each 20, and at the usual 80 it can still be heard.
const settles = 240;

const most_channels = 8;

/// What a container says of what's in it.
const Head = struct {
    channels: u8,
    rate: u32,
    skip: u64 = 0,

    /// What there is to hear, or null for all of the packets'.
    length: ?u64 = null,

    gain: f32 = 1,

    /// Streams, how many of them are stereo, and where each channel is in them. Null for Opus' usual.
    layout: ?Layout = null,

    is_ogg: bool = false,
};

const Layout = struct { streams: u8, coupled: u8, map: [most_channels]u8 };

/// Opus' own for each number of channels, from RFC 7845.
const layouts = [most_channels]Layout{
    .{ .streams = 1, .coupled = 0, .map = .{ 0, 0, 0, 0, 0, 0, 0, 0 } },
    .{ .streams = 1, .coupled = 1, .map = .{ 0, 1, 0, 0, 0, 0, 0, 0 } },
    .{ .streams = 2, .coupled = 1, .map = .{ 0, 2, 1, 0, 0, 0, 0, 0 } },
    .{ .streams = 2, .coupled = 2, .map = .{ 0, 1, 2, 3, 0, 0, 0, 0 } },
    .{ .streams = 3, .coupled = 2, .map = .{ 0, 4, 1, 2, 3, 0, 0, 0 } },
    .{ .streams = 4, .coupled = 2, .map = .{ 0, 4, 1, 2, 3, 5, 0, 0 } },
    .{ .streams = 4, .coupled = 3, .map = .{ 0, 4, 1, 2, 3, 5, 6, 0 } },
    .{ .streams = 5, .coupled = 3, .map = .{ 0, 6, 1, 2, 3, 4, 5, 7 } },
};

/// `file` has to last until `close`. libopus' own memory is the C library's.
pub fn open(gpa: std.mem.Allocator, file: []const u8) root.Error!Opus {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var datas: std.ArrayList([]const u8) = .empty;
    const head = if (std.mem.startsWith(u8, file, "OggS"))
        try readOgg(a, file, &datas)
    else if (std.mem.startsWith(u8, file, "UEOPUS\x00\x00"))
        try readUnreal5(a, file, &datas)
    else if (std.mem.startsWith(u8, file, "UE4OPUS\x00"))
        try readUnreal4(a, file, &datas)
    else if (isFmod(file))
        try readFmod(a, file, &datas)
    else
        return error.Unsupported;
    if (head.channels == 0 or head.channels > most_channels) return error.Unsupported;
    switch (head.rate) {
        8000, 12000, 16000, 24000, 48000 => {},
        else => return error.Unsupported,
    }
    const packets = try a.alloc(Packet, datas.items.len);
    var total: u64 = 0;
    for (packets, datas.items) |*p, data| {
        p.* = .{ .data = data, .first = total };
        const n = c.opus_packet_get_nb_samples(data.ptr, @intCast(data.len), @intCast(head.rate));
        // A damaged one is skipped as it's decoded
        if (n > 0) total += @intCast(n);
    }
    if (total <= head.skip) return error.Unreadable;
    const pcm = try a.alloc(f32, @as(usize, head.rate) * longest / 1000 * head.channels);
    const layout = head.layout orelse layouts[head.channels - 1];
    var problem: c_int = 0;
    const decoder = c.opus_multistream_decoder_create(@intCast(head.rate), head.channels, layout.streams, layout.coupled, &layout.map, &problem) orelse
        return if (problem == c.OPUS_ALLOC_FAIL) error.OutOfMemory else error.Unreadable;
    return .{
        .arena = arena,
        .decoder = decoder,
        .info = .{ .rate = head.rate, .channels = head.channels, .length = @min(total - head.skip, head.length orelse total), .speakers = if (head.is_ogg) Vorbis.speakersOf(head.channels) else 0 },
        .packets = packets,
        .skip = head.skip,
        .gain = head.gain,
        .reorders = head.is_ogg,
        .pcm = pcm,
    };
}

pub fn close(o: *Opus) void {
    c.opus_multistream_decoder_destroy(o.decoder);
    o.arena.deinit();
}

/// As `Decoder.read`.
pub fn read(o: *Opus, at: u64, out: []f32) usize {
    if (at >= o.info.length) return 0;
    const channels = o.info.channels;
    const most: usize = @intCast(@min(out.len / channels, o.info.length - at));
    var done: usize = 0;
    while (done < most) {
        const from = at + o.skip + done;
        const i = o.packetOf(from);
        if (o.at != i) o.decodeTo(i);
        const start: usize = @intCast(from - o.packets[i].first);
        const n = @min(most - done, o.lengthOf(i) - start);
        for (out[done * channels ..][0 .. n * channels], o.pcm[start * channels ..][0 .. n * channels]) |*to, x| to.* = x * o.gain;
        done += n;
    }
    if (o.reorders) Vorbis.reorder(channels, out[0 .. done * channels]);
    return done;
}

/// The one with frame `at`, which there is.
fn packetOf(o: *const Opus, at: u64) usize {
    var low: usize = 0;
    var high = o.packets.len;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (o.packets[middle].first <= at) low = middle else high = middle;
    }
    return low;
}

fn lengthOf(o: *const Opus, i: usize) usize {
    const end = if (i + 1 < o.packets.len) o.packets[i + 1].first else return o.held;
    return @intCast(end - o.packets[i].first);
}

/// Decodes on to it, or from a little before it, as each depends on those before.
fn decodeTo(o: *Opus, to: usize) void {
    const next = if (o.at) |at| at + 1 else null;
    var i = to;
    if (next != to) {
        _ = c.opus_multistream_decoder_ctl(o.decoder, c.OPUS_RESET_STATE);
        const from = o.packets[to].first -| @as(u64, o.info.rate) * settles / 1000;
        i = o.packetOf(from);
    }
    while (i <= to) : (i += 1) o.decode(i);
    o.at = to;
}

/// Silence for what's damaged.
fn decode(o: *Opus, i: usize) void {
    const data = o.packets[i].data;
    const room = o.pcm.len / o.info.channels;
    const got = c.opus_multistream_decode_float(o.decoder, data.ptr, @intCast(data.len), o.pcm.ptr, @intCast(room), 0);
    const n: usize = @intCast(@max(got, 0));
    @memset(o.pcm[n * o.info.channels ..], 0);
    o.held = @max(n, @as(usize, @intCast(@max(c.opus_packet_get_nb_samples(data.ptr, @intCast(data.len), @intCast(o.info.rate)), 0))));
}

/// RFC 7845's: a packet that says what it is, one of comments, then the sound's.
fn readOgg(a: std.mem.Allocator, file: []const u8, out: *std.ArrayList([]const u8)) root.Error!Head {
    var head: ?Head = null;
    var stream: u32 = 0;
    var last: u64 = 0;

    // What's so far of a packet that goes on in another page
    var part: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    var at: usize = 0;
    while (file.len - at >= 27 and std.mem.startsWith(u8, file[at..], "OggS")) {
        const page = file[at..];
        const sizes_end = 27 + @as(usize, page[26]);
        if (page.len < sizes_end) break;
        const sizes = page[27..sizes_end];
        var size: usize = 0;
        for (sizes) |n| size += n;
        if (page.len < sizes_end + size) break;
        at += sizes_end + size;
        const serial = std.mem.readInt(u32, page[14..18], .little);
        if (count == 0) stream = serial else if (serial != stream) continue;
        const ends_at = std.mem.readInt(i64, page[6..14], .little);
        if (ends_at > 0) last = @intCast(ends_at);
        var body = page[sizes_end..][0..size];
        var length: usize = 0;
        for (sizes) |n| {
            length += n;
            if (n == 255) continue;
            const data = if (part.items.len == 0) body[0..length] else whole: {
                try part.appendSlice(a, body[0..length]);
                break :whole try part.toOwnedSlice(a);
            };
            body = body[length..];
            length = 0;
            if (count == 0) head = try readHead(data) else if (count > 1) try out.append(a, data);
            count += 1;
        }
        try part.appendSlice(a, body[0..length]);
    }
    var h = head orelse return error.Unreadable;
    if (last > h.skip) h.length = last - h.skip;
    return h;
}

fn readHead(data: []const u8) root.Error!Head {
    // An Ogg of something else, like Vorbis
    if (!std.mem.startsWith(u8, data, "OpusHead")) return error.Unsupported;
    if (data.len < 19) return error.Unreadable;
    var h: Head = .{ .channels = data[9], .rate = 48000, .skip = std.mem.readInt(u16, data[10..12], .little), .is_ogg = true };
    // In 256ths of a decibel
    h.gain = std.math.pow(f32, 10, @as(f32, @floatFromInt(std.mem.readInt(i16, data[16..18], .little))) / (20 * 256));
    if (data[18] == 0) return h;
    if (h.channels == 0 or h.channels > most_channels) return error.Unsupported;
    if (data.len < 21 + @as(usize, h.channels)) return error.Unreadable;
    var layout: Layout = .{ .streams = data[19], .coupled = data[20], .map = @splat(0) };
    @memcpy(layout.map[0..h.channels], data[21..][0..h.channels]);
    h.layout = layout;
    // Another kind's channels are in no known order
    h.is_ogg = data[18] == 1;
    return h;
}

/// Unreal 4's `FOpusAudioInfo`: a header of 17 bytes, then each packet after its size.
fn readUnreal4(a: std.mem.Allocator, file: []const u8, out: *std.ArrayList([]const u8)) root.Error!Head {
    const start = 17;
    if (file.len < start + 4) return error.Unreadable;
    const rate = std.mem.readInt(u16, file[8..10], .little);
    // Later ones have how many frames each packet is after its size
    const said = std.mem.readInt(u16, file[start + 2 ..][0..2], .little);
    const is_later = said > 0 and c.opus_packet_get_nb_samples(file.ptr + start + 4, @intCast(file.len - start - 4), 48000) == said;
    try readSized(a, file[start..], if (is_later) 2 else 0, out);
    return .{ .channels = file[14], .rate = rate, .length = std.mem.readInt(u32, file[10..14], .little) };
}

/// Unreal 5's, of 42 bytes, with tables to seek by between some of the packets.
fn readUnreal5(a: std.mem.Allocator, file: []const u8, out: *std.ArrayList([]const u8)) root.Error!Head {
    const start = 42;
    if (file.len < start) return error.Unreadable;
    try readSized(a, file[start..], 0, out);
    return .{
        .channels = file[9],
        .rate = std.mem.readInt(u32, file[14..18], .little),
        .length = std.mem.readInt(u64, file[18..26], .little),
        .skip = @as(u64, std.mem.readInt(u32, file[30..34], .little)) + std.mem.readInt(u32, file[34..38], .little),
    };
}

/// Whether it's an FSB5 of Opus.
pub fn isFmod(file: []const u8) bool {
    return file.len >= 0x3C and std.mem.startsWith(u8, file, "FSB5") and std.mem.readInt(u32, file[0x18..][0..4], .little) == 0x11;
}

/// The first in FMOD's `.fsb`.
fn readFmod(a: std.mem.Allocator, file: []const u8, out: *std.ArrayList([]const u8)) root.Error!Head {
    const At = struct {
        fn int(T: type, bytes: []const u8, at: usize) error{Unreadable}!T {
            if (at > bytes.len or bytes.len - at < @sizeOf(T)) return error.Unreadable;
            return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
        }

        /// From where all the data starts.
        fn data(bits: u64) usize {
            return @as(u32, @truncate((bits >> 7) << 5));
        }
    };
    const heads: usize = if (try At.int(u32, file, 4) == 1) 0x3C else 0x40;
    const bits = try At.int(u64, file, heads);
    var channels: u8 = ([4]u8{ 1, 2, 6, 8 })[@as(u2, @truncate(bits >> 5))];
    var at = heads + 8;
    var has_more = bits & 1 != 0;
    while (has_more) {
        const about: bitpack struct(u32) { has_more: bool, size: u24, kind: u7 } = @bitCast(try At.int(u32, file, at));
        at += 4;
        if (about.kind == 1) channels = try At.int(u8, file, at);
        at += about.size;
        has_more = about.has_more;
    }
    const all = heads + @as(usize, try At.int(u32, file, 0xC)) + try At.int(u32, file, 0x10);
    const start = all + At.data(bits);
    const end = @min(file.len, if (try At.int(u32, file, 8) > 1) all + At.data(try At.int(u64, file, at)) else file.len);
    if (start > end) return error.Unreadable;
    try readSized(a, file[start..end], 0, out);
    // The encoder's delay isn't said, and is always this
    return .{ .channels = channels, .rate = 48000, .length = bits >> 34, .skip = 312, .is_ogg = true };
}

/// Each packet, after its size and `between` more bytes.
fn readSized(a: std.mem.Allocator, bytes: []const u8, between: usize, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    var at: usize = 0;
    while (bytes.len - at >= 2) {
        if (std.mem.startsWith(u8, bytes[at..], "SEEK")) {
            if (bytes.len - at < 15) return;
            at = std.math.add(usize, at + 15, 2 * @as(usize, std.mem.readInt(u16, bytes[at + 11 ..][0..2], .little))) catch return;
            if (at > bytes.len) return;
            continue;
        }
        const size: usize = std.mem.readInt(u16, bytes[at..][0..2], .little);
        at += 2 + between;
        if (at > bytes.len or size > bytes.len - at) return;
        if (size > 0) try out.append(a, bytes[at..][0..size]);
        at += size;
    }
}

const tests = struct {
    const testing = std.testing;

    /// Packets of 20 ms of a 400 Hz tone, at 48000 Hz.
    fn encoded(a: std.mem.Allocator, channels: u8, count: usize) ![]const []const u8 {
        var problem: c_int = 0;
        const e = c.opus_encoder_create(48000, channels, c.OPUS_APPLICATION_AUDIO, &problem) orelse return error.OutOfMemory;
        defer c.opus_encoder_destroy(e);
        const out = try a.alloc([]const u8, count);
        const pcm = try a.alloc(f32, 960 * @as(usize, channels));
        for (out, 0..) |*to, i| {
            for (0..960) |n| {
                const x = 0.5 * @sin(@as(f32, @floatFromInt(i * 960 + n)) * std.math.tau * 400 / 48000);
                for (0..channels) |ch| pcm[n * channels + ch] = x;
            }
            const room = try a.alloc(u8, 4000);
            const size = c.opus_encode_float(e, pcm.ptr, 960, room.ptr, 4000);
            if (size <= 0) return error.NotEncoded;
            to.* = room[0..@intCast(size)];
        }
        return out;
    }

    fn put(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
        try out.appendSlice(a, &std.mem.toBytes(value));
    }

    fn unreal5(a: std.mem.Allocator, channels: u8, count: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "UEOPUS\x00\x00\x00");
        try put(a, &out, u8, channels);
        try put(a, &out, u32, 44100);
        try put(a, &out, u32, 48000);
        try put(a, &out, u64, count * 960 - 312 - 100);
        try put(a, &out, u32, @intCast(count));
        for ([_]u32{ 312, 0, 100 }) |x| try put(a, &out, u32, x);
        for (try encoded(a, channels, count), 0..) |data, i| {
            if (i == 3) {
                try out.appendSlice(a, "SEEK");
                try out.appendSlice(a, &@as([7]u8, @splat(0)));
                try put(a, &out, u16, 2);
                try out.appendSlice(a, &@as([6]u8, @splat(0)));
            }
            try put(a, &out, u16, @intCast(data.len));
            try out.appendSlice(a, data);
        }
        return out.items;
    }

    /// With each packet split over two pages, the first's part a whole 255 bytes.
    fn ogg(a: std.mem.Allocator, count: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try page(a, &out, "OpusHead\x01\x01\x38\x01\x80\xBB\x00\x00\x00\x00\x00", 0, true);
        try page(a, &out, "OpusTags\x00\x00\x00\x00\x00\x00\x00\x00", 0, true);
        for (try encoded(a, 1, count), 1..) |data, i| {
            // Padding makes it long enough to split
            const long = try a.alloc(u8, 400);
            @memcpy(long[0..data.len], data);
            if (c.opus_packet_pad(long.ptr, @intCast(data.len), 400) != c.OPUS_OK) return error.NotPadded;
            try page(a, &out, long[0..255], -1, false);
            try page(a, &out, long[255..], @intCast(i * 960), true);
        }
        return out.items;
    }

    fn page(a: std.mem.Allocator, out: *std.ArrayList(u8), data: []const u8, ends_at: i64, ends: bool) !void {
        try out.appendSlice(a, "OggS\x00\x00");
        try put(a, out, i64, ends_at);
        try out.appendSlice(a, &@as([12]u8, @splat(7)));
        try out.appendSlice(a, &.{ 1, @intCast(data.len) });
        std.debug.assert(ends == (data.len < 255));
        try out.appendSlice(a, data);
    }

    /// How loud it is there, for a tone that's about 0.35.
    fn loudness(samples: []const f32) f32 {
        var sum: f32 = 0;
        for (samples) |x| sum += x * x;
        return @sqrt(sum / @as(f32, @floatFromInt(samples.len)));
    }

    fn expectSound(file: []const u8, channels: u16, length: u64) !void {
        const a = testing.allocator;
        var o = try open(a, file);
        defer o.close();
        try testing.expectEqual(48000, o.info.rate);
        try testing.expectEqual(channels, o.info.channels);
        try testing.expectEqual(length, o.info.length);
        const whole = try a.alloc(f32, @intCast(length * channels));
        defer a.free(whole);
        try testing.expectEqual(length, o.read(0, whole));
        try testing.expectApproxEqAbs(0.35, loudness(whole[whole.len / 2 ..]), 0.03);
        try testing.expectEqual(0, o.read(length, whole));

        // From the middle it's as it was
        const part = try a.alloc(f32, 2000 * channels);
        defer a.free(part);
        const from = length / 2;
        try testing.expectEqual(2000, o.read(from, part));
        for (part, whole[@intCast(from * channels)..][0..part.len]) |x, y| try testing.expectApproxEqAbs(y, x, 0.002);
        // Read on from there, up to its end
        try testing.expectEqual(500, o.read(length - 500, part));
    }

    test "Unreal's and an Ogg's are read, from anywhere in them" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try expectSound(try unreal5(a, 2, 30), 2, 30 * 960 - 412);
        try expectSound(try ogg(a, 30), 1, 30 * 960 - 312);

        // Unreal 4's, both with and without how long each packet is
        for ([_]bool{ false, true }) |is_later| {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(a, "UE4OPUS\x00");
            try put(a, &out, u16, 48000);
            try put(a, &out, u32, 30 * 960);
            try put(a, &out, u8, 1);
            try put(a, &out, u16, 30);
            for (try encoded(a, 1, 30)) |data| {
                try put(a, &out, u16, @intCast(data.len));
                if (is_later) try put(a, &out, u16, 960);
                try out.appendSlice(a, data);
            }
            try expectSound(out.items, 1, 30 * 960);
        }
    }

    test "FMOD's first sound is read" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var data: std.ArrayList(u8) = .empty;
        for (try encoded(a, 1, 30)) |packet| {
            try put(a, &data, u16, @intCast(packet.len));
            try data.appendSlice(a, packet);
        }
        // Each starts at a multiple of 32
        try data.appendNTimes(a, 0, 32 - data.items.len % 32);
        const length = 30 * 960 - 400;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "FSB5");
        // Two, and their heads' size, no names, the data's size and Opus
        for ([_]u32{ 1, 2, 21, 0, @intCast(data.items.len + 5), 0x11 }) |x| try put(a, &out, u32, x);
        try out.appendNTimes(a, 0, 32);
        // One that says its channels on their own
        try put(a, &out, u64, (length << 34) | (1 << 5) | 1);
        try put(a, &out, u32, (1 << 25) | (1 << 1));
        try put(a, &out, u8, 1);
        try put(a, &out, u64, data.items.len << 2);
        try out.appendSlice(a, data.items);
        try out.appendSlice(a, "\x03\x00abc");
        try expectSound(out.items, 1, length);
        for (0..200) |len| {
            var o = open(testing.allocator, out.items[0..len]) catch continue;
            o.close();
        }
    }

    test "one that's cut short is read as far as it goes, and what isn't one isn't" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        for ([_][]const u8{ try unreal5(a, 1, 10), try ogg(a, 10) }) |file| for (0..file.len) |len| {
            var o = open(testing.allocator, file[0..len]) catch |err| {
                try testing.expect(err == error.Unreadable or err == error.Unsupported);
                continue;
            };
            defer o.close();
            try testing.expect(o.info.length > 0);
        };
        try testing.expectError(error.Unsupported, open(testing.allocator, "RIFF and so on"));
    }

    test "running out of memory is said" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(a: std.mem.Allocator, file: []const u8) !void {
                var o = try open(a, file);
                o.close();
            }
        }.run, .{try ogg(arena.allocator(), 4)});
    }
};

test {
    _ = tests;
}
