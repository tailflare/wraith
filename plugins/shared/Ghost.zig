//! The ghost, bobbing where a picture will be until it's there.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

const lines = [_][]const u8{
    "Haunting the GPU...",
    "Rattling the render targets...",
    "Possessing your pixels...",
    "Floating between frames...",
    "Whispering to the shaders...",
    "Walking through the depth buffer...",
    "Spooking the swap chain...",
    "Asking the triangles to hold still...",
    "Digging up old textures...",
    "Saying boo to the vertex buffers...",
};

/// Of `elapsed`, unlike any its canvas has.
const clock_id = 0x6768_6F73_74;

/// How long each is there, in seconds.
const each_s = 2.5;

/// Nothing's said for a shorter wait, so what's quick doesn't flash.
const short_s = 0.25;

/// Fills `all`, with `doing` in plain words under it.
pub fn draw(d: Ui.Draw, all: Vec2f, doing: []const u8) void {
    const colors = d.colors();
    d.rect(.zero, all, colors.bg, 0, 0);
    const seconds = d.elapsed(clock_id) - short_s;
    if (seconds < 0) return;
    const side = std.math.clamp(@min(all.x * 0.4, all.y * 0.45), 0, 210);
    const says_h = 84;
    const middle = all.x / 2;
    if (side < 32 or all.y < side + says_h) {
        _ = d.text(.{ .x = 0, .y = all.y / 2 - 9 }, doing, .{ .color = colors.accent, .room = all.x, .@"align" = .center, .fit = .cut });
        return;
    }
    const top = (all.y - side - says_h) / 2;
    d.mascot(.{ .x = middle, .y = top + side / 2 }, side, .plain, true);
    _ = d.text(.{ .x = 0, .y = top + side + 24 }, lineAt(seconds), .{ .font = .heading, .size = 22, .color = colors.accent, .room = all.x, .@"align" = .center, .fit = .cut });
    _ = d.text(.{ .x = 0, .y = top + side + 56 }, doing, .{ .size = 15, .color = colors.soft, .room = all.x, .@"align" = .center, .fit = .cut });
}

fn lineAt(seconds: f32) []const u8 {
    const n: u64 = @trunc(seconds / each_s);
    return lines[@intCast(n % lines.len)];
}

const tests = struct {
    test "each line has its turn" {
        try std.testing.expectEqualStrings(lines[0], lineAt(1));
        try std.testing.expectEqualStrings(lines[1], lineAt(each_s));
        try std.testing.expectEqualStrings(lines[0], lineAt(each_s * @as(f32, lines.len)));
    }
};

test {
    _ = tests;
}
