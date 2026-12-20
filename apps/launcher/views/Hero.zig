//! The background of a game page: its wide picture, or its icon over a grid.

const std = @import("std");
const kit = @import("lib_ui");
const Covers = @import("../model/Covers.zig");
const colors = @import("colors.zig");
const emblems = @import("emblems.zig");
const Vec2f = @import("lib_math").Vec2f;

const Ui = kit.Ui;
const Hero = @This();

a: std.mem.Allocator,
cover: *Covers.Cover,

pub fn create(a: std.mem.Allocator, cover: *Covers.Cover) !*Hero {
    const h = try a.create(Hero);
    h.* = .{ .a = a, .cover = cover };
    return h;
}

pub fn drop(h: *Hero) void {
    h.a.destroy(h);
}

pub fn draw(h: *Hero, d: Ui.Draw, size: Vec2f) void {
    const all = [_]Vec2f{ .zero, .{ .x = size.x, .y = 0 }, size, .{ .x = 0, .y = size.y } };
    const ground = d.colors().panel;
    d.rect(.zero, size, ground, 0, 0);
    const image = h.cover.look();
    defer if (image) |i| i.release();
    if (image) |i| {
        d.picture(.from(i), .zero, size, 0xFFFFFFFF, false);
        // As the ground under the words
        d.shade(.from(&all), .zero, .{ .x = size.x, .y = 0 }, .from(&[_]Ui.ColorStop{
            .{ .at = 0, .color = colors.fade(ground, 0.88) },
            .{ .at = 0.4, .color = colors.fade(ground, 0.75) },
            .{ .at = 0.85, .color = colors.fade(ground, 0.1) },
        }));
    } else {
        floor(d, size);
        emblems.draw(d, h.cover.id, .{ .x = size.x - 185, .y = 135 }, 190, colors.fade(colors.Palette.of(h.cover.id).sun, 0.85), ground);
    }
    const tube = [_]Vec2f{ .{ .x = 0, .y = size.y - 2 }, .{ .x = size.x, .y = size.y - 2 }, size, .{ .x = 0, .y = size.y } };
    const accent = d.colors().accent;
    const second = d.colors().second;
    d.glow(.from(&tube), colors.fade(second, 0.8), 18);
    d.shade(.from(&tube), .zero, .{ .x = size.x, .y = 0 }, .from(&[_]Ui.ColorStop{ .{ .at = 0, .color = second }, .{ .at = 0.5, .color = accent }, .{ .at = 1, .color = second } }));
}

/// A grid going off into the distance.
fn floor(d: Ui.Draw, size: Vec2f) void {
    const far = size.y - 110;
    const middle = size.x / 2;
    const across = colors.fade(colors.floor, 0.3);
    const away = colors.fade(d.colors().second, 0.3);
    var deep: f32 = 1;
    while (deep < 12) : (deep += 1) {
        const y = far + 110 / deep;
        d.line(.{ .x = 0, .y = y }, .{ .x = size.x, .y = y }, across, 1);
    }
    const most = @ceil(size.x / 56) * 2;
    var i = -most;
    while (i <= most) : (i += 1) d.line(.{ .x = middle + i * 9, .y = far + 110.0 / 11.0 }, .{ .x = middle + i * 56, .y = size.y }, away, 1);
}
