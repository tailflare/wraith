//! A lock, an allocator and promise waiting for scripts, using what Wraith gives its plugin.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const W = wraith.Wraith;

pub const Heap = @import("shared_builtin").Heap;

/// One task at a time, the rest parked. Off a task it blocks the thread.
pub const Lock = struct {
    tasks: W.Tasks,

    /// 0 free, 1 held, 2 held with someone waiting.
    state: atomic.Value(u32) = .init(0),

    pub fn lock(l: *Lock) void {
        if (l.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
        while (l.state.swap(2, .acquire) != 0) _ = l.tasks.futexWait(&l.state.raw, 2, -1, false);
    }

    pub fn unlock(l: *Lock) void {
        if (l.state.swap(0, .release) == 2) l.tasks.futexWake(&l.state.raw, 1);
    }
};

/// For a few instructions, from any thread.
pub const SpinLock = atomic.SpinLock;

/// Parks this task until `p` settles. False if cancelled, which also cancels `p` and the task's next wait.
pub fn settled(tasks: W.Tasks, p: anytype) bool {
    if (p.settled()) return true;
    var w: Waiting = .{ .tasks = tasks };
    p.then(.owned(&w, Waiting.ready, Waiting.gone), .none);
    defer {
        // The last the settling thread touches
        while (w.done.load(.acquire) == 0) _ = tasks.futexWait(&w.done.raw, 0, 100_000, false);
    }
    while (w.word.load(.acquire) == 0) {
        if (tasks.futexWait(&w.word.raw, 0, -1, true)) continue;
        _ = p.cancel();
        tasks.recancel();
        return false;
    }
    return true;
}

const Waiting = struct {
    tasks: W.Tasks,
    word: atomic.Value(u32) = .init(0),

    /// Set without waking, as the plugin may already be closing.
    done: atomic.Value(u32) = .init(0),

    fn ready(w: *Waiting) void {
        w.word.store(1, .release);
        w.tasks.futexWake(&w.word.raw, 1);
    }

    fn gone(w: *Waiting) void {
        w.done.store(1, .release);
    }
};
