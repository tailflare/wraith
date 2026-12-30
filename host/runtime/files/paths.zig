//! How plugins' filters fit a path, in any case and with either slash.

const std = @import("std");
const skry = @import("wraith").skry;

pub fn isSame(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |c, d| if (std.ascii.toLower(if (c == '\\') '/' else c) != std.ascii.toLower(if (d == '\\') '/' else d)) return false;
    return true;
}

/// Without its dot.
pub fn endingOf(path: []const u8) []const u8 {
    const ending = std.fs.path.extension(path);
    return if (ending.len > 0) ending[1..] else "";
}

/// Whether it's somewhere in `folder` and ends in one of `types`. An empty one fits any.
pub fn fits(path: []const u8, folder: []const u8, types: []const skry.String) bool {
    const in = std.mem.trimEnd(u8, folder, "/\\");
    if (in.len > 0 and !(path.len > in.len and isSame(path[0..in.len], in) and std.fs.path.isSep(path[in.len]))) return false;
    if (types.len == 0) return true;
    for (types) |t| if (std.ascii.eqlIgnoreCase(t.slice(), endingOf(path))) return true;
    return false;
}

const tests = struct {
    test fits {
        const testing = std.testing;
        try testing.expect(isSame("Asset\\Image/a.DDS", "asset/image/A.dds"));
        try testing.expect(!isSame("asset/image/a.dds", "asset/image/b.dds"));
        try testing.expectEqualStrings("DDS", endingOf("a/b.DDS"));
        const types = [_]skry.String{.from("dds")};
        try testing.expect(fits("C:\\Example\\a.DDS", "c:/example/", &types));
        try testing.expect(!fits("C:\\Examples\\a.dds", "C:\\Example", &types));
        try testing.expect(!fits("C:\\Example\\a.png", "", &types));
        try testing.expect(fits("C:\\Example\\a.png", "", &.{}));
    }
};

test {
    _ = tests;
}
