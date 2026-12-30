//! Shapes, gradients, glows and text, used by the widgets. In a `Surface`'s layout units, before scaling.

const std = @import("std");
const imgui = @import("lib_imgui");
const c = imgui.c;
const math = @import("lib_math");
const caps = @import("caps.zig");
const fonts = @import("fonts.zig");
const marks = @import("marks.zig");
const Face = fonts.Face;
const Glitch = @import("Glitch.zig");
const Pictures = @import("Pictures.zig");

const Vec2f = math.Vec2f;

/// ImGui's version of it.
pub fn im(at: Vec2f) c.ImVec2 {
    return .{ .x = at.x, .y = at.y };
}

fn ims(points: []const Vec2f) [*]const c.ImVec2 {
    comptime std.debug.assert(@sizeOf(Vec2f) == @sizeOf(c.ImVec2) and @offsetOf(Vec2f, "y") == @offsetOf(c.ImVec2, "y"));
    return @ptrCast(points.ptr);
}

/// As ImGui packs them: red lowest, alpha highest.
pub const Color = u32;

pub fn rgb(hex: u24) Color {
    return 0xFF000000 | @as(u32, @byteSwap(hex));
}

/// `#rrggbb`.
pub fn parse(text: []const u8) ?Color {
    if (text.len != 7 or text[0] != '#') return null;
    return rgb(std.fmt.parseInt(u24, text[1..], 16) catch return null);
}

/// `color` with `alpha` of its opacity.
pub fn fade(color: Color, alpha: f32) Color {
    const a = @as(f32, @floatFromInt(color >> 24)) * std.math.clamp(alpha, 0, 1);
    return (color & 0xFFFFFF) | (@as(u32, @intFromFloat(@round(a))) << 24);
}

pub fn mix(a: Color, b: Color, t: f32) Color {
    var out: Color = 0;
    inline for (.{ 0, 8, 16, 24 }) |shift| {
        const x: f32 = @floatFromInt((a >> shift) & 0xFF);
        const y: f32 = @floatFromInt((b >> shift) & 0xFF);
        out |= @as(u32, @intFromFloat(@round(std.math.lerp(x, y, std.math.clamp(t, 0, 1))))) << shift;
    }
    return out;
}

/// A gradient's colour at `at`, from 0 to 1.
pub const Stop = struct { at: f32, color: Color };

fn colorAt(stops: []const Stop, at: f32) Color {
    if (at <= stops[0].at) return stops[0].color;
    for (stops[1..], stops[0 .. stops.len - 1]) |b, a| if (at <= b.at) return mix(a.color, b.color, (at - a.at) / (b.at - a.at));
    return stops[stops.len - 1].color;
}

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn right(r: Rect) f32 {
        return r.x + r.w;
    }

    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }

    pub fn inset(r: Rect, by: f32) Rect {
        return .{ .x = r.x + by, .y = r.y + by, .w = r.w - 2 * by, .h = r.h - 2 * by };
    }

    pub fn overlap(r: Rect, with: Rect) Rect {
        const x = @max(r.x, with.x);
        const y = @max(r.y, with.y);
        return .{ .x = x, .y = y, .w = @min(r.right(), with.right()) - x, .h = @min(r.bottom(), with.bottom()) - y };
    }

    pub fn has(r: Rect, at: Vec2f) bool {
        return at.x >= r.x and at.y >= r.y and at.x < r.right() and at.y < r.bottom();
    }

    fn min(r: Rect) c.ImVec2 {
        return .{ .x = r.x, .y = r.y };
    }

    fn max(r: Rect) c.ImVec2 {
        return .{ .x = r.right(), .y = r.bottom() };
    }
};

/// A convex outline, clockwise from its top left.
pub const Shape = struct {
    points: [5]Vec2f,
    len: usize,

    pub fn rect(r: Rect) Shape {
        return .{ .points = .{ .{ .x = r.x, .y = r.y }, .{ .x = r.right(), .y = r.y }, .{ .x = r.right(), .y = r.bottom() }, .{ .x = r.x, .y = r.bottom() }, undefined }, .len = 4 };
    }

    /// Its bottom right corner cut off, `x` along and `y` up.
    pub fn cut(r: Rect, x: f32, y: f32) Shape {
        return .{ .points = .{ .{ .x = r.x, .y = r.y }, .{ .x = r.right(), .y = r.y }, .{ .x = r.right(), .y = r.bottom() - y }, .{ .x = r.right() - x, .y = r.bottom() }, .{ .x = r.x, .y = r.bottom() } }, .len = 5 };
    }

    pub fn slice(s: *const Shape) []const Vec2f {
        return s.points[0..s.len];
    }
};

/// A point while clipping a gradient: how far along it is, and its opacity, which fades out at the shape's edge.
const Corner = struct { at: Vec2f, along: f32, cover: f32 };

/// A triangle or an edge cut by two lines has at most this many corners.
const max_cut = 9;

/// The part of `points` past `at` along the gradient, or before it with `side` -1.
fn cut(points: []const Corner, at: f32, side: f32, out: *[max_cut]Corner) []const Corner {
    var n: usize = 0;
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        const da = (a.along - at) * side;
        const db = (b.along - at) * side;
        if (da >= 0) {
            out[n] = a;
            n += 1;
        }
        if ((da > 0 and db < 0) or (da < 0 and db > 0)) {
            const t = da / (da - db);
            out[n] = .{ .at = a.at.lerp(b.at, t), .along = at, .cover = std.math.lerp(a.cover, b.cover, t) };
            n += 1;
        }
    }
    return out[0..n];
}

/// Whether clockwise points never turn back.
fn convex(points: []const Vec2f) bool {
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        const d = points[(i + 2) % points.len];
        if ((b.x - a.x) * (d.y - b.y) - (b.y - a.y) * (d.x - b.x) < 0) return false;
    }
    return true;
}

/// 1 if they go round clockwise, else -1.
fn turn(points: []const Vec2f) f32 {
    var area: f32 = 0;
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        area += (a.x - points[0].x) * (b.y - points[0].y) - (b.x - points[0].x) * (a.y - points[0].y);
    }
    return if (area < 0) -1 else 1;
}

pub const Style = struct {
    face: Face,

    /// As CSS has sizes, the em.
    size: f32,

    color: Color,

    /// Added between letters.
    spacing: f32 = 0,

    /// All in capitals, however it's written.
    caps: bool = false,

    glow: ?Glow = null,

    /// Down its letters, instead of `color`.
    stops: []const Stop = &.{},

    /// What the keys and icons in it are drawn with. Null leaves them as text.
    marks: ?*const fonts.Faces = null,

    pub const Glow = struct { color: Color, radius: f32 };

    pub fn height(s: Style) f32 {
        return s.size * s.face.line;
    }

    pub fn in(s: Style, color: Color) Style {
        var out = s;
        out.color = color;
        return out;
    }

    pub fn width(s: Style, text: []const u8) f32 {
        return s.fitting(text, std.math.floatMax(f32)).width;
    }

    /// Its width less the last letter's spacing, as it looks.
    fn wide(s: Style, text: []const u8) f32 {
        return s.trimmed(text, s.width(text));
    }

    /// As much of `text` from its start as `room` holds.
    pub fn fitting(s: Style, text: []const u8, room: f32) struct { len: usize, width: f32 } {
        const font = s.baked();
        var x: f32 = 0;
        var it: Letters = .{ .text = text, .marked = s.marks != null };
        while (true) {
            const at = it.at;
            const next = x + s.spacing + switch (it.next() orelse break) {
                .letter => |letter| c.wraith_advance(font, s.height(), s.cased(letter)),
                .mark => |m| s.markWidth(m),
            };
            if (next - s.spacing > room) return .{ .len = at, .width = x };
            x = next;
        }
        return .{ .len = text.len, .width = x };
    }

    /// The size `text` takes.
    pub fn measure(s: Style, b: Block, text: []const u8) Vec2f {
        var size: Vec2f = .{ .x = 0, .y = 0 };
        var it = s.lines(b, text);
        while (it.next()) |l| size = .{ .x = @max(size.x, l.width), .y = size.y + s.height() };
        return size;
    }

    fn lines(s: Style, b: Block, text: []const u8) Lines {
        return .{ .style = s, .block = b, .rest = text };
    }

    /// Looked up once for a run of letters, as finding it takes longer than a letter does.
    fn baked(s: Style) *c.ImFontBaked {
        return c.wraith_baked(s.face.font, s.height()).?;
    }

    /// A key's cap has to fit its line.
    fn markHigh(s: Style, m: marks.Mark) f32 {
        return switch (m.what) {
            .key => @round(@min(s.size * 1.15, s.height())),
            .icon => s.size,
        };
    }

    fn markWidth(s: Style, m: marks.Mark) f32 {
        return switch (m.what) {
            .key => |chord| caps.width(s.marks.?, chord, s.markHigh(m)),
            .icon => |of| iconWidth(s.marks.?, s.markHigh(m), of),
        };
    }

    fn cased(s: Style, letter: c.ImWchar) c.ImWchar {
        return if (s.caps) capital(letter) else letter;
    }

    /// `width`, less the spacing after its last letter.
    fn trimmed(s: Style, text: []const u8, all: f32) f32 {
        return if (text.len == 0) 0 else all - s.spacing;
    }
};

/// In the scripts that have them.
fn capital(letter: c.ImWchar) c.ImWchar {
    return switch (letter) {
        'a'...'z', 0xE0...0xF6, 0xF8...0xFE, 0x3B1...0x3C1, 0x3C3...0x3CB, 0x430...0x44F => letter - 0x20,
        0x450...0x45F => letter - 0x50,
        0x3C2 => 0x3A3,
        0xFF => 0x178,
        // Every other one of these
        0x100...0x12F, 0x14A...0x177 => letter & ~@as(c.ImWchar, 1),
        else => letter,
    };
}

pub fn iconWidth(faces: *const fonts.Faces, size: f32, of: u21) f32 {
    var buf: [4]u8 = undefined;
    const style: Style = .{ .face = faces.icons, .size = size, .color = 0 };
    return style.width(buf[0 .. std.unicode.utf8Encode(of, &buf) catch return 0]);
}

pub const Side = enum { left, center, right };

/// Where lines of text go.
pub const Block = struct {
    /// How wide they may be, null for as wide as the longest.
    room: ?f32 = null,

    side: Side = .left,

    /// What to do with longer text.
    fit: enum { spill, cut, wrap } = .spill,
};

const dots = "…";

const Lines = struct {
    style: Style,
    block: Block,

    /// Null once it's all been given.
    rest: ?[]const u8,

    const Line = struct { text: []const u8, width: f32, cut: bool = false };

    fn next(l: *Lines) ?Line {
        const s = l.style;
        const rest = l.rest orelse return null;
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = std.mem.trimEnd(u8, rest[0..end], "\r");
        const after = if (end < rest.len) rest[end + 1 ..] else null;
        l.rest = after;
        const room = l.block.room orelse return .{ .text = line, .width = s.wide(line) };
        switch (l.block.fit) {
            .spill => {},
            .cut => {
                const all = s.fitting(line, room);
                if (all.len == line.len) return .{ .text = line, .width = s.trimmed(line, all.width) };
                const end_width = s.width(dots);
                const left = s.fitting(line, room - end_width);
                return .{ .text = line[0..left.len], .width = left.width + s.trimmed(dots, end_width), .cut = true };
            },
            .wrap => {
                const all = s.fitting(line, room);
                const fits = all.len;
                if (fits == line.len) return .{ .text = line, .width = s.trimmed(line, all.width) };
                // At a space, or within a word too long for a line
                var first: Letters = .{ .text = line, .marked = s.marks != null };
                _ = first.next();
                const space = std.mem.findScalarLast(u8, line[0 .. fits + 1], ' ') orelse 0;
                const at = if (space > 0) space else @max(fits, first.at);
                const left = std.mem.trimEnd(u8, line[0..at], " ");
                const right = std.mem.trimStart(u8, line[at..], " ");
                if (right.len > 0) l.rest = rest[right.ptr - rest.ptr ..];
                return .{ .text = left, .width = s.wide(left) };
            },
        }
        return .{ .text = line, .width = s.wide(line) };
    }
};

/// Iterates code points, and marks if it's `marked`. Invalid ones become the replacement character.
const Letters = struct {
    text: []const u8,
    marked: bool,
    at: usize = 0,

    const One = union(enum) { letter: c.ImWchar, mark: marks.Mark };

    fn next(l: *Letters) ?One {
        if (l.at >= l.text.len) return null;
        const rest = l.text[l.at..];
        if (l.marked) if (marks.first(rest)) |m| {
            l.at += m.len;
            return .{ .mark = m };
        };
        return .{ .letter = l.letter(rest) };
    }

    fn letter(l: *Letters, rest: []const u8) c.ImWchar {
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
        if (len > rest.len) {
            l.at = l.text.len;
            return 0xFFFD;
        }
        l.at += len;
        return std.math.cast(c.ImWchar, std.unicode.utf8Decode(rest[0..len]) catch 0xFFFD) orelse 0xFFFD;
    }
};

/// Marks the list to erase from here until `drawing`. These are never actually called.
pub fn erasing(_: ?*const c.ImDrawList, _: ?*const c.ImDrawCmd) callconv(.c) void {}

/// Marks textures to draw with square pixels, until `drawing`.
pub fn sharpening(list: ?*const c.ImDrawList, cmd: ?*const c.ImDrawCmd) callconv(.c) void {
    std.mem.doNotOptimizeAway(list);
    std.mem.doNotOptimizeAway(cmd);
}

pub fn drawing(list: ?*const c.ImDrawList, _: ?*const c.ImDrawCmd) callconv(.c) void {
    // Two that do the same could be one
    std.mem.doNotOptimizeAway(list);
}

/// Somewhere in what a painter has drawn.
pub const Mark = struct { vertex: usize, index: usize };

pub const Painter = struct {
    list: *c.ImDrawList,

    /// How strong the light round things is, from 0 to 1.
    lit: f32 = 1,

    pub fn fill(p: Painter, r: Rect, color: Color) void {
        c.ImDrawList_AddRectFilled(p.list, r.min(), r.max(), color);
    }

    pub fn fillShape(p: Painter, s: Shape, color: Color) void {
        c.ImDrawList_AddConvexPolyFilled(p.list, ims(s.slice()), @intCast(s.len), color, 0);
    }

    /// Erases everything inside `points`, a convex outline, so a clear window shows what's behind it. Our own windows only.
    pub fn erase(p: Painter, points: []const Vec2f) void {
        c.ImDrawList_AddCallback(p.list, erasing);
        c.ImDrawList_AddConvexPolyFilled(p.list, ims(points), @intCast(points.len), 0xFFFFFFFF, 0);
        c.ImDrawList_AddCallback(p.list, drawing);
    }

    /// Replaces what's drawn there with `fill`, in whole pixels, as partly erased ones would show what's behind the window.
    pub fn replace(p: Painter, r: Rect, color: Color) void {
        const from, const to = .{ c.ImVec2{ .x = p.whole(r.x), .y = p.whole(r.y) }, c.ImVec2{ .x = p.whole(r.right()), .y = p.whole(r.bottom()) } };
        for ([_]Color{ 0xFFFFFFFF, color }, [_]c.ImDrawCallback{ erasing, drawing }) |one, as| {
            c.ImDrawList_AddCallback(p.list, as);
            c.ImDrawList_PrimReserve(p.list, 6, 4);
            c.ImDrawList_PrimRect(p.list, from, to, one);
        }
    }

    /// Its line inside it.
    pub fn outline(p: Painter, s: Shape, color: Color, thickness: f32) void {
        var in = s;
        offset(&in, -thickness / 2);
        c.ImDrawList_AddPolyline(p.list, ims(&in.points), @intCast(in.len), color, thickness, c.ImDrawFlags_Closed);
    }

    pub fn line(p: Painter, a: Vec2f, b: Vec2f, color: Color, thickness: f32) void {
        c.ImDrawList_AddLineEx(p.list, im(a), im(b), color, thickness, 0);
    }

    const most_at_once = 128;

    /// Through every point, and back to the first if `closed`.
    pub fn path(p: Painter, points: []const Vec2f, color: Color, thickness: f32, closed: bool) void {
        if (points.len < 2) return;
        if (closed) return c.ImDrawList_AddPolyline(p.list, ims(points), std.math.cast(c_int, points.len) orelse return, color, thickness, c.ImDrawFlags_Closed);
        // Drawn in chunks sharing a segment, so there's no gap. ImGui allocates for the longest line yet, so one that grows would allocate every frame
        var rest = points;
        while (true) {
            const part = rest[0..@min(rest.len, most_at_once)];
            c.ImDrawList_AddPolyline(p.list, ims(part), @intCast(part.len), color, thickness, 0);
            if (part.len == rest.len) return;
            rest = rest[part.len - 2 ..];
        }
    }

    /// Filled, or its line inside it if `thickness` isn't 0.
    pub fn round(p: Painter, r: Rect, color: Color, rounding: f32, thickness: f32) void {
        if (!(r.w > 0 and r.h > 0)) return;
        if (thickness == 0) c.ImDrawList_AddRectFilledEx(p.list, r.min(), r.max(), color, rounding, 0) else c.ImDrawList_AddRectEx(p.list, r.min(), r.max(), color, rounding, thickness, 0);
    }

    /// As `round`, about `at`.
    pub fn circle(p: Painter, at: Vec2f, radius: f32, color: Color, thickness: f32) void {
        if (!(radius > 0)) return;
        if (thickness == 0) c.ImDrawList_AddCircleFilled(p.list, im(at), radius, color, 0) else c.ImDrawList_AddCircleEx(p.list, im(at), radius, color, 0, thickness, 0);
    }

    /// Fills any outline whose edges don't cross, in either direction. May reverse `points`.
    pub fn polygon(p: Painter, points: []Vec2f, color: Color) void {
        if (points.len < 3) return;
        if (turn(points) < 0) std.mem.reverse(Vec2f, points);
        const n: c_int = std.math.cast(c_int, points.len) orelse return;
        if (convex(points)) c.ImDrawList_AddConvexPolyFilled(p.list, ims(points), n, color, 0) else c.ImDrawList_AddConcavePolyFilled(p.list, ims(points), n, color);
    }

    /// Left to right.
    pub fn across(p: Painter, r: Rect, stops: []const Stop) void {
        for (stops[1..], stops[0 .. stops.len - 1]) |b, a| {
            c.ImDrawList_AddRectFilledMultiColor(p.list, .{ .x = r.x + r.w * a.at, .y = r.y }, .{ .x = r.x + r.w * b.at, .y = r.bottom() }, a.color, b.color, b.color, a.color);
        }
    }

    /// Top to bottom.
    pub fn down(p: Painter, r: Rect, stops: []const Stop) void {
        for (stops[1..], stops[0 .. stops.len - 1]) |b, a| {
            c.ImDrawList_AddRectFilledMultiColor(p.list, .{ .x = r.x, .y = r.y + r.h * a.at }, .{ .x = r.right(), .y = r.y + r.h * b.at }, a.color, a.color, b.color, b.color);
        }
    }

    /// A convex outline filled with a gradient from `from` to `to`, its end colours carrying on past them.
    pub fn shade(p: Painter, points: []const Vec2f, from: Vec2f, to: Vec2f, stops: []const Stop) void {
        if (points.len < 3 or stops.len == 0) return;
        const g: Gradient = .init(points, from, to, p.list._FringeScale / 2);
        const last = stops.len - 1;
        p.band(g, -std.math.inf(f32), stops[0].at, stops[0].color, stops[0].color);
        for (stops[1..], stops[0..last]) |b, a| p.band(g, a.at, b.at, a.color, b.color);
        p.band(g, stops[last].at, std.math.inf(f32), stops[last].color, stops[last].color);
    }

    const Gradient = struct {
        points: []const Vec2f,
        from: Vec2f,
        step: Vec2f,

        /// Half of what its edge fades over, towards its outside.
        edge: f32,

        fn init(points: []const Vec2f, from: Vec2f, to: Vec2f, edge: f32) Gradient {
            const d = to.sub(from);
            return .{ .points = points, .from = from, .step = d.scale(1 / @max(d.lengthSq(), 0.0001)), .edge = edge * turn(points) };
        }

        fn corner(g: Gradient, i: usize, outside: bool) Corner {
            const at = moved(g.points, i % g.points.len, if (outside) g.edge else -g.edge);
            return .{ .at = at, .along = at.sub(g.from).dot(g.step), .cover = if (outside) 0 else 1 };
        }
    };

    /// The part from `start` to `end` of it.
    fn band(p: Painter, g: Gradient, start: f32, end: f32, a: Color, b: Color) void {
        if (!(end > start) or (a | b) >> 24 == 0) return;
        const first = g.corner(0, false);
        for (1..g.points.len - 1) |i| p.piece(&.{ first, g.corner(i, false), g.corner(i + 1, false) }, start, end, a, b);
        for (0..g.points.len) |i| p.piece(&.{ g.corner(i, false), g.corner(i, true), g.corner(i + 1, true), g.corner(i + 1, false) }, start, end, a, b);
    }

    fn piece(p: Painter, of: []const Corner, start: f32, end: f32, a: Color, b: Color) void {
        var buf: [2][max_cut]Corner = undefined;
        const points = cut(cut(of, start, 1, &buf[0]), end, -1, &buf[1]);
        if (points.len < 3) return;
        const white = c.ImGui_GetFontTexUvWhitePixel();
        c.ImDrawList_PrimReserve(p.list, @intCast((points.len - 2) * 3), @intCast(points.len));
        const base = p.list._VtxCurrentIdx;
        for (points) |v| {
            const tint = if (a == b) a else mix(a, b, (v.along - start) / (end - start));
            c.ImDrawList_PrimWriteVtx(p.list, im(v.at), white, fade(tint, v.cover));
        }
        for (1..points.len - 1) |i| for ([_]usize{ 0, i, i + 1 }) |k| c.ImDrawList_PrimWriteIdx(p.list, base + @as(u32, @intCast(k)));
    }

    /// Draws a picture that covers `r`, clipped to a convex outline and cropped to keep its shape.
    pub fn picture(p: Painter, points: []const Vec2f, what: *const Pictures.Ref, r: Rect, color: Color, sharp: bool) void {
        const size = what.size;
        if (points.len < 3 or !(size.x > 0 and size.y > 0)) return;
        const all = size.scale(@max(r.w / size.x, r.h / size.y));
        const from: Vec2f = .{ .x = r.x + (r.w - all.x) / 2, .y = r.y + (r.h - all.y) / 2 };
        const edge = p.list._FringeScale / 2 * turn(points);
        if (sharp) c.ImDrawList_AddCallback(p.list, sharpening);
        defer if (sharp) c.ImDrawList_AddCallback(p.list, drawing);
        c.ImDrawList_PushTexture(p.list, what.texture);
        defer c.ImDrawList_PopTexture(p.list);
        const n: u32 = @intCast(points.len);
        c.ImDrawList_PrimReserve(p.list, @intCast((n - 2) * 3 + n * 6), @intCast(n * 2));
        const base = p.list._VtxCurrentIdx;
        for (0..n) |i| for ([_]f32{ -edge, edge }, [_]Color{ color, fade(color, 0) }) |by, tint| {
            const at = moved(points, i, by);
            c.ImDrawList_PrimWriteVtx(p.list, im(at), .{ .x = (at.x - from.x) / all.x, .y = (at.y - from.y) / all.y }, tint);
        };
        for (1..n - 1) |i| for ([_]u32{ 0, @intCast(i), @intCast(i + 1) }) |k| c.ImDrawList_PrimWriteIdx(p.list, base + k * 2);
        for (0..n) |i| {
            const a = base + @as(u32, @intCast(i)) * 2;
            const b = base + ((@as(u32, @intCast(i)) + 1) % n) * 2;
            for ([_]u32{ a, a + 1, b + 1, a, b + 1, b }) |k| c.ImDrawList_PrimWriteIdx(p.list, k);
        }
    }

    /// Thin lines across it, `every` apart, as a CRT's.
    pub fn scanlines(p: Painter, r: Rect, color: Color, every: f32, thickness: f32) void {
        var y = @ceil(r.y / every) * every;
        while (y + thickness <= r.bottom()) : (y += every) p.fill(.{ .x = r.x, .y = y, .w = r.w, .h = thickness }, color);
    }

    pub fn grid(p: Painter, r: Rect, color: Color, every: f32) void {
        p.clip(r);
        defer p.unclip();
        var x = r.x;
        while (x < r.right()) : (x += every) p.fill(.{ .x = x, .y = r.y, .w = 1, .h = r.h }, color);
        var y = r.y;
        while (y < r.bottom()) : (y += every) p.fill(.{ .x = r.x, .y = y, .w = r.w, .h = 1 }, color);
    }

    pub fn clip(p: Painter, r: Rect) void {
        c.ImDrawList_PushClipRect(p.list, r.min(), r.max(), true);
    }

    pub fn unclip(p: Painter) void {
        c.ImDrawList_PopClipRect(p.list);
    }

    /// Light around a convex outline, fading out over `radius`, as CSS' box shadows do.
    pub fn glow(p: Painter, points: []const Vec2f, color: Color, radius: f32) void {
        if (points.len < 3 or p.lit == 0) return;
        const way = turn(points);
        var count: usize = 0;
        for (0..points.len) |i| count += Bend.init(points, i, way).rays();
        var out: Rays = .init(p, count, fade(color, p.lit));
        for (points, 0..) |at, i| {
            const bend: Bend = .init(points, i, way);
            const rays = bend.rays();
            for (0..rays) |k| {
                const d = bend.before.lerp(bend.after, if (rays == 1) 0.5 else @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(rays - 1))).normalize();
                out.add(at, d.scale(radius));
            }
        }
    }

    /// Out of the edges either side of a corner.
    const Bend = struct {
        before: Vec2f,
        after: Vec2f,

        fn init(points: []const Vec2f, i: usize, way: f32) Bend {
            const a = outward(points[(i + points.len - 1) % points.len], points[i]);
            const b = outward(points[i], points[(i + 1) % points.len]);
            return .{ .before = a.scale(way), .after = b.scale(way) };
        }

        /// More around a sharper one, 6 for a square's.
        fn rays(b: Bend) usize {
            const angle = std.math.acos(std.math.clamp(b.before.dot(b.after), -1, 1));
            return 1 + @as(usize, @intFromFloat(@ceil(std.math.clamp(angle / (std.math.pi / 10.0) - 0.01, 0, 10))));
        }
    };

    /// Light from its edges inwards.
    pub fn glowInside(p: Painter, s: Shape, color: Color, radius: f32) void {
        if (p.lit == 0) return;
        var out: Rays = .init(p, s.len, fade(color, p.lit));
        for (s.slice(), 0..) |at, i| {
            const in = moved(s.slice(), i, -radius);
            out.add(at, in.sub(at));
        }
    }

    /// Light along `count` rays next to each other, round to the first, fading as a blur does.
    const Rays = struct {
        p: Painter,
        white: c.ImVec2,
        tints: [steps + 1]Color,

        const steps = 8;

        fn init(p: Painter, count: usize, color: Color) Rays {
            const n: u32 = @intCast(count);
            const row = steps + 1;
            c.ImDrawList_PrimReserve(p.list, @intCast(steps * n * 6), @intCast(row * n));
            const base = p.list._VtxCurrentIdx;
            for (0..n) |ray| for (0..steps) |step| {
                const a = base + @as(u32, @intCast(ray * row + step));
                const b = base + @as(u32, @intCast(((ray + 1) % n) * row + step));
                for ([_]u32{ a, b, b + 1, a, b + 1, a + 1 }) |x| c.ImDrawList_PrimWriteIdx(p.list, x);
            };
            var out: Rays = .{ .p = p, .white = c.ImGui_GetFontTexUvWhitePixel(), .tints = undefined };
            for (&out.tints, 0..) |*tint, step| {
                const left = 1 - @as(f32, @floatFromInt(step)) / steps;
                tint.* = fade(color, 0.5 * left * left * left);
            }
            return out;
        }

        fn add(r: *Rays, from: Vec2f, along: Vec2f) void {
            for (r.tints, 0..) |tint, step| {
                const t = @as(f32, @floatFromInt(step)) / steps;
                c.ImDrawList_PrimWriteVtx(r.p.list, im(from.add(along.scale(t))), r.white, tint);
            }
        }
    };

    /// An ellipse of light, brightest at its middle.
    pub fn light(p: Painter, at: Vec2f, rx: f32, ry: f32, color: Color) void {
        const around = 48;
        // Half at its middle, as an edge is
        for (0..2) |_| {
            var rays: Rays = .init(p, around, color);
            for (0..around) |i| {
                const angle = std.math.tau * @as(f32, @floatFromInt(i)) / around;
                rays.add(at, .{ .x = @cos(angle) * rx, .y = @sin(angle) * ry });
            }
        }
    }

    /// The part of a disc from `top` to `bottom`, each from 0 to 1 down it.
    pub fn disc(p: Painter, r: Rect, top: f32, bottom: f32, color: Color) void {
        const steps = 32;
        var points: [2 * (steps + 1)]Vec2f = undefined;
        const radius = r.w / 2;
        // Even in angle, as its ends curve the most
        const a0 = std.math.acos(1 - 2 * top);
        const a1 = std.math.acos(1 - 2 * bottom);
        for (0..steps + 1) |i| {
            const angle = std.math.lerp(a0, a1, @as(f32, @floatFromInt(i)) / steps);
            const y = r.y + radius * (1 - @cos(angle));
            points[i] = .{ .x = r.x + radius + radius * @sin(angle), .y = y };
            points[points.len - 1 - i] = .{ .x = r.x + radius - radius * @sin(angle), .y = y };
        }
        c.ImDrawList_AddConvexPolyFilled(p.list, ims(&points), points.len, color, 0);
    }

    /// Marks where the next drawing starts, for `dim` and similar.
    pub fn mark(p: Painter) Mark {
        return .{ .vertex = @intCast(p.list.VtxBuffer.Size), .index = @intCast(p.list.IdxBuffer.Size) };
    }

    /// Fades everything drawn since `from`.
    pub fn dim(p: Painter, from: Mark, alpha: f32) void {
        for (imgui.items(p.list.VtxBuffer)[from.vertex..]) |*v| v.col = fade(v.col, alpha);
    }

    /// Fades everything drawn since `from`, from full at `top` to nothing at `bottom`.
    pub fn fadeOut(p: Painter, from: Mark, top: f32, bottom: f32) void {
        for (imgui.items(p.list.VtxBuffer)[from.vertex..]) |*v| v.col = fade(v.col, std.math.clamp((bottom - v.pos.y) / (bottom - top), 0, 1));
    }

    /// Rotates everything drawn since `from` around `about`, clockwise in radians.
    pub fn tilt(p: Painter, from: Mark, about: Vec2f, by: f32) void {
        for (imgui.items(p.list.VtxBuffer)[from.vertex..]) |*v| {
            const x = v.pos.x - about.x;
            const y = v.pos.y - about.y;
            v.pos = .{ .x = about.x + x * @cos(by) - y * @sin(by), .y = about.y + x * @sin(by) + y * @cos(by) };
        }
    }

    /// Cuts everything drawn since `from` into strips along `r`, shifted as `j` says, with `colors` at their ends. ImGui's mouse areas don't move.
    pub fn glitch(p: Painter, from: Mark, r: Rect, j: Glitch.Jolt, colors: [2]Color) void {
        const wide = r.w >= r.h;
        const to = p.mark();
        const commands: usize = @intCast(p.list.CmdBuffer.Size);
        // Past its edges, for its glow
        const start = if (wide) r.y else r.x;
        const thick = if (wide) r.h else r.w;
        const ends = [_]f32{ -std.math.floatMax(f32), @round(start + thick * j.cuts[0]), @round(start + thick * j.cuts[1]), std.math.floatMax(f32) };
        for (j.by, ends[0..3], ends[1..]) |by, low, high| p.strip(from, to, commands, wide, by, low, high);
        for (imgui.items(p.list.VtxBuffer)[from.vertex..to.vertex]) |*v| v.col = fade(v.col, 0);
        // Beside it, not behind, as it's transparent while it fades
        for (j.by, ends[0..3], ends[1..]) |by, low, high| {
            const a = @max(low, start);
            const b = @min(high, start + thick) - a;
            if (wide) {
                p.fill(.{ .x = r.x + by - j.apart, .y = a, .w = j.apart, .h = b }, colors[0]);
                p.fill(.{ .x = r.right() + by, .y = a, .w = j.apart, .h = b }, colors[1]);
            } else {
                p.fill(.{ .x = a, .y = r.y + by - j.apart, .w = b, .h = j.apart }, colors[0]);
                p.fill(.{ .x = a, .y = r.bottom() + by, .w = b, .h = j.apart }, colors[1]);
            }
        }
    }

    /// Copies what's between two marks, shifted by `by` and clipped from `low` to `high`, using the first `commands`.
    fn strip(p: Painter, from: Mark, to: Mark, commands: usize, wide: bool, by: f32, low: f32, high: f32) void {
        const move: Vec2f = if (wide) .{ .x = by } else .{ .y = by };
        const base = p.list._VtxCurrentIdx;
        c.ImDrawList_PrimReserve(p.list, 0, @intCast(to.vertex - from.vertex));
        // Looked up each time, as the lists move as they grow
        for (from.vertex..to.vertex) |i| {
            const v = imgui.items(p.list.VtxBuffer)[i];
            c.ImDrawList_PrimWriteVtx(p.list, .{ .x = v.pos.x + move.x, .y = v.pos.y + move.y }, v.uv, v.col);
        }
        for (0..commands) |i| {
            const cmd = imgui.items(p.list.CmdBuffer)[i];
            if (cmd.UserCallback) |call| {
                if (cmd.IdxOffset >= from.index) c.ImDrawList_AddCallback(p.list, call);
                continue;
            }
            const first = @max(cmd.IdxOffset, from.index);
            const end = cmd.IdxOffset + cmd.ElemCount;
            if (end <= first) continue;
            var of = cmd.ClipRect;
            of = .{ .x = of.x + move.x, .y = of.y + move.y, .z = of.z + move.x, .w = of.w + move.y };
            if (wide) {
                of.y = @max(of.y, low);
                of.w = @min(of.w, high);
            } else {
                of.x = @max(of.x, low);
                of.z = @min(of.z, high);
            }
            if (of.z <= of.x or of.w <= of.y) continue;
            c.ImDrawList_PushClipRect(p.list, .{ .x = of.x, .y = of.y }, .{ .x = of.z, .y = of.w }, false);
            defer c.ImDrawList_PopClipRect(p.list);
            c.ImDrawList_PushTexture(p.list, cmd.TexRef);
            defer c.ImDrawList_PopTexture(p.list);
            c.ImDrawList_PrimReserve(p.list, @intCast(end - first), 0);
            for (first..end) |at| c.ImDrawList_PrimWriteIdx(p.list, imgui.items(p.list.IdxBuffer)[at] - @as(u32, @intCast(from.vertex)) + base);
        }
    }

    /// `x`, `y` is the top left of its line. Returns where it ends.
    pub fn text(p: Painter, s: Style, x: f32, y: f32, str: []const u8) f32 {
        if (s.glow) |g| if (p.lit > 0) {
            // A blur, as copies of it spiralling out, each fainter. More for a wider one, so none shows
            const copies: usize = @trunc(std.math.clamp(g.radius * 2, 12, 48));
            const all: f32 = @floatFromInt(copies);
            for (0..copies) |i| {
                const n = (@as(f32, @floatFromInt(i)) + 0.5) / all;
                const out = @sqrt(n) * g.radius * 0.6;
                const angle = @as(f32, @floatFromInt(i)) * 2.39996;
                _ = p.letters(s, x + @cos(angle) * out, y + @sin(angle) * out, str, &.{.{ .at = 0, .color = fade(g.color, p.lit * 1.7 * (1 - n) / all) }});
            }
        };
        // On whole pixels, to be sharp
        return p.letters(s, p.whole(x), p.whole(y), str, if (s.stops.len > 0) s.stops else &.{.{ .at = 0, .color = s.color }});
    }

    /// The nearest whole pixel to `at`, at the display's scale.
    fn whole(p: Painter, at: f32) f32 {
        return @round(at * p.list._InvFringeScale) * p.list._FringeScale;
    }

    /// Down the middle of `r`, cut short with an ellipsis if it can't hold it.
    pub fn textIn(p: Painter, s: Style, r: Rect, side: Side, str: []const u8) void {
        const wide = s.wide(str);
        if (wide > r.w + 1) return p.textWithin(s, r.x, r.y + (r.h - s.height()) / 2, r.w, str);
        const x = switch (side) {
            .left => r.x,
            .center => r.x + (r.w - wide) / 2,
            .right => r.right() - wide,
        };
        _ = p.text(s, x, r.y + (r.h - s.height()) / 2, str);
    }

    /// On one line, cut short with an ellipsis if `room` can't hold it.
    pub fn textWithin(p: Painter, s: Style, x: f32, y: f32, room: f32, str: []const u8) void {
        _ = p.block(s, x, y, .{ .room = room, .fit = .cut }, str);
    }

    /// Lines of text from their top left, giving the size they took.
    pub fn block(p: Painter, s: Style, x: f32, y: f32, b: Block, str: []const u8) Vec2f {
        const room = b.room orelse if (b.side == .left) 0 else s.measure(b, str).x;
        var size: Vec2f = .{ .x = 0, .y = 0 };
        var it = s.lines(b, str);
        while (it.next()) |l| {
            const at = y + size.y;
            defer size = .{ .x = @max(size.x, l.width), .y = size.y + s.height() };
            const left = x + switch (b.side) {
                .left => 0,
                .center => (room - l.width) / 2,
                .right => room - l.width,
            };
            const end = p.text(s, left, at, l.text);
            if (l.cut) _ = p.text(s, end, at, dots);
        }
        return size;
    }

    /// In the middle of its line.
    fn drawMark(p: Painter, s: Style, x: f32, y: f32, m: marks.Mark, color: Color) void {
        const high = s.markHigh(m);
        const top = y + (s.height() - high) / 2;
        switch (m.what) {
            .key => |chord| _ = caps.draw(p, s.marks.?, .{ .x = x, .y = top }, chord, high, color),
            .icon => |of| p.icon(s.marks.?, .{ .x = x, .y = top, .w = s.markWidth(m), .h = high }, high, color, of),
        }
    }

    /// In the middle of `r`.
    pub fn icon(p: Painter, faces: *const fonts.Faces, r: Rect, size: f32, color: Color, of: u21) void {
        var buf: [4]u8 = undefined;
        const str = buf[0 .. std.unicode.utf8Encode(of, &buf) catch return];
        const style: Style = .{ .face = faces.icons, .size = size, .color = color };
        _ = p.text(style, r.x + (r.w - style.width(str)) / 2, r.y + (r.h - size) / 2, str);
    }

    fn letters(p: Painter, s: Style, left: f32, top: f32, str: []const u8, stops: []const Stop) f32 {
        // Drawn before any room's reserved, as a new glyph can move the others' in the atlas
        const wide = s.width(str);
        const font = s.baked();
        const y = top;
        const high = s.height();
        var x = left;
        var it: Letters = .{ .text = str, .marked = s.marks != null };
        while (it.next()) |one| {
            const letter = switch (one) {
                .letter => |l| l,
                .mark => |m| {
                    p.drawMark(s, x, y, m, stops[0].color);
                    x += s.markWidth(m) + s.spacing;
                    continue;
                },
            };
            var g: c.WraithGlyph = undefined;
            c.wraith_glyph(font, high, s.cased(letter), &g);
            defer x += g.advance + s.spacing;
            if (!g.visible) continue;
            const x0 = x + g.x0;
            const x1 = x + g.x1;
            const y0 = y + g.y0;
            const y1 = y + g.y1;
            if (stops.len == 1) {
                c.ImDrawList_PrimReserve(p.list, 6, 4);
                c.ImDrawList_PrimRectUV(p.list, .{ .x = x0, .y = y0 }, .{ .x = x1, .y = y1 }, .{ .x = g.u0, .y = g.v0 }, .{ .x = g.u1, .y = g.v1 }, stops[0].color);
                continue;
            }
            // Cut into bands at each stop, each shaded from one to the next
            var from = y0;
            for (0..stops.len + 1) |i| {
                const to = if (i == stops.len) y1 else @min(y1, y + stops[i].at * high);
                if (to <= from) continue;
                const v0 = std.math.lerp(g.v0, g.v1, (from - y0) / (y1 - y0));
                const v1 = std.math.lerp(g.v0, g.v1, (to - y0) / (y1 - y0));
                const above = colorAt(stops, (from - y) / high);
                const below = colorAt(stops, (to - y) / high);
                c.ImDrawList_PrimReserve(p.list, 6, 4);
                const base = p.list._VtxCurrentIdx;
                c.ImDrawList_PrimWriteVtx(p.list, .{ .x = x0, .y = from }, .{ .x = g.u0, .y = v0 }, above);
                c.ImDrawList_PrimWriteVtx(p.list, .{ .x = x1, .y = from }, .{ .x = g.u1, .y = v0 }, above);
                c.ImDrawList_PrimWriteVtx(p.list, .{ .x = x1, .y = to }, .{ .x = g.u1, .y = v1 }, below);
                c.ImDrawList_PrimWriteVtx(p.list, .{ .x = x0, .y = to }, .{ .x = g.u0, .y = v1 }, below);
                for ([_]u32{ 0, 1, 2, 0, 2, 3 }) |k| c.ImDrawList_PrimWriteIdx(p.list, base + k);
                from = to;
            }
        }
        return left + wide;
    }
};

/// Out of an edge from `a` to `b`.
fn outward(a: Vec2f, b: Vec2f) Vec2f {
    return Vec2f.init(b.y - a.y, a.x - b.x).normalize();
}

/// Corner `i` once each edge of a clockwise outline's moved out by `by`, or in if it's negative.
fn moved(points: []const Vec2f, i: usize, by: f32) Vec2f {
    const at = points[i];
    const a = outward(points[(i + points.len - 1) % points.len], at);
    const b = outward(at, points[(i + 1) % points.len]);
    // A sharp one would go on forever
    return at.add(a.add(b).scale(by / @max(1 + a.dot(b), 0.1)));
}

/// Each edge moved out by `by`, or in if it's negative.
fn offset(s: *Shape, by: f32) void {
    const was = s.*;
    for (0..s.len) |i| s.points[i] = moved(was.slice(), i, by);
}

const tests = struct {
    test "colours" {
        try std.testing.expectEqual(0xFFFFF23D, rgb(0x3df2ff));
        try std.testing.expectEqual(rgb(0x3df2ff), parse("#3df2ff").?);
        try std.testing.expectEqual(null, parse("3df2ff0"));
        try std.testing.expectEqual(0x80FFFFFF, fade(rgb(0xffffff), 0.5));
        try std.testing.expectEqual(rgb(0x808080), mix(rgb(0), rgb(0xffffff), 0.5));
    }

    test "capitals" {
        const from = [_]c.ImWchar{ 'a', 0xE9, 0xF7, 0x3C3, 0x44F, 0x451, 0x119, 'Z', '1', 0xDF };
        const to = [_]c.ImWchar{ 'A', 0xC9, 0xF7, 0x3A3, 0x42F, 0x401, 0x118, 'Z', '1', 0xDF };
        for (from, to) |a, b| try std.testing.expectEqual(b, capital(a));
    }

    test "offsetting a cut shape keeps its edges square" {
        var s: Shape = .cut(.{ .x = 0, .y = 0, .w = 100, .h = 50 }, 10, 10);
        offset(&s, -1);
        try std.testing.expectApproxEqAbs(1, s.points[0].x, 0.001);
        try std.testing.expectApproxEqAbs(99, s.points[2].x, 0.001);
        try std.testing.expectApproxEqAbs(49, s.points[4].y, 0.001);
    }

    test "keeping part of a gradient" {
        // Its right follows a cut corner
        const points = [_]Corner{ .{ .at = .{ .x = 0, .y = 40 }, .along = 40, .cover = 1 }, .{ .at = .{ .x = 100, .y = 40 }, .along = 40, .cover = 1 }, .{ .at = .{ .x = 90, .y = 50 }, .along = 50, .cover = 0 }, .{ .at = .{ .x = 0, .y = 50 }, .along = 50, .cover = 0 } };
        var buf: [2][max_cut]Corner = undefined;
        const low = cut(cut(&points, 45, 1, &buf[0]), 60, -1, &buf[1]);
        try std.testing.expectEqual(4, low.len);
        for (low) |v| try std.testing.expect(v.along >= 45 and v.at.x <= 95.001 and v.cover <= 0.501);
        try std.testing.expectEqual(0, cut(&points, 51, 1, &buf[0]).len);
    }

    test "which way an outline goes round" {
        const square = [_]Vec2f{ .{ .x = 0, .y = 0 }, .{ .x = 9, .y = 0 }, .{ .x = 9, .y = 9 }, .{ .x = 0, .y = 9 } };
        try std.testing.expectEqual(1, turn(&square));
        try std.testing.expectEqual(-1, turn(&.{ square[3], square[2], square[1], square[0] }));
    }
};

test {
    _ = tests;
}
