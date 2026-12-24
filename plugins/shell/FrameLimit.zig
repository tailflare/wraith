//! The player's frame rate limits, always and in the background, and what lowers input lag.

const std = @import("std");
const wraith = @import("wraith");
const Saved = @import("wraith_shell").Wraith.Shell;
const atomic = @import("lib_atomic");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const FrameLimit = @This();

const io = @import("shared_builtin").io;

api: W.Api,
changes: Skry.Owned = .none,
frames: Skry.Owned = .none,

/// There's a limit in the background, so each frame looks whether that's where the game is.
looks: atomic.Value(bool) = .init(false),

/// Over what follows.
lock: std.Io.Mutex = .init,
always: Limit = .{},
background: Limit = .{},
wanted: f64 = 0,
late: Skry.Owned = .none,
queue: Skry.Owned = .none,
queued: u32 = 0,

const Limit = struct {
    fps: f64 = 0,
    held: Skry.Owned = .none,

    /// 0 for none.
    fn set(l: *Limit, api: W.Api, fps: f64) void {
        if (fps == l.fps) return;
        l.held.drop();
        l.fps = fps;
        l.held = if (fps > 0) api.time().pacing().limit(fps) else .none;
    }
};

pub fn start(f: *FrameLimit) !void {
    const display = f.api.settings().of(Saved.Display);
    f.follow(display.get());
    f.changes = display.changed(.init(f, follow));
    f.frames = f.api.phases().on(W.DrawUi, .init(f, look));
    if (f.changes.table == null or f.frames.table == null) return error.Closing;
}

/// In a task.
pub fn stop(f: *FrameLimit) void {
    inline for (.{ &f.changes, &f.frames, &f.always.held, &f.background.held, &f.late, &f.queue }) |x| {
        x.drop();
        x.* = .none;
    }
}

fn follow(f: *FrameLimit, to: Saved.Display) void {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    f.always.set(f.api, to.frameLimit);
    f.wanted = to.backgroundLimit;
    f.looks.store(f.wanted > 0, .release);
    if (f.wanted == 0) f.background.set(f.api, 0);
    const pacing = f.api.time().pacing();
    if (to.startsLate != (f.late.table != null)) {
        if (to.startsLate) {
            f.late = pacing.startLate();
        } else {
            f.late.drop();
            f.late = .none;
        }
    }
    if (to.framesQueued == f.queued) return;
    f.queue.drop();
    f.queued = to.framesQueued;
    f.queue = if (f.queued > 0) pacing.queue(f.queued) else .none;
}

/// Each frame, as Windows says who's in front only when asked.
fn look(f: *FrameLimit) void {
    if (!f.looks.load(.acquire)) return;
    const windows = f.api.windows();
    // It may have no window yet
    const is_behind = windows.game() != 0 and windows.focused() == 0;
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    f.background.set(f.api, if (is_behind) f.wanted else 0);
}
