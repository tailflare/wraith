//! The ghost, bobbing where a picture will be until it's there.

const std = @import("std");
const units = @import("units.zig");
const Shared = @import("Shared.zig");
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

/// How long each is there, in seconds.
const each_s = 2.5;

/// The icon's drawn taller than its size.
const icon_part = 0.7;

/// Fills `all`, with `doing` in plain words under it.
pub fn draw(shared: *Shared, d: Ui.Draw, all: Vec2f, doing: []const u8) void {
    const colors = d.colors();
    d.rect(.zero, all, colors.bg, 0, 0);
    const seconds = @as(f64, @floatFromInt(units.nanos(shared.api))) / std.time.ns_per_s;
    const side = std.math.clamp(@min(all.x * 0.4, all.y * 0.45), 0, 210);
    const says_h = 84;
    const middle = all.x / 2;
    if (side < 32 or all.y < side + says_h) {
        _ = d.text(.{ .x = 0, .y = all.y / 2 - 9 }, doing, .{ .color = colors.accent, .room = all.x, .@"align" = .center, .fit = .cut });
        return;
    }
    const top = (all.y - side - says_h) / 2;
    const bob: f32 = @floatCast(@sin(seconds * std.math.tau / 1.8));
    shadow(d, .{ .x = middle, .y = top + side * 1.03 }, side * (0.2 - 0.05 * bob), colors.selected);
    d.icon("wraith", .{ .x = middle, .y = top + side / 2 - side * 0.04 * (1 + bob) }, side * icon_part, colors.text);
    _ = d.text(.{ .x = 0, .y = top + side + 24 }, lineAt(seconds), .{ .font = .heading, .size = 22, .color = colors.accent, .room = all.x, .@"align" = .center, .fit = .cut });
    _ = d.text(.{ .x = 0, .y = top + side + 56 }, doing, .{ .size = 15, .color = colors.soft, .room = all.x, .@"align" = .center, .fit = .cut });
}

/// Smaller as it's higher up.
fn shadow(d: Ui.Draw, at: Vec2f, wide: f32, color: u32) void {
    var points: [24]Vec2f = undefined;
    for (&points, 0..) |*p, i| {
        const turn = std.math.tau * @as(f32, @floatFromInt(i)) / points.len;
        p.* = .{ .x = at.x + wide * @cos(turn), .y = at.y + wide * 0.16 * @sin(turn) };
    }
    d.shape(@as([]const Vec2f, &points), color);
}

fn lineAt(seconds: f64) []const u8 {
    const n: u64 = @trunc(@max(seconds, 0) / each_s);
    return lines[@intCast(n % lines.len)];
}

test "each line has its turn" {
    try std.testing.expectEqualStrings(lines[0], lineAt(1));
    try std.testing.expectEqualStrings(lines[1], lineAt(each_s));
    try std.testing.expectEqualStrings(lines[0], lineAt(each_s * @as(f64, lines.len)));
}
