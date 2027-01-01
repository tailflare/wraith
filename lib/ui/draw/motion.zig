//! The player can turn off animations. Any thread.

const os = @import("lib_os");

var is_reduced: os.atomic.Value(bool) = .init(false);

pub fn reduce(on: bool) void {
    is_reduced.store(on, .monotonic);
}

pub fn isReduced() bool {
    return is_reduced.load(.monotonic);
}
