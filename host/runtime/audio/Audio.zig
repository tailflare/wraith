//! `Wraith.Audio`: plays sounds and mutes the game, on one thread started at first use.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Mute = @import("Mute.zig");
const wasapi = @import("wasapi.zig");
const Wav = @import("Wav.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Audio = @This();

const log = std.log.scoped(.audio);

/// For Windows' own sounds, read on our thread.
const io = std.Io.Threaded.global_single_threaded.io();

/// How often to refill playing sounds. A stream holds half a second.
const fill_ms = 50;

/// How long to wait before trying to mute again, like without speakers.
const retry_ms = 2000;

a: std.mem.Allocator,
mute: Mute,
wake: os.sync.Signal = .{},
stopping: os.atomic.Value(bool) = .init(false),

/// The mute's trouble has been logged. Our thread's.
complained: bool = false,

/// For what follows.
lock: os.sync.Mutex = .{},

/// How many times the game was unmuted, which ends the mutes from before.
unmutes: u32 = 0,

thread: ?os.thread.Thread = null,

/// Only our thread takes them out.
voices: std.ArrayList(*Voice) = .empty,

/// A playing or starting sound.
const Voice = struct {
    /// The list's, and its `Playing`'s if it has one.
    refs: os.atomic.Value(u32),

    /// The owner, for stopping its sounds. Null for system sounds.
    things: ?*Things,

    sound: Given,
    volume: f32,

    /// Finished, or should stop.
    stopped: os.atomic.Value(bool) = .init(false),

    // Our thread's
    wav: Wav = undefined,
    stream: ?wasapi.Stream = null,

    const Given = union(enum) { wav: []u8, system: W.SystemSound };

    fn unref(v: *Voice, a: std.mem.Allocator) void {
        if (v.refs.fetchSub(1, .acq_rel) != 1) return;
        if (v.sound == .wav) a.free(v.sound.wav);
        a.destroy(v);
    }

    /// Reads a system sound. False if there isn't one.
    fn load(v: *Voice, a: std.mem.Allocator) bool {
        if (v.sound != .system) return true;
        // Read first, as `v.sound` is already the new one while it's being set
        const wav = systemAlloc(a, v.sound.system) orelse return false;
        v.sound = .{ .wav = wav };
        return true;
    }

    /// False once it's over.
    fn step(v: *Voice, a: std.mem.Allocator) bool {
        if (v.stopped.load(.acquire)) return false;
        if (v.stream) |*s| return s.fill(&v.wav, v.volume) catch false;
        if (!v.load(a)) return false;
        v.wav = Wav.parse(v.sound.wav) catch return false;
        v.stream = wasapi.Stream.open(&v.wav, v.volume) catch {
            log.warn("can't play a sound, no speakers found or they refused it", .{});
            return false;
        };
        return true;
    }
};

/// Null if the player turned it off.
fn systemAlloc(a: std.mem.Allocator, sound: W.SystemSound) ?[]u8 {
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
        const playing = x.stepAll(false);
        const waits = x.mute.isOn() and !x.mute.hooked and !x.hookMute();
        _ = x.wake.wait(if (playing) fill_ms else if (waits) retry_ms else null);
    }
    _ = x.stepAll(true);
}

/// Whether any are still playing. `stop` ends them all.
fn stepAll(x: *Audio, stop: bool) bool {
    var i: usize = 0;
    while (true) {
        const v = v: {
            x.lock.lock();
            defer x.lock.unlock();
            if (i >= x.voices.items.len) return i > 0;
            break :v x.voices.items[i];
        };
        if (!stop and v.step(x.a)) {
            i += 1;
            continue;
        }
        if (v.stream) |*s| s.close();
        v.stopped.store(true, .release);
        {
            x.lock.lock();
            defer x.lock.unlock();
            _ = x.voices.orderedRemove(i);
        }
        v.unref(x.a);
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

/// Stops what `things` has playing, as its plugin unloads.
pub fn leave(x: *Audio, things: *Things) void {
    x.lock.lock();
    defer x.lock.unlock();
    for (x.voices.items) |v| if (v.things == things) v.stopped.store(true, .release);
    x.wake.set();
}

/// Takes `sound`, unless it fails.
fn start(x: *Audio, things: ?*Things, sound: Voice.Given, volume: f32) error{ OutOfMemory, SystemResources }!*Voice {
    const v = try x.a.create(Voice);
    errdefer x.a.destroy(v);
    v.* = .{ .refs = .init(if (things == null) 1 else 2), .things = things, .sound = sound, .volume = if (volume > 0) volume else 0 };
    x.lock.lock();
    defer x.lock.unlock();
    try x.voices.ensureUnusedCapacity(x.a, 1);
    try x.tell();
    x.voices.appendAssumeCapacity(v);
    return v;
}

/// A plugin's `Things`, as its `Wraith.Audio`.
pub const Api = opaque {
    fn things(p: *Api) *Things {
        return @ptrCast(@alignCast(p));
    }

    pub fn play(p: *Api, wav: []const u8, volume: f32) W.AudioError.Error!W.Sound {
        _ = Wav.parse(wav) catch return error.InvalidSound;
        const made = Playing.create(p.things(), wav, volume) catch return error.Failed;
        return W.Sound.from(made);
    }

    pub fn playSystem(p: *Api, sound: W.SystemSound) void {
        _ = p.things().display.audio.start(null, .{ .system = sound }, 1) catch {};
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

/// A `Wraith.Sound`.
const Playing = struct {
    thing: Things.Thing,
    voice: *Voice,

    fn create(things: *Things, wav: []const u8, volume: f32) !*Playing {
        const x = &things.display.audio;
        const s = try x.a.create(Playing);
        errdefer x.a.destroy(s);
        const copy = try x.a.dupe(u8, wav);
        const voice = x.start(things, .{ .wav = copy }, volume) catch |err| {
            x.a.free(copy);
            return err;
        };
        s.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .voice = voice };
        // After it starts, so if the plugin unloads, either this fails or `leave` sees it
        things.add(&s.thing) catch |err| {
            s.stop();
            voice.unref(x.a);
            return err;
        };
        return s;
    }

    pub fn isPlaying(s: *Playing) bool {
        return !s.voice.stopped.load(.acquire);
    }

    pub fn stop(s: *Playing) void {
        s.voice.stopped.store(true, .release);
        s.thing.things.display.audio.wake.set();
    }

    pub fn drop(s: *Playing) void {
        s.thing.drop();
    }

    /// It plays on. `leave` stops it, if the plugin's unloading.
    fn end(_: *Things.Thing) void {}

    fn destroy(t: *Things.Thing) void {
        const s = t.as(Playing);
        const a = t.things.display.audio.a;
        s.voice.unref(a);
        a.destroy(s);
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

    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    /// A tenth of a second of silence.
    const quiet = Wav.made(1, 16, 8000, &@as([1600]u8, @splat(0)));

    fn till(sound: W.Sound) !void {
        for (0..5000) |_| {
            if (!sound.isPlaying()) return;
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
        try testing.expectError(error.InvalidSound, x.play("not a wav", 1));
        const first = try x.play(quiet, 1);
        const second = try x.play(quiet, 0.5);
        second.stop();
        try testing.expect(!second.isPlaying());
        second.drop();
        try till(first);
        first.drop();
        (try x.play(quiet, 1)).drop();
        _ = try x.play(quiet, 1);
        h.plugins[0].unload();
        try testing.expectError(error.Failed, h.plugins[0].audio().play(quiet, 1));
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
        var v: Voice = .{ .refs = .init(1), .things = null, .sound = .{ .system = .default }, .volume = 1 };
        if (!v.load(a)) return;
        defer a.free(v.sound.wav);
        _ = try Wav.parse(v.sound.wav);
    }
};

test {
    _ = tests;
    _ = Wav;
    _ = Mute;
}
