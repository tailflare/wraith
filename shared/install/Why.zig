//! Why something failed, for the player.

const std = @import("std");

const Why = @This();

pub const Error = error{ OutOfMemory, Failed };

/// An arena's.
a: std.mem.Allocator,

text: []const u8 = "",

pub fn fail(w: *Why, comptime fmt: []const u8, args: anytype) Error {
    w.text = try std.fmt.allocPrint(w.a, fmt, args);
    return error.Failed;
}
