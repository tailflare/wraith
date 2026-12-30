//! Brand logos from Simple Icons (CC0), by name, for `fonts/SimpleIcons.ttf`, which only has these. To add one, get its codepoint from simple-icons-font's CSS and subset the font again. `wraith` is `shared/resources/mark.svg`, in `fonts/Wraith.ttf`.

const icons = @import("icons.zig");

/// Sorted. None share a codepoint with Lucide's.
pub const all = [_]icons.Icon{
    .{ .name = "discord", .codepoint = 0xed0f },
    .{ .name = "github", .codepoint = 0xee68 },
    .{ .name = "kofi", .codepoint = 0xf03f },
    .{ .name = "wraith", .codepoint = 0xf8fe },
};

const tests = struct {
    test "sorted, and clear of Lucide's" {
        const std = @import("std");
        for (all[1..], all[0 .. all.len - 1]) |b, a| try std.testing.expect(std.mem.order(u8, a.name, b.name) == .lt);
        for (all) |b| for (icons.all) |l| try std.testing.expect(l.codepoint != b.codepoint);
    }
};

test {
    _ = tests;
}
