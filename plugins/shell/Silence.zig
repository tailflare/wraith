//! Something of the game's that's off while it isn't in use, or always, as the player has it.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const When = @import("wraith_shell").Wraith.Shell.When;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Silence = @This();

const io = @import("shared_builtin").io;

/// How often the focus is looked at, as a game in the background may not be drawing.
const look_ns = 100 * std.time.ns_per_ms;

api: W.Api,

/// Turns it off till what's returned is dropped.
hold: *const fn (api: W.Api) Skry.Owned,

/// What looks at the focus, while that matters.
looking: W.TaskGroup = .none,

when: atomic.Value(When) = .init(.always),

/// For what follows.
lock: std.Io.Mutex = .init,
never: Skry.Owned = .none,
is_looking: bool = false,

pub fn start(s: *Silence, when: When) !void {
    s.looking = s.api.tasks().group();
    if (s.looking.table == null) return error.Closing;
    s.follow(when);
}

/// In a task.
pub fn stop(s: *Silence) void {
    s.when.store(.always, .release);
    s.looking.drop();
    s.looking = .none;
    end(&s.never);
}

pub fn end(x: *Skry.Owned) void {
    x.drop();
    x.* = .none;
}

pub fn follow(s: *Silence, when: When) void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    s.when.store(when, .release);
    // Held as other settings change, so an unmuted game stays so
    if (when != .never) end(&s.never) else if (s.never.table == null) s.never = s.hold(s.api);
    if (isByFocus(when) and !s.is_looking) s.is_looking = s.looking.start(.init(s, look));
}

fn isByFocus(when: When) bool {
    return when == .game or when == .gameOrWraith;
}

/// A task that runs while the focus matters.
fn look(s: *Silence) void {
    var held: Skry.Owned = .none;
    defer held.drop();
    var was_away = false;
    while (true) {
        const when = s.when.load(.acquire);
        if (!isByFocus(when)) {
            s.lock.lockUncancelable(io);
            defer s.lock.unlock(io);
            // Changed again in the meantime
            if (isByFocus(s.when.load(.acquire))) continue;
            s.is_looking = false;
            return;
        }
        // Its window isn't known until it's drawn
        const away = s.api.time().frames().count() > 0 and !isUsed(s.api.windows(), when);
        // Briefly nothing has the focus when it moves between windows
        if (away and was_away and held.table == null) held = s.hold(s.api);
        if (!away and held.table != null) end(&held);
        was_away = away;
        if (!s.api.tasks().sleep(look_ns)) return;
    }
}

/// What has to be for it to be on has the focus.
fn isUsed(windows: W.Windows, when: When) bool {
    const front = windows.focused();
    return front != 0 and (when != .game or front == windows.game());
}
