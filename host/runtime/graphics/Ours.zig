//! Between `enter` and `leave`, this thread's calls aren't recorded as the game's.

const host_gpu = @import("host_gpu");

const Ours = @This();

pub fn enter() Ours {
    _ = host_gpu.ours.enter();
    return .{};
}

pub fn leave(_: Ours) void {
    _ = host_gpu.ours.leave();
}
