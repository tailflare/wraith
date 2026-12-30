//! Every key, button and axis there is, as one number, for tables, and chords as text.

const std = @import("std");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const text = @import("lib_view").keys;

/// Controllers tracked at once.
pub const max_pads = text.max_pads;

fn countOf(comptime E: type) comptime_int {
    return @typeInfo(E).@"enum".field_names.len;
}

/// The members of one of the API's enums, which count from 0.
pub fn members(comptime E: type) *const [countOf(E)]E {
    const all = comptime blk: {
        var out: [countOf(E)]E = undefined;
        for (&out, 0..) |*e, i| e.* = @fromBackingInt(@intCast(i));
        break :blk out;
    };
    return &all;
}

const keys = countOf(Ui.Key);
const mouse_buttons = countOf(Ui.MouseButton);
const mouse_axes = countOf(Ui.MouseAxis);
const pad_buttons = countOf(Ui.PadButton);
const pad_axes = countOf(Ui.PadAxis);

const first_mouse_button = keys;
const first_mouse_axis = first_mouse_button + mouse_buttons;
const first_pad_button = first_mouse_axis + mouse_axes;
const first_pad_axis = first_pad_button + max_pads * pad_buttons;

pub const KeySet = std.StaticBitSet(keys);

/// Something for each key, by `keyIndex`.
pub fn ForKeys(comptime T: type) type {
    return [keys]T;
}

/// `k` is one there is.
pub fn keyIndex(k: Ui.Key) usize {
    return numberOf(k).?;
}

/// A bit for each, the first member's the lowest. `b` is one there is.
pub fn bitOf(b: Ui.MouseButton) u8 {
    return @as(u8, 1) << @intCast(@backingInt(b));
}

pub fn padBitOf(b: Ui.PadButton) u32 {
    return @as(u32, 1) << @intCast(@backingInt(b));
}

pub const Control = enum(u16) {
    _,

    /// How many there are, so `index` is below it.
    pub const count = first_pad_axis + max_pads * pad_axes;

    pub fn index(c: Control) u16 {
        return @backingInt(c);
    }

    /// Below `count`.
    pub fn fromIndex(i: usize) Control {
        std.debug.assert(i < count);
        return @fromBackingInt(@intCast(i));
    }

    pub fn key(k: Ui.Key) Control {
        return fromIndex(numberOf(k).?);
    }

    pub fn mouseButton(b: Ui.MouseButton) Control {
        return fromIndex(first_mouse_button + numberOf(b).?);
    }

    pub fn mouseAxis(a: Ui.MouseAxis) Control {
        return fromIndex(first_mouse_axis + numberOf(a).?);
    }

    pub fn padButton(pad: usize, b: Ui.PadButton) Control {
        return fromIndex(first_pad_button + pad * pad_buttons + numberOf(b).?);
    }

    pub fn padAxis(pad: usize, a: Ui.PadAxis) Control {
        return fromIndex(first_pad_axis + pad * pad_axes + numberOf(a).?);
    }

    /// Null if it names nothing, as a plugin's might.
    pub fn of(c: Ui.Control) ?Control {
        return switch (c.get() orelse return null) {
            .key => |k| fromIndex(numberOf(k) orelse return null),
            .mouseButton => |b| fromIndex(first_mouse_button + (numberOf(b) orelse return null)),
            .mouseAxis => |a| fromIndex(first_mouse_axis + (numberOf(a) orelse return null)),
            .padButton => |p| if (p.pad < max_pads) fromIndex(first_pad_button + @as(usize, p.pad) * pad_buttons + (numberOf(p.button) orelse return null)) else null,
            .padAxis => |p| if (p.pad < max_pads) fromIndex(first_pad_axis + @as(usize, p.pad) * pad_axes + (numberOf(p.axis) orelse return null)) else null,
        };
    }

    pub fn value(c: Control) Ui.Control.Value {
        const i = c.index();
        if (i < first_mouse_button) return .{ .key = @fromBackingInt(i) };
        if (i < first_mouse_axis) return .{ .mouseButton = @fromBackingInt(i - first_mouse_button) };
        if (i < first_pad_button) return .{ .mouseAxis = @fromBackingInt(i - first_mouse_axis) };
        if (i < first_pad_axis) {
            const n = i - first_pad_button;
            return .{ .padButton = .{ .pad = @intCast(n / pad_buttons), .button = @fromBackingInt(n % pad_buttons) } };
        }
        const n = i - first_pad_axis;
        return .{ .padAxis = .{ .pad = @intCast(n / pad_axes), .axis = @fromBackingInt(n % pad_axes) } };
    }

    /// The API's version.
    pub fn api(c: Control) Ui.Control {
        return .of(c.value());
    }

    pub fn asKey(c: Control) ?Ui.Key {
        return if (c.index() < first_mouse_button) @fromBackingInt(c.index()) else null;
    }

    pub fn asMouseButton(c: Control) ?Ui.MouseButton {
        const i = c.index();
        return if (i >= first_mouse_button and i < first_mouse_axis) @fromBackingInt(i - first_mouse_button) else null;
    }

    pub fn device(c: Control) W.InputDevice {
        const i = c.index();
        return if (i < first_mouse_button) .keyboard else if (i < first_pad_button) .mouse else .pad;
    }

    /// Pressed and released, rather than moved.
    pub fn isButton(c: Control) bool {
        const i = c.index();
        return i < first_mouse_axis or (i >= first_pad_button and i < first_pad_axis);
    }

    /// Every control of `d`, as the first's index and one past the last's.
    pub fn range(d: W.InputDevice) struct { usize, usize } {
        return switch (d) {
            .keyboard => .{ 0, first_mouse_button },
            .mouse => .{ first_mouse_button, first_pad_button },
            else => .{ first_pad_button, count },
        };
    }

    /// Like `F8`, `MouseX1` or `Pad1.Start`, and a digit alone for its key.
    pub fn format(c: Control, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return text.writeControl(w, c.api());
    }
};

/// A member's number, or null if it doesn't exist.
fn numberOf(e: anytype) ?usize {
    const n = @backingInt(e);
    return if (n < 0 or n >= countOf(@TypeOf(e))) null else @intCast(n);
}

pub fn isModifier(k: Ui.Key) bool {
    return switch (k) {
        .leftCtrl, .rightCtrl, .leftShift, .rightShift, .leftAlt, .rightAlt, .leftSuper, .rightSuper => true,
        else => false,
    };
}

/// A button with exactly these modifiers held.
pub const Chord = struct {
    control: Control,
    mods: Ui.Mods = .{},

    /// Null for one that can't be pressed: an axis, a modifier, or a controller's with modifiers.
    pub fn of(c: Ui.Chord) ?Chord {
        const chord = held(c) orelse return null;
        if (chord.control.asKey()) |k| if (isModifier(k)) return null;
        return chord;
    }

    /// As `of`, but a modifier can be one, as it can for a held binding.
    pub fn held(c: Ui.Chord) ?Chord {
        const control = Control.of(c.control) orelse return null;
        if (!control.isButton()) return null;
        const mods: Ui.Mods = .{ .ctrl = c.mods.ctrl, .shift = c.mods.shift, .alt = c.mods.alt, .super = c.mods.super };
        if (control.device() == .pad and mods != Ui.Mods{}) return null;
        return .{ .control = control, .mods = mods };
    }

    pub fn api(c: Chord) Ui.Chord {
        return .{ .control = c.control.api(), .mods = c.mods };
    }

    /// Like `Ctrl+Shift+F8`.
    pub fn format(c: Chord, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return text.write(w, c.api());
    }

    /// What `format` writes, in any case and spacing.
    pub fn parse(given: []const u8) ?Chord {
        return .held(text.parse(given) orelse return null);
    }
};

const tests = struct {
    const testing = std.testing;

    test "controls are dense and go round, and what isn't there is refused" {
        for (0..Control.count) |i| {
            const c: Control = .fromIndex(i);
            try testing.expectEqual(c, Control.of(c.api()).?);
        }
        try testing.expectEqual(Control.count - 1, Control.padAxis(max_pads - 1, .rightTrigger).index());
        for (members(W.InputDevice)) |d| {
            const from, const to = Control.range(d);
            for (from..to) |i| try testing.expectEqual(d, Control.fromIndex(i).device());
        }
        try testing.expectEqual(null, Control.of(.of(.{ .key = @fromBackingInt(250) })));
        try testing.expectEqual(null, Control.of(.of(.{ .key = @fromBackingInt(-1) })));
        try testing.expectEqual(null, Control.of(.of(.{ .padButton = .{ .pad = max_pads, .button = .a } })));
        try testing.expectEqual(null, Control.of(.{ .tag = @fromBackingInt(9), .payload = .{ .key = .a } }));
        try testing.expect(Control.mouseButton(.x2).isButton() and !Control.mouseAxis(.moveX).isButton());
        try testing.expect(Control.padButton(7, .guide).isButton() and !Control.padAxis(0, .leftX).isButton());
    }

    test "chords as text, and those that can't be" {
        const Case = struct { []const u8, Chord };
        for ([_]Case{
            .{ "Ctrl+F8", .{ .control = .key(.f8), .mods = .{ .ctrl = true } } },
            .{ "Shift+Alt+1", .{ .control = .key(.digit1), .mods = .{ .shift = true, .alt = true } } },
            .{ "MouseX1", .{ .control = .mouseButton(.x1) } },
            .{ "Pad2.Start", .{ .control = .padButton(1, .start) } },
            .{ "Super+PageUp", .{ .control = .key(.pageUp), .mods = .{ .super = true } } },
        }) |c| {
            var buf: [64]u8 = undefined;
            try testing.expectEqualStrings(c[0], try std.fmt.bufPrint(&buf, "{f}", .{c[1]}));
            try testing.expectEqual(c[1], Chord.parse(c[0]).?);
            try testing.expectEqual(c[1], Chord.of(c[1].api()).?);
        }
        try testing.expectEqual(Chord{ .control = .key(.f8), .mods = .{ .ctrl = true } }, Chord.parse(" ctrl + f8 ").?);
        // A modifier can be one, for a held binding
        try testing.expectEqual(Chord{ .control = .key(.leftCtrl) }, Chord.parse("LeftCtrl").?);
        for ([_][]const u8{ "Ctrl+", "Hyper+F8", "Pad9.A", "Pad1.LeftX", "Alt+Pad1.A", "MouseWheelY", "" }) |t| try testing.expectEqual(null, Chord.parse(t));
    }
};

test {
    _ = tests;
}
