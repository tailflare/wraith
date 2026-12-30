//! A colour: a swatch that opens a picker, and its hex, which can be typed.

const std = @import("std");
const c = @import("lib_imgui").c;
const math = @import("lib_math");
const paint = @import("../draw/paint.zig");
const Widgets = @import("Widgets.zig");
const Color = math.Color;
const Rect = paint.Rect;

pub const colored_w = 130;

const swatch_w = 40;
const edge = 10;
const square_w = 216;
const square_h = 140;
const bar_h = 14;
const number_h = 26;

/// The colour in the open picker. Grey and black lose their hue, so it's saved here.
pub const Mixing = struct { id: c.ImGuiID = 0, hue: f32 = 0, saturation: f32 = 0, value: f32 = 0 };

/// `now` is null if it's of several things that differ. Returns the new colour.
pub fn colored(w: *Widgets, id: [*:0]const u8, r: Rect, now: ?Color) ?Color {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    const t = &w.theme.colors;
    const me = c.ImGui_GetID("hex");
    const srgb = (now orelse Color.white).toSrgb();
    const hex = if (now == null) "" else std.fmt.allocPrint(w.scratch(), "#{X:0>6}", .{hexOf(srgb)}) catch "";
    const swatch: Rect = .{ .x = r.x, .y = r.y, .w = @min(swatch_w, r.w / 2), .h = r.h };
    const text: Rect = .{ .x = swatch.right(), .y = r.y, .w = r.w - swatch.w, .h = r.h };
    const s = w.item("swatch", swatch, false);
    const is_typing = c.ImGui_IsItemDeactivated() and Widgets.typesInstead();
    if (s.clicked and !is_typing) _ = c.ImGui_OpenPopup("picker", 0);
    w.p.fill(r, t.well);
    if (now != null) w.p.fill(swatch.inset(3), paint.rgb(hexOf(srgb))) else w.p.textIn(w.mono(12).in(t.dim), swatch, .center, "-");
    var to: ?[3]f32 = null;
    w.typed = true;
    if (w.isTyping(me)) {
        if (w.typingBox(text)) |typed| to = read(typed);
    } else {
        const over = w.item("text", text, false);
        if (c.ImGui_IsItemHovered(0)) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_TextInput);
        w.p.textIn(w.mono(12).in(paint.mix(t.text, t.accentLight, over.hover)), .{ .x = text.x + 4, .y = text.y, .w = @max(text.w - 8, 1), .h = text.h }, .left, if (now == null) "-" else hex);
        if (over.clicked or is_typing) w.typeOver(me, hex);
    }
    w.p.outline(.rect(r), paint.mix(t.line, t.accent, s.hover), 1);
    if (w.under("picker", swatch, square_w + 2 * edge, square_h + bar_h + number_h + 4 * edge)) |m| {
        defer m.close(w);
        if (picker(w, me, m.all.inset(edge), srgb, now == null)) |picked| to = picked;
    }
    return if (to) |x| .fromSrgb(x[0], x[1], x[2]) else null;
}

fn picker(w: *Widgets, id: c.ImGuiID, r: Rect, now: [3]f32, differ: bool) ?[3]f32 {
    const t = &w.theme.colors;
    const m = &w.mixing;
    if (m.id != id or !isNear(toRgb(m.*), now)) mix(m, id, now);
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
    if (!std.meta.eql(was, m.*)) {
        w.typed = false;
        return toRgb(m.*);
    }

    var to: ?[3]f32 = null;
    const gap = 6;
    const wide = (r.w - 2 * gap) / 3;
    for ([_][:0]const u8{ "R", "G", "B" }, [_]paint.Color{ t.danger, t.success, t.accent }, 0..) |name, tint, i| {
        const box: Rect = .{ .x = r.x + (wide + gap) * @as(f32, @floatFromInt(i)), .y = bar.bottom() + edge, .w = wide, .h = number_h };
        if (w.number(name, box, .{ .range = .{ .min = 0, .max = 255, .step = 1 }, .tag = name, .tint = tint, .differ = differ }, @round(now[i] * 255))) |x| {
            to = now;
            to.?[i] = @floatCast(x / 255);
        }
    }
    return to;
}

/// Leaves the hue of a grey, and the saturation of black.
fn mix(m: *Mixing, id: c.ImGuiID, rgb: [3]f32) void {
    if (m.id != id) m.* = .{ .id = id };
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

fn isNear(a: [3]f32, b: [3]f32) bool {
    for (a, b) |x, y| if (@abs(x - y) > 0.004) return false;
    return true;
}

fn hexOf(rgb: [3]f32) u24 {
    var out: u24 = 0;
    for (rgb) |x| out = (out << 8) | @as(u24, @trunc(@round(std.math.clamp(x, 0, 1) * 255)));
    return out;
}

/// Like `#ff8800` or `f80`.
fn read(text: []const u8) ?[3]f32 {
    var s = std.mem.trim(u8, text, " ");
    if (std.mem.cutPrefix(u8, s, "#")) |rest| s = rest;
    if (s.len != 3 and s.len != 6) return null;
    var out: [3]f32 = undefined;
    const n = s.len / 3;
    for (&out, 0..) |*x, i| {
        const value = std.fmt.parseInt(u8, s[i * n ..][0..n], 16) catch return null;
        x.* = @as(f32, @floatFromInt(if (n == 1) value * 17 else value)) / 255;
    }
    return out;
}

const tests = struct {
    test "a colour's hex, and its hue once it's grey" {
        try std.testing.expectEqual(0xFF8800, hexOf(read(" #ff8800 ").?));
        try std.testing.expectEqual(0xFF8800, hexOf(read("f80").?));
        try std.testing.expectEqual(null, read("red"));
        try std.testing.expectEqual(null, read("#ff88"));
        var m: Mixing = .{};
        var buf: [6]u8 = undefined;
        for ([_]u24{ 0xFF8800, 0x0080FF, 0x20C040, 0xC02060, 0xFFFFFF, 0 }) |hex| {
            const x = read(try std.fmt.bufPrint(&buf, "{x:0>6}", .{hex})).?;
            mix(&m, 1, x);
            try std.testing.expectEqual(hex, hexOf(toRgb(m)));
        }
        mix(&m, 1, read("0080ff").?);
        const hue = m.hue;
        mix(&m, 1, read("808080").?);
        try std.testing.expectEqual(hue, m.hue);
    }
};

test {
    _ = tests;
}
