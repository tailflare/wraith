//! A colour: a swatch that opens a picker, and its hex, which can be typed. An HDR one has a brightness as well, like `#FF8800 ×4`.

const std = @import("std");
const c = @import("lib_imgui").c;
const math = @import("lib_math");
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Color = math.Color;
const Rect = paint.Rect;

pub const colored_w = 130;
pub const hdr_w = 180;

const swatch_w = 40;
const edge = 10;
const square_w = 216;
const square_h = 140;
const bar_h = 14;
const number_h = 26;
const bright_w = 78;

/// How many times the brightness bar doubles it. More can be typed.
const doublings = 6;

/// The colour in the open picker. Grey and black lose their hue, so it's saved here.
pub const Mixing = struct { id: c.ImGuiID = 0, hue: f32 = 0, saturation: f32 = 0, value: f32 = 0, bright: f32 = 1 };

/// `now` is null if it's of several things that differ. Returns the new colour.
pub fn colored(w: *Widgets, id: [*:0]const u8, r: Rect, now: ?Color, is_hdr: bool) ?Color {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    const t = &w.theme.colors;
    const me = c.ImGui_GetID("hex");
    const parts: Parts = .of(now orelse .white, is_hdr);
    const hex = if (now == null) "" else parts.text(w.scratch(), true);
    const swatch: Rect = .{ .x = r.x, .y = r.y, .w = @min(swatch_w, r.w / 2), .h = r.h };
    const text: Rect = .{ .x = swatch.right(), .y = r.y, .w = r.w - swatch.w, .h = r.h };
    const s = w.item("swatch", swatch, false);
    const is_typing = c.ImGui_IsItemDeactivated() and Widgets.typesInstead();
    if (s.clicked and !is_typing) _ = c.ImGui_OpenPopup("picker", 0);
    w.p.fill(r, t.well);
    if (now != null) w.p.fill(swatch.inset(3), paint.rgb(hexOf(parts.srgb))) else w.p.textIn(w.mono(12).in(t.dim), swatch, .center, "-");
    var to: ?Color = null;
    w.typed = true;
    if (w.isTyping(me)) {
        if (w.typingBox(text)) |typed| to = if (read(typed, is_hdr)) |x| x.color() else null;
    } else {
        const over = w.item("text", text, false);
        if (c.ImGui_IsItemHovered(0)) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_TextInput);
        w.p.textIn(w.mono(12).in(paint.mix(t.text, t.accentLight, over.hover)), .{ .x = text.x + 4, .y = text.y, .w = @max(text.w - 8, 1), .h = text.h }, .left, if (now == null) "-" else hex);
        if (over.clicked or is_typing) w.typeOver(me, if (now == null) "" else parts.text(w.scratch(), false));
    }
    w.p.outline(.rect(r), paint.mix(t.line, t.accent, s.hover), 1);
    if (w.under("picker", swatch, square_w + 2 * edge, square_h + bar_h + number_h + 4 * edge + if (is_hdr) number_h + edge else @as(f32, 0))) |m| {
        defer m.close(w);
        if (picker(w, me, m.all.inset(edge), now orelse .white, now == null, is_hdr)) |picked| to = picked;
    }
    return to;
}

fn picker(w: *Widgets, id: c.ImGuiID, r: Rect, now: Color, differ: bool, is_hdr: bool) ?Color {
    const t = &w.theme.colors;
    const m = &w.mixing;
    if (m.id != id or !isNear(colorOf(m.*), now)) mix(m, id, .of(now, is_hdr));
    const was = m.*;
    const mouse = c.ImGui_GetIO().*.MousePos;
    const black = 0xFF000000;

    const square: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = square_h };
    if (w.item("square", square, false).held) {
        m.saturation = std.math.clamp((mouse.x - square.x) / square.w, 0, 1);
        m.value = 1 - std.math.clamp((mouse.y - square.y) / square.h, 0, 1);
    }
    w.p.across(square, &.{ .{ .at = 0, .color = 0xFFFFFFFF }, .{ .at = 1, .color = paint.rgb(hexOf(toRgb(.{ .hue = m.hue, .saturation = 1, .value = 1 }))) } });
    w.p.down(square, &.{ .{ .at = 0, .color = 0 }, .{ .at = 1, .color = black } });
    w.p.outline(.rect(square), t.line, 1);

    const bar: Rect = .{ .x = r.x, .y = square.bottom() + edge, .w = r.w, .h = bar_h };
    if (w.item("hue", bar, false).held) m.hue = std.math.clamp((mouse.x - bar.x) / bar.w, 0, 1);
    var stops: [7]paint.Stop = undefined;
    for (&stops, 0..) |*stop, i| {
        const at = @as(f32, @floatFromInt(i)) / (stops.len - 1);
        stop.* = .{ .at = at, .color = paint.rgb(hexOf(toRgb(.{ .hue = at, .saturation = 1, .value = 1 }))) };
    }
    w.p.across(bar, &stops);
    w.p.outline(.rect(bar), t.line, 1);

    const at: math.Vec2f = .{ .x = square.x + square.w * m.saturation, .y = square.y + square.h * (1 - m.value) };
    w.p.circle(at, 6, black, 1);
    w.p.circle(at, 5, 0xFFFFFFFF, 2);
    const handle: Rect = .{ .x = bar.x + bar.w * m.hue - 3, .y = bar.y - 2, .w = 6, .h = bar.h + 4 };
    w.p.outline(.rect(handle.inset(-1)), black, 1);
    w.p.outline(.rect(handle), 0xFFFFFFFF, 2);
    // The rest is still drawn as it's dragged, or it'd flicker
    var to: ?Color = if (std.meta.eql(was, m.*)) null else colorOf(m.*);
    var typed = false;
    const base = toRgb(m.*);
    const gap = 6;
    const wide = (r.w - 2 * gap) / 3;
    for ([_][:0]const u8{ "R", "G", "B" }, [_]paint.Color{ t.danger, t.success, t.accent }, 0..) |name, tint, i| {
        const box: Rect = .{ .x = r.x + (wide + gap) * @as(f32, @floatFromInt(i)), .y = bar.bottom() + edge, .w = wide, .h = number_h };
        if (w.number(name, box, .{ .range = .{ .min = 0, .max = 255, .step = 1 }, .tag = name, .tint = tint, .differ = differ }, @round(base[i] * 255))) |x| {
            if (to != null) continue;
            var parts: Parts = .{ .srgb = base, .bright = m.bright };
            parts.srgb[i] = @floatCast(x / 255);
            to = parts.color();
            typed = w.typed;
        }
    }
    if (is_hdr) if (brightness(w, .{ .x = r.x, .y = bar.bottom() + 2 * edge + number_h, .w = r.w, .h = number_h }, m, base, differ)) |x| if (to == null) {
        to = x;
        typed = w.typed;
    };
    if (to != null) w.typed = typed;
    return to;
}

/// Each step along its bar is as many times brighter.
fn brightness(w: *Widgets, r: Rect, m: *Mixing, base: [3]f32, differ: bool) ?Color {
    const t = &w.theme.colors;
    const box: Rect = .{ .x = r.right() - bright_w, .y = r.y, .w = bright_w, .h = r.h };
    const bar: Rect = .{ .x = r.x, .y = r.y + (r.h - bar_h) / 2, .w = r.w - bright_w - edge, .h = bar_h };
    const was = m.bright;
    if (w.item("bright", bar, false).held) {
        m.bright = @exp2(doublings * std.math.clamp((c.ImGui_GetIO().*.MousePos.x - bar.x) / bar.w, 0, 1));
    }
    const is_dragged = m.bright != was;
    const color = paint.rgb(hexOf(base));
    w.p.across(bar, &.{ .{ .at = 0, .color = color }, .{ .at = 1, .color = paint.mix(color, 0xFFFFFFFF, 0.85) } });
    w.p.outline(.rect(bar), t.line, 1);
    const at = std.math.clamp(@log2(m.bright) / doublings, 0, 1);
    const handle: Rect = .{ .x = bar.x + bar.w * at - 3, .y = bar.y - 2, .w = 6, .h = bar.h + 4 };
    w.p.outline(.rect(handle.inset(-1)), 0xFF000000, 1);
    w.p.outline(.rect(handle), 0xFFFFFFFF, 2);
    if (w.number("times", box, .{ .range = .{ .min = 1, .max = std.math.inf(f64) }, .tag = "×", .differ = differ }, m.bright)) |x| {
        if (!is_dragged) m.bright = @floatCast(x);
    }
    if (is_dragged) w.typed = false;
    return if (m.bright != was) colorOf(m.*) else null;
}

/// A colour no brighter than white, as screens have it, and how many times brighter it is.
const Parts = struct {
    srgb: [3]f32,
    bright: f32 = 1,

    fn of(x: Color, is_hdr: bool) Parts {
        const most = @max(x.r, x.g, x.b);
        if (!is_hdr or most <= 1.0001) return .{ .srgb = x.toSrgb() };
        return .{ .srgb = times(x, 1 / most).toSrgb(), .bright = most };
    }

    fn color(x: Parts) Color {
        return times(.fromSrgb(x.srgb[0], x.srgb[1], x.srgb[2]), x.bright);
    }

    /// All of its brightness, or `is_short`.
    fn text(x: Parts, a: std.mem.Allocator, is_short: bool) []const u8 {
        const hex = hexOf(x.srgb);
        if (x.bright == 1) return std.fmt.allocPrint(a, "#{X:0>6}", .{hex}) catch "";
        return (if (is_short) std.fmt.allocPrint(a, "#{X:0>6} ×{d:.2}", .{ hex, x.bright }) else std.fmt.allocPrint(a, "#{X:0>6} ×{d}", .{ hex, x.bright })) catch "";
    }
};

fn times(x: Color, by: f32) Color {
    return .{ .r = x.r * by, .g = x.g * by, .b = x.b * by };
}

fn colorOf(m: Mixing) Color {
    return (Parts{ .srgb = toRgb(m), .bright = m.bright }).color();
}

/// Leaves the hue of a grey, and the saturation of black.
fn mix(m: *Mixing, id: c.ImGuiID, parts: Parts) void {
    if (m.id != id) m.* = .{ .id = id };
    m.bright = parts.bright;
    const rgb = parts.srgb;
    const most = @max(rgb[0], rgb[1], rgb[2]);
    const wide = most - @min(rgb[0], rgb[1], rgb[2]);
    m.value = most;
    if (most <= 0) return;
    m.saturation = wide / most;
    if (wide <= 0) return;
    const sixth = if (most == rgb[0]) (rgb[1] - rgb[2]) / wide else if (most == rgb[1]) 2 + (rgb[2] - rgb[0]) / wide else 4 + (rgb[0] - rgb[1]) / wide;
    m.hue = @mod(sixth / 6, 1);
}

fn toRgb(m: Mixing) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, [_]f32{ 0, 2, 1 }) |*x, third| {
        const at = @abs(@mod(m.hue + third / 3, 1) * 6 - 3) - 1;
        x.* = m.value * (1 - m.saturation * (1 - std.math.clamp(at, 0, 1)));
    }
    return out;
}

fn isNear(a: Color, b: Color) bool {
    for (a.toSrgb(), b.toSrgb()) |x, y| if (@abs(x - y) > 0.004 * @max(1, x)) return false;
    return true;
}

fn hexOf(rgb: [3]f32) u24 {
    var out: u24 = 0;
    for (rgb) |x| out = (out << 8) | @as(u24, @trunc(@round(std.math.clamp(x, 0, 1) * 255)));
    return out;
}

/// Like `#ff8800` or `f80`, and for HDR `f80 ×4`, `f80 x4` or `f80 4`.
fn read(text: []const u8, is_hdr: bool) ?Parts {
    var s = std.mem.trim(u8, text, " ");
    if (std.mem.cutPrefix(u8, s, "#")) |rest| s = rest;
    var bright: f32 = 1;
    if (std.mem.findScalar(u8, s, ' ')) |at| {
        if (!is_hdr) return null;
        const by = std.mem.trimStart(u8, s[at..], " ×x*");
        bright = std.fmt.parseFloat(f32, by) catch return null;
        if (!(bright >= 0) or std.math.isInf(bright)) return null;
        s = s[0..at];
    }
    if (s.len != 3 and s.len != 6) return null;
    var out: [3]f32 = undefined;
    const n = s.len / 3;
    for (&out, 0..) |*x, i| {
        const value = std.fmt.parseInt(u8, s[i * n ..][0..n], 16) catch return null;
        x.* = @as(f32, @floatFromInt(if (n == 1) value * 17 else value)) / 255;
    }
    return .{ .srgb = out, .bright = bright };
}

const tests = struct {
    test "a colour's hex, and its hue once it's grey" {
        try std.testing.expectEqual(0xFF8800, hexOf(read(" #ff8800 ", false).?.srgb));
        try std.testing.expectEqual(0xFF8800, hexOf(read("f80", false).?.srgb));
        try std.testing.expectEqual(null, read("red", true));
        try std.testing.expectEqual(null, read("#ff88", false));
        try std.testing.expectEqual(null, read("#ff8800 ×4", false));
        var m: Mixing = .{};
        var buf: [6]u8 = undefined;
        for ([_]u24{ 0xFF8800, 0x0080FF, 0x20C040, 0xC02060, 0xFFFFFF, 0 }) |hex| {
            const x = read(try std.fmt.bufPrint(&buf, "{x:0>6}", .{hex}), false).?;
            mix(&m, 1, x);
            try std.testing.expectEqual(hex, hexOf(toRgb(m)));
        }
        mix(&m, 1, read("0080ff", false).?);
        const hue = m.hue;
        mix(&m, 1, read("808080", false).?);
        try std.testing.expectEqual(hue, m.hue);
    }

    test "an HDR colour's hex and brightness are what's typed for it" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        for ([_][]const u8{ "#FF8800 ×4", "f80 x4", "f80  4" }) |typed| {
            const parts: Parts = .of(read(typed, true).?.color(), true);
            try std.testing.expectApproxEqAbs(4, parts.bright, 1e-4);
            try std.testing.expectEqualStrings("#FF8800 ×4.00", parts.text(arena.allocator(), true));
        }
        try std.testing.expectEqual(null, read("f80 -1", true));
        // Dark ones are only darker
        try std.testing.expectEqual(1, Parts.of(.fromSrgb(0.2, 0.1, 0), true).bright);
        try std.testing.expectEqualStrings("#FF8800", Parts.of(.fromSrgb(1, 136.0 / 255.0, 0), true).text(arena.allocator(), false));
    }
};

test {
    _ = tests;
}
