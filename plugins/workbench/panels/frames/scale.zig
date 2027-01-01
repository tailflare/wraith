//! Steps between a chart's marks.

const std = @import("std");

/// The smallest 1, 2 or 5 times a power of ten where `room` steps reach `covers`.
pub fn step(room: f64, covers: f64) f64 {
    const least = @max(covers / room, 0.001);
    const tens = std.math.pow(f64, 10, @floor(@log10(least)));
    for ([_]f64{ 1, 2, 5 }) |by| if (tens * by >= least * 0.9999) return tens * by;
    return tens * 10;
}

/// No decimals if the steps are whole.
pub fn say(buf: []u8, value: f64, by: f64) []const u8 {
    const places: usize = if (by >= 1) 0 else if (by >= 0.1) 1 else 2;
    return std.fmt.bufPrint(buf, "{d:.[1]}", .{ value, places }) catch "";
}

const tests = struct {
    test step {
        try std.testing.expectApproxEqAbs(10, step(3, 24), 0.001);
        try std.testing.expectApproxEqAbs(0.2, step(15, 2.6), 0.001);
        try std.testing.expectApproxEqAbs(5, step(4, 20), 0.001);
    }
};

test {
    _ = tests;
}
