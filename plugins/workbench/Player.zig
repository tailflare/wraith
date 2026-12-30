//! Plays an asset's sound, one at a time. The tool's thread's.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const Saved = @import("wraith_workbench").Wraith.Workbench.SoundPlayer;
const Shared = @import("Shared.zig");
const Sound = @import("panels/assets/Sound.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Player = @This();

const Asking = @TypeOf(@as(W.Assets, undefined).soundAsync(0, 0));

api: W.Api,

/// The one that's playing, paused or being opened.
of: ?*Sound = null,

asking: ?Asking = null,

/// `none` until it's open.
playing: W.Playing = .none,

/// Has the game muted.
muted: Skry.Owned = .none,

/// Each frame, seen or not.
pub fn follow(p: *Player) void {
    const s = p.of orelse return;
    if (lib_view.answered(&p.asking)) |got| p.take(s, got) catch |err| {
        p.stop();
        return s.failed(Shared.whyFrom(p.api, err));
    };
    if (p.asking != null) return;
    if (!p.playing.isPlaying() and !p.playing.isPaused()) {
        p.stop();
        s.at = 0;
        return;
    }
    p.mute();
}

fn take(p: *Player, s: *Sound, got: anyerror!W.Sound) !void {
    p.playing = try p.api.audio().play(try got, .{ .layers = .from(s.volumes()), .volume = p.saved().volume, .loops = s.isLooping(), .at = s.at });
}

fn mute(p: *Player) void {
    const mutes = p.playing.isPlaying() and p.saved().mutesGame;
    if (mutes == (p.muted.table != null)) return;
    p.muted.drop();
    p.muted = if (mutes) p.api.audio().mute() else .none;
}

/// Plays `s` from where it is, in place of any other.
pub fn play(p: *Player, s: *Sound) void {
    const file = s.file() orelse return;
    if (p.has(s)) {
        if (p.asking == null) p.playing.setPaused(false);
        return;
    }
    p.stop();
    const x = p.api.assets().soundAsync(file.number, file.item);
    if (x.table == null) return;
    p.asking = x;
    p.of = s;
}

/// Pauses whichever it is.
pub fn pause(p: *Player) void {
    if (p.asking != null) return p.stop();
    if (p.of == null) return;
    p.playing.setPaused(true);
    p.mute();
}

/// If it's `s`, there or not.
pub fn drop(p: *Player, s: *const Sound) void {
    if (p.has(s)) p.stop();
}

fn stop(p: *Player) void {
    if (p.asking) |x| x.drop();
    p.asking = null;
    if (p.playing.table != null) p.playing.stop();
    p.playing.drop();
    p.playing = .none;
    p.muted.drop();
    p.muted = .none;
    p.of = null;
}

pub fn deinit(p: *Player) void {
    p.stop();
}

fn has(p: *const Player, s: *const Sound) bool {
    return p.of == s;
}

/// Or about to be.
pub fn isPlaying(p: *const Player, s: *const Sound) bool {
    return p.has(s) and (p.asking != null or p.playing.isPlaying());
}

/// Null if it's not `s`, or isn't open yet.
pub fn position(p: *const Player, s: *const Sound) ?u64 {
    return if (p.has(s) and p.playing.table != null) p.playing.position() else null;
}

pub fn seek(p: *Player, s: *const Sound, to: u64) void {
    if (p.has(s) and p.playing.table != null) p.playing.seek(to);
}

pub fn setLoops(p: *Player, s: *const Sound, on: bool) void {
    if (p.has(s) and p.playing.table != null) p.playing.setLoops(on);
}

pub fn setLayers(p: *Player, s: *const Sound, to: []const f32) void {
    if (p.has(s) and p.playing.table != null) p.playing.setLayers(to);
}

pub fn saved(p: *const Player) Saved {
    return p.api.settings().of(Saved).get();
}

pub fn setVolume(p: *Player, to: f32) void {
    var now = p.saved();
    now.volume = to;
    p.api.settings().of(Saved).set(now);
    if (p.playing.table != null) p.playing.setVolume(to);
}

pub fn setMutesGame(p: *Player, on: bool) void {
    var now = p.saved();
    now.mutesGame = on;
    p.api.settings().of(Saved).set(now);
}

const tests = struct {
    test "stopped with nothing playing" {
        var p: Player = .{ .api = .none };
        p.stop();
        p.pause();
        try std.testing.expectEqual(null, p.of);
    }
};

test {
    _ = tests;
}
