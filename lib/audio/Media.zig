//! What Windows' Media Foundation decodes, like MP3, AAC, FLAC and WMA. Also the sound of a video.
//! Its times and lengths are only estimates for some, like MP3, so frames are counted by decoding them.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");

const Media = @This();

const com = os.com;
const Win32 = os.sys.Win32;
const F = Win32.Media.MediaFoundation;
const Com = Win32.System.Com;
const HRESULT = Win32.Foundation.HRESULT;

a: std.mem.Allocator,
session: Session,

/// The file, for a new reader.
memory: *Com.IStream,

reader: *F.IMFSourceReader,
info: root.Info,
sample: Sample,

/// Its own.
codec: []const u8,

/// The next frame it gives.
at: u64 = 0,

/// What's decoded and not given yet, from `used` on.
ready: std.ArrayList(f32) = .empty,
used: usize = 0,
has_ended: bool = false,

/// The decoder may not give floats.
const Sample = enum { f32, i16, i24, i32 };

const audio_stream: u32 = @bitCast(@backingInt(F.MF_SOURCE_READER_CONSTANTS.MF_SOURCE_READER_FIRST_AUDIO_STREAM));
const all_streams: u32 = @bitCast(@backingInt(F.MF_SOURCE_READER_CONSTANTS.MF_SOURCE_READER_ALL_STREAMS));

/// Media Foundation, and COM on whatever thread it's used from, for as long as it's needed.
const Session = struct {
    cookie: Com.CO_MTA_USAGE_COOKIE,

    /// Fails on a Windows without it, like the N editions.
    fn begin() error{Unsupported}!Session {
        const startup = F.MFStartup_find() orelse return error.Unsupported;
        if (F.MFCreateSourceReaderFromByteStream_find() == null) return error.Unsupported;
        var s: Session = undefined;
        if (!com.ok(Com.CoIncrementMTAUsage(&s.cookie))) return error.Unsupported;
        errdefer _ = Com.CoDecrementMTAUsage(s.cookie);
        if (!com.ok(startup(F.MF_VERSION, F.MFSTARTUP_LITE))) return error.Unsupported;
        return s;
    }

    fn end(s: Session) void {
        _ = F.MFShutdown();
        _ = Com.CoDecrementMTAUsage(s.cookie);
    }
};

/// Copies `file`, as Windows' own threads read it. Decodes all of it once, for its length.
pub fn open(a: std.mem.Allocator, file: []const u8) root.Error!Media {
    const session: Session = try .begin();
    errdefer session.end();
    const size = std.math.cast(u32, file.len) orelse return error.Unsupported;
    const memory = Win32.UI.Shell.SHCreateMemStream(if (size == 0) null else @constCast(&file[0]), size) orelse return error.OutOfMemory;
    errdefer com.release(memory);
    const reader = try readerOf(memory);
    var m: Media = .{ .a = a, .session = session, .memory = memory, .reader = reader, .info = undefined, .sample = undefined, .codec = "" };
    // It's another by now if it went back
    errdefer com.release(m.reader);
    m.sample = try sampleOf(reader);
    m.codec = try codecOf(a, reader);
    errdefer a.free(m.codec);
    errdefer m.ready.deinit(a);
    // Some only know what they give once they've decoded some
    m.info = try m.infoNow();
    try m.fillOrFail();
    m.info = try m.infoNow();
    while (!m.has_ended) {
        m.info.length += m.left();
        m.at = m.info.length;
        try m.fillOrFail();
    }
    // Windows opens some of what isn't a sound, as one with nothing in it
    if (m.info.length == 0) return error.Unsupported;
    return m;
}

pub fn close(m: *Media) void {
    m.ready.deinit(m.a);
    m.a.free(m.codec);
    com.release(m.reader);
    com.release(m.memory);
    m.session.end();
}

/// As `Decoder.read`.
pub fn read(m: *Media, at: u64, out: []f32) usize {
    if (at >= m.info.length) return 0;
    m.seek(at) catch return 0;
    const channels = m.info.channels;
    var done: usize = 0;
    while (done < out.len) {
        if (m.left() == 0) {
            if (m.has_ended) break;
            m.fill() catch break;
            continue;
        }
        const n = @min(out.len - done, m.ready.items.len - m.used);
        @memcpy(out[done..][0..n], m.ready.items[m.used..][0..n]);
        m.skip(n / channels);
        done += n;
    }
    return done / channels;
}

/// Goes back to the start if `at` is behind, and decodes up to it.
fn seek(m: *Media, at: u64) error{ Failed, OutOfMemory }!void {
    if (at < m.at) {
        // Windows' own way back, `SetCurrentPosition`, can leave the next read waiting forever
        const reader = readerOf(m.memory) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
        const sample = sampleOf(reader) catch {
            com.release(reader);
            return error.Failed;
        };
        com.release(m.reader);
        m.reader = reader;
        m.sample = sample;
        m.ready.clearRetainingCapacity();
        m.used = 0;
        m.has_ended = false;
        m.at = 0;
    }
    while (m.at < at) {
        if (m.left() == 0) {
            if (m.has_ended) return error.Failed;
            try m.fill();
        }
        m.skip(@intCast(@min(at - m.at, m.left())));
    }
}

/// How many frames are ready.
fn left(m: *const Media) usize {
    return (m.ready.items.len - m.used) / m.info.channels;
}

fn skip(m: *Media, frames: usize) void {
    m.used += frames * m.info.channels;
    m.at += frames;
}

fn check(hr: HRESULT) error{Failed}!void {
    if (!com.ok(hr)) return error.Failed;
}

/// At the start of `memory`, with only its sound.
fn readerOf(memory: *Com.IStream) root.Error!*F.IMFSourceReader {
    // Windows' own threads may still read by another reader's place
    var bytes: *Com.IStream = undefined;
    if (!com.ok(memory.Clone(@ptrCast(&bytes)))) return error.OutOfMemory;
    defer com.release(bytes);
    var stream: *F.IMFByteStream = undefined;
    if (!com.ok(F.MFCreateMFByteStreamOnStream(bytes, &stream))) return error.OutOfMemory;
    defer com.release(stream);
    var reader: *F.IMFSourceReader = undefined;
    // Why it can't differs from one time to the next
    if (!com.ok(F.MFCreateSourceReaderFromByteStream(stream, null, &reader))) return error.Unsupported;
    errdefer com.release(reader);
    // A file that has no sound has no such stream
    if (!com.ok(reader.SetStreamSelection(all_streams, os.sys.of(false))) or !com.ok(reader.SetStreamSelection(audio_stream, os.sys.of(true)))) return error.Unsupported;
    return reader;
}

/// Has it give floats, or whole numbers if it can't.
fn sampleOf(reader: *F.IMFSourceReader) root.Error!Sample {
    if (com.ok(setSample(reader, &F.MFAudioFormat_Float))) return .f32;
    if (!com.ok(setSample(reader, &F.MFAudioFormat_PCM))) return error.Unsupported;
    var kind: *F.IMFMediaType = undefined;
    if (!com.ok(reader.GetCurrentMediaType(audio_stream, &kind))) return error.Unsupported;
    defer com.release(kind);
    return switch (numberOf(kind, &F.MF_MT_AUDIO_BITS_PER_SAMPLE)) {
        16 => .i16,
        24 => .i24,
        32 => .i32,
        else => error.Unsupported,
    };
}

fn setSample(reader: *F.IMFSourceReader, sample: *const Guid) HRESULT {
    var kind: *F.IMFMediaType = undefined;
    const hr = F.MFCreateMediaType(&kind);
    if (!com.ok(hr)) return hr;
    defer com.release(kind);
    _ = kind.SetGUID(@constCast(&F.MF_MT_MAJOR_TYPE), @constCast(&F.MFMediaType_Audio));
    _ = kind.SetGUID(@constCast(&F.MF_MT_SUBTYPE), @constCast(sample));
    return reader.SetCurrentMediaType(audio_stream, null, kind);
}

const Guid = @TypeOf(F.MFAudioFormat_Float);

/// 0 if it doesn't say.
fn numberOf(kind: *F.IMFMediaType, key: *const Guid) u32 {
    var n: u32 = 0;
    return if (com.ok(kind.GetUINT32(@constCast(key), &n))) n else 0;
}

/// What it's in, before it's decoded.
fn codecOf(a: std.mem.Allocator, reader: *F.IMFSourceReader) root.Error![]const u8 {
    var kind: *F.IMFMediaType = undefined;
    if (!com.ok(reader.GetNativeMediaType(audio_stream, 0, &kind))) return error.Unsupported;
    defer com.release(kind);
    var is: Guid = undefined;
    if (!com.ok(kind.GetGUID(@constCast(&F.MF_MT_SUBTYPE), &is))) return a.dupe(u8, "");
    for (codecs) |one| if (std.meta.eql(one[0].*, is)) return a.dupe(u8, one[1]);
    // The rest are a WAV's number for it, in one GUID
    return std.fmt.allocPrint(a, "codec 0x{X}", .{is.data1});
}

const codecs = [_]struct { *const Guid, []const u8 }{
    .{ &F.MFAudioFormat_MP3, "MP3" },
    .{ &F.MFAudioFormat_MPEG, "MPEG audio" },
    .{ &F.MFAudioFormat_AAC, "AAC" },
    .{ &F.MFAudioFormat_ADTS, "AAC" },
    .{ &F.MFAudioFormat_FLAC, "FLAC" },
    .{ &F.MFAudioFormat_ALAC, "Apple Lossless" },
    .{ &F.MFAudioFormat_Opus, "Opus" },
    .{ &F.MFAudioFormat_WMAudioV8, "WMA" },
    .{ &F.MFAudioFormat_WMAudioV9, "WMA Pro" },
    .{ &F.MFAudioFormat_WMAudio_Lossless, "WMA Lossless" },
    .{ &F.MFAudioFormat_Dolby_AC3, "Dolby Digital" },
    .{ &F.MFAudioFormat_Dolby_DDPlus, "Dolby Digital Plus" },
    .{ &F.MFAudioFormat_PCM, "PCM" },
    .{ &F.MFAudioFormat_Float, "PCM, floats" },
};

/// All but its length.
fn infoNow(m: *Media) root.Error!root.Info {
    var kind: *F.IMFMediaType = undefined;
    if (!com.ok(m.reader.GetCurrentMediaType(audio_stream, &kind))) return error.Unreadable;
    defer com.release(kind);
    const channels = std.math.cast(u16, numberOf(kind, &F.MF_MT_AUDIO_NUM_CHANNELS)) orelse return error.Unsupported;
    const rate = numberOf(kind, &F.MF_MT_AUDIO_SAMPLES_PER_SECOND);
    if (channels == 0 or rate == 0) return error.Unreadable;
    // One or two are always the usual ones
    return .{ .rate = rate, .channels = channels, .length = 0, .speakers = if (channels > 2) numberOf(kind, &F.MF_MT_AUDIO_CHANNEL_MASK) else 0 };
}

/// Once all that's ready is given, decodes some more, or sets `has_ended`.
fn fill(m: *Media) error{ Failed, OutOfMemory }!void {
    m.ready.clearRetainingCapacity();
    m.used = 0;
    while (m.ready.items.len == 0 and !m.has_ended) {
        var flags: u32 = 0;
        var sample: ?*F.IMFSample = null;
        try check(m.reader.ReadSample(audio_stream, 0, null, &flags, null, @ptrCast(&sample)));
        defer if (sample) |s| com.release(s);
        const said: F.MF_SOURCE_READER_FLAG = @bitCast(flags);
        if (said.MF_SOURCE_READERF_ERROR) return error.Failed;
        if (said.MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) {
            // The channels can't change once they're given
            const now = m.infoNow() catch return error.Failed;
            if (m.info.length != 0 and (now.channels != m.info.channels or now.rate != m.info.rate)) return error.Failed;
        }
        if (sample) |s| try m.take(s);
        if (said.MF_SOURCE_READERF_ENDOFSTREAM) m.has_ended = true;
    }
}

fn fillOrFail(m: *Media) root.Error!void {
    m.fill() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unreadable;
}

fn take(m: *Media, s: *F.IMFSample) error{ Failed, OutOfMemory }!void {
    var buffer: *F.IMFMediaBuffer = undefined;
    try check(s.ConvertToContiguousBuffer(&buffer));
    defer com.release(buffer);
    var data: *u8 = undefined;
    var len: u32 = 0;
    try check(buffer.Lock(&data, null, &len));
    defer _ = buffer.Unlock();
    const bytes = @as([*]const u8, @ptrCast(data))[0..len];
    const size: usize = switch (m.sample) {
        .f32, .i32 => 4,
        .i24 => 3,
        .i16 => 2,
    };
    const out = try m.ready.addManyAsSlice(m.a, bytes.len / size);
    for (out, 0..) |*x, i| {
        const b = bytes[i * size ..];
        x.* = switch (m.sample) {
            .f32 => @bitCast(std.mem.readInt(u32, b[0..4], .little)),
            .i16 => @as(f32, @floatFromInt(std.mem.readInt(i16, b[0..2], .little))) / (1 << 15),
            .i24 => @as(f32, @floatFromInt(std.mem.readInt(i24, b[0..3], .little))) / (1 << 23),
            .i32 => @as(f32, @floatFromInt(std.mem.readInt(i32, b[0..4], .little))) / (1 << 31),
        };
    }
}

const tests = struct {
    const testing = std.testing;
    const rate = 44100;

    /// Two channels that are never the same twice, so a place in it is known by how it sounds.
    fn wave(frame: usize, channel: usize) f32 {
        const t = @as(f64, @floatFromInt(frame)) / rate;
        const base: f64 = if (channel == 0) 300 else 500;
        return @floatCast(0.4 * @sin(2 * std.math.pi * (base * t + 200 * t * t)));
    }

    /// `frames` of `wave`, by Windows' own encoder.
    fn encoded(a: std.mem.Allocator, container: *const Guid, codec: *const Guid, frames: usize, quality: Quality) ![]u8 {
        const session: Session = try .begin();
        defer session.end();
        const memory = Win32.UI.Shell.SHCreateMemStream(null, 0) orelse return error.OutOfMemory;
        defer com.release(memory);
        var stream: *F.IMFByteStream = undefined;
        try check(F.MFCreateMFByteStreamOnStream(memory, &stream));
        defer com.release(stream);
        var options: *F.IMFAttributes = undefined;
        try check(F.MFCreateAttributes(&options, 1));
        defer com.release(options);
        try check(options.SetGUID(@constCast(&F.MF_TRANSCODE_CONTAINERTYPE), @constCast(container)));
        var writer: *F.IMFSinkWriter = undefined;
        try check(F.MFCreateSinkWriterFromURL(null, stream, options, &writer));
        defer com.release(writer);

        const to = try outputOf(codec, quality);
        defer com.release(to);
        var index: u32 = 0;
        try check(writer.AddStream(to, &index));
        var from: *F.IMFMediaType = undefined;
        try check(F.MFCreateMediaType(&from));
        defer com.release(from);
        try check(from.SetGUID(@constCast(&F.MF_MT_MAJOR_TYPE), @constCast(&F.MFMediaType_Audio)));
        try check(from.SetGUID(@constCast(&F.MF_MT_SUBTYPE), @constCast(&F.MFAudioFormat_PCM)));
        for ([_]struct { *const Guid, u32 }{ .{ &F.MF_MT_AUDIO_NUM_CHANNELS, 2 }, .{ &F.MF_MT_AUDIO_SAMPLES_PER_SECOND, rate }, .{ &F.MF_MT_AUDIO_BITS_PER_SAMPLE, 16 }, .{ &F.MF_MT_AUDIO_BLOCK_ALIGNMENT, 4 }, .{ &F.MF_MT_AUDIO_AVG_BYTES_PER_SECOND, rate * 4 } }) |x| try check(from.SetUINT32(@constCast(x[0]), x[1]));
        try check(writer.SetInputMediaType(index, from, null));
        try check(writer.BeginWriting());
        var at: usize = 0;
        while (at < frames) {
            const n: usize = @min(frames - at, rate / 10);
            var buffer: *F.IMFMediaBuffer = undefined;
            try check(F.MFCreateMemoryBuffer(@intCast(n * 4), &buffer));
            defer com.release(buffer);
            var data: *u8 = undefined;
            try check(buffer.Lock(&data, null, null));
            const samples = @as([*]align(1) i16, @ptrCast(data))[0 .. n * 2];
            for (samples, 0..) |*s, i| s.* = @intFromFloat(wave(at + i / 2, i % 2) * 32767);
            _ = buffer.Unlock();
            try check(buffer.SetCurrentLength(@intCast(n * 4)));
            var sample: *F.IMFSample = undefined;
            try check(F.MFCreateSample(&sample));
            defer com.release(sample);
            try check(sample.AddBuffer(buffer));
            try check(sample.SetSampleTime(@intCast(@as(u64, at) * 10_000_000 / rate)));
            try check(sample.SetSampleDuration(@intCast(@as(u64, n) * 10_000_000 / rate)));
            try check(writer.WriteSample(index, sample));
            at += n;
        }
        try check(writer.Finalize());

        var size: u64 = 0;
        try check(memory.Seek(0, .STREAM_SEEK_END, &size));
        try check(memory.Seek(0, .STREAM_SEEK_SET, null));
        const file = try a.alloc(u8, @intCast(size));
        errdefer a.free(file);
        var got: u32 = 0;
        try check(memory.Read(file.ptr, @intCast(file.len), &got));
        try testing.expectEqual(file.len, got);
        return file;
    }

    const Quality = enum { least, most };

    /// What the encoder has for two channels at `rate`.
    fn outputOf(codec: *const Guid, quality: Quality) !*F.IMFMediaType {
        var all: *F.IMFCollection = undefined;
        try check(F.MFTranscodeGetAudioOutputAvailableTypes(@constCast(codec), @bitCast(@as(i32, @bitCast(F.MFT_ENUM_FLAG.MFT_ENUM_FLAG_ALL))), null, &all));
        defer com.release(all);
        var count: u32 = 0;
        try check(all.GetElementCount(&count));
        var best: ?*F.IMFMediaType = null;
        for (0..count) |i| {
            var object: *Com.IUnknown = undefined;
            try check(all.GetElement(@intCast(i), &object));
            defer com.release(object);
            const kind = com.query(F.IMFMediaType, object) orelse continue;
            const speed = numberOf(kind, &F.MF_MT_AUDIO_AVG_BYTES_PER_SECOND);
            // Compressed ones may not say how many bits
            const bits = numberOf(kind, &F.MF_MT_AUDIO_BITS_PER_SAMPLE);
            const fits = numberOf(kind, &F.MF_MT_AUDIO_NUM_CHANNELS) == 2 and numberOf(kind, &F.MF_MT_AUDIO_SAMPLES_PER_SECOND) == rate and (bits == 0 or bits == 16);
            const is_better = if (best) |b| switch (quality) {
                .least => speed < numberOf(b, &F.MF_MT_AUDIO_AVG_BYTES_PER_SECOND),
                .most => speed > numberOf(b, &F.MF_MT_AUDIO_AVG_BYTES_PER_SECOND),
            } else true;
            if (!fits or !is_better) {
                com.release(kind);
                continue;
            }
            if (best) |b| com.release(b);
            best = kind;
        }
        return best orelse error.NoEncoder;
    }

    /// The most that `samples`, from frame `at`, are off `wave` moved by `delay`.
    fn offWave(samples: []const f32, at: usize, delay: usize) f32 {
        var most: f32 = 0;
        for (samples, 0..) |s, i| most = @max(most, @abs(s - wave(at + i / 2 - delay, i % 2)));
        return most;
    }

    /// Reads all of `file`, then that every place in it is as it was then.
    fn expectSeeks(a: std.mem.Allocator, file: []const u8) ![]f32 {
        var m = try open(a, file);
        defer m.close();
        try testing.expectEqual(rate, m.info.rate);
        try testing.expectEqual(2, m.info.channels);
        const length: usize = @intCast(m.info.length);
        const all = try a.alloc(f32, length * 2);
        errdefer a.free(all);
        try testing.expectEqual(length, m.read(0, all));
        for ([_]usize{ length - 100, 0, 1, 1000, length / 2 + 17, length / 2, 5 }) |at| {
            var some: [800]f32 = undefined;
            const n = m.read(at, &some);
            try testing.expectEqual(@min(400, length - at), n);
            try testing.expectEqualSlices(f32, all[at * 2 ..][0 .. n * 2], some[0 .. n * 2]);
        }
        try testing.expectEqual(0, m.read(length, all));
        return all;
    }

    const length_made = rate * 3;

    test "what Windows decodes sounds as it did, and seeks to the frame" {
        const a = testing.allocator;
        for ([_]struct { *const Guid, *const Guid, usize, []const u8 }{
            // An MP3 starts with its encoder's delay
            .{ &F.MFTranscodeContainerType_MP3, &F.MFAudioFormat_MP3, 673, "MP3" },
            .{ &F.MFTranscodeContainerType_MPEG4, &F.MFAudioFormat_AAC, 0, "AAC" },
            .{ &F.MFTranscodeContainerType_ADTS, &F.MFAudioFormat_AAC, 0, "AAC" },
            .{ &F.MFTranscodeContainerType_FLAC, &F.MFAudioFormat_FLAC, 0, "FLAC" },
            .{ &F.MFTranscodeContainerType_ASF, &F.MFAudioFormat_WMAudioV8, 0, "WMA" },
        }) |x| {
            const file = try encoded(a, x[0], x[1], length_made, .most);
            defer a.free(file);
            var m = try open(a, file);
            defer m.close();
            try testing.expectEqualStrings(x[3], m.codec);
            const all = try expectSeeks(a, file);
            defer a.free(all);
            // Encoders fill up their last block
            try testing.expect(all.len / 2 >= length_made and all.len / 2 < length_made + 4096);
            try testing.expect(offWave(all[rate * 2 ..][0 .. rate * 2], rate, x[2]) < 0.02);
        }
    }

    test "an MP3 of more than one bitrate has its real length" {
        const a = testing.allocator;
        const low = try encoded(a, &F.MFTranscodeContainerType_MP3, &F.MFAudioFormat_MP3, length_made, .least);
        defer a.free(low);
        const high = try encoded(a, &F.MFTranscodeContainerType_MP3, &F.MFAudioFormat_MP3, length_made, .most);
        defer a.free(high);
        const file = try std.mem.concat(a, u8, &.{ low, high });
        defer a.free(file);
        const all = try expectSeeks(a, file);
        defer a.free(all);
        try testing.expect(all.len / 2 > length_made * 2 - 2048 and all.len / 2 < length_made * 2 + 8192);
    }

    test "it fits on half of a task's stack" {
        const Task = struct {
            fiber: os.fiber.Fiber = undefined,
            file: []const u8,
            result: anyerror!void = {},

            fn run(fiber: *os.fiber.Fiber) void {
                const t: *@This() = @fieldParentPtr("fiber", fiber);
                t.result = t.decode();
            }

            fn decode(t: *@This()) !void {
                testing.allocator.free(try expectSeeks(testing.allocator, t.file));
            }
        };
        const a = testing.allocator;
        const home: os.fiber.Home = try .enter();
        defer home.leave();
        for ([_][2]*const Guid{ .{ &F.MFTranscodeContainerType_MP3, &F.MFAudioFormat_MP3 }, .{ &F.MFTranscodeContainerType_MPEG4, &F.MFAudioFormat_AAC }, .{ &F.MFTranscodeContainerType_FLAC, &F.MFAudioFormat_FLAC }, .{ &F.MFTranscodeContainerType_ASF, &F.MFAudioFormat_WMAudioV8 } }) |x| {
            const file = try encoded(a, x[0], x[1], length_made, .most);
            defer a.free(file);
            var t: Task = .{ .file = file };
            try t.fiber.init(Task.run, .{ .reserve = 128 << 10 });
            defer t.fiber.deinit();
            t.fiber.resumeHere();
            try t.result;
        }
    }

    test "what isn't a sound, or is cut short" {
        const a = testing.allocator;
        try testing.expectError(error.Unsupported, open(a, ""));
        try testing.expectError(error.Unsupported, open(a, &@as([2000]u8, @splat('S'))));
        try testing.expectError(error.Unsupported, open(a, "SEDB and so on"));
    }
};

test {
    _ = tests;
}
