//! Games on disk: what a game's files say, and which store's install an exe belongs to.

pub const detect = @import("detect/root.zig");
pub const stores = @import("stores/root.zig");

test {
    _ = detect;
    _ = stores;
}
