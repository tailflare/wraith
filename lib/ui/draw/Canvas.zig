//! Part of a UI drawn on through `Wraith.Ui.Draw`, by a plugin or a program, with `paint`.

const std = @import("std");
const c = @import("lib_imgui").c;
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const math = @import("lib_math");
const paint = @import("paint.zig");
const Pictures = @import("Pictures.zig");
const Widgets = @import("../widgets/Widgets.zig");
const chords = @import("../widgets/chords.zig");
const Painter = paint.Painter;
const find_icon = @import("icon.zig").find;
const Rect = paint.Rect;
const Vec2f = math.Vec2f;

const Canvas = @This();

w: *Widgets,
p: Painter,
origin: Vec2f,

/// Drawing and mouse input are limited to this, in screen coordinates.
clip: Rect,

/// ImGui's, the same for all of one and its parts.
id: c.ImGuiID,

/// The mouse is over it, or over its parent, and no ImGui item is in the way.
over: bool,

/// State shared by a UI's canvases, some of it across frames.
pub const Shared = struct {
    /// What an open canvas draws with: its parts, and its position.
    memory: std.heap.ArenaAllocator.State = .{},

    /// Whose `clip` is set in its list.
    clipped: ?*const Canvas = null,

    grabs: Grabs = .{},

    /// Animations from the last frame, and this one's.
    before: Moving = .empty,
    now: Moving = .empty,

    const Moving = std.hash_map.Auto(Key, Motion);

    pub fn deinit(s: *Shared, a: std.mem.Allocator) void {
        s.memory.promote(a).deinit();
        s.before.deinit(a);
        s.now.deinit(a);
    }

    /// As a frame ends.
    pub fn settle(s: *Shared) void {
        s.grabs.settle();
        std.mem.swap(Moving, &s.before, &s.now);
        s.now.clearRetainingCapacity();
    }

    /// Null if out of memory.
    fn room(s: *Shared, a: std.mem.Allocator, T: type, n: usize) []T {
        var arena = s.memory.promote(a);
        defer s.memory = arena.state;
        return arena.allocator().alloc(T, n) catch &.{};
    }
};

/// Something of a canvas', by the id it was given.
const Key = struct { canvas: c.ImGuiID, id: u64, of: enum { grab, ease, elapsed } };

/// Which grab has the mouse. The nearest isn't known until all are drawn, so each frame uses the last one's result.
const Grabs = struct {
    hovered: ?Key = null,
    held: ?Key = null,
    pressed: ?Key = null,
    released: ?Key = null,

    /// Where `held` was pressed.
    from: Vec2f = .{ .x = 0, .y = 0 },

    /// `held` has been drawn this frame.
    drawn: bool = false,

    nearest: ?struct { key: Key, distance: f32 } = null,

    fn settle(g: *Grabs) void {
        const down = c.ImGui_IsMouseDown(c.ImGuiMouseButton_Left);
        const nearest = if (g.nearest) |n| n.key else null;
        g.pressed = null;
        g.released = null;
        if (g.held) |held| {
            if (!down and g.drawn) g.released = held;
            if (!down or !g.drawn) g.held = null;
        } else if (nearest != null and c.ImGui_IsMouseClicked(c.ImGuiMouseButton_Left)) {
            g.pressed = nearest;
            g.held = nearest;
            g.from = mouse();
        }
        g.hovered = if (g.held == null or std.meta.eql(g.held, nearest)) nearest else null;
        g.nearest = null;
        g.drawn = false;
    }
};

const Motion = struct {
    from: f32,
    to: f32,
    start: f64,

    fn at(m: Motion, now: f64, seconds: f32) f32 {
        const t = @as(f32, @floatCast(now - m.start)) / seconds;
        if (!(t < 1)) return m.to;
        const left = 1 - t;
        return std.math.lerp(m.from, m.to, 1 - left * left * left);
    }
};

fn mouse() Vec2f {
    const at = c.ImGui_GetIO().*.MousePos;
    return .{ .x = at.x, .y = at.y };
}

pub const Options = struct {
    /// How far past its edges it may draw.
    spill: f32 = 0,

    /// Whether the mouse is over its parent, when that takes the mouse instead.
    within: ?bool = null,
};

/// In the current window.
pub fn open(w: *Widgets, id: [*:0]const u8, r: Rect, options: Options) Canvas {
    var v: Canvas = .{ .w = w, .p = w.p, .origin = .{ .x = r.x, .y = r.y }, .clip = r.inset(-options.spill), .id = undefined, .over = undefined };
    if (options.within) |over| {
        v.id = c.ImGui_GetID(id);
        v.over = over;
        return v;
    }
    c.ImGui_SetCursorScreenPos(.{ .x = r.x, .y = r.y });
    c.ImGui_SetNextItemAllowOverlap();
    _ = c.ImGui_InvisibleButton(id, .{ .x = @max(r.w, 1), .y = @max(r.h, 1) }, 0);
    v.id = c.ImGui_GetItemID();
    v.over = c.ImGui_IsItemHovered(c.ImGuiHoveredFlags_AllowWhenOverlappedByItem);
    return v;
}

/// What to draw with, until `close`. Don't move this before then.
pub fn draw(v: *Canvas) Ui.Draw {
    return .from(v);
}

pub fn close(v: *Canvas) void {
    const s = &v.w.canvases;
    if (s.clipped != null) v.p.unclip();
    s.clipped = null;
    // Its memory is reused
    var arena = s.memory.promote(v.w.a);
    _ = arena.reset(.retain_capacity);
    s.memory = arena.state;
}

/// Its painter, clipped to it.
fn on(v: *const Canvas) Painter {
    const s = &v.w.canvases;
    if (s.clipped != v) {
        if (s.clipped != null) v.p.unclip();
        v.p.clip(v.clip);
        s.clipped = v;
    }
    return v.p;
}

fn place(v: *const Canvas, at: Vec2f) Vec2f {
    return v.origin.add(at);
}

fn back(v: *const Canvas, at: Vec2f) Vec2f {
    return at.sub(v.origin);
}

/// Between `0xRRGGBBAA` and ImGui's.
fn swap(color_: u32) u32 {
    return @byteSwap(color_);
}

/// `points` on the screen, none without the memory.
fn placed(v: *const Canvas, points: []const Vec2f) []Vec2f {
    const given = points;
    const out = v.w.canvases.room(v.w.a, Vec2f, given.len);
    for (out, given[0..out.len]) |*to, at| to.* = v.place(at);
    return out;
}

// `Wraith.Ui.Draw`

pub fn line(v: *Canvas, from: Vec2f, to: Vec2f, color_: u32, thickness: f32) void {
    v.on().line(v.place(from), v.place(to), swap(color_), thickness);
}

pub fn lines(v: *Canvas, points: []const Vec2f, color_: u32, thickness: f32) void {
    const p = v.on();
    const all = points;
    for (0..all.len / 2) |i| p.line(v.place(all[i * 2]), v.place(all[i * 2 + 1]), swap(color_), thickness);
}

pub fn path(v: *Canvas, points: []const Vec2f, color_: u32, thickness: f32, closed: bool) void {
    v.on().path(v.placed(points), swap(color_), thickness, closed);
}

pub fn rect(v: *Canvas, at: Vec2f, size: Vec2f, color_: u32, rounding: f32, thickness: f32) void {
    const from = v.place(at);
    v.on().round(.{ .x = from.x, .y = from.y, .w = size.x, .h = size.y }, swap(color_), rounding, thickness);
}

pub fn ground(v: *Canvas, at: Vec2f, size: Vec2f, color: u32) void {
    const from = v.place(at);
    const was = v.w.p;
    defer v.w.p = was;
    v.w.p = v.on();
    v.w.ground(.{ .x = from.x, .y = from.y, .w = size.x, .h = size.y }, swap(color));
}

pub fn circle(v: *Canvas, at: Vec2f, radius: f32, color_: u32, thickness: f32) void {
    v.on().circle(v.place(at), radius, swap(color_), thickness);
}

pub fn shape(v: *Canvas, points: []const Vec2f, color_: u32) void {
    v.on().polygon(v.placed(points), swap(color_));
}

pub fn shade(v: *Canvas, points: []const Vec2f, from: Vec2f, to: Vec2f, stops: []const Ui.ColorStop) void {
    const given = stops;
    const all = v.w.canvases.room(v.w.a, paint.Stop, given.len);
    for (all, given[0..all.len]) |*out, s| out.* = .{ .at = s.at, .color = swap(s.color) };
    v.on().shade(v.placed(points), v.place(from), v.place(to), all);
}

pub fn glow(v: *Canvas, points: []const Vec2f, color_: u32, radius: f32) void {
    v.on().glow(v.placed(points), swap(color_), radius);
}

pub fn mesh(v: *Canvas, vertices: []const Ui.DrawVertex, indices: []const u32) void {
    const corners = vertices;
    const all = indices;
    const whole = all[0 .. all.len / 3 * 3];
    if (whole.len == 0 or corners.len == 0) return;
    for (whole) |i| if (i >= corners.len) return;
    const list = v.on().list;
    const white = c.ImGui_GetFontTexUvWhitePixel();
    c.ImDrawList_PrimReserve(list, std.math.cast(c_int, whole.len) orelse return, std.math.cast(c_int, corners.len) orelse return);
    const base = list._VtxCurrentIdx;
    for (whole) |i| c.ImDrawList_PrimWriteIdx(list, base + i);
    for (corners) |at| c.ImDrawList_PrimWriteVtx(list, paint.im(v.place(at.at)), white, swap(at.color));
}

pub fn picture(v: *Canvas, of: Ui.Picture, at: Vec2f, size: Vec2f, color_: u32, sharp: bool) void {
    const from = v.place(at);
    const r: Rect = .{ .x = from.x, .y = from.y, .w = size.x, .h = size.y };
    v.pictured(of, paint.Shape.rect(r).slice(), r, color_, sharp);
}

pub fn pictureIn(v: *Canvas, points: []const Vec2f, of: Ui.Picture, at: Vec2f, size: Vec2f, color_: u32, sharp: bool) void {
    const from = v.place(at);
    v.pictured(of, v.placed(points), .{ .x = from.x, .y = from.y, .w = size.x, .h = size.y }, color_, sharp);
}

fn pictured(v: *Canvas, of: Ui.Picture, points: []const Vec2f, r: Rect, color_: u32, sharp: bool) void {
    v.w.picture(v.on(), Pictures.of(of) orelse return, points, r, swap(color_), sharp);
}

pub fn hovered(v: *Canvas) bool {
    return v.over;
}

pub fn text(v: *Canvas, at: Vec2f, str: []const u8, style: Ui.TextStyle) Vec2f {
    const from = v.place(at);
    return v.on().block(v.styled(style), from.x, from.y, block(style), str);
}

pub fn icon(v: *Canvas, name: []const u8, at: Vec2f, size: f32, color_: u32) void {
    const letter = find_icon(name) orelse return;
    const from = v.place(at);
    const was = v.w.p;
    defer v.w.p = was;
    v.w.p = v.on();
    v.w.icon(.{ .x = from.x, .y = from.y, .w = 0, .h = 0 }, size, swap(color_), letter);
}

pub fn measure(v: *Canvas, str: []const u8, style: Ui.TextStyle) Vec2f {
    return v.styled(style).measure(block(style), str);
}

fn styled(v: *const Canvas, s: Ui.TextStyle) paint.Style {
    const faces = &v.w.faces;
    return .{
        .face = switch (s.font) {
            .code => faces.mono,
            .heading => faces.display,
            .title => faces.heavy,
            else => faces.text,
        },
        .size = s.size,
        .color = swap(s.color),
        .spacing = s.spacing,
        .glow = if (s.glow > 0) .{ .color = swap(s.glowColor), .radius = s.glow } else null,
        .marks = if (s.marked) faces else null,
    };
}

fn block(s: Ui.TextStyle) paint.Block {
    return .{
        .room = if (s.room > 0) s.room else null,
        .side = switch (s.@"align") {
            .center => .center,
            .right => .right,
            else => .left,
        },
        .fit = switch (s.fit) {
            .cut => .cut,
            .wrap => .wrap,
            else => .spill,
        },
    };
}

pub fn within(v: *Canvas, at: Vec2f, size: Vec2f) Ui.Draw {
    const room = v.w.canvases.room(v.w.a, Canvas, 1);
    // Without the memory, it's drawn on the whole of this
    if (room.len == 0) return .from(v);
    const part = &room[0];
    const from = v.place(at);
    part.* = v.*;
    part.origin = from;
    part.clip = v.clip.overlap(.{ .x = from.x, .y = from.y, .w = size.x, .h = size.y });
    return .from(part);
}

pub fn apart(v: *Canvas, id: u64) Ui.Draw {
    const room = v.w.canvases.room(v.w.a, Canvas, 1);
    // Without memory, its ids are this one's
    if (room.len == 0) return .from(v);
    const part = &room[0];
    part.* = v.*;
    v.named(id);
    defer unnamed();
    part.id = c.ImGui_GetID("apart");
    return .from(part);
}

pub fn colors(v: *Canvas) Ui.Colors {
    var out = v.w.theme.colors;
    inline for (@typeInfo(Ui.Colors).@"struct".field_names) |name| @field(out, name) = swap(@field(out, name));
    return out;
}

pub fn grab(v: *Canvas, id: u64, at: Vec2f, radius: f32) Ui.Grab {
    const away = mouse().distance(v.place(at));
    return v.grabbed(id, if (away <= radius) away else null);
}

pub fn grabIn(v: *Canvas, id: u64, at: Vec2f, size: Vec2f) Ui.Grab {
    const from = v.place(at);
    return v.grabbed(id, if (Rect.has(.{ .x = from.x, .y = from.y, .w = size.x, .h = size.y }, mouse())) std.math.inf(f32) else null);
}

pub fn grabAlong(v: *Canvas, id: u64, points: []const Vec2f, radius: f32) Ui.Grab {
    const all = points;
    const m = mouse();
    var least: f32 = std.math.inf(f32);
    for (all, 0..) |at, i| least = @min(least, m.toLine(v.place(if (i == 0) at else all[i - 1]), v.place(at)));
    return v.grabbed(id, if (least <= radius) least else null);
}

/// Returns `away` from the mouse, or null if it can't be grabbed.
fn grabbed(v: *Canvas, id: u64, away: ?f32) Ui.Grab {
    const g = &v.w.canvases.grabs;
    const key: Key = .{ .canvas = v.id, .id = id, .of = .grab };
    if (away) |d| if (v.over and v.clip.has(mouse())) {
        if (g.nearest == null or d <= g.nearest.?.distance) g.nearest = .{ .key = key, .distance = d };
    };
    const held = std.meta.eql(g.held, key);
    if (held) g.drawn = true;
    const over = std.meta.eql(g.hovered, key);
    if (held or over) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Hand);
    return .{ .hovered = over, .held = held, .pressed = std.meta.eql(g.pressed, key), .released = std.meta.eql(g.released, key), .from = v.back(g.from), .at = v.back(mouse()) };
}

/// ImGui item `id` covers what's drawn until `unnamed`.
fn named(v: *const Canvas, id: u64) void {
    c.ImGui_PushIDInt(@bitCast(v.id));
    c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(id))));
    c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(id >> 32))));
}

fn unnamed() void {
    for (0..3) |_| c.ImGui_PopID();
}

pub fn area(v: *Canvas, id: u64, at: Vec2f, size: Vec2f) Ui.Area {
    const from = v.place(at);
    v.named(id);
    defer unnamed();
    // Arrow keys go to the drawing
    c.ImGui_PushItemFlag(c.ImGuiItemFlags_NoNav, true);
    defer c.ImGui_PopItemFlag();
    var got = v.w.area("area", .{ .x = from.x, .y = from.y, .w = size.x, .h = size.y });
    got.at = v.back(got.at);
    return got;
}

pub fn scrollbar(v: *Canvas, id: u64, at: Vec2f, size: Vec2f, first: f64, page: f64, all: f64) skry.Opt(f64) {
    const from = v.place(at);
    v.named(id);
    defer unnamed();
    const was = v.w.p;
    defer v.w.p = was;
    v.w.p = v.on();
    return .from(v.w.scrollbar("bar", .{ .x = from.x, .y = from.y, .w = size.x, .h = size.y }, first, page, all));
}

pub fn focused(_: *Canvas) bool {
    return c.ImGui_IsWindowFocused(0) and !c.ImGui_GetIO().*.WantTextInput;
}

pub fn pressed(v: *Canvas, keys: []const Ui.Chord) bool {
    if (!v.focused()) return false;
    var any = false;
    for (keys) |one| any = v.pressedOne(chords.of(one)) or any;
    return any;
}

fn pressedOne(v: *Canvas, one: c.ImGuiKeyChord) bool {
    if (one == 0) return false;
    const key = one & ~@as(c.ImGuiKeyChord, c.ImGuiMod_Mask_);
    c.wraith_own_key(key, v.id);
    return one & c.ImGuiMod_Mask_ == c.ImGui_GetIO().*.KeyMods and c.ImGui_IsKeyPressed(key);
}

pub fn typed(v: *Canvas) skry.String {
    const io = c.ImGui_GetIO();
    // Both are AltGr, which types letters
    if (!v.focused() or io.*.KeyCtrl != io.*.KeyAlt) return .empty;
    const letters = @import("lib_imgui").items(io.*.InputQueueCharacters);
    if (letters.len == 0) return .empty;
    const out = v.w.canvases.room(v.w.a, u8, letters.len * 4);
    var n: usize = 0;
    for (letters) |letter| {
        if (letter < ' ' or letter == 0x7F or out.len - n < 4) continue;
        n += std.unicode.utf8Encode(std.math.cast(u21, letter) orelse continue, out[n..]) catch continue;
    }
    return .from(out[0..n]);
}

pub fn ease(v: *Canvas, id: u64, to: f32, seconds: f32) f32 {
    const s = &v.w.canvases;
    const key: Key = .{ .canvas = v.id, .id = id, .of = .ease };
    const now = c.ImGui_GetTime();
    var m = s.now.get(key) orelse s.before.get(key) orelse Motion{ .from = to, .to = to, .start = now };
    if (m.to != to) m = .{ .from = m.at(now, seconds), .to = to, .start = now };
    // Without the memory, it's there at once next time
    s.now.put(v.w.a, key, m) catch {};
    return m.at(now, seconds);
}

pub fn pixelScale(_: *Canvas) f32 {
    return c.ImGui_GetIO().*.DisplayFramebufferScale.x;
}

pub fn elapsed(v: *Canvas, id: u64) f32 {
    const s = &v.w.canvases;
    const key: Key = .{ .canvas = v.id, .id = id, .of = .elapsed };
    const now = c.ImGui_GetTime();
    const m = s.now.get(key) orelse s.before.get(key) orelse Motion{ .from = 0, .to = 0, .start = now };
    s.now.put(v.w.a, key, m) catch {};
    return @floatCast(now - m.start);
}

pub fn mascot(v: *Canvas, at: Vec2f, side: f32, look: Ui.Ghost, floats: bool) void {
    const was = v.w.p;
    defer v.w.p = was;
    v.w.p = v.on();
    v.w.mascot(v.place(at), side, .{ .look = look, .floats = floats });
}

const tests = struct {
    const fixed = @import("lib_view").keys.fixed;

    const testing = std.testing;
    const Surface = @import("../surface/Surface.zig");
    const drawing = @import("lib_gpu").d3d11.drawing;

    const test_size = 100;

    /// A frame with one canvas, 10 from its left and top.
    fn testFrame(s: *Surface, scale: f32, seconds: f32, ctx: anytype, drawn: fn (@TypeOf(ctx), Ui.Draw) void) void {
        const pixels: u32 = @intFromFloat(test_size * scale);
        s.begin(pixels, pixels, scale, seconds);
        defer s.end();
        c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
        c.ImGui_SetNextWindowSize(.{ .x = test_size, .y = test_size }, c.ImGuiCond_Always);
        _ = c.ImGui_Begin("Test", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground);
        defer c.ImGui_End();
        s.ui.begin();
        var v = s.ui.canvas("canvas", .{ .x = 10, .y = 10, .w = 80, .h = 80 }, .{});
        defer v.close();
        drawn(ctx, v.draw());
    }

    /// What it looks like on black, as `0xRRGGBB`s.
    const Seen = struct {
        pixels: []u8,
        scale: usize,

        fn of(scale: usize, drawn: fn (void, Ui.Draw) void) !Seen {
            const size: u32 = @intCast(test_size * scale);
            const device: drawing.On = try .create();
            defer device.release();
            var drawer: drawing.Drawer = try .init(device);
            defer drawer.deinit();
            var seen: drawing.Picture = try .init(device, size, size);
            defer seen.deinit();
            var s: Surface = try .init(testing.allocator, Surface.test_options);
            defer s.deinit();
            defer s.release(&drawer);
            // A new window's hidden its first frame
            for (0..2) |_| testFrame(&s, @floatFromInt(scale), 0.01, {}, drawn);
            drawer.clear(seen.target, .{ 0, 0, 0, 1 });
            try s.draw(&drawer, seen.target);
            return .{ .pixels = try seen.read(testing.allocator), .scale = scale };
        }

        fn deinit(p: Seen) void {
            testing.allocator.free(p.pixels);
        }

        /// The pixel whose top left is at `x`, `y` in the canvas.
        fn at(p: Seen, x: usize, y: usize) u24 {
            const i = ((y + 10) * p.scale * test_size * p.scale + (x + 10) * p.scale) * 4;
            return std.mem.readInt(u24, p.pixels[i..][0..3], .little);
        }
    };

    test "what's drawn, where it is and what it's kept to, at either scale" {
        const Drawn = struct {
            fn all(_: void, d: Ui.Draw) void {
                d.rect(.{ .x = 0, .y = 0 }, .{ .x = 10, .y = 10 }, 0xFF8000FF, 0, 0);
                // Relative to itself, and clipped to it
                const part = d.within(.{ .x = 20, .y = 0 }, .{ .x = 10, .y = 10 });
                part.rect(.{ .x = 5, .y = 5 }, .{ .x = 50, .y = 50 }, 0x00FF00FF, 0, 0);
                // Goes past its parent, but is clipped to both
                d.within(.{ .x = 70, .y = 0 }, .{ .x = 50, .y = 10 }).rect(.{ .x = 0, .y = 0 }, .{ .x = 50, .y = 50 }, 0x0000FFFF, 0, 0);
                // Its parent isn't clicked after it
                d.rect(.{ .x = 40, .y = 0 }, .{ .x = 10, .y = 20 }, 0xFFFFFFFF, 0, 2);
                // A notch in its top, either way round
                const notched = [_]Vec2f{ .{ .x = 0, .y = 30 }, .{ .x = 10, .y = 45 }, .{ .x = 20, .y = 30 }, .{ .x = 20, .y = 50 }, .{ .x = 0, .y = 50 } };
                d.shape(&notched, 0xFF0000FF);
                var other: [5]Vec2f = undefined;
                for (&other, 0..) |*o, i| o.* = .{ .x = notched[4 - i].x + 30, .y = notched[4 - i].y };
                d.shape(&other, 0xFF0000FF);
                // Solid to 40, then from red to blue by 60
                const square = [_]Vec2f{ .{ .x = 0, .y = 60 }, .{ .x = 80, .y = 60 }, .{ .x = 80, .y = 70 }, .{ .x = 0, .y = 70 } };
                d.shade(&square, .{ .x = 40, .y = 0 }, .{ .x = 60, .y = 0 }, &[_]Ui.ColorStop{ .{ .at = 0, .color = 0xFF0000FF }, .{ .at = 1, .color = 0x0000FFFF } });
                const corners = [_]Ui.DrawVertex{ .{ .at = .{ .x = 0, .y = 72 }, .color = 0xFFFF00FF }, .{ .at = .{ .x = 8, .y = 72 }, .color = 0xFFFF00FF }, .{ .at = .{ .x = 0, .y = 80 }, .color = 0xFFFF00FF } };
                d.mesh(&corners, &[_]u32{ 0, 1, 2 });
                // No such corner, so none of it
                d.mesh(&corners, &[_]u32{ 0, 1, 3, 0, 1, 2 });
            }
        };
        for ([_]usize{ 1, 2 }) |scale| {
            const p: Seen = try .of(scale, Drawn.all);
            defer p.deinit();
            try testing.expectEqual(0xFF8000, p.at(5, 5));
            try testing.expectEqual(0, p.at(12, 5));
            try testing.expectEqual(0, p.at(22, 5));
            try testing.expectEqual(0x00FF00, p.at(27, 7));
            try testing.expectEqual(0, p.at(32, 7));
            try testing.expectEqual(0, p.at(27, 12));
            try testing.expectEqual(0x0000FF, p.at(75, 5));
            try testing.expectEqual(0, p.at(82, 5));
            // Its line's inside its edge
            try testing.expectEqual(0xFFFFFF, p.at(40, 15));
            try testing.expectEqual(0xFFFFFF, p.at(48, 15));
            try testing.expectEqual(0, p.at(45, 15));
            try testing.expectEqual(0, p.at(39, 15));
            for ([_]usize{ 0, 30 }) |x| {
                try testing.expectEqual(0, p.at(x + 10, 35));
                try testing.expectEqual(0xFF0000, p.at(x + 10, 48));
                try testing.expectEqual(0xFF0000, p.at(x + 2, 40));
            }
            try testing.expectEqual(0xFF0000, p.at(20, 65));
            try testing.expectEqual(0x0000FF, p.at(70, 65));
            const middle = p.at(50, 65);
            try testing.expect(@abs(@as(i32, middle >> 16) - 0x80) < 10 and @abs(@as(i32, middle & 0xFF) - 0x80) < 10);
            try testing.expectEqual(0xFFFF00, p.at(2, 74));
        }
    }

    test "a marked key is one word, and only text that's marked has any" {
        const Drawn = struct {
            fn all(_: void, d: Ui.Draw) void {
                const key = d.measure("[[key:Ctrl+F8]]", .{ .marked = true });
                const written = d.measure("[[key:Ctrl+F8]]", .{});
                std.debug.assert(key.x > 0 and key.x < written.x and key.y == written.y);
                const same = d.text(.{ .x = 0, .y = 0 }, "[[key:Ctrl+F8]]", .{ .marked = true });
                std.debug.assert(std.meta.eql(key, same));
                // Never broken, even with no room for it
                std.debug.assert(d.measure("[[key:Ctrl+F8]]", .{ .marked = true, .room = 1, .fit = .wrap }).x == key.x);
                const two = d.measure("[[key:Ctrl+F8]] [[icon:ghost]]", .{ .marked = true, .room = key.x + 2, .fit = .wrap });
                std.debug.assert(two.x == key.x and two.y == 2 * key.y);
                std.debug.assert(std.meta.eql(d.measure("[[this]]", .{ .marked = true }), d.measure("[[this]]", .{})));
            }
        };
        const p: Seen = try .of(1, Drawn.all);
        defer p.deinit();
        var lit: u32 = 0;
        for (0..20) |y| for (0..80) |x| {
            lit += @intFromBool(p.at(x, y) > 0);
        };
        try testing.expect(lit > 40);
    }

    test "text, as wide and tall as it says" {
        const Drawn = struct {
            var size: Vec2f = .{};
            var cut: Vec2f = .{};
            var long: Vec2f = .{};

            fn all(_: void, d: Ui.Draw) void {
                const one = d.measure("Wraith", .{});
                const same = d.text(.{ .x = 0, .y = 0 }, "Wraith", .{});
                std.debug.assert(std.meta.eql(one, same));
                size = d.measure("Wraith\r\nWraith Wraith", .{ .room = one.x * 1.5, .fit = .wrap });
                std.debug.assert(size.x == one.x and size.y == 3 * one.y);
                cut = d.measure("Wraith Wraith", .{ .room = one.x * 1.5, .fit = .cut });
                std.debug.assert(cut.x > one.x and cut.x <= one.x * 1.5 and cut.y == one.y);
                // No spaces to wrap at, nor room for a letter
                long = d.measure("日本", .{ .room = 1, .fit = .wrap });
                std.debug.assert(long.y == 2 * one.y);
                _ = d.text(.{ .x = 0, .y = 20 }, "I", .{ .room = 80, .@"align" = .right });
            }
        };
        const p: Seen = try .of(1, Drawn.all);
        defer p.deinit();
        var left: u32 = 0;
        var right: u32 = 0;
        for (20..40) |y| for (0..80) |x| {
            if (p.at(x, y) > 0) if (x < 70) {
                left += 1;
            } else {
                right += 1;
            };
        };
        try testing.expectEqual(0, left);
        try testing.expect(right > 5);
    }

    test "the mouse goes to whoever's nearest it, till it's let go" {
        const Drawn = struct {
            got: [3]Ui.Grab = undefined,
            gone: bool = false,

            fn all(t: *@This(), d: Ui.Draw) void {
                // The last, drawn over them, is a rectangle, so they come first
                if (!t.gone) t.got[0] = d.grab(0, .{ .x = 20, .y = 20 }, 10);
                t.got[1] = d.within(.{ .x = 20, .y = 0 }, .{ .x = 60, .y = 80 }).grabAlong(1, &[_]Vec2f{ .{ .x = 10, .y = 0 }, .{ .x = 10, .y = 80 } }, 8);
                // The first's id too, but apart from it
                t.got[2] = d.apart(9).grabIn(0, .{ .x = 0, .y = 0 }, .{ .x = 80, .y = 80 });
            }

            fn hovered(t: *@This()) ?usize {
                var out: ?usize = null;
                for (t.got, 0..) |g, i| if (g.hovered) {
                    std.debug.assert(out == null);
                    out = i;
                };
                return out;
            }
        };
        var s: Surface = try .init(testing.allocator, Surface.test_options);
        defer s.deinit();
        var t: Drawn = .{};
        const Run = struct {
            fn frames(s_: *Surface, t_: *Drawn, n: usize) void {
                for (0..n) |_| testFrame(s_, 1, 0.01, t_, Drawn.all);
            }
        };
        Run.frames(&s, &t, 2);
        try testing.expectEqual(null, t.hovered());
        // Where each is nearest. Canvases are 10 in
        for ([_][3]f32{ .{ 21, 20, 0 }, .{ 28, 20, 1 }, .{ 60, 60, 2 } }) |m| {
            s.mouse(.{ .x = m[0] + 10, .y = m[1] + 10 });
            Run.frames(&s, &t, 3);
            try testing.expectEqual(@as(usize, @intFromFloat(m[2])), t.hovered().?);
        }
        // When it moves and presses at once, the press goes to what's under it after the move
        s.mouse(.{ .x = 31, .y = 30 });
        s.button(.left, true);
        Run.frames(&s, &t, 2);
        try testing.expect(t.got[0].pressed and t.got[0].held and !t.got[1].held and !t.got[2].pressed);
        try testing.expectEqual(Vec2f{ .x = 21, .y = 20 }, t.got[0].from);
        // Dragged over another, and out of the canvas, it's still the first's
        s.mouse(.{ .x = 95, .y = 70 });
        Run.frames(&s, &t, 2);
        try testing.expect(t.got[0].held and !t.got[0].pressed and t.hovered() == null);
        try testing.expectEqual(Vec2f{ .x = 85, .y = 60 }, t.got[0].at);
        s.button(.left, false);
        Run.frames(&s, &t, 2);
        try testing.expect(t.got[0].released and !t.got[0].held);
        Run.frames(&s, &t, 1);
        try testing.expect(!t.got[0].released);
        // If it disappears while held, it isn't held when it returns
        s.mouse(.{ .x = 31, .y = 30 });
        s.button(.left, true);
        Run.frames(&s, &t, 2);
        try testing.expect(t.got[0].held);
        t.gone = true;
        Run.frames(&s, &t, 2);
        t.gone = false;
        Run.frames(&s, &t, 2);
        try testing.expect(!t.got[0].held and !t.got[0].released);
    }

    test "rows are picked with the mouse, the wheel and the keyboard, beside their bar" {
        const Drawn = struct {
            got: Ui.Area = undefined,
            to: ?f64 = null,
            down: u32 = 0,
            more: u32 = 0,
            letters: [8]u8 = undefined,
            n: usize = 0,

            fn all(t: *@This(), d: Ui.Draw) void {
                t.got = d.area(1, .{}, .{ .x = 70, .y = 80 });
                if (d.scrollbar(2, .{ .x = 70, .y = 0 }, .{ .x = 10, .y = 80 }, 0, 10, 100)) |to| t.to = to;
                t.down += @intFromBool(d.pressed(fixed("Down").slice()));
                t.more += @intFromBool(d.pressed(fixed("Shift+Down").slice()));
                const typed_ = d.typed();
                @memcpy(t.letters[t.n..][0..typed_.len], typed_);
                t.n += typed_.len;
            }
        };
        var s: Surface = try .init(testing.allocator, Surface.test_options);
        defer s.deinit();
        var t: Drawn = .{};
        for (0..3) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expect(!t.got.over);
        s.mouse(.{ .x = 30, .y = 40 });
        for (0..2) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expect(t.got.over and !t.got.held);
        try testing.expectEqual(Vec2f{ .x = 20, .y = 30 }, t.got.at);
        s.wheel(0, -1);
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expectEqual(1, t.got.wheel);
        s.button(.left, true);
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expect(t.got.pressed and t.got.held and !t.got.right);
        // Past its bottom, it keeps scrolling down
        s.mouse(.{ .x = 30, .y = 99 });
        for (0..2) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expect(!t.got.pressed and t.got.held and t.got.edge > 0);
        s.button(.left, false);
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expect(!t.got.held and t.got.edge == 0);
        // Its bar, from its top to its bottom
        try testing.expectEqual(null, t.to);
        s.mouse(.{ .x = 85, .y = 12 });
        for (0..2) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        s.button(.left, true);
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        s.mouse(.{ .x = 85, .y = 99 });
        for (0..2) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expectEqual(90, t.to.?);
        try testing.expect(!t.got.held);
        s.button(.left, false);
        for (0..2) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);

        s.key(c.ImGuiKey_DownArrow, true);
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expectEqual([2]u32{ 1, 0 }, [2]u32{ t.down, t.more });
        // Again while it's held
        for (0..60) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expect(t.down > 2);
        s.key(c.ImGuiKey_DownArrow, false);
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        const was = t.down;
        s.mods(.{ .shift = true });
        s.key(c.ImGuiKey_DownArrow, true);
        for (0..2) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expectEqual([2]u32{ was, 1 }, [2]u32{ t.down, t.more });
        s.key(c.ImGuiKey_DownArrow, false);
        s.mods(.{});
        s.char('a');
        s.char(0xE9);
        for (0..3) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expectEqualStrings("a\u{e9}", t.letters[0..t.n]);
    }

    test "easing goes from where it's got to, and starts over once it's been gone" {
        const Drawn = struct {
            to: f32 = 1,
            at: ?f32 = null,
            gone: bool = false,

            fn all(t: *@This(), d: Ui.Draw) void {
                t.at = if (t.gone) null else d.ease(7, t.to, 0.1);
            }
        };
        var s: Surface = try .init(testing.allocator, Surface.test_options);
        defer s.deinit();
        var t: Drawn = .{};
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expectEqual(1, t.at.?);
        t.to = 0;
        var last: f32 = 1;
        for (0..6) |i| {
            testFrame(&s, 1, 0.01, &t, Drawn.all);
            try testing.expect(if (i == 0) t.at.? == 1 else t.at.? < last and t.at.? > 0);
            last = t.at.?;
        }
        // Turned back, with no jump
        t.to = 1;
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expect(t.at.? < last and last - t.at.? < 0.2);
        for (0..12) |_| testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expectEqual(1, t.at.?);
        t.gone = true;
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        t.gone = false;
        t.to = 0;
        testFrame(&s, 1, 0.01, &t, Drawn.all);
        try testing.expectEqual(0, t.at.?);
        try testing.expectEqual(0, s.ui.canvases.before.count() - 1);
    }

    test "how long it's been drawn, from 0 again once it's been gone" {
        const Drawn = struct {
            at: ?f32 = null,
            gone: bool = false,

            fn all(t: *@This(), d: Ui.Draw) void {
                t.at = if (t.gone) null else d.elapsed(7);
                // Apart from the time, with the same id
                _ = d.ease(7, 1, 0.1);
            }
        };
        var s: Surface = try .init(testing.allocator, Surface.test_options);
        defer s.deinit();
        var t: Drawn = .{};
        testFrame(&s, 1, 0.1, &t, Drawn.all);
        try testing.expectEqual(0, t.at.?);
        for (0..3) |_| testFrame(&s, 1, 0.1, &t, Drawn.all);
        try testing.expectApproxEqAbs(0.3, t.at.?, 0.001);
        t.gone = true;
        testFrame(&s, 1, 0.1, &t, Drawn.all);
        t.gone = false;
        testFrame(&s, 1, 0.1, &t, Drawn.all);
        try testing.expectEqual(0, t.at.?);
    }
};

test {
    _ = tests;
}
