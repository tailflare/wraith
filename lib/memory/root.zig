//! Things that are reused instead of reallocated. The docs say which to use, under Allocating.

pub const Pool = @import("pool.zig").Pool;
pub const Ring = @import("ring.zig").Ring;
pub const Room = @import("pool.zig").Room;
pub const StringPool = @import("StringPool.zig");
pub const copied = @import("copied.zig").copied;
pub const Swapped = @import("swapped.zig").Swapped;
pub const Turns = @import("turns.zig").Turns;

/// How much memory to keep for the next answer. More than repeated requests need, so only huge ones are allocated again.
pub const answer_room = 1 << 20;

/// How much each unused `Room` keeps where they're for one call's temporary memory.
pub const scratch_room = 64 << 10;

test {
    _ = @import("pool.zig");
    _ = @import("ring.zig");
    _ = StringPool;
    _ = @import("copied.zig");
    _ = @import("swapped.zig");
    _ = @import("turns.zig");
}
