//! The overlay's bar, with a tile for each window, along the bottom or a side. One thread only.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Ui = @import("wraith_ui").Wraith.Ui;
const paint = @import("../draw/paint.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Base = @import("Base.zig");
const Rect = paint.Rect;
const Shape = paint.Shape;
const Color = paint.Color;
const fade = paint.fade;
const mix = paint.mix;

const Bar = @This();

const side = 56;
const gap = 10;

/// From the edge of the screen.
const away = 24;

a: std.mem.Allocator,

base: Base = .{ .comes = .{ .glitch = .{} } },

// Its tiles' places, computed each frame
wides: std.ArrayList(f32) = .empty,
spots: std.ArrayList(Spot) = .empty,
lines: std.ArrayList(f32) = .empty,

pub const Place = Ui.BarPlace;

pub const Tile = struct {
    /// Unique on the bar, and what `draw` says was pressed.
    id: u32,

    label: []const u8,

    /// Its label's first letter without one.
    icon: ?u21 = null,

    state: Ui.TileState = .{},

    /// Draws a line between different groups.
    group: u32 = 0,
};

pub const Options = struct {
    /// In the order they're shown.
    tiles: []const Tile,

    show: bool = true,
    place: Place = .bottom,
};

/// Which line a tile's on, and how far along it.
const Spot = struct { line: usize, at: f32, split: bool };

pub fn init(a: std.mem.Allocator) Bar {
    return .{ .a = a };
}

pub fn deinit(b: *Bar) void {
    b.wides.deinit(b.a);
    b.spots.deinit(b.a);
    b.lines.deinit(b.a);
}

/// Wraps `wides` into lines up to `room`, with `between` between tiles and extra around group lines. Returns the longest line.
fn arrange(b: *Bar, tiles: []const Tile, room: f32, between: f32) !f32 {
    b.spots.clearRetainingCapacity();
    b.lines.clearRetainingCapacity();
    var longest: f32 = 0;
    for (tiles, b.wides.items, 0..) |one, wide, i| {
        const other = i > 0 and tiles[i - 1].group != one.group;
        const before = if (other) 2 * between + 1 else between;
        const n = b.lines.items.len;
        if (n == 0 or b.lines.items[n - 1] + before + wide > room) {
            try b.lines.append(b.a, wide);
            try b.spots.append(b.a, .{ .line = n, .at = 0, .split = false });
        } else {
            const line = &b.lines.items[n - 1];
            try b.spots.append(b.a, .{ .line = n - 1, .at = line.* + before, .split = other });
            line.* += before + wide;
        }
        longest = @max(longest, b.lines.items[b.lines.items.len - 1]);
    }
    return longest;
}

/// Call in a frame of `w`, outside any window. Drawn in front. Returns the id of the pressed tile.
pub fn draw(b: *Bar, w: *Widgets, all: Rect, o: Options) ?u32 {
    if (!b.base.step(w, o.show)) return null;
    const pressed = b.paintAll(w, all, o) catch return null;
    return if (o.show) pressed else null;
}

fn paintAll(b: *Bar, w: *Widgets, all: Rect, o: Options) !?u32 {
    const t = &w.theme.colors;
    const across = o.place == .bottom;
    b.wides.clearRetainingCapacity();
    try b.wides.appendNTimes(b.a, side, o.tiles.len);
    const ends: f32 = if (across) 16 else 18;

    // From one line to the next, with their marks
    const step: f32 = if (across) side + 14 else side + 16;
    const longest = try b.arrange(o.tiles, (if (across) all.w else all.h) - 2 * away - 2 * ends, gap);
    const long = longest + 2 * ends;
    const thick = step * @as(f32, @floatFromInt(b.lines.items.len)) + if (across) @as(f32, 17) else 16;
    const r: Rect = switch (o.place) {
        else => .{ .x = @round(all.x + (all.w - long) / 2), .y = all.bottom() - away - thick, .w = long, .h = thick },
        .left => .{ .x = all.x + away, .y = @round(all.y + (all.h - long) / 2), .w = thick, .h = long },
        .right => .{ .x = all.right() - away - thick, .y = @round(all.y + (all.h - long) / 2), .w = thick, .h = long },
    };
    const opened = b.base.open(w, "Bar", r);
    defer b.base.close(w, opened);
    const p = w.p;
    const shape: Shape = .cut(r, 18, 18);
    p.glow(shape.slice(), fade(t.second, 0.6), 34);
    p.fillShape(shape, fade(t.bg, 0.95));
    p.outline(shape, t.lineOn, 1);
    w.neon(.{ .x = r.x, .y = r.y, .w = r.w, .h = 2 });

    var pressed: ?u32 = null;
    var named: ?struct { []const u8, Rect } = null;
    for (o.tiles, b.spots.items) |*one, spot| {
        const along = @round((longest - b.lines.items[spot.line]) / 2) + spot.at + ends;
        const line = step * @as(f32, @floatFromInt(spot.line));
        const at: Vec2f = switch (o.place) {
            else => .{ .x = r.x + along, .y = r.y + 14 + line },
            .left => .{ .x = r.x + 16 + line, .y = r.y + along },
            .right => .{ .x = r.right() - 16 - side - line, .y = r.y + along },
        };
        if (spot.split) p.fill(if (across) .{ .x = at.x - gap - 1, .y = at.y + 8, .w = 1, .h = side - 16 } else .{ .x = at.x + 8, .y = at.y - gap - 1, .w = side - 16, .h = 1 }, t.lineStrong);
        const place: Rect = .{ .x = at.x, .y = at.y, .w = side, .h = side };
        const s = tile(w, place, one, o.place);
        if (s.clicked) pressed = one.id;
        if (s.entered != null) named = .{ one.label, place };
    }
    if (named) |n| {
        const style = w.body(16);
        const wide = @ceil(style.width(n[0])) + 28;
        const high = 34;
        const of = n[1];
        const x = switch (o.place) {
            else => std.math.clamp(of.x + (side - wide) / 2, all.x + 8, @max(all.right() - wide - 8, all.x + 8)),
            .left => r.right() + 12,
            .right => r.x - 12 - wide,
        };
        const sheet: Rect = .{ .x = @round(x), .y = if (across) r.y - 12 - high else of.y + (side - high) / 2, .w = wide, .h = high };
        w.sheet(sheet);
        p.textIn(style, .{ .x = sheet.x + 14, .y = sheet.y, .w = wide - 28, .h = high }, .center, n[0]);
    }
    return pressed;
}

fn tile(w: *Widgets, r: Rect, one: *const Tile, place: Place) Widgets.State {
    const t = &w.theme.colors;
    const p = w.p;
    c.ImGui_PushIDInt(@bitCast(one.id));
    defer c.ImGui_PopID();
    const s = w.item("tile", r, one.state.focused);

    // Hidden off the edge of the screen until it's opened
    const up: f32 = if (s.held) 0 else 4 * s.hover;
    const to: Rect = switch (place) {
        else => .{ .x = r.x, .y = r.y - up, .w = r.w, .h = r.h },
        .left => .{ .x = r.x + up, .y = r.y, .w = r.w, .h = r.h },
        .right => .{ .x = r.x - up, .y = r.y, .w = r.w, .h = r.h },
    };
    const shape: Shape = .cut(to, 12, 12);
    if (s.on > 0) p.glow(shape.slice(), fade(t.accent, 0.7 * s.on), 18);
    if (s.hover > 0 and !s.held) p.glow(shape.slice(), fade(t.second, 0.8 * s.hover * (1 - s.on)), 18);
    const rest = if (s.held) t.lineOn else mix(t.card, t.selected, s.hover);
    p.fillShape(shape, mix(rest, mix(t.accent, t.accentLight, s.hover), s.on));
    p.outline(shape, mix(t.line, t.accent, @max(s.hover, s.on)), 1);
    sign(w, to, 28, one.icon, one.label, mix(mix(t.soft, t.accentLight, s.hover), t.bg, s.on));
    if (markOf(w, one)) |color| {
        const mark: Rect = switch (place) {
            else => .{ .x = r.x, .y = r.bottom() + 5, .w = r.w, .h = 3 },
            .left => .{ .x = r.x - 9, .y = r.y, .w = 3, .h = r.h },
            .right => .{ .x = r.right() + 6, .y = r.y, .w = 3, .h = r.h },
        };
        p.glow(Shape.rect(mark).slice(), fade(color, 0.8), 10);
        p.fill(mark, color);
    }
    if (one.state.attention) {
        const flag: Rect = .{ .x = to.right() - 8, .y = to.y - 4, .w = 12, .h = 12 };
        p.glow(Shape.rect(flag).slice(), t.warn, 12);
        p.fill(flag, t.warn);
    }
    return s;
}

fn markOf(w: *const Widgets, one: *const Tile) ?Color {
    const t = &w.theme.colors;
    if (one.state.attention) return t.warn;
    return if (one.state.open or one.state.focused) t.accent else null;
}

/// `icon`, or `label`'s first letter.
pub fn sign(w: *const Widgets, r: Rect, size: f32, icon: ?u21, label: []const u8, color: Color) void {
    if (icon) |of| return w.icon(r, size, color, of);
    if (label.len == 0) return;
    var style = w.strong(@round(size * 1.15)).in(color);
    style.caps = true;
    const len = std.unicode.utf8ByteSequenceLength(label[0]) catch 1;
    w.p.textIn(style, r, .center, label[0..@min(len, label.len)]);
}

// Tests

const testing = std.testing;

test "tiles go along a line, past a line between groups, and on to the next when it's full" {
    var b: Bar = .init(testing.allocator);
    defer b.deinit();
    const tiles = [_]Tile{ .{ .id = 1, .label = "A" }, .{ .id = 2, .label = "B" }, .{ .id = 3, .label = "C", .group = 1 }, .{ .id = 4, .label = "D", .group = 1 } };
    try b.wides.appendNTimes(testing.allocator, 50, 4);
    try testing.expectEqual(4 * 50 + 2 * 10 + 21, try b.arrange(&tiles, 400, 10));
    try testing.expectEqual(1, b.lines.items.len);
    try testing.expectEqual(Spot{ .line = 0, .at = 131, .split = true }, b.spots.items[2]);
    try testing.expectEqual(110, try b.arrange(&tiles, 120, 10));
    try testing.expectEqual(2, b.lines.items.len);
    try testing.expectEqual(Spot{ .line = 1, .at = 0, .split = false }, b.spots.items[2]);
    // No room for any is still one to a line
    _ = try b.arrange(&tiles, 10, 10);
    try testing.expectEqual(4, b.lines.items.len);
}

test "a tile's pressed wherever the bar is, and not once it's hidden" {
    const Surface = @import("../surface/Surface.zig");
    const tiles = [_]Tile{ .{ .id = 7, .label = "Seven" }, .{ .id = 9, .label = "Nine" } };
    const all: Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };
    // With the second tile's middle
    const Case = struct { Options, Vec2f };
    for ([_]Case{
        .{ .{ .tiles = &tiles }, .{ .x = 433, .y = 530 } },
        .{ .{ .tiles = &tiles, .place = .left }, .{ .x = 68, .y = 333 } },
        .{ .{ .tiles = &tiles, .place = .right }, .{ .x = 732, .y = 333 } },
    }) |case| {
        var surface: Surface = try .init(testing.allocator, Surface.test_options);
        defer surface.deinit();
        var b: Bar = .init(testing.allocator);
        defer b.deinit();
        var o = case[0];
        for ([_]bool{ true, false }) |show| {
            o.show = show;
            var got: ?u32 = null;
            for (0..40) |i| {
                surface.mouse(case[1]);
                if (i == 20 or i == 21) surface.button(.left, i == 20);
                surface.begin(800, 600, 1, 0.02);
                defer surface.end();
                surface.ui.begin();
                got = got orelse b.draw(&surface.ui, all, o);
            }
            try testing.expectEqual(if (show) @as(?u32, 9) else null, got);
        }
    }
}
