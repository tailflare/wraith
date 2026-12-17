//! Guards what exceptions read and change. Wait until nobody is inside before freeing it or pausing the game for long.

const os = @import("lib_os");

var readers: os.atomic.Value(u32) = .init(0);

pub fn enter() void {
    _ = readers.fetchAdd(1, .seq_cst);
}

pub fn leave() void {
    _ = readers.fetchSub(1, .seq_cst);
}

pub fn isAny() bool {
    return readers.load(.seq_cst) != 0;
}

/// Waits until everyone reading now is done.
pub fn settle() void {
    while (isAny()) os.thread.yield();
}
