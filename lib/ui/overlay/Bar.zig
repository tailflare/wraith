//! The overlay's bar along the bottom or a side, with a tile per window. One thread only.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Ui = @import("wraith_ui").Wraith.Ui;
const paint = @import("../draw/paint.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Pictures = @import("../draw/Pictures.zig");
const Base = @import("Base.zig");
const window_flags = @import("frame.zig").flags;
const Rect = paint.Rect;
const Shape = paint.Shape;
const Color = paint.Color;
const fade = paint.fade;
const mix = paint.mix;

const Bar = @This();

const side = 56;
const gap = 10;

/// From the screen's edge.
const away = 24;

// A list of windows
const row_h = 30;
const list_pad = 6;

/// From a tile, clear of the bar.
const list_away = 28;

a: std.mem.Allocator,

base: Base = .{},

listing: ?u32 = null,

// Tile places, computed each frame
wides: std.ArrayList(f32) = .empty,
spots: std.ArrayList(Spot) = .empty,
lines: std.ArrayList(f32) = .empty,

pub const Place = Ui.BarPlace;

pub const Tile = struct {
    /// Unique. `draw` returns it when pressed.
    id: u32,

    label: []const u8,

    /// Null for the label's first letter.
    icon: ?u21 = null,

    /// Instead of `icon`, in its own colours.
    picture: ?Pictures.Picture = null,

    state: Ui.TileState = .{},

    /// A line separates groups.
    group: u32 = 0,

    /// Listed while the mouse is on the tile.
    windows: []const Window = &.{},

    /// Greys it out, with this as its tip.
    why_off: ?[]const u8 = null,
};

pub const Window = struct {
    /// Unique in its tile.
    id: u32,

    title: []const u8,
};

pub const Pressed = struct {
    tile: u32,

    /// Null for the tile itself.
    window: ?u32 = null,
};

pub const Options = struct {
    tiles: []const Tile,

    show: bool = true,
    place: Place = .bottom,
};

/// Its line, how far along, and whether a group line comes before it.
const Spot = struct { line: usize, at: f32, split: bool };

pub fn init(a: std.mem.Allocator) Bar {
    return .{ .a = a };
}

pub fn deinit(b: *Bar) void {
    b.wides.deinit(b.a);
    b.spots.deinit(b.a);
    b.lines.deinit(b.a);
}

/// Wraps `wides` into lines up to `room`, with extra space around group lines. Returns the longest.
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

/// In a frame of `w`, outside any window. Returns what was pressed.
pub fn draw(b: *Bar, w: *Widgets, all: Rect, o: Options) ?Pressed {
    if (!o.show) b.listing = null;
    if (!b.base.step(w, o.show)) return null;
    const pressed = b.paintAll(w, all, o) catch return null;
    return if (o.show) pressed else null;
}

fn paintAll(b: *Bar, w: *Widgets, all: Rect, o: Options) !?Pressed {
    const t = &w.theme.colors;
    const across = o.place == .bottom;
    b.wides.clearRetainingCapacity();
    try b.wides.appendNTimes(b.a, side, o.tiles.len);
    const ends: f32 = if (across) 16 else 18;

    // Between lines, marks included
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

    var pressed: ?Pressed = null;
    var named: ?struct { []const u8, Rect } = null;
    var listed: ?struct { *const Tile, Rect } = null;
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
        if (s.clicked and one.why_off == null) pressed = .{ .tile = one.id };
        if (s.entered != null) {
            b.listing = if (one.windows.len > 0 and o.show) one.id else null;
            if (b.listing == null) named = .{ one.why_off orelse one.label, place };
        }
        if (b.listing == one.id and one.windows.len > 0) listed = .{ one, place };
    }
    // Another tile may have taken over since
    if (listed) |l| if (b.listing == l[0].id) {
        if (b.list(w, all, l[0], l[1], o.place)) |id| pressed = .{ .tile = l[0].id, .window = id };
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

/// Until the mouse leaves both. Returns the pressed one.
fn list(b: *Bar, w: *Widgets, all: Rect, one: *const Tile, of: Rect, place: Place) ?u32 {
    const t = &w.theme.colors;
    const name = w.body(13).in(t.soft);
    const style = w.body(16);
    var wide = name.width(one.label);
    for (one.windows) |x| wide = @max(wide, style.width(x.title));
    wide = @min(@max(@ceil(wide) + 2 * list_pad + 20, 160), all.w - 16);
    const n: f32 = @floatFromInt(one.windows.len);
    const row = @min(row_h, (all.h - side - away - list_away - row_h - 2 * list_pad) / n);
    const high = row_h + row * n + 2 * list_pad;
    const sheet: Rect = .{
        .x = @round(switch (place) {
            else => std.math.clamp(of.x + (of.w - wide) / 2, all.x + 8, @max(all.right() - wide - 8, all.x + 8)),
            .left => of.right() + list_away,
            .right => of.x - list_away - wide,
        }),
        .y = @round(if (place == .bottom) of.y - list_away - high else std.math.clamp(of.y + (of.h - high) / 2, all.y + 8, @max(all.bottom() - high - 8, all.y + 8))),
        .w = wide,
        .h = high,
    };
    // Reaches the tile, so the mouse can get there
    const r: Rect = switch (place) {
        else => .{ .x = sheet.x, .y = sheet.y, .w = wide, .h = high + list_away },
        .left => .{ .x = of.right(), .y = sheet.y, .w = wide + list_away, .h = high },
        .right => .{ .x = sheet.x, .y = sheet.y, .w = wide + list_away, .h = high },
    };
    c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    c.ImGui_SetNextWindowViewport(c.ImGui_GetMainViewport().*.ID);
    _ = c.ImGui_Begin("Bar windows", null, window_flags | c.ImGuiWindowFlags_NoFocusOnAppearing);
    c.ImGui_PopStyleVar();
    defer c.ImGui_End();
    c.wraith_to_front();
    const back = w.p;
    defer w.p = back;
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    c.ImDrawList_PushClipRectFullScreen(w.p.list);
    defer c.ImDrawList_PopClipRect(w.p.list);

    w.sheet(sheet);
    const in = sheet.inset(list_pad);
    w.p.textIn(name, .{ .x = in.x + 10, .y = in.y, .w = in.w - 20, .h = row_h }, .left, one.label);
    var pressed: ?u32 = null;
    for (one.windows, 0..) |*x, i| {
        c.ImGui_PushIDInt(@bitCast(x.id));
        defer c.ImGui_PopID();
        const at: Rect = .{ .x = in.x, .y = in.y + row_h + row * @as(f32, @floatFromInt(i)), .w = in.w, .h = row };
        const s = w.item("window", at, false);
        if (s.hover > 0) w.p.fill(at, fade(t.selected, s.hover));
        w.p.textIn(style.in(mix(t.text, t.accentLight, s.hover)), .{ .x = at.x + 10, .y = at.y, .w = at.w - 20, .h = at.h }, .left, x.title);
        if (s.clicked) pressed = x.id;
    }
    const mouse = c.ImGui_GetIO().*.MousePos;
    const over = c.ImGui_IsWindowHovered(c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem) or of.has(.{ .x = mouse.x, .y = mouse.y });
    if (pressed != null or !over) b.listing = null;
    return pressed;
}

fn tile(w: *Widgets, r: Rect, one: *const Tile, place: Place) Widgets.State {
    const t = &w.theme.colors;
    const p = w.p;
    c.ImGui_PushIDInt(@bitCast(one.id));
    defer c.ImGui_PopID();
    const s = w.item("tile", r, one.state.focused);
    if (one.why_off != null) {
        const shape: Shape = .cut(r, 12, 12);
        p.fillShape(shape, fade(t.card, 0.5));
        p.outline(shape, fade(t.line, 0.5), 1);
        sign(w, r, 28, one, fade(t.soft, 0.3));
        return s;
    }

    // Lifts under the mouse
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
    sign(w, to, 28, one, mix(mix(t.soft, t.accentLight, s.hover), t.bg, s.on));
    if (markOf(w, one)) |color| {
        const mark: Rect = switch (place) {
            else => .{ .x = r.x, .y = r.bottom() + 5, .w = r.w, .h = 3 },
            .left => .{ .x = r.x - 9, .y = r.y, .w = 3, .h = r.h },
            .right => .{ .x = r.right() + 6, .y = r.y, .w = 3, .h = r.h },
        };
        for (split(mark, one.windows.len > 0)) |part| {
            p.glow(Shape.rect(part).slice(), fade(color, 0.8), 10);
            p.fill(part, color);
        }
    }
    if (one.state.attention) {
        const flag: Rect = .{ .x = to.right() - 8, .y = to.y - 4, .w = 12, .h = 12 };
        p.glow(Shape.rect(flag).slice(), t.warn, 12);
        p.fill(flag, t.warn);
    }
    return s;
}

/// A short end piece means more windows.
fn split(mark: Rect, more: bool) [2]Rect {
    const end: f32 = if (more) 8 else 0;
    const off: f32 = if (more) end + 5 else 0;
    return if (mark.w > mark.h) .{
        .{ .x = mark.x, .y = mark.y, .w = mark.w - off, .h = mark.h },
        .{ .x = mark.right() - end, .y = mark.y, .w = end, .h = mark.h },
    } else .{
        .{ .x = mark.x, .y = mark.y, .w = mark.w, .h = mark.h - off },
        .{ .x = mark.x, .y = mark.bottom() - end, .w = mark.w, .h = end },
    };
}

fn markOf(w: *const Widgets, one: *const Tile) ?Color {
    const t = &w.theme.colors;
    if (one.state.attention) return t.warn;
    return if (one.state.open or one.state.focused) t.accent else null;
}

/// Its picture or icon, or its label's first letter.
fn sign(w: *Widgets, r: Rect, size: f32, one: *const Tile, color: Color) void {
    if (one.picture != null or one.icon != null) return w.mark(r, size, color, one.icon, one.picture);
    const label = one.label;
    if (label.len == 0) return;
    var style = w.strong(@round(size * 1.15)).in(color);
    style.caps = true;
    const len = std.unicode.utf8ByteSequenceLength(label[0]) catch 1;
    w.p.textIn(style, r, .center, label[0..@min(len, label.len)]);
}

const tests = struct {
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
        // Without room, still one per line
        _ = try b.arrange(&tiles, 10, 10);
        try testing.expectEqual(4, b.lines.items.len);
    }

    test "a tile's pressed wherever the bar is, and not once it's hidden or off" {
        const Surface = @import("../surface/Surface.zig");
        var tiles = [_]Tile{ .{ .id = 7, .label = "Seven" }, .{ .id = 9, .label = "Nine" } };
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
            for ([_][2]bool{ .{ true, false }, .{ true, true }, .{ false, false } }) |now| {
                const show, const is_off = now;
                o.show = show;
                tiles[1].why_off = if (is_off) "Not now" else null;
                var got: ?u32 = null;
                for (0..40) |i| {
                    surface.mouse(case[1]);
                    if (i == 20 or i == 21) surface.button(.left, i == 20);
                    surface.begin(800, 600, 1, 0.02);
                    defer surface.end();
                    surface.ui.begin();
                    if (b.draw(&surface.ui, all, o)) |x| got = got orelse x.tile;
                }
                try testing.expectEqual(if (show and !is_off) @as(?u32, 9) else null, got);
            }
        }
    }

    test "a tile's windows are listed while the mouse is on it or them, and pressed there" {
        const Surface = @import("../surface/Surface.zig");
        const windows = [_]Window{ .{ .id = 4, .title = "One" }, .{ .id = 5, .title = "Two" } };
        const tiles = [_]Tile{ .{ .id = 7, .label = "Seven" }, .{ .id = 9, .label = "Nine", .windows = &windows } };
        const all: Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };
        var surface: Surface = try .init(testing.allocator, Surface.test_options);
        defer surface.deinit();
        var b: Bar = .init(testing.allocator);
        defer b.deinit();
        const on_tile: Vec2f = .{ .x = 433, .y = 530 };
        var got: ?Pressed = null;
        // The tile, between it and the list, the second window, and away
        const Step = struct { Vec2f, ?u32 };
        for ([_]Step{ .{ .{ .x = 367, .y = 530 }, null }, .{ on_tile, 9 }, .{ .{ .x = 433, .y = 490 }, 9 }, .{ .{ .x = 433, .y = 453 }, 9 }, .{ .{ .x = 20, .y = 20 }, null }, .{ on_tile, 9 }, .{ .{ .x = 433, .y = 453 }, null } }, 0..) |step, n| {
            for (0..30) |i| {
                surface.mouse(step[0]);
                // Only click last
                if (n == 6 and (i == 20 or i == 21)) surface.button(.left, i == 20);
                surface.begin(800, 600, 1, 0.02);
                defer surface.end();
                surface.ui.begin();
                got = b.draw(&surface.ui, all, .{ .tiles = &tiles }) orelse got;
                if (got != null) break;
            }
            try testing.expectEqual(step[1], b.listing);
        }
        try testing.expectEqual(Pressed{ .tile = 9, .window = 5 }, got.?);
    }
};

test {
    _ = tests;
}
