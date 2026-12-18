//! Wraith's logo, for whatever shows it: the console, windows, the CLI. And the AGPL, for plugins.

const std = @import("std");

/// Text, ending in a newline.
pub const logo_txt = @embedFile("logo.txt");

/// The AGPL's text, which `wraith new` gives a plugin. The same as the repo's `LICENSE`.
pub const agpl_txt = @embedFile("agpl.txt");

/// 512 by 512.
pub const logo_png = @embedFile("logo.png");

/// The colours and cut corners of Wraith's UI, in the order of `Wraith.Theme` and by its names.
pub const themes = [_]Theme{ theme("neon"), theme("daylight"), theme("blueprint"), theme("slate"), theme("terminal"), theme("ember"), theme("parchment"), theme("contrast") };

pub const Theme = struct { name: []const u8, json: []const u8 };

fn theme(comptime name: []const u8) Theme {
    return .{ .name = name, .json = @embedFile("themes/" ++ name ++ ".json") };
}

/// The theme called `name`, or the first.
pub fn themeCalled(name: []const u8) *const Theme {
    for (&themes) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return &themes[0];
}

/// 16 to 256, as Windows wants for icons.
pub const logo_ico = @embedFile("logo.ico");

test {
    for (themes) |t| try std.testing.expect(std.mem.startsWith(u8, t.json, "{"));
    try std.testing.expectEqualStrings("ember", themeCalled("ember").name);
    try std.testing.expectEqualStrings("neon", themeCalled("gone").name);
    try std.testing.expect(std.mem.startsWith(u8, logo_png, "\x89PNG"));
    try std.testing.expect(std.mem.startsWith(u8, logo_ico, "\x00\x00\x01\x00"));
    try std.testing.expect(std.mem.endsWith(u8, logo_txt, "\n"));
}
