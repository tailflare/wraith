//! Tasks as fibers behind a `std.Io`. Generic, knows nothing about Wraith.

pub const Fibers = @import("Fibers.zig");

test {
    _ = Fibers;
    _ = @import("tests.zig");
}
