//! Wraith's install: its versions, its releases, and what Windows knows of it.

const std = @import("std");

pub const Install = @import("Install.zig");
pub const releases = @import("releases.zig");
pub const pack = @import("pack.zig").pack;
pub const keys = @import("keys.zig");
pub const fetch = @import("fetch.zig");
pub const desktop = @import("desktop.zig");
pub const Why = @import("Why.zig");
pub const FakeSite = @import("fake.zig");

/// Where Credential Manager has this PC's sign in to `site`.
pub fn signInName(a: std.mem.Allocator, site: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "Wraith {s}", .{site});
}

/// Whether `version` is newer than `than`.
pub fn isNewer(version: []const u8, than: []const u8) bool {
    const x = std.SemanticVersion.parse(version) catch return false;
    const y = std.SemanticVersion.parse(than) catch return false;
    return x.order(y) == .gt;
}

const tests = struct {
    test isNewer {
        try std.testing.expect(isNewer("0.10.0", "0.9.9") and isNewer("1.0.0", "1.0.0-alpha.1"));
        try std.testing.expect(!isNewer("1.0.0", "1.0.0") and !isNewer("0.9.0", "0.10.0"));
    }
};

test {
    _ = tests;
    _ = Install;
    _ = @import("current.zig");
    _ = keys;
    _ = desktop;
    _ = @import("tests.zig");
}
