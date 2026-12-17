//! Games on disk: what a game's files say, and which install an exe is among every store's.

pub const detect = @import("detect/root.zig");
pub const stores = @import("stores/root.zig");

test {
    _ = detect;
    _ = stores;
}
