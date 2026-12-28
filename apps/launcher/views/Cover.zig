//! A game's cover. Valid until the panel is rebuilt, on the drawing thread.

const std = @import("std");
const kit = @import("lib_ui");
const Covers = @import("../model/Covers.zig");
const Image = @import("lib_gpu").Image;
const colors = @import("colors.zig");
const emblems = @import("emblems.zig");
const Starting = @import("Starting.zig");
const Vec2f = @import("lib_math").Vec2f;

const Ui = kit.Ui;

const Cover = @This();

a: std.mem.Allocator,
cover: *Covers.Cover,

/// Its own.
name: []const u8,

palette: colors.Palette,
live: bool,

/// It has anti-cheat.
guarded: bool,

starting: Starting,

const Of = struct { cover: *Covers.Cover, name: []const u8, palette: colors.Palette, live: bool, guarded: bool, starting: Starting };

/// Takes `of.starting`, even if it fails.
pub fn create(a: std.mem.Allocator, of: Of) !*Cover {
    errdefer of.starting.deinit();
    const f = try a.create(Cover);
    errdefer a.destroy(f);
    f.* = .{ .a = a, .cover = of.cover, .name = try std.ascii.allocUpperString(a, of.name), .palette = of.palette, .live = of.live, .guarded = of.guarded, .starting = of.starting };
    return f;
}

pub fn drop(f: *Cover) void {
    f.a.free(f.name);
    f.starting.deinit();
    f.a.destroy(f);
}

pub fn draw(f: *Cover, d: Ui.Draw, size: Vec2f) void {
    const over = d.hovered();
    const lift = d.ease(1, if (over) 1 else 0, 0.18);
    const near = d.ease(2, if (over) 1 else 0, 0.3);
    const through = d.ease(3, if (over) 1 else 0, 0.35);
    const jolt: Jolt = if (over) .at(through, d) else .{};
    const top = -4 * lift;
    const cut = 16;
    const edge = [_]Vec2f{ .{ .x = 0, .y = top }, .{ .x = size.x, .y = top }, .{ .x = size.x, .y = top + size.y - cut }, .{ .x = size.x - cut, .y = top + size.y }, .{ .x = 0, .y = top + size.y } };
    const accent = d.colors().accent;
    if (lift > 0) d.glow(&edge, colors.fade(accent, 0.45 * lift), 14);
    d.shape(&edge, f.palette.ground);

    const image = f.cover.look();
    defer if (image) |i| i.release();
    const now = f.starting.now(d);
    now.picture(d, size, Face{ .f = f, .image = image, .edge = &edge, .size = size, .top = top, .grown = 1 + 0.06 * near, .jolt = jolt }, Face.draw);
    f.starting.draw(d, now, &edge, .{ .x = size.x / 2, .y = top + size.y * 0.42 }, size.x - 20, 92);
    d.path(&[_]Vec2f{ .{ .x = 0.5, .y = top + 0.5 }, .{ .x = size.x - 0.5, .y = top + 0.5 }, .{ .x = size.x - 0.5, .y = top + size.y - cut - 0.2 }, .{ .x = size.x - cut - 0.2, .y = top + size.y - 0.5 }, .{ .x = 0.5, .y = top + size.y - 0.5 } }, colors.mix(if (f.live) accent else if (f.guarded) d.colors().danger else d.colors().line, accent, lift), 1, true);

    if (f.live) {
        const s: Ui.TextStyle = .{ .font = .heading, .size = 10, .spacing = 2, .color = d.colors().bg };
        const word = d.measure("LIVE", s);
        d.rect(.{ .x = 10, .y = top + 10 }, .{ .x = @ceil(word.x) + 12, .y = @ceil(word.y) + 6 }, accent, 0, 0);
        _ = d.text(.{ .x = 16, .y = top + 13 }, "LIVE", s);
    }
}

const Face = struct {
    f: *const Cover,
    image: ?*Image,
    edge: []const Vec2f,
    size: Vec2f,
    top: f32,
    grown: f32,
    jolt: Jolt,

    fn draw(x: Face, d: Ui.Draw) void {
        const i = x.image orelse return x.f.plain(d, x.size, x.top, x.grown, x.jolt);
        const all = x.size.scale(x.grown);
        const from = x.size.sub(all).scale(0.5).add(x.jolt.by).add(.{ .x = 0, .y = x.top });
        d.pictureIn(x.edge, .from(i), from, all, x.jolt.on(0xFFFFFFFF), false);
    }
};

/// Its emblem and its name, for a game with no picture.
fn plain(f: *const Cover, d: Ui.Draw, size: Vec2f, top: f32, grown: f32, jolt: Jolt) void {
    const middle: Vec2f = Vec2f.add(.{ .x = size.x / 2, .y = top + size.y * 0.12 + 60 }, jolt.by);
    emblems.draw(d, f.cover.id, middle, 120 * grown, jolt.on(f.palette.sun), f.palette.ground);

    const color = colors.fade(if (f.guarded) d.colors().danger else d.colors().second, 0.3);
    const from = @round(size.y * 0.6);
    var y = from;
    while (y < size.y) : (y += 22) d.rect(.{ .x = 0, .y = top + y }, .{ .x = if (y > size.y - 16) size.x - 16 + (size.y - y) else size.x, .y = 1 }, color, 0, 0);
    var x: f32 = 0;
    while (x < size.x) : (x += 22) d.rect(.{ .x = x, .y = top + from }, .{ .x = 1, .y = size.y - from - @max(x - (size.x - 16), 0) }, color, 0, 0);

    const style: Ui.TextStyle = .{ .font = .title, .size = 16, .spacing = 1, .room = size.x - 24, .fit = .wrap };
    const tall = d.measure(f.name, style).y;
    const at: Vec2f = .{ .x = 12, .y = top + size.y - 12 - tall };
    if (jolt.by.x != 0) for ([_]f32{ 1.5, -1.5 }, [_]u32{ d.colors().second, d.colors().accent }) |by, tint| {
        var ghost = style;
        ghost.color = tint;
        _ = d.text(at.add(.{ .x = jolt.by.x * by, .y = 0 }), f.name, ghost);
    };
    _ = d.text(at.add(jolt.by), f.name, style);
}

/// What a cover's drawn by as it glitches, in four steps as the mouse comes over it.
const Jolt = struct {
    by: Vec2f = .zero,

    /// A tint over the whole picture.
    tint: ?u32 = null,

    /// `t` from 0 to 1 through it.
    fn at(t: f32, d: Ui.Draw) Jolt {
        const steps = [_]Jolt{ .{ .by = .{ .x = -4, .y = 0 }, .tint = d.colors().second }, .{ .by = .{ .x = 3, .y = -1 } }, .{ .by = .{ .x = -2, .y = 1 }, .tint = d.colors().accent }, .{ .by = .{ .x = 2, .y = 0 } } };
        return if (t >= 1) .{} else steps[@intFromFloat(t * steps.len)];
    }

    fn on(j: Jolt, color: u32) u32 {
        return if (j.tint) |tint| colors.mix(color, tint, 0.35) else color;
    }
};
