//! The developer bar, at the bottom or top like Windows' taskbar: tools on the left, open windows next, stats on the right. One thread only.

const std = @import("std");
const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Menu = @import("../widgets/Menu.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Bar = @import("Bar.zig");
const Base = @import("Base.zig");
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;
const mix = paint.mix;

const DevBar = @This();

/// Of a line of it. More windows than fit go on more lines.
const line_h = 44;
const pad = 14;

/// Windows' buttons share what room there is, between these.
const widest = 220;
const narrowest = 44;

/// With less than this each, tools go without their names.
const readable = 120;
const between_facts = 18;

base: Base = .{ .comes = .{ .slide = 0 } },

/// How high it was last, and is while it's hidden too.
high: f32 = line_h,

/// It's at the top, or was before it was off.
top: bool = false,

pub const Window = struct {
    /// Its own, the same each frame.
    key: usize,
    title: []const u8,

    /// Its title's first letter without one.
    icon: ?u21 = null,
    focused: bool = false,
    minimized: bool = false,

    /// Of the system's, which can be.
    minimizes: bool = false,
};

pub const Options = struct {
    /// Its tools, in the order they're shown.
    tiles: []const Bar.Tile = &.{},
    windows: []const Window = &.{},

    /// The first ones are dropped if they don't all fit.
    facts: []const Ui.Fact = &.{},
    place: Ui.DevBarPlace = .bottom,
    show: bool = true,
};

pub const Pressed = union(enum) {
    /// By its id.
    tile: u32,
    window: struct { which: usize, what: What },

    pub const What = enum { focus, minimize, close };
};

/// Where windows' buttons go.
const Places = struct {
    wide: f32,
    to_line: usize,
    lines: usize,

    fn of(n: usize, room: f32) Places {
        if (n == 0) return .{ .wide = widest, .to_line = 1, .lines = 1 };
        const wide = std.math.clamp(@floor(room / @as(f32, @floatFromInt(n))), narrowest, widest);
        const to_line: usize = @max(@as(usize, @trunc(@max(room, 0) / wide)), 1);
        return .{ .wide = wide, .to_line = to_line, .lines = std.math.divCeil(usize, n, to_line) catch unreachable };
    }
};

/// What it leaves of `all` while it's there, shown or not.
pub fn rest(b: *const DevBar, all: Rect, place: Ui.DevBarPlace) Rect {
    return .{ .x = all.x, .y = all.y + if (place == .top) b.high else 0, .w = all.w, .h = all.h - b.high };
}

/// Call in a frame of `w`, outside any window, to draw it in front. Returns what was pressed.
pub fn draw(b: *DevBar, w: *Widgets, all: Rect, o: Options) ?Pressed {
    b.top = o.place == .top;
    if (!b.base.step(w, o.show)) return null;
    const t = &w.theme.colors;
    const small = w.mono(13);
    const style = toolStyle(w);

    var facts = o.facts;
    var right = factsWidth(w, facts);
    while (right > all.w / 2 and facts.len > 0) {
        facts = facts[1..];
        right = factsWidth(w, facts);
    }
    var names = true;
    var left = toolsWidth(w, o.tiles, names);
    if (all.w - left - right < readable * @as(f32, @floatFromInt(o.windows.len))) {
        names = false;
        left = toolsWidth(w, o.tiles, names);
    }
    const from = left + if (left > 0) @as(f32, 13) else 6;
    const places: Places = .of(o.windows.len, all.w - from - right);
    b.high = line_h * @as(f32, @floatFromInt(places.lines));
    const r: Rect = .{ .x = all.x, .y = if (b.top) all.y - b.base.left() else all.bottom() - b.high + b.base.left(), .w = all.w, .h = b.high };
    // Its light's on the game's side of it
    const y = r.y + if (b.top) 0 else @as(f32, 2);
    const opened = b.base.open(w, "Developer bar", r);
    defer b.base.close(w, opened);
    const p = w.p;
    p.glow(Shape.rect(r).slice(), fade(t.second, 0.6), 34);
    p.fill(r, fade(t.bg, 0.96));
    w.neon(.{ .x = r.x, .y = if (b.top) r.bottom() - 2 else r.y, .w = r.w, .h = 2 });

    var pressed: ?Pressed = null;
    var x = r.x;
    for (o.tiles) |*one| {
        const at: Rect = .{ .x = x, .y = y, .w = toolWidth(w, one, names), .h = line_h - 2 };
        x += at.w;
        c.ImGui_PushIDInt(@bitCast(one.id));
        defer c.ImGui_PopID();
        const s = w.item("tool", at, false);
        if (s.clicked) pressed = .{ .tile = one.id };
        if (!names and s.entered != null) w.tip(one.label);
        if (s.hover > 0) p.fill(at, fade(t.second, 0.2 * s.hover));
        const color = mix(t.soft, t.accentLight, s.hover);
        Bar.sign(w, .{ .x = at.x + pad, .y = at.y, .w = 18, .h = at.h }, 18, one.icon, one.label, color);
        if (names) p.textIn(style.in(color), .{ .x = at.x + pad + 26, .y = at.y, .w = at.w - 2 * pad - 26, .h = at.h }, .left, one.label);
        if (one.state.attention) p.fill(.{ .x = at.x, .y = at.bottom() - 3, .w = at.w, .h = 3 }, t.warn);
    }
    if (left > 0) p.fill(.{ .x = x + 6, .y = y + 8, .w = 1, .h = line_h - 18 }, t.lineStrong);

    for (o.windows, 0..) |*one, i| {
        const at: Rect = .{
            .x = r.x + from + places.wide * @as(f32, @floatFromInt(i % places.to_line)),
            .y = y + line_h * @as(f32, @floatFromInt(i / places.to_line)),
            .w = places.wide - 2,
            .h = line_h - 2,
        };
        if (button(w, at, one, if (b.top) at.bottom() else at.y - 100)) |what| pressed = .{ .window = .{ .which = i, .what = what } };
    }

    x = r.right() - right;
    for (facts) |f| {
        const name_w = nameWidth(w, f);
        p.textIn(small.in(t.dim), .{ .x = x, .y = y, .w = name_w, .h = line_h - 2 }, .left, f.name.slice());
        x += name_w;
        const value_w = @ceil(small.width(f.value.slice()));
        p.textIn(small.in(switch (f.tone) {
            .main => t.accent,
            .second => t.secondLight,
            .danger => t.dangerLight,
            .warning => t.warn,
            .quiet => t.dim,
            else => t.soft,
        }), .{ .x = x, .y = y, .w = value_w, .h = line_h - 2 }, .left, f.value.slice());
        x += value_w + between_facts;
    }
    return if (o.show) pressed else null;
}

/// A window's. Its menu's a right click's, from `menu_y`, and the middle button closes it.
fn button(w: *Widgets, r: Rect, one: *const Window, menu_y: f32) ?Pressed.What {
    const t = &w.theme.colors;
    const p = w.p;
    c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(one.key))));
    defer c.ImGui_PopID();
    const s = w.item("window", r, one.focused);
    var pressed: ?Pressed.What = if (s.clicked) .focus else null;
    if (c.ImGui_IsItemHovered(0) and c.ImGui_IsMouseReleased(c.ImGuiMouseButton_Middle)) pressed = .close;
    _ = c.ImGui_OpenPopupOnItemClick("window menu", c.ImGuiPopupFlags_MouseButtonRight);

    const titled = r.w >= 2 * pad + 16 + 30;
    const color = mix(mix(if (one.minimized) t.dim else t.soft, t.text, s.hover), t.text, s.on);
    const lit = @max(0.14 * s.hover, 0.24 * s.on);
    if (lit > 0) p.fill(r, fade(t.second, lit));
    const sign: Rect = if (titled) .{ .x = r.x + pad - 2, .y = r.y, .w = 16, .h = r.h } else r;
    Bar.sign(w, sign, 16, one.icon, one.title, mix(color, t.accentLight, s.on));
    if (titled) p.textIn(w.body(15).in(color), .{ .x = r.x + pad + 22, .y = r.y, .w = r.w - pad - 22 - 8, .h = r.h }, .left, one.title);
    // As wide as it's needed, and 0 when hidden
    if (!one.minimized) {
        const half = @round(mix1(12, r.w / 2, s.on));
        p.fill(.{ .x = @round(r.x + r.w / 2 - half), .y = r.bottom() - 3, .w = 2 * half, .h = 3 }, mix(t.lineStrong, t.accent, s.on));
    }
    if (s.entered != null and (!titled or w.body(15).width(one.title) > r.w - pad - 30)) w.tip(one.title);

    var of: Commands = .{ .one = one };
    _ = Menu.show(w, "window menu", .{ .x = r.x, .y = menu_y }, 160, .{ .ctx = &of, .func = Commands.all });
    return of.chosen orelse pressed;
}

const Commands = struct {
    one: *const Window,
    chosen: ?Pressed.What = null,

    fn all(ctx: *anyopaque, m: *Menu) void {
        const of: *Commands = @ptrCast(@alignCast(ctx));
        if (m.command(.{ .label = if (of.one.minimized) "Restore" else "Bring to front" })) of.chosen = .focus;
        if (of.one.minimizes and m.command(.{ .label = "Minimize", .enabled = !of.one.minimized })) of.chosen = .minimize;
        m.line();
        if (m.command(.{ .label = "Close" })) of.chosen = .close;
    }
};

fn mix1(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn toolStyle(w: *const Widgets) paint.Style {
    var style = w.strong(15);
    style.spacing = 1;
    style.caps = true;
    return style;
}

fn toolWidth(w: *const Widgets, one: *const Bar.Tile, names: bool) f32 {
    return 2 * pad + 18 + if (names) 8 + @ceil(toolStyle(w).width(one.label)) else 0;
}

fn toolsWidth(w: *const Widgets, tiles: []const Bar.Tile, names: bool) f32 {
    var sum: f32 = 0;
    for (tiles) |*one| sum += toolWidth(w, one, names);
    return sum;
}

fn nameWidth(w: *const Widgets, f: Ui.Fact) f32 {
    return if (f.name.len == 0) 0 else @ceil(w.mono(13).width(f.name.slice())) + 8;
}

/// Includes the gaps around them.
fn factsWidth(w: *const Widgets, facts: []const Ui.Fact) f32 {
    var sum: f32 = 12;
    for (facts) |f| sum += nameWidth(w, f) + @ceil(w.mono(13).width(f.value.slice())) + between_facts;
    return sum;
}

// Tests

const testing = std.testing;

test "windows share the room there is, then go on more lines" {
    try testing.expectEqual(Places{ .wide = widest, .to_line = 4, .lines = 1 }, Places.of(2, 1000));
    try testing.expectEqual(Places{ .wide = 100, .to_line = 10, .lines = 1 }, Places.of(10, 1000));
    try testing.expectEqual(Places{ .wide = narrowest, .to_line = 4, .lines = 3 }, Places.of(10, 200));
    try testing.expectEqual(Places{ .wide = narrowest, .to_line = 1, .lines = 3 }, Places.of(3, -50));
}

test "a window's brought to the front by a click, and closed by the middle button" {
    const Surface = @import("../surface/Surface.zig");
    const windows = [_]Window{ .{ .key = 7, .title = "Seven" }, .{ .key = 9, .title = "Nine" } };
    const all: Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };
    for ([_]Surface.Button{ .left, .middle }, [_]Pressed.What{ .focus, .close }, [_]Ui.DevBarPlace{ .bottom, .top }, [_]f32{ 580, 20 }) |mouse, what, place, y| {
        var surface: Surface = try .init(testing.allocator, Surface.test_options);
        defer surface.deinit();
        var b: DevBar = .{};
        var got: ?Pressed = null;
        for (0..40) |i| {
            surface.mouse(.{ .x = 6 + widest + 40, .y = y });
            if (i == 20 or i == 21) surface.button(mouse, i == 20);
            surface.begin(800, 600, 1, 0.02);
            defer surface.end();
            surface.ui.begin();
            got = got orelse b.draw(&surface.ui, all, .{ .windows = &windows, .place = place });
        }
        try testing.expectEqual(Pressed{ .window = .{ .which = 1, .what = what } }, got);
    }
}
