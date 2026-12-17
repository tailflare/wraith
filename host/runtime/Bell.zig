//! Something a task can park on until it's rung.

const std = @import("std");
const atomic = @import("lib_os").atomic;
const Fibers = @import("host_fibers").Fibers;

const Bell = @This();

fibers: *Fibers,
rung: atomic.Value(u32) = .init(0),

pub fn ring(b: *Bell) void {
    // It can go once it's rung, and the wake only uses its address
    const fibers = b.fibers;
    const word = &b.rung.raw;
    _ = b.rung.fetchAdd(1, .release);
    fibers.futexWake(word, std.math.maxInt(u32));
}

/// Call before checking the condition, then pass it to `wait`.
pub fn seen(b: *const Bell) u32 {
    return b.rung.load(.acquire);
}

/// Parks until it's rung after `since`, or `ns` pass.
pub fn wait(b: *Bell, since: u32, ns: ?u64) void {
    b.fibers.futexWait(&b.rung.raw, since, false, ns) catch {};
}
