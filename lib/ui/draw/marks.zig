//! Keys and icons in text: `[[key:Ctrl+F8]]` and `[[icon:ghost]]`. What isn't one is text like the rest.

const std = @import("std");
const keys = @import("lib_view").keys;
const icon = @import("icon.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

pub const Mark = struct {
    what: union(enum) { key: Ui.Chord, icon: u16 },

    /// All of it, with its brackets.
    len: usize,
};

/// The one `text` starts with.
pub fn first(text: []const u8) ?Mark {
    if (!std.mem.startsWith(u8, text, "[[")) return null;
    const end = std.mem.find(u8, text, "]]") orelse return null;
    const said = text[2..end];
    // One word, as a line may break at a space
    if (std.mem.findAny(u8, said, " \n") != null) return null;
    const colon = std.mem.findScalar(u8, said, ':') orelse return null;
    const of = said[colon + 1 ..];
    const kind = std.meta.stringToEnum(enum { key, icon }, said[0..colon]) orelse return null;
    return .{ .len = end + 2, .what = switch (kind) {
        .key => .{ .key = keys.parse(of) orelse keys.parseHeld(of) orelse return null },
        .icon => .{ .icon = icon.find(of) orelse return null },
    } };
}

const tests = struct {
    test "keys and icons, and anything else is text" {
        const key = first("[[key:Ctrl+F8]] hides it").?;
        try std.testing.expectEqual("[[key:Ctrl+F8]]".len, key.len);
        try std.testing.expect(key.what.key.mods.ctrl and key.what.key.control.get().?.key == .f8);
        try std.testing.expect(first("[[key:Ctrl]] adds").?.what.key.mods.ctrl);
        try std.testing.expectEqual(icon.named("ghost"), first("[[icon:ghost]]").?.what.icon);
        try std.testing.expectEqual(icon.named("github"), first("[[icon:github]]").?.what.icon);
        try std.testing.expectEqual(icon.named("home"), first("[[icon:home]]").?.what.icon);
        try std.testing.expect(first("[[key:home]]").?.what.key.control.get().?.key == .home);
        for ([_][]const u8{ "", "[", "[[", "[[]]", "[[home]]", "[[key:nothing]]", "[[icon:nothing]]", "[[sound:ghost]]", "[[key:Ctrl + F8]]", "[[key:Home", " [[key:Home]]" }) |text| try std.testing.expect(first(text) == null);
    }
};

test {
    _ = tests;
}
