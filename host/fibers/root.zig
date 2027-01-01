//! Tasks as fibers behind a `std.Io`. Knows nothing about Wraith.

pub const Fibers = @import("Fibers.zig");

test {
    _ = Fibers;
    _ = @import("tests.zig");
}
