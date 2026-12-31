//! Parts of a Windows path.

const std = @import("std");

pub fn nameOf(path: []const u8) []const u8 {
    const name = std.fs.path.basenameWindows(path);
    return if (name.len == 0) path else name;
}

pub fn folderOf(path: []const u8) []const u8 {
    return std.fs.path.dirnameWindows(path) orelse "";
}

const tests = struct {
    test "a path's name and folder" {
        try std.testing.expectEqualStrings("a.pak", nameOf("C:\\Example\\a.pak"));
        try std.testing.expectEqualStrings("C:\\", nameOf("C:\\"));
        try std.testing.expectEqualStrings("C:\\Example", folderOf("C:\\Example\\a.pak"));
    }
};

test {
    _ = tests;
}
