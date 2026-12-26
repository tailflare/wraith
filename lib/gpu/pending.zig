//! Reads whose results only the game's own device can get, so they get there in its `step`.
//! One has `thread`, its device's, `look`, which sees if the GPU's done, `isDone`, `close` and `release`.

const std = @import("std");
const os = @import("lib_os");

/// Looks at each of `all`, and frees those that were dropped. On the device's thread.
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

/// Before their device goes.
pub fn closeAll(a: std.mem.Allocator, all: anytype) void {
    for (all.items) |x| {
        x.close(error.DeviceLost);
        x.release();
    }
    all.deinit(a);
}

/// False if `x` still isn't done after `ms`. Off the device's thread, that takes its `step`.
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
