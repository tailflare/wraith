//! A sound being played, read ahead of what's heard. A plugin has it as its `Wraith.Playing`.

const std = @import("std");
const os = @import("lib_os");
const audio = @import("lib_audio");
const wraith = @import("wraith");
const within = @import("../assets/PluginAssets.zig").within;
const Things = @import("../Things.zig");
const Audio = @import("Audio.zig");
const Sound = @import("Sound.zig");
const wasapi = @import("wasapi.zig");
const W = wraith.Wraith;

const Voice = @This();

const log = std.log.scoped(.audio);

/// How many parts are read ahead, each an eighth of a second.
const chunk_count = 10;

/// Its holder's reference, then the list's and its reading task's. A system sound has no `things`.
thing: Things.Thing,

of: *Audio,
source: Source,

// Set by `prepare`
info: audio.Info = undefined,
loop: Loop = undefined,

/// Every chunk's, `chunk_frames` each.
samples: []f32 = &.{},
chunk_frames: usize = 0,

/// A chunk's room to mix in, before it's fitted to two speakers.
mixed: []f32 = &.{},

/// Our thread's.
stream: ?wasapi.Stream = null,

// The rest is under the audio's lock

/// In its list, so it's playing or paused.
is_listed: bool = false,

/// For good.
is_stopped: bool = false,

/// Its `thing` has ended.
is_over: bool = false,

/// Its holder dropped it as it played, so it ends with the sound.
is_dropped: bool = false,

is_paused: bool = false,
loops: bool = false,
volume: f32 = 1,

/// Each layer's.
layers: [Sound.most_channels]f32 = @splat(1),

/// Each layer's as it was last written, with `volume` in it. Null before the first.
was: ?[Sound.most_channels]f32 = null,

/// What's read, oldest first from `first`. Each is kept until it's been heard.
chunks: [chunk_count]Chunk = undefined,
first: usize = 0,
count: usize = 0,

/// The next frame to read.
next: u64 = 0,

/// Everything has been read.
is_read: bool = false,

/// A task is reading.
is_reading: bool = false,

/// Goes up when what's being read is no longer next.
changes: u32 = 0,

// Counted in frames since it started or was last moved
read: u64 = 0,
written: u64 = 0,
heard: u64 = 0,

/// When `heard` was that, in `os.time.nanos`.
heard_at: u64 = 0,

/// Silence written after its end, as stopping cuts off what's still queued.
silence: u32 = 0,

/// Moved since the stream was last emptied.
is_moved: bool = false,

/// `heard` when its speakers last failed.
failed_at: ?u64 = null,

const Source = union(enum) {
    given: Things.Callback(W.Sound),
    system: W.SystemSound,
    file: struct { bytes: []const u8, decoder: audio.Decoder },
};

const Loop = struct {
    start: u64,
    end: u64,

    /// The frame that a run from `at` goes back at.
    fn edgeFrom(l: Loop, at: u64, length: u64) u64 {
        return if (at < l.end) l.end else length;
    }
};

const Chunk = struct {
    /// Its first in the sound.
    at: u64,

    /// Set if it goes back at the loop's end.
    loop: ?Loop,

    /// Its first as `read` counts.
    from: u64,

    len: usize,

    /// Where its frame `n` is in the sound.
    fn placeOf(c: Chunk, n: u64, length: u64) u64 {
        const l = c.loop orelse return c.at + n;
        const edge = l.edgeFrom(c.at, length);
        return if (c.at + n < edge) c.at + n else l.start + (c.at + n - edge) % (l.end - l.start);
    }
};

/// Owns `sound`, even if it fails.
pub fn create(things: *Things, sound: W.Sound, options: W.PlayOptions) !*Voice {
    const x = &things.display.audio;
    const v = x.a.create(Voice) catch |err| {
        sound.drop();
        return err;
    };
    v.* = .{
        .thing = .{ .things = things, .end = end, .destroy = destroy },
        .of = x,
        .source = .{ .given = .init(things, sound) },
        .loops = options.loops,
        .is_paused = options.isPaused,
        .volume = Sound.usable(options.volume),
        .layers = Sound.volumesOf(options.layers.slice()),
    };
    {
        errdefer {
            v.source.given.forget();
            sound.drop();
            x.a.free(v.samples);
            x.a.free(v.mixed);
            x.a.destroy(v);
        }
        const said = sound.info();
        try v.prepare(Sound.infoOf(said) orelse return error.Unsupported, Sound.usableLoop(said.loop.get(), said.length));
        v.next = @min(options.at, v.info.length);
        try things.add(&v.thing);
    }
    // Ending it drops the sound
    errdefer v.thing.drop();
    x.lock.lock();
    defer x.lock.unlock();
    try x.list(v);
    return v;
}

pub fn createSystem(x: *Audio, sound: W.SystemSound) !void {
    const v = try x.a.create(Voice);
    v.* = .{ .thing = .{ .things = undefined, .end = end, .destroy = destroy }, .of = x, .source = .{ .system = sound } };
    // The list has its own
    defer v.thing.unref();
    x.lock.lock();
    defer x.lock.unlock();
    try x.list(v);
}

fn prepare(v: *Voice, info: audio.Info, loop: ?W.SoundLoop) error{OutOfMemory}!void {
    v.info = info;
    v.loop = if (loop) |l| .{ .start = l.start, .end = l.end } else .{ .start = 0, .end = info.length };
    v.chunk_frames = @max(info.rate / 8, 1);
    v.mixed = try v.of.a.alloc(f32, v.chunk_frames * info.mixed().channels);
    v.samples = try v.of.a.alloc(f32, v.chunk_frames * chunk_count * info.channels);
}

fn end(t: *Things.Thing) void {
    const v = t.as(Voice);
    {
        v.of.lock.lock();
        defer v.of.lock.unlock();
        v.is_over = true;
        v.is_stopped = true;
        v.of.wake.set();
    }
    v.source.given.end();
}

fn destroy(t: *Things.Thing) void {
    const v = t.as(Voice);
    const a = v.of.a;
    if (v.source == .file) {
        v.source.file.decoder.close();
        a.free(v.source.file.bytes);
    }
    a.free(v.samples);
    a.free(v.mixed);
    a.destroy(v);
}

// Reading ahead

const Next = struct { chunk: usize, at: u64, loop: ?Loop, changes: u32 };

/// Null once there's enough, which ends the task that reads.
fn nextRead(v: *Voice) ?Next {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    if (!v.wantsReading()) {
        v.is_reading = false;
        return null;
    }
    return .{ .chunk = (v.first + v.count) % chunk_count, .at = v.next, .loop = if (v.loops and v.loop.end > v.loop.start) v.loop else null, .changes = v.changes };
}

fn wantsReading(v: *const Voice) bool {
    return !v.is_stopped and !v.is_read and v.count < chunk_count;
}

/// In a task of its plugin's, or on our thread for a system sound. One at a time.
fn readAhead(v: *Voice) void {
    while (v.nextRead()) |next| {
        const n = v.readChunk(next);
        v.of.lock.lock();
        defer v.of.lock.unlock();
        if (next.changes != v.changes) continue;
        if (n > 0) {
            const chunk: Chunk = .{ .at = next.at, .loop = next.loop, .from = v.read, .len = n };
            v.chunks[next.chunk] = chunk;
            v.count += 1;
            v.read += n;
            v.next = chunk.placeOf(n, v.info.length);
        }
        if (n < v.chunk_frames) v.is_read = true;
        v.of.wake.set();
    }
}

fn readTask(v: *Voice) void {
    defer v.thing.unref();
    v.readAhead();
}

/// How many frames there were, fewer than fit only at its end or if it can't be read.
fn readChunk(v: *Voice, next: Next) usize {
    const channels = v.info.channels;
    const out = v.samples[next.chunk * v.chunk_frames * channels ..][0 .. v.chunk_frames * channels];
    var done: usize = 0;
    var at = next.at;
    var edge = if (next.loop) |l| l.edgeFrom(at, v.info.length) else v.info.length;
    // Where in the chunk it last went back
    var back: ?usize = null;
    while (done < v.chunk_frames) {
        if (at >= edge) {
            const l = next.loop orelse break;
            if (back) |from| {
                // All of a short loop is here already
                const len = (done - from) * channels;
                for (done * channels..out.len) |i| out[i] = out[i - len];
                return v.chunk_frames;
            }
            back = done;
            at = l.start;
            edge = l.end;
            continue;
        }
        const wanted: usize = @intCast(@min(v.chunk_frames - done, edge - at));
        const n = v.readFrames(at, out[done * channels ..][0 .. wanted * channels]);
        done += n;
        at += n;
        if (n < wanted) break;
    }
    return done;
}

fn readFrames(v: *Voice, at: u64, out: []f32) usize {
    const c = switch (v.source) {
        .system => unreachable,
        .file => |*f| return f.decoder.read(at, out),
        .given => |*c| c,
    };
    const Reading = struct { sound: W.Sound, at: u64, out: []f32, channels: usize };
    return within(v.thing.things, c, usize, Sound.errorOf, Reading{ .sound = c.func, .at = at, .out = out, .channels = v.info.channels }, struct {
        fn work(r: Reading) anyerror!usize {
            const blob = try r.sound.read(r.at, r.out.len / r.channels);
            defer blob.owner.drop();
            const bytes = blob.bytes.slice();
            const n = @min(bytes.len / (r.channels * @sizeOf(f32)), r.out.len / r.channels);
            const into = std.mem.sliceAsBytes(r.out[0 .. n * r.channels]);
            @memcpy(into, bytes[0..into.len]);
            return n;
        }
    }.work) catch |err| {
        // It's no trouble if it's being stopped
        if (!c.isOver()) log.warn("can't read a sound {s} plays: {t}", .{ v.thing.things.id, err });
        return 0;
    };
}

// On our thread

/// False once it's over, and out of the list.
pub fn step(v: *Voice) bool {
    if (v.source == .system) v.load() catch return v.leave(true);
    if (v.source == .file) v.readAhead();
    if (v.stream == null and v.isReady()) {
        v.stream = wasapi.Stream.open(v.info.mixed()) catch {
            log.warn("can't play a sound, no speakers found or they refused it", .{});
            return v.leave(true);
        };
    }
    v.of.lock.lock();
    defer v.of.lock.unlock();
    if (v.is_stopped) return v.leaveLocked(false);
    if (v.source == .given and !v.is_reading and v.wantsReading()) {
        v.is_reading = true;
        v.thing.ref();
        if (!v.thing.things.tasks.serve(v, readTask)) {
            v.is_reading = false;
            v.thing.unref();
        }
    }
    const s = if (v.stream) |*s| s else return if (v.is_read and v.count == 0) v.leaveLocked(false) else true;
    const is_on = v.write(s) catch {
        // The player may have changed speakers, so it goes on with the new ones
        s.close();
        v.stream = null;
        if (v.failed_at == v.heard) return v.leaveLocked(true);
        v.failed_at = v.heard;
        v.written = v.heard;
        v.silence = 0;
        v.is_moved = false;
        return true;
    };
    return if (is_on) true else v.leaveLocked(false);
}

fn isReady(v: *Voice) bool {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    return !v.is_stopped and !v.is_paused and v.count > 0;
}

/// Tops up its stream. False once it's all been heard.
fn write(v: *Voice, s: *wasapi.Stream) wasapi.Error!bool {
    if (v.is_moved) try s.empty();
    v.is_moved = false;
    const waiting = try s.waiting();
    v.heard = @min(v.written, v.written + v.silence -| waiting);
    v.heard_at = os.time.nanos();
    while (v.count > 0 and v.chunks[v.first].from + v.chunks[v.first].len <= v.heard) {
        v.first = (v.first + 1) % chunk_count;
        v.count -= 1;
    }
    if (v.is_paused) {
        try s.pause();
        return true;
    }
    const channels = v.info.channels;
    var room = s.room -| waiting;
    while (room > 0) {
        const i = v.chunkAt(v.written) orelse break;
        const c = v.chunks[i];
        const skip: usize = @intCast(v.written - c.from);
        const n: u32 = @intCast(@min(room, c.len - skip));
        const from = v.samples[(i * v.chunk_frames + skip) * channels ..][0 .. n * channels];
        // Fading, as a jump clicks
        var now = v.layers;
        for (&now) |*x| x.* *= v.volume;
        const count = v.info.layers;
        const was = (v.was orelse now)[0..count];
        const to = try s.space(n);
        if (s.stereo) |*stereo| {
            const mixed = v.mixed[0 .. n * stereo.channels];
            audio.mix(from, channels, was, now[0..count], mixed);
            stereo.fold(mixed, to);
        } else audio.mix(from, channels, was, now[0..count], to);
        v.was = now;
        try s.wrote(n);
        v.written += n;
        room -= n;
    }
    const most = v.info.rate / 10;
    if (v.is_read and v.written == v.read) {
        const n = @min(room, most - v.silence);
        if (n > 0) {
            @memset(try s.space(n), 0);
            try s.wrote(n);
            v.silence += n;
        }
        if (v.silence == most and waiting == 0) return false;
    }
    if (v.written > 0) try s.start();
    return true;
}

/// Which chunk has the frame that's counted as `total`.
fn chunkAt(v: *const Voice, total: u64) ?usize {
    for (0..v.count) |n| {
        const i = (v.first + n) % chunk_count;
        const c = v.chunks[i];
        if (total >= c.from and total < c.from + c.len) return i;
    }
    return null;
}

fn leave(v: *Voice, for_good: bool) bool {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    return v.leaveLocked(for_good);
}

/// Takes it out of the list, which has our thread close its stream.
fn leaveLocked(v: *Voice, for_good: bool) bool {
    if (for_good) v.is_stopped = true;
    v.is_listed = false;
    const all = &v.of.voices;
    _ = all.orderedRemove(std.mem.findScalar(*Voice, all.items, v).?);
    // If it's unloading, that ends it
    if (v.is_dropped and !v.is_over) _ = v.thing.things.tasks.serve(v, dropTask);
    return false;
}

/// Drops its sound where its plugin's code can run.
fn dropTask(v: *Voice) void {
    v.thing.things.tasks.runHere(&v.thing, Things.Thing.drop);
}

/// Reads a system sound. It fails if the player turned it off.
fn load(v: *Voice) !void {
    const a = v.of.a;
    const bytes = Audio.systemAlloc(a, v.source.system) orelse return error.NotFound;
    errdefer a.free(bytes);
    var decoder: audio.Decoder = try .open(a, bytes, .wav, .{});
    errdefer decoder.close();
    try v.prepare(decoder.info(), null);
    v.source = .{ .file = .{ .bytes = bytes, .decoder = decoder } };
}

// `Wraith.Playing`

pub fn drop(v: *Voice) void {
    {
        v.of.lock.lock();
        defer v.of.lock.unlock();
        v.is_dropped = v.plays();
        if (v.is_dropped) return;
    }
    v.thing.drop();
}

fn plays(v: *const Voice) bool {
    return v.is_listed and !v.is_stopped and !v.is_paused;
}

pub fn isPlaying(v: *Voice) bool {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    return v.plays();
}

pub fn position(v: *Voice) u64 {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    var total = v.heard;
    // Our thread only looks now and then
    if (v.plays()) total = @min(v.written, total + @as(u64, @intCast(@as(u128, os.time.nanos() -| v.heard_at) * v.info.rate / std.time.ns_per_s)));
    const c = v.chunks[v.chunkAt(total) orelse return v.next];
    return c.placeOf(total - c.from, v.info.length);
}

pub fn seek(v: *Voice, frame: u64) void {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    if (v.is_stopped) return;
    v.next = @min(frame, v.info.length);
    v.changes +%= 1;
    v.first = 0;
    v.count = 0;
    v.read = 0;
    v.written = 0;
    v.heard = 0;
    v.silence = 0;
    v.is_read = false;
    v.is_moved = true;
    v.failed_at = null;
    if (!v.is_listed) v.of.list(v) catch return log.warn("can't play a sound again, out of memory", .{});
    v.of.wake.set();
}

pub fn isPaused(v: *Voice) bool {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    return v.is_paused;
}

pub fn setPaused(v: *Voice, paused: bool) void {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    v.is_paused = paused;
    v.of.wake.set();
}

pub fn setVolume(v: *Voice, volume: f32) void {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    v.volume = Sound.usable(volume);
}

pub fn setLayers(v: *Voice, volumes: []const f32) void {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    v.layers = Sound.volumesOf(volumes);
}

pub fn setLoops(v: *Voice, loops: bool) void {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    if (v.loops == loops) return;
    v.loops = loops;
    // What isn't written yet is read again, as it goes elsewhere now
    v.changes +%= 1;
    if (v.chunkAt(v.written)) |i| {
        const c = &v.chunks[i];
        v.next = c.placeOf(v.written - c.from, v.info.length);
        c.len = @intCast(v.written - c.from);
        const n = (i + chunk_count - v.first) % chunk_count;
        v.count = if (c.len > 0) n + 1 else n;
        v.read = v.written;
    }
    v.is_read = false;
    v.of.wake.set();
}

pub fn stop(v: *Voice) void {
    v.of.lock.lock();
    defer v.of.lock.unlock();
    v.is_stopped = true;
    v.of.wake.set();
}

pub const tests = struct {
    const testing = std.testing;

    /// Each frame's sample is its number, and it counts how often it's dropped.
    pub const Counting = struct {
        length: u64,
        loop: ?W.SoundLoop = null,
        drops: os.atomic.Value(u32) = .init(0),
        runtime: @import("skry_rt_zig").Runtime,

        pub fn info(c: *Counting) W.SoundInfo {
            return .{ .codec = .from("counts"), .rate = 8000, .channels = 1, .length = c.length, .loop = .from(c.loop) };
        }

        pub fn read(c: *Counting, at: u64, count: u64) W.AudioError.Error!wraith.Skry.Blob {
            const n: usize = @intCast(@min(count, c.length -| at));
            const blob = c.runtime.blob(n * 4);
            for (0..n) |i| std.mem.writeInt(u32, @constCast(blob.bytes.slice())[i * 4 ..][0..4], @bitCast(@as(f32, @floatFromInt(at + i))), .little);
            return blob;
        }

        pub fn readAsync(_: *Counting, _: u64, _: u64) wraith.Skry.Promise(wraith.skry.Result(W.AudioError, wraith.Skry.Blob)) {
            return .none;
        }

        pub fn drop(c: *Counting) void {
            _ = c.drops.fetchAdd(1, .acq_rel);
        }
    };

    fn expectFrames(v: *const Voice, chunk: usize, wanted: []const f32) !void {
        try testing.expectEqualSlices(f32, wanted, v.samples[chunk * v.chunk_frames ..][0..wanted.len]);
    }

    /// One nothing plays, whose chunks have 8 frames.
    fn quiet(x: *Audio, decoder: audio.Decoder, loop: ?W.SoundLoop) !Voice {
        var v: Voice = .{ .thing = .{ .things = undefined, .end = end, .destroy = destroy }, .of = x, .source = .{ .file = .{ .bytes = &.{}, .decoder = decoder } } };
        var info = decoder.info();
        info.rate = 64;
        try v.prepare(info, loop);
        // Or moving it has the audio's thread play it
        v.is_listed = true;
        return v;
    }

    /// 12 frames of 0 to 11, in 32768ths.
    fn steps() audio.Decoder {
        const bytes = comptime bytes: {
            var all: [24]u8 = undefined;
            for (0..12) |i| std.mem.writeInt(i16, all[i * 2 ..][0..2], i, .little);
            const copy = all;
            break :bytes copy;
        };
        return .{ .wav = audio.Wav.parse(audio.Wav.made(1, 16, 64, &bytes)) catch unreachable };
    }

    fn samplesOf(comptime frames: []const u8) []const f32 {
        return comptime out: {
            var all: [frames.len]f32 = undefined;
            for (frames, &all) |n, *to| to.* = @as(f32, n) / 32768.0;
            const copy = all;
            break :out &copy;
        };
    }

    test "it's read to its end, or round its loop, and knows where each frame is" {
        const a = testing.allocator;
        var x: Audio = .init(a);
        {
            var v = try quiet(&x, steps(), null);
            defer a.free(v.samples);
            defer a.free(v.mixed);
            v.readAhead();
            try testing.expectEqual(2, v.count);
            try testing.expect(v.is_read);
            try expectFrames(&v, 0, samplesOf(&.{ 0, 1, 2, 3, 4, 5, 6, 7 }));
            try expectFrames(&v, 1, samplesOf(&.{ 8, 9, 10, 11 }));
            try testing.expectEqual(12, v.next);
        }
        {
            var v = try quiet(&x, steps(), .{ .start = 4, .end = 10 });
            defer a.free(v.samples);
            defer a.free(v.mixed);
            v.loops = true;
            v.readAhead();
            try testing.expectEqual(chunk_count, v.count);
            try expectFrames(&v, 1, samplesOf(&.{ 8, 9, 4, 5, 6, 7, 8, 9 }));
            try testing.expectEqual(5, v.chunks[1].placeOf(3, 12));
            // From past the loop it goes to the end first
            v.seek(11);
            v.readAhead();
            try expectFrames(&v, 0, samplesOf(&.{ 11, 4, 5, 6, 7, 8, 9, 4 }));
            // Its loop turned off after 3 were written, so it plays on from there
            v.written = 3;
            v.setLoops(false);
            try testing.expectEqual(6, v.next);
            v.readAhead();
            try testing.expectEqual(2, v.count);
            try expectFrames(&v, 1, samplesOf(&.{ 6, 7, 8, 9, 10, 11 }));
        }
        {
            // A loop that's shorter than a chunk
            var v = try quiet(&x, steps(), .{ .start = 2, .end = 5 });
            defer a.free(v.samples);
            defer a.free(v.mixed);
            v.loops = true;
            v.readAhead();
            try expectFrames(&v, 0, samplesOf(&.{ 0, 1, 2, 3, 4, 2, 3, 4 }));
            try expectFrames(&v, 1, samplesOf(&.{ 2, 3, 4, 2, 3, 4, 2, 3 }));
            try testing.expectEqual(4, v.chunks[1].placeOf(5, 12));
        }
    }
};

test {
    _ = tests;
}
