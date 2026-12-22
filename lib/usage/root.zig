//! Counts memory and time by owner, a plugin's id or empty for our own, and name. Records are shared across the process and last until `releaseAll`.

pub const heap = @import("heap.zig");
pub const timing = @import("timing.zig");
pub const traces = @import("traces.zig");
pub const pages = @import("pages.zig");
pub const Records = @import("records.zig").Records;

/// Forgets every record, as the binary's unloaded. Only once nothing allocates or times.
pub fn releaseAll() void {
    traces.stop();
    heap.records.deinit();
    timing.records.deinit();
    pages.release();
}

test {
    _ = @import("blocks.zig");
    _ = heap;
    _ = timing;
    _ = traces;
    _ = pages;
}
