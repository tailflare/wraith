//! Counts memory and time by name and owner, which is a plugin's id or empty for ours. Shared across the process until `releaseAll`.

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
