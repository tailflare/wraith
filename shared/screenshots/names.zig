//! Screenshot paths and names, for the game and Windows.

const std = @import("std");
const W = @import("wraith").Wraith;

/// The player's `folder` as typed, or Wraith. Goes in their Pictures if it isn't a full path.
pub fn folderOf(folder: []const u8) []const u8 {
    const text = std.mem.trim(u8, folder, " \"");
    return if (text.len > 0) text else "Wraith";
}

/// The file name of a screenshot of `what` at `at`, without the extension. `n` starts at 1 and goes up if it's taken.
pub fn nameOf(a: std.mem.Allocator, what: []const u8, at: W.Date, n: u32) error{OutOfMemory}![]u8 {
    const name = try std.fmt.allocPrint(a, "{s} {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}-{d:0>2}-{d:0>2}", .{ what, at.year, at.month, at.day, at.hour, at.minute, at.second });
    // What Windows won't have in one
    for (name) |*c| if (c.* < ' ' or std.mem.findScalar(u8, "<>:\"/\\|?*", c.*) != null) {
        c.* = '_';
    };
    if (n < 2) return name;
    defer a.free(name);
    return std.fmt.allocPrint(a, "{s} ({d})", .{ name, n });
}

const tests = struct {
    test folderOf {
        try std.testing.expectEqualStrings("Wraith", folderOf(" "));
        try std.testing.expectEqualStrings("C:\\Shots", folderOf("\"C:\\Shots\""));
    }

    test nameOf {
        const a = std.testing.allocator;
        const at: W.Date = .{ .year = 2026, .month = 1, .day = 2, .hour = 3, .minute = 4, .second = 5, .millisecond = 6 };
        for ([_]u32{ 1, 2 }, [_][]const u8{ "Example_ Two 2026-01-02 03-04-05", "Example_ Two 2026-01-02 03-04-05 (2)" }) |n, want| {
            const name = try nameOf(a, "Example: Two", at, n);
            defer a.free(name);
            try std.testing.expectEqualStrings(want, name);
        }
    }
};

test {
    _ = tests;
}
