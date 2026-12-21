//! Shared by every Wraith program and the runtime: folders, the daemon's pipe and skry_rpc.

const std = @import("std");

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = @import("skry_dyn");
}

pub const Roots = @import("Roots.zig");
pub const daemon = @import("daemon.zig");
pub const Line = @import("Line.zig");
pub const Unit = @import("shared_units");

test {
    std.testing.refAllDecls(@This());
}
