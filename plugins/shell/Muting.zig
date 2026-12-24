//! The game muted by the player's key, and while it isn't in use or always, as they've set.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const Shell = @import("wraith_shell").Wraith.Shell;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Muting = @This();

const io = @import("shared_builtin").io;

/// How often the focus is looked at, as a game in the background may not be drawing.
const look_ns = 100 * std.time.ns_per_ms;

api: W.Api,
changes: Skry.Owned = .none,

/// What looks at the focus, while that matters.
looking: W.TaskGroup = .none,
heard: atomic.Value(Shell.GameSound) = .init(.always),

/// For what follows.
lock: std.Io.Mutex = .init,
by_key: Skry.Owned = .none,
by_setting: Skry.Owned = .none,
is_looking: bool = false,

pub fn start(m: *Muting) !void {
    m.looking = m.api.tasks().group();
    if (m.looking.table == null) return error.Closing;
    const audio = m.api.settings().of(Shell.Audio);
    m.follow(audio.get());
    m.changes = audio.changed(.init(m, follow));
    if (m.changes.table == null) return error.Closing;
}

/// In a task.
pub fn stop(m: *Muting) void {
    if (m.changes.table != null) m.changes.drop();
    m.changes = .none;
    m.heard.store(.always, .release);
    if (m.looking.table != null) m.looking.drop();
    m.looking = .none;
    for ([_]*Skry.Owned{ &m.by_key, &m.by_setting }) |x| end(x);
}

/// Any thread.
pub fn toggle(m: *Muting) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    const audio = m.api.audio();
    const was_muted = audio.isMuted();
    end(&m.by_key);
    if (was_muted) audio.unmute() else m.by_key = audio.mute();
}

fn end(x: *Skry.Owned) void {
    if (x.table != null) x.drop();
    x.* = .none;
}

fn follow(m: *Muting, to: Shell.Audio) void {
    m.lock.lockUncancelable(io);
    defer m.lock.unlock(io);
    m.heard.store(to.heard, .release);
    // Kept as other settings change, so an unmuted game stays so
    if (to.heard != .never) end(&m.by_setting) else if (m.by_setting.table == null) m.by_setting = m.api.audio().mute();
    if (isByFocus(to.heard) and !m.is_looking) m.is_looking = m.looking.start(.init(m, look));
}

fn isByFocus(heard: Shell.GameSound) bool {
    return heard == .game or heard == .gameOrWraith;
}

/// A task that runs while the focus matters.
fn look(m: *Muting) void {
    var muted: Skry.Owned = .none;
    defer if (muted.table != null) muted.drop();
    var was_away = false;
    while (true) {
        const heard = m.heard.load(.acquire);
        if (!isByFocus(heard)) {
            m.lock.lockUncancelable(io);
            defer m.lock.unlock(io);
            // Changed again in the meantime
            if (isByFocus(m.heard.load(.acquire))) continue;
            m.is_looking = false;
            return;
        }
        // Its window isn't known until it's drawn
        const away = m.api.time().frames().count() > 0 and !isUsed(m.api.windows(), heard);
        // Briefly nothing has the focus when it moves between windows
        if (away and was_away and muted.table == null) muted = m.api.audio().mute();
        if (!away and muted.table != null) {
            muted.drop();
            muted = .none;
        }
        was_away = away;
        if (!m.api.tasks().sleep(look_ns)) return;
    }
}

/// What has to be for it to be heard has the focus.
fn isUsed(windows: W.Windows, heard: Shell.GameSound) bool {
    const front = windows.focused();
    return front != 0 and (heard != .game or front == windows.game());
}
