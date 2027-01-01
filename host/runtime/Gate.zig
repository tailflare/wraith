//! Counts calls into something, so closing waits for them and it can be freed after.

const std = @import("std");
const os = @import("lib_os");
const Fibers = @import("host_fibers").Fibers;

const Gate = @This();

/// Calls inside, plus `closed`. A futex for `close`.
state: os.atomic.Value(u32) = .init(0),

const closed: u32 = 1 << 31;

pub fn nothing(_: void) void {}

pub fn isClosed(g: *const Gate) bool {
    return g.state.load(.acquire) & closed != 0;
}

/// Whether a call may pass. `leave` after each true.
pub fn enter(g: *Gate) bool {
    var s = g.state.load(.monotonic);
    while (true) {
        if (s & closed != 0) return false;
        s = g.state.cmpxchgWeak(s, s + 1, .acquire, .monotonic) orelse return true;
    }
}

/// The last call out of a closed gate runs `last` before `close` returns.
pub fn leave(g: *Gate, fibers: *Fibers, ctx: anytype, comptime last: fn (@TypeOf(ctx)) void) void {
    // May be freed once woken, and the wake only uses its address
    const word = &g.state.raw;
    const was = g.state.fetchSub(1, .acq_rel);
    if (was & closed == 0) return;
    if (was == closed | 1) last(ctx);
    fibers.futexWake(word, std.math.maxInt(u32));
}

/// Refuses new calls and waits out those in. `last` runs as the last leaves.
pub fn close(g: *Gate, fibers: *Fibers, ctx: anytype, comptime last: fn (@TypeOf(ctx)) void) void {
    const was = g.state.fetchOr(closed, .acq_rel);
    if (was & closed != 0) return;
    if (was == 0) return last(ctx);
    const mine = inside(fibers, g);
    while (true) {
        const s = g.state.load(.acquire);
        if (s & ~closed <= mine) return;
        fibers.futexWait(&g.state.raw, s, false, null) catch unreachable;
    }
}

pub fn isInside(g: *const Gate, fibers: *Fibers) bool {
    return inside(fibers, g) > 0;
}

/// Inside `g` during a call, so closing it from there doesn't wait for itself.
pub const Inside = struct {
    gate: *const Gate,
    outer: ?*Inside,

    pub fn begin(in: *Inside, fibers: *Fibers, g: *const Gate) void {
        const at = here(fibers);
        in.* = .{ .gate = g, .outer = @ptrCast(@alignCast(at.*)) };
        at.* = in;
    }

    pub fn end(in: *Inside, fibers: *Fibers) void {
        here(fibers).* = in.outer;
    }
};

threadlocal var inside_thread: ?*anyopaque = null;

/// Gates this task or thread is inside.
fn here(fibers: *Fibers) *?*anyopaque {
    if (fibers.current()) |task| return &task.local;
    return &inside_thread;
}

fn inside(fibers: *Fibers, g: *const Gate) u32 {
    var n: u32 = 0;
    var at: ?*Inside = @ptrCast(@alignCast(here(fibers).*));
    while (at) |x| : (at = x.outer) {
        if (x.gate == g) n += 1;
    }
    return n;
}
