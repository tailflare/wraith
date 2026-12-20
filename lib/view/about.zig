//! What About shows, in the overlay and the launcher: the logo and version, where to read more, and whose Wraith is.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("lib_math").Vec2f;

/// Short links on the site, so they can move without a release.
pub const site = "https://wraith.io";

pub const Link = struct {
    label: []const u8,
    icon: []const u8,
    url: []const u8,

    /// A card's, with the mouse on it or not.
    pub fn draw(l: *const Link, d: Ui.Draw, size: Vec2f) void {
        const color = mix(d.colors().text, d.colors().accent, d.ease(1, if (d.hovered()) 1 else 0, 0.15));
        d.icon(.from(l.icon), .{ .x = size.x / 2, .y = 14 }, 24, color);
        _ = d.text(.{ .x = -8, .y = 34 }, .from(l.label), .{ .size = 14, .color = color, .room = size.x + 16, .@"align" = .center });
    }
};

pub const links = [_]Link{
    .{ .label = "Website", .icon = "globe", .url = site },
    .{ .label = "Docs", .icon = "book-open", .url = site ++ "/docs" },
    .{ .label = "GitHub", .icon = "github", .url = site ++ "/github" },
};

/// How tall `logo` is, and how far it may draw past its edges.
pub const logo_height = 262;
pub const logo_spill = 24;

/// The ghost bobbing at `seconds`, Wraith's name, and `version`.
pub fn logo(d: Ui.Draw, size: Vec2f, version: []const u8, seconds: f64) void {
    const bob: f32 = @floatCast(4 * @sin(seconds * std.math.pi * 0.6));
    d.icon(.from("wraith"), .{ .x = size.x / 2, .y = 92 + bob }, 145, d.colors().text);
    middle(d, size, 190, "WRAITH", .{ .font = .title, .size = 36, .spacing = 4, .color = d.colors().accent, .glow = 18, .glowColor = d.colors().second });
    var buf: [64]u8 = undefined;
    middle(d, size, 238, std.fmt.bufPrint(&buf, "Version {s}", .{version}) catch version, .{ .font = .code, .color = d.colors().accent });
}

pub const what_height = 50;

pub fn what(d: Ui.Draw, size: Vec2f) void {
    middle(d, size, 0, "The overlay, and your plugins and tweaks.", .{ .size = 17, .color = d.colors().text, .fit = .wrap });
}

pub const whose_height = 44;

/// Its licence, and who made it, with a heart.
pub fn whose(d: Ui.Draw, size: Vec2f) void {
    const style: Ui.TextStyle = .{ .color = d.colors().dim };
    middle(d, size, 2, "Open source under the AGPL.", style);
    const heart = 14;
    const gap = 5;
    const before = d.measure(.from("Made with"), style).x;
    const after = d.measure(.from("by Tailflare"), style).x;
    var x = (size.x - before - heart - after - 2 * gap) / 2;
    const y = 24;
    _ = d.text(.{ .x = x, .y = y }, .from("Made with"), style);
    x += before + gap;
    d.icon(.from("heart"), .{ .x = x + heart / 2, .y = y + 9 }, heart, d.colors().second);
    x += heart + gap;
    _ = d.text(.{ .x = x, .y = y }, .from("by Tailflare"), style);
}

fn middle(d: Ui.Draw, size: Vec2f, y: f32, text: []const u8, style: Ui.TextStyle) void {
    var s = style;
    s.room = size.x;
    s.@"align" = .center;
    _ = d.text(.{ .y = y }, .from(text), s);
}

/// `from` as far to `to` as `part`, each `0xRRGGBBAA`.
fn mix(from: u32, to: u32, part: f32) u32 {
    var out: u32 = 0;
    for (0..4) |i| {
        const by: u5 = @intCast(i * 8);
        const x: f32 = @floatFromInt((from >> by) & 0xFF);
        const y: f32 = @floatFromInt((to >> by) & 0xFF);
        out |= @as(u32, @intFromFloat(@round(x + (y - x) * std.math.clamp(part, 0, 1)))) << by;
    }
    return out;
}

test "every link's under the site" {
    for (links) |l| try std.testing.expect(std.mem.startsWith(u8, l.url, site));
}

test mix {
    try std.testing.expectEqual(0x804080FF, mix(0x000080FF, 0xFF8080FF, 0.5));
}
