//! Whether what moves by itself does, as the player can turn that off. For the whole process, on any thread.

const os = @import("lib_os");

var is_reduced: os.atomic.Value(bool) = .init(false);

pub fn reduce(on: bool) void {
    is_reduced.store(on, .monotonic);
}

pub fn isReduced() bool {
    return is_reduced.load(.monotonic);
}
