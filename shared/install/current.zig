//! Which of an install's versions is in use. Only uses std, for the proxies.

const std = @import("std");

pub const versions = "versions";

/// The file in `versions` naming the one in use.
pub const name = "current.txt";

/// The version in use in the install at `dir`, or null if it isn't one.
pub fn version(a: std.mem.Allocator, io: std.Io, dir: []const u8) error{OutOfMemory}!?[]const u8 {
    const path = try std.fs.path.join(a, &.{ dir, versions, name });
    defer a.free(path);
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer a.free(text);
    const said = std.mem.trim(u8, text, " \t\r\n");
    return if (isVersion(said)) try a.dupe(u8, said) else null;
}

pub fn bin(a: std.mem.Allocator, io: std.Io, dir: []const u8) error{OutOfMemory}!?[]const u8 {
    const v = try version(a, io, dir) orelse return null;
    defer a.free(v);
    return try std.fs.path.join(a, &.{ dir, versions, v, "bin" });
}

/// Like `1.2.3` or `1.2.3-alpha.1`, all safe as folder names.
pub fn isVersion(text: []const u8) bool {
    _ = std.SemanticVersion.parse(text) catch return false;
    return true;
}

const tests = struct {
    test isVersion {
        for ([_][]const u8{ "0.1.0", "1.2.3-alpha.1" }) |v| try std.testing.expect(isVersion(v));
        for ([_][]const u8{ "", "..", "1.2", "1.2.3\\..", "1.2.3-a/b" }) |v| try std.testing.expect(!isVersion(v));
    }
};

test {
    _ = tests;
}
