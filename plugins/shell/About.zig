//! The About window: the logo, Wraith's version, where to read more, and the log.

const std = @import("std");
const handlers = @import("lib_view").handlers;
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2 = @import("wraith_math").Wraith.Math.Vec2;
const W = wraith.Wraith;
const String = wraith.skry.String;

const About = @This();

pub const options: W.PanelOptions = .{ .key = .from("about"), .title = .from("About"), .icon = .from("wraith"), .size = .{ .width = 520, .height = 612 }, .fixed = true, .order = 30 };

/// Short links on the site, so they can move without a release.
const site = "https://wraith.io";

const Link = struct {
    label: []const u8,
    icon: []const u8,
    url: []const u8,

    /// A card's, with the mouse on it or not.
    fn draw(l: *const Link, d: Ui.Draw, size: Vec2) void {
        const color = mix(d.colors().text, d.colors().accent, d.ease(1, if (d.hovered()) 1 else 0, 0.15));
        d.icon(.from(l.icon), .{ .x = size.x / 2, .y = 14 }, 24, color);
        _ = d.text(.{ .x = -8, .y = 34 }, .from(l.label), .{ .size = 14, .color = color, .room = size.x + 16, .@"align" = .center });
    }
};

const links = [_]Link{
    .{ .label = "Website", .icon = "globe", .url = site },
    .{ .label = "Docs", .icon = "book-open", .url = site ++ "/docs" },
    .{ .label = "Discord", .icon = "discord", .url = site ++ "/discord" },
    .{ .label = "GitHub", .icon = "github", .url = site ++ "/github" },
    .{ .label = "Ko-fi", .icon = "kofi", .url = site ++ "/donate" },
};

api: W.Api,

/// The Log window, while this is.
log: W.Panel,

pub fn deinit(_: *About) void {}

pub fn build(x: *About, a: std.mem.Allocator, ui: Ui.View) !void {
    const in = ui.with(.{ .spacing = 16 }).column();
    in.with(.{ .spill = 24 }).canvas(262, .init(x, drawLogo));
    in.canvas(50, .from(drawWhat));
    const row = in.row();
    for (&links) |*l| {
        const card = row.with(.{ .key = .from(l.label), .grow = 1, .tip = .from(l.url) }).card();
        card.press(try handlers.press(a, follow, .{ x, l }));
        card.with(.{ .spill = 16 }).canvas(52, .init(l, Link.draw));
    }
    in.canvas(24, .from(drawWhose));
    const last = in.row();
    last.gap();
    last.button(.from("Open log"), .init(x, openLog));
    last.gap();
}

fn openLog(x: *About) void {
    x.log.setOpen(true);
}

fn follow(x: *About, l: *const Link) void {
    x.api.openLink(.from(l.url));
}

fn drawLogo(x: *About, d: Ui.Draw, size: Vec2) void {
    const bob: f32 = @floatCast(4 * @sin(x.api.time().real() * std.math.pi * 0.6));
    d.icon(.from("wraith"), .{ .x = size.x / 2, .y = 92 + bob }, 145, d.colors().text);
    middle(d, size, 190, "WRAITH", .{ .font = .title, .size = 36, .spacing = 4, .color = d.colors().accent, .glow = 18, .glowColor = d.colors().second });
    var buf: [64]u8 = undefined;
    middle(d, size, 238, std.fmt.bufPrint(&buf, "Version {s}", .{x.api.about().version.slice()}) catch "", .{ .font = .code, .color = d.colors().accent });
}

fn drawWhat(d: Ui.Draw, size: Vec2) void {
    middle(d, size, 0, "The overlay, and your plugins and tweaks.", .{ .size = 17, .color = d.colors().text, .fit = .wrap });
}

fn drawWhose(d: Ui.Draw, size: Vec2) void {
    middle(d, size, 2, "Open source under the AGPL. Made by Tailflare.", .{ .color = d.colors().dim });
}

fn middle(d: Ui.Draw, size: Vec2, y: f32, text: []const u8, style: Ui.TextStyle) void {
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
