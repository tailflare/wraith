//! `Wraith.Audio`: opens and plays sounds and mutes the game, on one thread started at first use.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Mute = @import("Mute.zig");
const wasapi = @import("wasapi.zig");
const Sound = @import("Sound.zig");
const Voice = @import("Voice.zig");
const jobs = @import("../jobs.zig");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Audio = @This();

const log = std.log.scoped(.audio);

/// For Windows' own sounds, read on our thread.
const io = std.Io.Threaded.global_single_threaded.io();

/// How often to refill playing sounds. A stream holds four times as much.
const fill_ms = 50;

/// How long to wait before trying to mute again, like without speakers.
const retry_ms = 2000;

a: std.mem.Allocator,
mute: Mute,
wake: os.sync.Signal = .{},
stopping: os.atomic.Value(bool) = .init(false),

/// The mute's trouble has been logged. Our thread's.
complained: bool = false,

/// For what follows, and what each voice says is under it.
lock: os.sync.Mutex = .{},

/// How many times the game was unmuted, which ends the mutes from before.
unmutes: u32 = 0,

thread: ?os.thread.Thread = null,

/// What's playing or paused, each with a reference. Only our thread takes them out.
voices: std.ArrayList(*Voice) = .empty,

/// Null if the player turned it off.
pub fn systemAlloc(a: std.mem.Allocator, sound: W.SystemSound) ?[]u8 {
    const key = switch (sound) {
        .default => "AppEvents\\Schemes\\Apps\\.Default\\.Default\\.Current",
        .info => "AppEvents\\Schemes\\Apps\\.Default\\SystemAsterisk\\.Current",
        .warning => "AppEvents\\Schemes\\Apps\\.Default\\SystemExclamation\\.Current",
        .@"error" => "AppEvents\\Schemes\\Apps\\.Default\\SystemHand\\.Current",
        .question => "AppEvents\\Schemes\\Apps\\.Default\\SystemQuestion\\.Current",
        .notification => "AppEvents\\Schemes\\Apps\\.Default\\SystemNotification\\.Current",
        _ => return null,
    };
    const path = (os.registry.stringAlloc(a, .user, .native, key, "") catch return null) orelse return null;
    defer a.free(path);
    if (path.len == 0) return null;
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| {
        log.warn("can't read {s}: {t}", .{ path, err });
        return null;
    };
}

pub fn init(a: std.mem.Allocator) Audio {
    return .{ .a = a, .mute = .{ .a = a } };
}

/// Once no plugin's left. False if a call never left a hook, and then it stays.
pub fn deinit(x: *Audio) bool {
    x.stopping.store(true, .release);
    if (x.thread) |t| {
        x.wake.set();
        t.join();
    }
    x.voices.deinit(x.a);
    return x.mute.deinit();
}

/// Has our thread look again, starting it if need be. Under the lock.
fn tell(x: *Audio) error{SystemResources}!void {
    if (x.thread == null) x.thread = try os.thread.spawn("Wraith audio", x, run);
    x.wake.set();
}

fn run(x: *Audio) void {
    x.mute.ours.store(std.os.windows.GetCurrentThreadId(), .monotonic);
    const has_com = wasapi.begin();
    defer if (has_com) wasapi.end();
    while (!x.stopping.load(.acquire)) {
        const playing = x.stepAll();
        const waits = x.mute.isOn() and !x.mute.hooked and !x.hookMute();
        _ = x.wake.wait(if (playing) fill_ms else if (waits) retry_ms else null);
    }
    {
        x.lock.lock();
        defer x.lock.unlock();
        for (x.voices.items) |v| v.is_stopped = true;
    }
    _ = x.stepAll();
}

/// Whether any are still playing.
fn stepAll(x: *Audio) bool {
    var playing = false;
    var i: usize = 0;
    while (true) {
        const v = v: {
            x.lock.lock();
            defer x.lock.unlock();
            if (i >= x.voices.items.len) return playing;
            break :v x.voices.items[i];
        };
        if (v.step()) {
            i += 1;
            if (!v.isPaused()) playing = true;
            continue;
        }
        // Here, as one that's moved can be back in the list already
        if (v.stream) |*s| s.close();
        v.stream = null;
        v.thing.unref();
    }
}

/// False if it should be tried again.
fn hookMute(x: *Audio) bool {
    x.mute.install() catch |err| {
        if (!x.complained) log.warn("can't mute the game yet: {t}", .{err});
        x.complained = true;
        return false;
    };
    return true;
}

/// Has our thread play `v`. Under the lock.
pub fn list(x: *Audio, v: *Voice) error{ OutOfMemory, SystemResources, Closing }!void {
    if (v.is_stopped) return error.Closing;
    try x.voices.ensureUnusedCapacity(x.a, 1);
    try x.tell();
    v.thing.ref();
    v.is_listed = true;
    x.voices.appendAssumeCapacity(v);
}

/// A plugin's `Things`, as its `Wraith.Audio`.
pub const Api = opaque {
    fn things(p: *Api) *Things {
        return @ptrCast(@alignCast(p));
    }

    pub fn open(p: *Api, data: Skry.Blob, format: W.SoundFormat, options: W.SoundOptions) Sound.Error!W.Sound {
        return jobs.wait(p.things().tasks, Sound.Error, p.openAsync(data, format, options));
    }

    pub fn openAsync(p: *Api, data: Skry.Blob, format: W.SoundFormat, options: W.SoundOptions) Skry.Promise(Sound.Opened) {
        const tasks = p.things().tasks;
        const made: Sound.Error!*Sound = Sound.create(p.things(), data, format, options) catch |err| Sound.explained(p.things(), err);
        const s = made catch |err| return jobs.now(tasks.runtime, Sound.Opened, err, struct {
            fn run(why: Sound.Error, _: std.mem.Allocator) error{}!Sound.Opened {
                return .from(why);
            }
        }.run);
        return jobs.start(tasks, Sound.Opened, &s.thing, .{s}, struct {
            fn run(x: *Sound, _: std.mem.Allocator) Sound.Opened {
                return .from(x.open());
            }
        }.run);
    }

    pub fn play(p: *Api, sound: W.Sound, options: W.PlayOptions) Sound.Error!W.Playing {
        return .from(Voice.create(p.things(), sound, options) catch |err| return switch (err) {
            error.Unsupported => rt.explain(p.things().tasks.runtime, error.Unsupported, "it has a rate or a number of channels that can't be played", .{}),
            else => Sound.explained(p.things(), err),
        });
    }

    const Encoded = skry.Result(W.AudioError, Skry.Blob);

    pub fn encode(p: *Api, sound: W.Sound, layers: []const f32) Sound.Error!Skry.Blob {
        return Sound.encoded(p.things(), sound, layers);
    }

    pub fn encodeAsync(p: *Api, sound: W.Sound, layers: []const f32) Skry.Promise(Encoded) {
        return jobs.later(p.things().tasks, Encoded, null, .{ p, sound, layers }, struct {
            fn run(x: *Api, given: W.Sound, volumes: []const f32, _: std.mem.Allocator) Encoded {
                return .from(x.encode(given, volumes));
            }
        }.run);
    }

    pub fn playSystem(p: *Api, sound: W.SystemSound) void {
        Voice.createSystem(&p.things().display.audio, sound) catch {};
    }

    pub fn mute(p: *Api) Skry.Owned {
        return .from(Muting.create(p.things()) catch return .none);
    }

    pub fn unmute(p: *Api) void {
        const x = &p.things().display.audio;
        x.lock.lock();
        defer x.lock.unlock();
        x.unmutes +%= 1;
        x.mute.holds.store(0, .release);
    }

    pub fn isMuted(p: *Api) bool {
        return p.things().display.audio.mute.isOn();
    }
};

/// The game silenced for a plugin.
const Muting = struct {
    thing: Things.Thing,

    /// `unmutes` as it began.
    since: u32,

    fn create(things: *Things) !*Muting {
        const x = &things.display.audio;
        const m = try x.a.create(Muting);
        errdefer x.a.destroy(m);
        x.lock.lock();
        defer x.lock.unlock();
        m.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .since = x.unmutes };
        _ = x.mute.holds.fetchAdd(1, .acq_rel);
        errdefer _ = x.mute.holds.fetchSub(1, .acq_rel);
        try x.tell();
        try things.add(&m.thing);
        return m;
    }

    pub fn drop(m: *Muting) void {
        m.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const m = t.as(Muting);
        const x = &t.things.display.audio;
        x.lock.lock();
        defer x.lock.unlock();
        if (m.since == x.unmutes) _ = x.mute.holds.fetchSub(1, .acq_rel);
    }

    fn destroy(t: *Things.Thing) void {
        const m = t.as(Muting);
        t.things.display.audio.a.destroy(m);
    }
};

const tests = struct {
    const hook = @import("host_hook");
    const audio = @import("lib_audio");

    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    /// A tenth of a second of silence.
    const quiet = audio.Wav.made(1, 16, 8000, &@as([1600]u8, @splat(0)));

    const Counting = Voice.tests.Counting;

    fn opened(x: W.Audio) !W.Sound {
        return x.open(.{ .bytes = .from(quiet) }, .wav, .{});
    }

    fn till(playing: W.Playing) !void {
        for (0..5000) |_| {
            if (!playing.isPlaying()) return;
            os.thread.sleepMs(1);
        }
        return error.NeverEnded;
    }

    test "sounds play over each other, stop, play on once dropped, and stop as their plugin unloads" {
        // The machine may have no speakers, which is logged
        testing.log_level = .err;
        defer testing.log_level = .warn;
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const x = h.plugins[0].audio();
        const first = try x.play(try opened(x), .{});
        const second = try x.play(try opened(x), .{ .volume = 0.5 });
        second.stop();
        try testing.expect(!second.isPlaying());
        second.drop();
        try till(first);
        first.drop();
        (try x.play(try opened(x), .{})).drop();
        _ = try x.play(try opened(x), .{ .loops = true });
        h.plugins[0].unload();
        try testing.expectError(error.Failed, opened(h.plugins[0].audio()));
    }

    test "a file opens as a sound, and is written as a WAV" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const x = h.plugins[0].audio();
        try testing.expectError(error.Unreadable, x.open(.{ .bytes = .from("this is some text, not a sound") }, .wav, .{}));
        try testing.expectError(error.Unreadable, x.open(.{ .bytes = .from("RIFF") }, .wav, .{}));
        try testing.expectError(error.Unsupported, x.open(.{ .bytes = .from(quiet) }, .hca, .{}));
        const file = comptime audio.Wav.made(1, 16, 8000, &.{ 0, 0x40, 0, 0xC0, 1, 0 });
        const sound = try x.open(.{ .bytes = .from(file) }, .wav, .{ .loop = .from(W.SoundLoop{ .start = 1, .end = 99 }) });
        defer sound.drop();
        try testing.expectEqual(3, sound.info().length);
        try testing.expectEqualStrings("PCM, 16 bit", sound.info().codec.slice());
        try testing.expectEqual(W.SoundLoop{ .start = 1, .end = 3 }, sound.info().loop.get().?);
        const some = try sound.read(1, 9);
        defer some.owner.drop();
        try testing.expectEqualSlices(f32, &.{ -0.5, 1.0 / 32768.0 }, @alignCast(std.mem.bytesAsSlice(f32, some.bytes.slice())));
        const written = try x.encode(sound, &.{});
        defer written.owner.drop();
        try testing.expectEqualSlices(u8, file, written.bytes.slice());
    }

    test "one's layers are written mixed, as loud as each is" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const x = h.plugins[0].audio();
        // Two of mono: a quarter and an eighth
        const bytes = comptime stereo: {
            const file = audio.Wav.made(1, 16, 8000, &.{ 0, 0x20, 0, 0x10 });
            var all = file[0..file.len].*;
            all[22] = 2;
            all[32] = 4;
            const copy = all;
            break :stereo copy;
        };
        try testing.expectError(error.Unsupported, x.open(.{ .bytes = .from(&bytes) }, .wav, .{ .layers = 3 }));
        const sound = try x.open(.{ .bytes = .from(&bytes) }, .wav, .{ .layers = 2 });
        defer sound.drop();
        try testing.expectEqual(2, sound.info().layers);
        for ([_][]const f32{ &.{}, &.{ 0, 1 }, &.{ 1, 0.5 } }, [_]i16{ 0x3000, 0x1000, 0x2800 }) |volumes, wanted| {
            const written = try x.encode(sound, volumes);
            defer written.owner.drop();
            const file = written.bytes.slice();
            try testing.expectEqual(1, file[22]);
            try testing.expectEqual(wanted, std.mem.readInt(i16, file[file.len - 2 ..][0..2], .little));
        }
    }

    test "a plugin's own sound is dropped once, when it's over or as it unloads" {
        testing.log_level = .err;
        defer testing.log_level = .warn;
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const x = h.plugins[0].audio();
        var over: Counting = .{ .length = 800, .runtime = h.runtime };
        const playing = try x.play(.from(&over), .{});
        playing.drop();
        for (0..5000) |_| {
            if (over.drops.load(.acquire) != 0) break;
            os.thread.sleepMs(1);
        }
        try testing.expectEqual(1, over.drops.load(.acquire));
        var none: Counting = .{ .length = 0, .runtime = h.runtime };
        const nothing = try x.play(.from(&none), .{});
        try till(nothing);
        nothing.drop();
        try testing.expectEqual(1, none.drops.load(.acquire));
        // One that's paused has nobody to resume it
        var paused: Counting = .{ .length = 800, .runtime = h.runtime };
        (try x.play(.from(&paused), .{ .isPaused = true })).drop();
        try testing.expectEqual(1, paused.drops.load(.acquire));
        var endless: Counting = .{ .length = 800, .runtime = h.runtime };
        (try x.play(.from(&endless), .{ .loops = true })).drop();
        h.plugins[0].unload();
        try testing.expectEqual(1, endless.drops.load(.acquire));
        var late: Counting = .{ .length = 800, .runtime = h.runtime };
        try testing.expectError(error.Failed, x.play(.from(&late), .{}));
        try testing.expectEqual(1, late.drops.load(.acquire));
    }

    test "one that's playing pauses, moves and ends, and plays again, where there are speakers" {
        testing.log_level = .err;
        defer testing.log_level = .warn;
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const x = h.plugins[0].audio();
        var sound: Counting = .{ .length = 80000, .loop = .{ .start = 100, .end = 300 }, .runtime = h.runtime };
        const p = try x.play(.from(&sound), .{ .volume = 0, .at = 40, .isPaused = true });
        defer p.drop();
        try testing.expect(!p.isPlaying() and p.isPaused());
        os.thread.sleepMs(100);
        try testing.expectEqual(40, p.position());
        p.setPaused(false);
        for (0..3000) |_| {
            if (!p.isPlaying()) return error.SkipZigTest;
            if (p.position() > 40) break;
            os.thread.sleepMs(1);
        } else return error.NeverHeard;
        p.setPaused(true);
        os.thread.sleepMs(100);
        const at = p.position();
        os.thread.sleepMs(100);
        try testing.expectEqual(at, p.position());
        p.seek(200);
        try testing.expectEqual(200, p.position());
        p.setLoops(true);
        p.setPaused(false);
        for (0..100) |_| {
            os.thread.sleepMs(2);
            const here = p.position();
            try testing.expect(here >= 100 and here <= 300);
        }
        p.setLoops(false);
        p.seek(79000);
        try till(p);
        try testing.expectEqual(80000, p.position());
        p.seek(79000);
        try testing.expect(p.isPlaying());
        try till(p);
    }

    test "the game's muted while anyone has it so, and is back as they unload" {
        testing.log_level = .err;
        defer testing.log_level = .warn;
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const x = h.plugins[0].audio();
        const y = h.plugins[1].audio();
        const first = x.mute();
        const second = y.mute();
        try testing.expect(first.table != null and second.table != null and x.isMuted());
        first.drop();
        try testing.expect(x.isMuted());
        h.plugins[1].unload();
        try testing.expect(!x.isMuted());
        try testing.expect(y.mute().table == null and !x.isMuted());
    }

    test "unmuting ends every mute, and one from before doesn't end a new one" {
        testing.log_level = .err;
        defer testing.log_level = .warn;
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const x = h.plugins[0].audio();
        const y = h.plugins[1].audio();
        const before = x.mute();
        y.unmute();
        try testing.expect(!x.isMuted());
        const after = y.mute();
        before.drop();
        try testing.expect(x.isMuted());
        after.drop();
        try testing.expect(!x.isMuted());
    }

    test "what Windows plays through is hooked, where there are speakers" {
        const Finding = struct {
            m: Mute = .{ .a = testing.allocator },
            result: anyerror!void = error.NoAudio,

            fn run(f: *@This()) void {
                if (!wasapi.begin()) return;
                defer wasapi.end();
                f.result = f.m.install();
            }
        };
        var f: Finding = .{};
        (try os.thread.spawn("Finding", &f, Finding.run)).join();
        const clear = f.m.deinit();
        try testing.expect(hook.deinit() and clear);
        f.result catch |err| return if (err == error.NoAudio) error.SkipZigTest else err;
        try testing.expect(f.m.hooked);
    }

    test "a system sound is read, or there's none" {
        const a = std.testing.allocator;
        const file = systemAlloc(a, .default) orelse return;
        defer a.free(file);
        var d: audio.Decoder = try .open(a, file, .wav, .{});
        d.close();
    }
};

test {
    _ = tests;
    _ = Voice;
    _ = Mute;
}
