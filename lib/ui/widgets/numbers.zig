//! Number controls: sliders, dragged numbers and steppers, with optional steps, typed with a click.

const std = @import("std");
const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;

/// What each likes to have, a number's being less with its name inside it.
pub const slider_w = 220;

pub const number_w = 110;
pub const named_number_w = 90;

/// How much of a slider its number has, or more if it's longer.
const said_w = 78;

/// Drags a value within `of`'s range, with its number at the right. Returns the new value.
pub fn slider(w: *Widgets, id: [*:0]const u8, r: Rect, of: Ui.Range, value: f64) ?f64 {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    const range = of;
    const unit = of.unit.slice();
    const wide = range.max - range.min;
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d:.[1]}", .{ value, places(range, value) }) catch "";
    const s = w.mono(14).in(w.theme.colors.accent);
    // Wide enough for any it can show, so the track doesn't move as it plays
    const most: usize = if (range.step == 0) places(range, value) else 4;
    var widest = s.width(text);
    var end_buf: [64]u8 = undefined;
    for ([_]f64{ range.min, range.max }) |end| widest = @max(widest, s.width(std.fmt.bufPrint(&end_buf, "{d:.[1]}", .{ end, most }) catch ""));
    const said = @max(said_w, @min(@ceil(widest + s.width(unit)) + 18, r.w * 2 / 3));
    var to = value;
    var part: f32 = if (wide > 0) @floatCast(std.math.clamp((value - range.min) / wide, 0, 1)) else 0;
    if (w.track("track", .{ .x = r.x + knob_reach, .y = r.y + 4, .w = @max(r.w - said - 2 * knob_reach, 20), .h = r.h - 8 }, &part)) to = snapped(range, range.min + part * wide);
    const instead = c.ImGui_IsItemDeactivated() and Widgets.typesInstead();
    const line: Rect = .{ .x = r.right() - said, .y = r.y, .w = said, .h = r.h };
    const me = c.ImGui_GetID("value");
    if (w.isTyping(me)) {
        if (w.typingBox(line)) |typing| if (read(typing, unit)) |typed| {
            to = allowed(range, typed);
        };
        w.typed = true;
        return if (to != value) to else null;
    }
    w.typed = false;
    if (over(w, "value", line.inset(2)) or instead) w.typeOver(me, text);
    const in: Rect = .{ .x = line.x + 8, .y = line.y, .w = line.w - 16, .h = line.h };
    w.p.textIn(s, in, .right, unit);
    w.p.textIn(s, .{ .x = in.x, .y = in.y, .w = in.w - s.width(unit), .h = in.h }, .right, text);
    return if (to != value) to else null;
}

/// Behind a value that can be typed by clicking it. True when it's clicked.
fn over(w: *Widgets, id: [*:0]const u8, r: Rect) bool {
    const s = w.item(id, r, false);
    if (c.ImGui_IsItemHovered(0)) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_TextInput);
    w.p.fill(r, fade(w.theme.colors.accent, 0.08 * s.hover));
    w.p.outline(.rect(r), fade(w.theme.colors.accent, 0.6 * s.hover), 1);
    return s.clicked;
}

pub const Number = struct {
    /// With no end if its ends are the same.
    range: Ui.Range = .{},

    /// At its left, like X.
    tag: []const u8 = "",

    /// Of its left. The theme's dim if it's null.
    tint: ?paint.Color = null,

    /// It's of several things, and not the same for all of them.
    differ: bool = false,
};

/// A number that's dragged sideways, a tenth as fast with Alt, and typed with a click. Returns the new value.
pub fn number(w: *Widgets, id: [*:0]const u8, r: Rect, o: Number, value: f64) ?f64 {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    const range = o.range;
    const unit = range.unit.slice();
    const bounded = range.max > range.min;
    const me = c.ImGui_GetID("number");
    if (w.isTyping(me)) {
        const typed = read(w.typingBox(r) orelse return null, unit) orelse return null;
        const to = if (bounded) allowed(range, typed) else typed;
        w.typed = true;
        return if (to != value or o.differ) to else null;
    }
    w.typed = false;
    const s = w.item("number", r, false);
    const done = c.ImGui_IsItemDeactivated();
    const io = c.ImGui_GetIO();
    if (s.hover > 0.5 or s.held) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_ResizeEW);
    face(w, r, o.tag, o.tint orelse w.theme.colors.dim, if (o.differ) "-" else figure(w, r.w - 22, value, unit, range.step), if (s.held) 1 else s.hover, s.held);
    const is_dragged = io.*.MouseDragMaxDistanceSqr[0] > io.*.MouseDragThreshold * io.*.MouseDragThreshold;
    if (if (Widgets.typesInstead()) done else s.clicked and !is_dragged) w.typeOver(me, if (o.differ) "" else std.fmt.allocPrint(w.scratch(), "{d}", .{value}) catch "");
    if (c.ImGui_IsItemActivated()) w.grip = .{};
    if (!s.held or !is_dragged or Widgets.typesInstead()) return null;
    const mouse = io.*.MousePos.x;
    // It starts from there, so it doesn't jump by what it took to be a drag
    const from = w.grip.at orelse (mouse - io.*.MouseDelta.x);
    w.grip.at = mouse;
    if (from == mouse) return null;
    const speed = if (range.speed > 0) range.speed else if (range.step > 0) range.step else if (bounded and std.math.isFinite(range.max - range.min)) (range.max - range.min) / 400 else @max(@abs(value) * 0.002, 0.005);
    const by = speed * @as(f64, if (io.*.KeyAlt) 0.1 else 1);
    const wanted = value + (mouse - from) * by;
    var to = wanted;
    if (range.step > 0) {
        const first = if (std.math.isFinite(range.min)) range.min else 0;
        to = first + @round((wanted - first) / range.step) * range.step;
        // What's left over counts for the next
        w.grip.at = @floatCast(mouse - (wanted - to) / by);
    }
    if (bounded) to = std.math.clamp(to, range.min, range.max);
    return if (to != value) to else null;
}

const step_w = 28;

/// How far a stepper's number is dragged for each step.
const step_drag = 8;

pub const stepper_w = number_w + 2 * step_w;

/// A number between buttons that change it by a step, repeating while held. It's dragged by steps too, and typed with a click. Returns the new value.
pub fn stepper(w: *Widgets, id: [*:0]const u8, r: Rect, range: Ui.Range, value: f64) ?f64 {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    const t = &w.theme.colors;
    const unit = range.unit.slice();
    const bounded = range.max > range.min;
    const by = if (range.step > 0) range.step else 1;
    const side = @min(step_w, r.w / 3);
    const middle: Rect = .{ .x = r.x + side, .y = r.y, .w = r.w - 2 * side, .h = r.h };
    var to = value;
    w.typed = true;
    const me = c.ImGui_GetID("value");
    if (w.isTyping(me)) {
        if (w.typingBox(middle)) |typing| if (read(typing, unit)) |typed| {
            to = if (bounded) allowed(range, typed) else typed;
        };
    } else {
        w.p.fill(middle, t.well);
        const s = w.item("value", middle, false);
        const mouse = c.ImGui_GetIO();
        if (c.ImGui_IsItemActivated()) w.grip = .{ .at = mouse.*.MousePos.x };
        if (s.hover > 0.5 or s.held) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_ResizeEW);
        w.p.fill(middle, fade(t.accent, 0.12 * if (s.held) 1 else s.hover));
        const is_dragged = mouse.*.MouseDragMaxDistanceSqr[0] > mouse.*.MouseDragThreshold * mouse.*.MouseDragThreshold;
        if (s.clicked and !is_dragged) w.typeOver(me, std.fmt.allocPrint(w.scratch(), "{d}", .{value}) catch "");
        if (s.held and is_dragged and !Widgets.typesInstead()) if (w.grip.at) |from| {
            const steps = @trunc((mouse.*.MousePos.x - from) / step_drag);
            // What's left over counts for the next
            w.grip.at = from + steps * step_drag;
            to = value + steps * by;
            w.typed = false;
        };
        w.p.textIn(w.mono(12).in(t.text), middle, .center, figure(w, middle.w - 8, value, unit, by));
    }
    c.ImGui_PushItemFlag(c.ImGuiItemFlags_ButtonRepeat, true);
    defer c.ImGui_PopItemFlag();
    if (stepped(w, "less", .{ .x = r.x, .y = r.y, .w = side, .h = r.h }, false, !bounded or value > range.min)) to = value - by;
    if (stepped(w, "more", .{ .x = middle.right(), .y = r.y, .w = side, .h = r.h }, true, !bounded or value < range.max)) to = value + by;
    w.p.outline(.rect(r), t.line, 1);
    if (bounded) to = std.math.clamp(to, range.min, range.max);
    return if (to != value) to else null;
}

/// One of its buttons, with a plus or a minus.
fn stepped(w: *Widgets, id: [*:0]const u8, r: Rect, is_plus: bool, can: bool) bool {
    const t = &w.theme.colors;
    const s = w.item(id, r, false);
    const lit: f32 = if (!can) 0 else if (s.held) 1 else s.hover;
    w.p.fill(r, fade(t.accent, 0.06 + 0.14 * lit));
    const color = if (can) paint.mix(t.soft, t.accent, lit) else fade(t.dim, 0.5);
    const x = @round(r.x + r.w / 2);
    const y = @round(r.y + r.h / 2);
    w.p.fill(.{ .x = x - 5, .y = y - 1, .w = 10, .h = 2 }, color);
    if (is_plus) w.p.fill(.{ .x = x - 1, .y = y - 5, .w = 2, .h = 10 }, color);
    if (can and s.clicked) w.typed = !s.held;
    return can and s.clicked;
}

/// `lit` is how hovered or held it looks, from 0 to 1.
fn face(w: *Widgets, r: Rect, tag: []const u8, tint: paint.Color, text: []const u8, lit: f32, held: bool) void {
    const t = &w.theme.colors;
    const strip: Rect = .{ .x = r.x, .y = r.y, .w = if (tag.len > 0) 14 else 2, .h = r.h };
    w.p.fill(r, t.well);
    w.p.fill(strip, fade(tint, 0.25 + 0.35 * lit));
    w.p.textIn(w.body(12).in(paint.mix(t.soft, t.text, lit)), strip, .center, tag);
    w.p.textIn(w.mono(12).in(t.text), .{ .x = strip.right() + 4, .y = r.y, .w = @max(r.w - strip.w - 8, 1), .h = r.h }, .left, text);
    w.p.outline(.rect(r), if (held) t.accent else paint.mix(t.line, t.accent, lit), 1);
}

/// Half as wide as a track's handle, which goes that far past its ends.
const knob_reach = 5;

/// How far past its handle's sides still holds it.
const knob_slack = 3;

/// Only the draggable track, and its handle. True when `value`, from 0 to 1, changes.
pub fn track(w: *Widgets, id: [*:0]const u8, r: Rect, value: *f32) bool {
    const t = &w.theme.colors;
    const s = w.item(id, .{ .x = r.x - knob_reach, .y = r.y, .w = r.w + 2 * knob_reach, .h = r.h }, false);
    const before = value.*;
    const mouse = c.ImGui_GetIO().*.MousePos.x;
    // Held by its handle it goes on from there, and only elsewhere on the line jumps to the mouse
    if (c.ImGui_IsItemActivated()) {
        const off = mouse - r.x - r.w * before;
        w.grip = if (@abs(off) <= knob_reach + knob_slack) .{ .off = off, .at = mouse } else .{};
    }
    if (s.held and !Widgets.typesInstead() and w.grip.at != mouse) {
        w.grip.at = null;
        value.* = std.math.clamp((mouse - w.grip.off - r.x) / r.w, 0, 1);
    }
    const line: Rect = .{ .x = r.x, .y = r.y + r.h / 2 - 3, .w = r.w, .h = 6 };
    const done = @round(r.w * value.*);
    const lit = if (s.held) 1 else s.hover;
    w.p.fill(line, t.well);
    w.p.outline(.rect(line), t.lineStrong, 1);
    w.p.across(.{ .x = line.x, .y = line.y, .w = done, .h = line.h }, &.{ .{ .at = 0, .color = t.second }, .{ .at = 1, .color = t.accent } });
    const knob: Rect = .{ .x = r.x + done - knob_reach, .y = r.y + r.h / 2 - 9, .w = 2 * knob_reach, .h = 18 };
    const shape: Shape = .cut(knob, 4, 4);
    w.p.glow(shape.slice(), fade(t.accent, 0.35 + 0.4 * lit), 12);
    w.p.fillShape(shape, paint.mix(t.accent, t.accentLight, lit));
    return value.* != before;
}

/// Formats with as many decimals as fit in `room`, up to three, or none for whole steps. Drops `unit` if it still doesn't fit.
fn figure(w: *Widgets, room: f32, value: f64, unit: []const u8, step: f64) []const u8 {
    var n: usize = if (step >= 1 and step == @round(step) and value == @round(value)) 0 else 3;
    while (true) : (n -= 1) {
        const text = std.fmt.allocPrint(w.scratch(), "{d:.[1]}{[2]s}", .{ value, n, unit }) catch return "";
        if (w.mono(12).width(text) <= room) return text;
        if (n == 0) return text[0 .. text.len - unit.len];
    }
}

/// With a comma or a point, and `unit` after it or not.
fn read(text: []const u8, unit: []const u8) ?f64 {
    var buf: [64]u8 = undefined;
    var s = std.mem.trim(u8, text, " ");
    if (unit.len > 0 and std.mem.endsWith(u8, s, unit)) s = std.mem.trimEnd(u8, s[0 .. s.len - unit.len], " ");
    if (s.len > buf.len) return null;
    const plain = buf[0..s.len];
    _ = std.mem.replace(u8, s, ",", ".", plain);
    const v = std.fmt.parseFloat(f64, plain) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn snapped(range: anytype, value: f64) f64 {
    if (range.step <= 0) return value;
    return std.math.clamp(range.min + @round((value - range.min) / range.step) * range.step, range.min, range.max);
}

/// Typed values can be between steps, but stay whole if the steps are
fn allowed(range: anytype, typed: anytype) @TypeOf(range.step) {
    const whole = range.step >= 1 and range.step == @round(range.step);
    return std.math.clamp(if (whole) @round(typed) else typed, range.min, range.max);
}

/// How many decimals to show: as many as its step has, or as the value has if it's between steps.
fn places(range: anytype, value: f64) usize {
    var n: usize = if (range.step >= 1 or (range.step == 0 and range.max - range.min >= 50)) 0 else if (range.step >= 0.1) 1 else 2;
    if (range.step == 0) return n;
    while (n < 4) : (n += 1) {
        const by = std.math.pow(f64, 10, @floatFromInt(n));
        if (@abs(@round(value * by) / by - value) < 0.00005) break;
    }
    return n;
}

const tests = struct {
    test "a number as it's typed" {
        try std.testing.expectEqual(0.87, read(" 0,87 ", ""));
        try std.testing.expectEqual(90, read("90 °", "°"));
        try std.testing.expectEqual(null, read("", ""));
        try std.testing.expectEqual(null, read("fast", ""));
        try std.testing.expectEqual(null, read("inf", ""));
    }

    test "what's typed" {
        const steps = .{ .min = @as(f32, 0.3), .max = @as(f32, 1), .step = @as(f32, 0.05) };
        try std.testing.expectEqual(0.875, allowed(steps, 0.875));
        try std.testing.expectEqual(1, allowed(steps, 90));
        try std.testing.expectEqual(3, places(steps, 0.875));
        try std.testing.expectEqual(2, places(steps, 0.9));
        const whole = .{ .min = @as(f64, 0), .max = @as(f64, 10), .step = @as(f64, 2) };
        try std.testing.expectEqual(3, allowed(whole, 3.2));
        try std.testing.expectEqual(0, places(whole, 3));
    }

    test "a slider's steps" {
        const range = .{ .min = @as(f64, 1), .max = @as(f64, 10), .step = @as(f64, 4) };
        try std.testing.expectEqual(5, snapped(range, 4));
        try std.testing.expectEqual(9, snapped(range, 10));
        try std.testing.expectEqual(4.2, snapped(.{ .min = @as(f64, 1), .max = @as(f64, 10), .step = @as(f64, 0) }, 4.2));
    }
};

test {
    _ = tests;
}
