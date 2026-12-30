//! Keys as caps, and mouse and controller buttons as pictures.

const std = @import("std");
const paint = @import("paint.zig");
const icon = @import("icon.zig");
const prompts = @import("prompts.zig");
const Faces = @import("fonts.zig").Faces;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("lib_math").Vec2f;
const Rect = paint.Rect;
const Painter = paint.Painter;

/// How much of a picture's height is the button.
const filled = 0.75;

const Part = union(enum) {
    cap: []const u8,
    arrow: u16,
    picture: u16,

    /// Which controller, for any but the first.
    pad: u8,
};

/// Every modifier, the controller and the key.
const Parts = struct {
    all: [6]Part = undefined,
    len: usize = 0,

    /// What a one letter cap says.
    letter: [1]u8 = undefined,

    fn add(p: *Parts, part: Part) void {
        p.all[p.len] = part;
        p.len += 1;
    }

    fn fill(p: *Parts, chord: Ui.Chord) void {
        inline for (.{ "ctrl", "shift", "alt", "super" }, .{ "Ctrl", "Shift", "Alt", "Win" }) |mod, label| if (@field(chord.mods, mod)) p.add(.{ .cap = label });
        const pad: ?u8 = switch (chord.control.get() orelse return) {
            .padButton => |b| b.pad,
            .padAxis => |a| a.pad,
            else => null,
        };
        if (pad) |n| if (n > 0) p.add(.{ .pad = '1' +| n });
        switch (chord.control.get().?) {
            .key => |k| p.add(p.ofKey(k)),
            .mouseButton => |b| p.add(pictured(prompts.ofMouse(b))),
            .mouseAxis => |a| p.add(pictured(prompts.ofMouseAxis(a))),
            .padButton => |b| p.add(if (prompts.isGuideCap(b.button)) .{ .cap = "PS" } else pictured(prompts.ofPad(b.button))),
            .padAxis => |a| p.add(pictured(prompts.ofPadAxis(a.axis))),
        }
    }

    fn pictured(name: []const u8) Part {
        return .{ .picture = icon.find(name) orelse return .{ .cap = "?" } };
    }

    fn ofKey(p: *Parts, k: Ui.Key) Part {
        if (within(k, .digit0, .digit9)) |n| return p.one('0' + n);
        if (within(k, .a, .z)) |n| return p.one('A' + n);
        if (within(k, .f1, .f24)) |n| return .{ .cap = function_keys[n] };
        if (within(k, .keypad0, .keypad9)) |n| return .{ .cap = keypad_keys[n] };
        return switch (k) {
            .left => .{ .arrow = icon.named("arrow-left") },
            .right => .{ .arrow = icon.named("arrow-right") },
            .up => .{ .arrow = icon.named("arrow-up") },
            .down => .{ .arrow = icon.named("arrow-down") },
            else => .{ .cap = labelOf(k) },
        };
    }

    fn one(p: *Parts, letter: u8) Part {
        p.letter[0] = letter;
        return .{ .cap = &p.letter };
    }
};

fn within(k: Ui.Key, first: Ui.Key, last: Ui.Key) ?u8 {
    const n = @backingInt(k) - @backingInt(first);
    return if (n < 0 or n > @backingInt(last) - @backingInt(first)) null else @intCast(n);
}

const function_keys = numbered("F", 1, 24);
const keypad_keys = numbered("Num ", 0, 10);

fn numbered(comptime before: []const u8, comptime from: usize, comptime n: usize) [n][]const u8 {
    var out: [n][]const u8 = undefined;
    for (&out, from..) |*to, i| to.* = std.fmt.comptimePrint("{s}{d}", .{ before, i });
    return out;
}

fn labelOf(k: Ui.Key) []const u8 {
    return switch (k) {
        .tab => "Tab",
        .pageUp => "PgUp",
        .pageDown => "PgDn",
        .home => "Home",
        .end => "End",
        .insert => "Insert",
        .delete => "Delete",
        .backspace => "Backspace",
        .space => "Space",
        .enter => "Enter",
        .escape => "Esc",
        .leftCtrl => "Left Ctrl",
        .leftShift => "Left Shift",
        .leftAlt => "Left Alt",
        .leftSuper => "Left Win",
        .rightCtrl => "Right Ctrl",
        .rightShift => "Right Shift",
        .rightAlt => "Right Alt",
        .rightSuper => "Right Win",
        .menu => "Menu",
        .apostrophe => "'",
        .comma => ",",
        .minus => "-",
        .period => ".",
        .slash => "/",
        .semicolon => ";",
        .equal => "=",
        .leftBracket => "[",
        .backslash => "\\",
        .rightBracket => "]",
        .grave => "`",
        .capsLock => "Caps Lock",
        .scrollLock => "Scroll Lock",
        .numLock => "Num Lock",
        .printScreen => "PrtSc",
        .pause => "Pause",
        .keypadDecimal => "Num .",
        .keypadDivide => "Num /",
        .keypadMultiply => "Num *",
        .keypadSubtract => "Num -",
        .keypadAdd => "Num +",
        .keypadEnter => "Num Enter",
        .browserBack => "Browser Back",
        .browserForward => "Browser Forward",
        .oem102 => "<",
        else => "?",
    };
}

/// How wide `draw` draws it, `high` tall.
pub fn width(faces: *const Faces, chord: Ui.Chord, high: f32) f32 {
    return go(faces, null, .zero, chord, high, 0);
}

/// From its top left. Returns how wide it is.
pub fn draw(p: Painter, faces: *const Faces, at: Vec2f, chord: Ui.Chord, high: f32, color: paint.Color) f32 {
    return go(faces, p, .{ .x = @round(at.x), .y = @round(at.y) }, chord, high, color);
}

/// Only measured without a painter.
fn go(faces: *const Faces, p: ?Painter, at: Vec2f, chord: Ui.Chord, high: f32, color: paint.Color) f32 {
    var parts: Parts = .{};
    parts.fill(chord);
    const small: paint.Style = .{ .face = faces.text, .size = high * 0.7, .color = color };
    const gap = @round(high * 0.15);
    var x = at.x;
    for (parts.all[0..parts.len], 0..) |part, i| {
        if (i > 0 and parts.all[i - 1] == .cap) x += said(p, x, at.y, high, small, "+") + gap;
        x += switch (part) {
            .cap => |label| cap(faces, p, x, at.y, high, color, .{ .text = label }),
            .arrow => |of| cap(faces, p, x, at.y, high, color, .{ .icon = of }),
            .picture => |of| picture: {
                const size = high / filled;
                const wide = @ceil(paint.iconWidth(faces, size, of));
                if (p) |on| on.icon(faces, .{ .x = x, .y = at.y, .w = wide, .h = high }, size, color, of);
                break :picture wide;
            },
            .pad => |digit| said(p, x, at.y, high, small, &.{digit}),
        };
        if (i + 1 < parts.len) x += gap;
    }
    return x - at.x;
}

fn said(p: ?Painter, x: f32, y: f32, high: f32, style: paint.Style, text: []const u8) f32 {
    const wide = @ceil(style.width(text));
    if (p) |on| on.textIn(style, .{ .x = x, .y = y, .w = wide, .h = high }, .center, text);
    return wide;
}

/// Its bottom right corner is cut, and the others as round as the pictures'.
fn cap(faces: *const Faces, p: ?Painter, x: f32, y: f32, high: f32, color: paint.Color, label: union(enum) { text: []const u8, icon: u16 }) f32 {
    const style: paint.Style = .{ .face = faces.strong, .size = high * 0.7, .color = color };
    const wide = @max(high, @ceil(switch (label) {
        .text => |t| style.width(t) + high * 0.5,
        .icon => high,
    }));
    const on = p orelse return wide;
    const r: Rect = .{ .x = x, .y = y, .w = wide, .h = high };
    const thick = @max(1, high / 16);
    var points: [3 * corner_points + 2]Vec2f = undefined;
    on.path(outline(&points, r.inset(thick / 2), high * 0.11, high * 0.25), color, thick, true);
    switch (label) {
        .text => |t| on.textIn(style, r, .center, t),
        .icon => |of| on.icon(faces, r, high * 0.62, color, of),
    }
    return wide;
}

const corner_points = 4;

/// Clockwise from its bottom left corner.
fn outline(out: *[3 * corner_points + 2]Vec2f, r: Rect, radius: f32, cut: f32) []const Vec2f {
    const middles = [_]Vec2f{ .{ .x = r.x + radius, .y = r.bottom() - radius }, .{ .x = r.x + radius, .y = r.y + radius }, .{ .x = r.right() - radius, .y = r.y + radius } };
    for (middles, 0..) |m, i| for (0..corner_points) |n| {
        const turn = (@as(f32, @floatFromInt(i)) + 1 + @as(f32, @floatFromInt(n)) / (corner_points - 1)) * std.math.pi / 2;
        out[i * corner_points + n] = .{ .x = m.x + radius * @cos(turn), .y = m.y + radius * @sin(turn) };
    };
    out[3 * corner_points] = .{ .x = r.right(), .y = r.bottom() - cut };
    out[3 * corner_points + 1] = .{ .x = r.right() - cut, .y = r.bottom() };
    return out;
}

const tests = struct {
    test "every key has a label" {
        for (std.enums.values(Ui.Key)) |k| {
            var parts: Parts = .{};
            parts.fill(.{ .control = .of(.{ .key = k }) });
            if (parts.all[0] == .cap) try std.testing.expect(!std.mem.eql(u8, parts.all[0].cap, "?"));
        }
    }

    test "a chord's parts, and only later controllers say which" {
        var parts: Parts = .{};
        parts.fill(.{ .control = .of(.{ .key = .f8 }), .mods = .{ .ctrl = true, .shift = true } });
        try std.testing.expectEqual(3, parts.len);
        try std.testing.expectEqualStrings("Shift", parts.all[1].cap);
        try std.testing.expectEqualStrings("F8", parts.all[2].cap);
        parts = .{};
        parts.fill(.{ .control = .of(.{ .padButton = .{ .pad = 0, .button = .a } }) });
        try std.testing.expectEqual(1, parts.len);
        parts = .{};
        parts.fill(.{ .control = .of(.{ .padButton = .{ .pad = 1, .button = .a } }) });
        try std.testing.expectEqual('2', parts.all[0].pad);
    }

    test "the outline stays in its place, with its bottom right corner cut" {
        var points: [3 * corner_points + 2]Vec2f = undefined;
        for (outline(&points, .{ .x = 0, .y = 0, .w = 20, .h = 16 }, 2, 4)) |p| {
            try std.testing.expect(p.x >= -0.001 and p.x <= 20.001 and p.y >= -0.001 and p.y <= 16.001);
            try std.testing.expect(p.x + p.y <= 32.001);
        }
    }
};

test {
    _ = tests;
}
