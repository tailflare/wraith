//! Reads that only the game's own device can finish, in its `step`.
//! Each has the device's `thread`, `look`, which checks on the GPU, `isDone`, `close` and `release`.

const std = @import("std");
const os = @import("lib_os");

/// Also frees dropped ones. On the device's thread.
pub fn step(all: anytype) void {
    var i: usize = 0;
    while (i < all.items.len) {
        const x = all.items[i];
        if (x.is_dropped.load(.acquire)) {
            x.close(error.Failed);
            x.release();
            _ = all.swapRemove(i);
            continue;
        }
        x.look();
        i += 1;
    }
}

/// Call before their device goes.
pub fn closeAll(a: std.mem.Allocator, all: anytype) void {
    for (all.items) |x| {
        x.close(error.DeviceLost);
        x.release();
    }
    all.deinit(a);
}

/// Off the device's thread, something else has to call its `step`.
pub fn wait(x: anytype, ms: u32) bool {
    if (x.isDone()) return true;
    if (os.thread.currentId() != x.thread) {
        _ = x.done.wait(ms);
        return x.isDone();
    }
    const until = os.time.nanos() + @as(u64, ms) * std.time.ns_per_ms;
    x.device.sendOff();
    while (true) {
        x.look();
        if (x.isDone()) return true;
        if (os.time.nanos() >= until) return false;
        os.thread.sleepMs(1);
    }
}
