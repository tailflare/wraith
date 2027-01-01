const std = @import("std");

/// Text, ending in a newline.
pub const logo_txt = @embedFile("logo.txt");

/// The AGPL's text, which `wraith new` gives a plugin. The same as the repo's `LICENSE`.
pub const agpl_txt = @embedFile("agpl.txt");

/// Named and ordered like `Wraith.Theme`.
pub const themes = [_]Theme{ theme("neon"), theme("daylight"), theme("blueprint"), theme("slate"), theme("terminal"), theme("ember"), theme("parchment"), theme("contrast") };

pub const Theme = struct { name: []const u8, json: []const u8 };

fn theme(comptime name: []const u8) Theme {
    return .{ .name = name, .json = @embedFile("themes/" ++ name ++ ".json") };
}

/// Defaults to the first.
pub fn themeCalled(name: []const u8) *const Theme {
    for (&themes) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return &themes[0];
}

const tests = struct {
    test {
        for (themes) |t| try std.testing.expect(std.mem.startsWith(u8, t.json, "{"));
        try std.testing.expectEqualStrings("ember", themeCalled("ember").name);
        try std.testing.expectEqualStrings("neon", themeCalled("gone").name);
        try std.testing.expect(std.mem.endsWith(u8, logo_txt, "\n"));
    }
};

test {
    _ = tests;
}
