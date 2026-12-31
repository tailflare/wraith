//! A `Wraith.Sound` of a file, decoded as it's read.

const std = @import("std");
const audio = @import("lib_audio");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const jobs = @import("../jobs.zig");
const Things = @import("../Things.zig");
const Bytes = @import("../files/Bytes.zig");
const within = @import("../assets/PluginAssets.zig").within;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Sound = @This();

const Allocator = std.mem.Allocator;
pub const Error = W.AudioError.Error;
const Read = skry.Result(W.AudioError, Skry.Blob);
pub const Opened = skry.Result(W.AudioError, W.Sound);

/// Holds what the decoders use.
const gpa = usage.heap.named("sounds");

thing: Things.Thing,

/// The file, which the decoder reads.
blob: Skry.Blob,

format: W.SoundFormat,
options: W.SoundOptions,

/// For the decoder and `is_over`.
lock: std.Io.Mutex = .init,

/// Null until `open`.
decoder: ?audio.Decoder = null,

/// A copy, as the decoder's goes first.
codec: []const u8 = "",

is_over: bool = false,

/// Shares `data`, or copies it if nothing owns it. `open` it next.
pub fn create(things: *Things, data: Skry.Blob, format: W.SoundFormat, options: W.SoundOptions) error{ OutOfMemory, Closing }!*Sound {
    const s = try gpa.create(Sound);
    errdefer gpa.destroy(s);
    s.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .blob = things.tasks.runtime.share(data), .format = format, .options = options };
    if (s.blob.owner.table == null) return error.OutOfMemory;
    errdefer Bytes.dropBlob(s.blob);
    try things.add(&s.thing);
    return s;
}

/// Drops it if it can't be.
pub fn open(s: *Sound) Error!W.Sound {
    s.openDecoder() catch |err| {
        const why = explained(s.thing.things, err);
        s.drop();
        return why;
    };
    return .from(s);
}

fn openDecoder(s: *Sound) error{ OutOfMemory, Unreadable, Unsupported, Closing }!void {
    const io = Bytes.ioOf(s.thing.things);
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (s.is_over) return error.Closing;
    s.decoder = try .open(gpa, s.blob.bytes.slice(), decoderOf(s.format) orelse return error.Unsupported, .{ .layers = s.options.layers, .speakers = s.options.speakers });
    s.codec = try gpa.dupe(u8, s.decoder.?.codec());
}

/// Null for one from a later API.
fn decoderOf(format: W.SoundFormat) ?audio.Decoder.Kind {
    return switch (format) {
        .wav => .wav,
        .ogg => .vorbis,
        .opus => .opus,
        .mp3, .aac, .flac, .wma => .media,
        .hca => .{ .vgmstream = "hca" },
        .adx => .{ .vgmstream = "adx" },
        .awb => .{ .vgmstream = "awb" },
        .fsb => .{ .vgmstream = "fsb" },
        .wem => .{ .vgmstream = "wem" },
        .bink => .{ .vgmstream = "binka" },
        _ => null,
    };
}

/// Waits for a read that's running.
fn end(t: *Things.Thing) void {
    const s = t.as(Sound);
    const io = Bytes.ioOf(t.things);
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    s.is_over = true;
    if (s.decoder) |*d| d.close();
    Bytes.dropBlob(s.blob);
}

fn destroy(t: *Things.Thing) void {
    const s = t.as(Sound);
    gpa.free(s.codec);
    gpa.destroy(s);
}

/// `loop` if it fits in a sound of `length`.
pub fn usableLoop(loop: ?W.SoundLoop, length: u64) ?W.SoundLoop {
    const l = loop orelse return null;
    const last = @min(l.end, length);
    return if (l.start < last) .{ .start = l.start, .end = last } else null;
}

pub fn errorOf(err: anyerror) Error {
    return switch (err) {
        error.Unreadable => error.Unreadable,
        error.Unsupported => error.Unsupported,
        else => error.Failed,
    };
}

/// Why a call here failed.
pub fn explained(things: *Things, err: anyerror) Error {
    const r = things.tasks.runtime;
    return switch (err) {
        error.Unreadable => rt.explain(r, error.Unreadable, "it's damaged, cut short, or not in the format it's said to be", .{}),
        error.Unsupported => rt.explain(r, error.Unsupported, "there's no decoder for what's in it", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Closing => rt.explain(r, error.Failed, "the plugin's unloading", .{}),
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
}

// `Wraith.Sound`

pub fn drop(s: *Sound) void {
    s.thing.drop();
}

pub fn info(s: *Sound) W.SoundInfo {
    // It's only handed out once it's open, and stays there till it's freed
    const it = s.decoder.?.info();
    return .{ .codec = .from(s.codec), .rate = it.rate, .channels = it.channels, .length = it.length, .speakers = it.speakers, .loop = .from(usableLoop(s.options.loop.get() orelse if (it.loop) |l| .{ .start = l.start, .end = l.end } else null, it.length)), .layers = it.layers };
}

pub fn read(s: *Sound, at: u64, count: u64) Error!Skry.Blob {
    const things = s.thing.things;
    const io = Bytes.ioOf(things);
    s.thing.ref();
    defer s.thing.unref();
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (s.is_over) return rt.explain(things.tasks.runtime, error.Failed, "the sound was dropped", .{});
    const d = &s.decoder.?;
    const it = d.info();
    const size = @as(usize, it.channels) * @sizeOf(f32);
    const n = @min(count, it.length -| at);
    var blob = Bytes.emptyBlob(things, n * size) catch return explained(things, error.OutOfMemory);
    errdefer blob.owner.drop();
    const bytes = @constCast(blob.bytes.slice());
    // It's as aligned as any allocation
    const samples: []f32 = @alignCast(std.mem.bytesAsSlice(f32, bytes));
    const got = d.read(at, samples);
    if (got == 0 and n > 0) return explained(things, error.Unreadable);
    blob.bytes = .from(bytes[0 .. got * size]);
    return blob;
}

pub fn readAsync(s: *Sound, at: u64, count: u64) Skry.Promise(Read) {
    return jobs.start(s.thing.things.tasks, Read, &s.thing, .{ s, at, count }, struct {
        fn run(x: *Sound, from: u64, n: u64, _: Allocator) Read {
            return .from(x.read(from, n));
        }
    }.run);
}

/// `given` by `maker`'s plugin, as `to`'s own. Runs as `maker`, which can't unload meanwhile.
pub fn handOver(given: W.Sound, maker: *Things, to: *Things) !W.Sound {
    if (given.table != &W.Sound.Impl(Sound).table) return Lent.create(given, maker, to);
    defer given.drop();
    const from: *Sound = @ptrCast(@alignCast(given.self));
    // It decodes on its own, so neither waits for the other
    const s = try create(to, from.blob, from.format, from.options);
    s.openDecoder() catch |err| {
        s.drop();
        return err;
    };
    return .from(s);
}

/// A plugin's own sound, lent to another till either's gone.
const Lent = struct {
    thing: Things.Thing,

    /// With a reference to its `thing`.
    by: *Lender,

    /// Its codec is a copy.
    said: W.SoundInfo,

    /// The end of its plugin's, which ends with that plugin.
    const Lender = struct {
        thing: Things.Thing,
        sound: Things.Callback(W.Sound),

        fn end(t: *Things.Thing) void {
            t.as(Lender).sound.end();
        }

        fn destroy(t: *Things.Thing) void {
            gpa.destroy(t.as(Lender));
        }
    };

    /// Owns `given`, even if it fails.
    fn create(given: W.Sound, maker: *Things, to: *Things) !W.Sound {
        const by = by: {
            errdefer given.drop();
            const by = try gpa.create(Lender);
            errdefer gpa.destroy(by);
            by.* = .{ .thing = .{ .things = maker, .end = Lender.end, .destroy = Lender.destroy }, .sound = .init(maker, given) };
            errdefer by.sound.forget();
            try maker.add(&by.thing);
            break :by by;
        };
        // Ending it drops the sound
        errdefer by.thing.drop();
        const l = try gpa.create(Lent);
        errdefer gpa.destroy(l);
        l.* = .{ .thing = .{ .things = to, .end = Lent.end, .destroy = Lent.destroy }, .by = by, .said = given.info() };
        const codec = try gpa.dupe(u8, l.said.codec.slice());
        errdefer gpa.free(codec);
        l.said.codec = .from(codec);
        try to.add(&l.thing);
        by.thing.ref();
        return .from(l);
    }

    fn end(t: *Things.Thing) void {
        const l = t.as(Lent);
        // If its plugin's gone, so is the sound
        within(t.things, &l.by.sound, void, errorOf, l.by, struct {
            fn work(by: *Lender) anyerror!void {
                by.thing.drop();
            }
        }.work) catch {};
    }

    fn destroy(t: *Things.Thing) void {
        const l = t.as(Lent);
        l.by.thing.unref();
        gpa.free(l.said.codec.slice());
        gpa.destroy(l);
    }

    // `Wraith.Sound`

    pub fn drop(l: *Lent) void {
        l.thing.drop();
    }

    pub fn info(l: *Lent) W.SoundInfo {
        return l.said;
    }

    pub fn read(l: *Lent, at: u64, count: u64) Error!Skry.Blob {
        const things = l.thing.things;
        l.thing.ref();
        defer l.thing.unref();
        const Reading = struct { sound: W.Sound, runtime: rt.Runtime, at: u64, count: u64 };
        return within(things, &l.by.sound, Skry.Blob, errorOf, Reading{ .sound = l.by.sound.func, .runtime = things.tasks.runtime, .at = at, .count = count }, struct {
            fn work(r: Reading) anyerror!Skry.Blob {
                const blob = try r.sound.read(r.at, r.count);
                defer Bytes.dropBlob(blob);
                // Its plugin's own kind is copied, as it may unload first
                const ours = r.runtime.share(blob);
                return if (ours.owner.table == null) error.OutOfMemory else ours;
            }
        }.work);
    }

    pub fn readAsync(l: *Lent, at: u64, count: u64) Skry.Promise(Read) {
        return jobs.start(l.thing.things.tasks, Read, &l.thing, .{ l, at, count }, struct {
            fn run(x: *Lent, from: u64, n: u64, _: Allocator) Read {
                return .from(x.read(from, n));
            }
        }.run);
    }
};

/// The most channels one can have.
pub const most_channels = 32;

/// Null if it can't be played.
pub fn infoOf(said: W.SoundInfo) ?audio.Info {
    if (said.channels == 0 or said.channels > most_channels or said.rate == 0 or said.rate > 1_000_000) return null;
    if (said.layers == 0 or said.channels % said.layers != 0) return null;
    return .{ .rate = said.rate, .channels = @intCast(said.channels), .length = said.length, .speakers = said.speakers, .layers = @intCast(said.layers) };
}

/// Each layer's, 1 for those `given` doesn't have.
pub fn volumesOf(given: []const f32) [most_channels]f32 {
    var out: [most_channels]f32 = @splat(1);
    for (given[0..@min(given.len, out.len)], out[0..@min(given.len, out.len)]) |from, *to| to.* = usable(from);
    return out;
}

pub fn usable(volume: f32) f32 {
    return if (volume > 0) volume else 0;
}

/// All of `sound` as a WAV.
pub fn encoded(things: *Things, sound: W.Sound, layers: []const f32) Error!Skry.Blob {
    const whole = infoOf(sound.info()) orelse return explained(things, error.Unsupported);
    const volumes = volumesOf(layers);
    var it = whole.mixed();
    const size = audio.Wav.sizeOf(it) catch return rt.explain(things.tasks.runtime, error.Unsupported, "it's over the 4 GB a WAV can have", .{});
    var blob = Bytes.emptyBlob(things, size) catch return explained(things, error.OutOfMemory);
    errdefer blob.owner.drop();
    const file = @constCast(blob.bytes.slice());
    const samples = file[audio.Wav.headSize(it)..];
    const frame = @as(usize, it.channels) * @sizeOf(i16);
    var done: u64 = 0;
    while (done < it.length) {
        const some = try sound.read(done, @min(it.length - done, 1 << 16));
        defer Bytes.dropBlob(some);
        const n: usize = @intCast(@min(some.bytes.slice().len / (@as(usize, whole.channels) * @sizeOf(f32)), it.length - done));
        if (n == 0) break;
        const all = some.bytes.slice()[0 .. n * whole.channels * @sizeOf(f32)];
        const mixed = gpa.alloc(f32, n * it.channels) catch return explained(things, error.OutOfMemory);
        defer gpa.free(mixed);
        audio.mix(std.mem.bytesAsSlice(f32, all), whole.channels, volumes[0..whole.layers], volumes[0..whole.layers], mixed);
        audio.Wav.encode(std.mem.sliceAsBytes(mixed), samples[@intCast(done * frame)..]);
        done += n;
    }
    // It can turn out shorter than it said
    it.length = done;
    audio.Wav.writeHead(it, file);
    blob.bytes = .from(file[0..@intCast(audio.Wav.sizeOf(it) catch unreachable)]);
    return blob;
}
