//! The game muted by the player's key, and while it isn't in use or always, as they've set.

const std = @import("std");
const wraith = @import("wraith");
const Shell = @import("wraith_shell").Wraith.Shell;
const Silence = @import("Silence.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Muting = @This();

const io = @import("shared_builtin").io;

api: W.Api,
silence: Silence,
changes: Skry.Owned = .none,

/// For `by_key`.
lock: std.Io.Mutex = .init,
by_key: Skry.Owned = .none,

pub fn init(api: W.Api) Muting {
    return .{ .api = api, .silence = .{ .api = api, .hold = mute } };
}

fn mute(api: W.Api) Skry.Owned {
    return api.audio().mute();
}

pub fn start(m: *Muting) !void {
    const audio = m.api.settings().of(Shell.Audio);
    try m.silence.start(audio.get().heard);
    m.changes = audio.changed(.init(m, follow));
    if (m.changes.table == null) return error.Closing;
}

/// In a task.
pub fn stop(m: *Muting) void {
    Silence.end(&m.changes);
    m.silence.stop();
    Silence.end(&m.by_key);
}

/// Any thread.
pub fn toggle(m: *Muting) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const audio = m.api.audio();
    const was_muted = audio.isMuted();
    Silence.end(&m.by_key);
    if (was_muted) audio.unmute() else m.by_key = audio.mute();
}

fn follow(m: *Muting, to: Shell.Audio) void {
    m.silence.follow(to.heard);
}
