//! Windows' codes and messages, as our controls.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const window = @import("lib_window");
const input = @import("root.zig");

const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const Control = input.Control;
const Message = window.Message;
const sys = os.sys;
const M = sys.Win32.UI.WindowsAndMessaging;
const Controls = sys.Win32.UI.Controls;
const VK = sys.Win32.UI.Input.KeyboardAndMouse.VIRTUAL_KEY;

const wheel_delta = 120.0;
const scancode_right_shift = 0x36;

/// Sent with `WM_UNICHAR` to ask whether the window supports it.
const unicode_no_char = 0xFFFF;

/// `keypadEnter` shares Enter's: the extended flag tells them apart.
const vk_codes: input.ForKeys(u8) = blk: {
    @setEvalBranchQuota(20_000);
    var t: input.ForKeys(u8) = @splat(0);
    for (0..26) |i| t[input.keyIndex(.a) + i] = 'A' + i;
    for (0..10) |i| {
        t[input.keyIndex(.digit0) + i] = '0' + i;
        t[input.keyIndex(.keypad0) + i] = @backingInt(VK.VK_NUMPAD0) + i;
    }
    for (0..24) |i| t[input.keyIndex(.f1) + i] = @backingInt(VK.VK_F1) + i;
    for ([_]struct { Ui.Key, VK }{
        .{ .tab, .VK_TAB },                 .{ .left, .VK_LEFT },                .{ .right, .VK_RIGHT },
        .{ .up, .VK_UP },                   .{ .down, .VK_DOWN },                .{ .pageUp, .VK_PRIOR },
        .{ .pageDown, .VK_NEXT },           .{ .home, .VK_HOME },                .{ .end, .VK_END },
        .{ .insert, .VK_INSERT },           .{ .delete, .VK_DELETE },            .{ .backspace, .VK_BACK },
        .{ .space, .VK_SPACE },             .{ .enter, .VK_RETURN },             .{ .escape, .VK_ESCAPE },
        .{ .leftCtrl, .VK_LCONTROL },       .{ .leftShift, .VK_LSHIFT },         .{ .leftAlt, .VK_LMENU },
        .{ .leftSuper, .VK_LWIN },          .{ .rightCtrl, .VK_RCONTROL },       .{ .rightShift, .VK_RSHIFT },
        .{ .rightAlt, .VK_RMENU },          .{ .rightSuper, .VK_RWIN },          .{ .menu, .VK_APPS },
        .{ .apostrophe, .VK_OEM_7 },        .{ .comma, .VK_OEM_COMMA },          .{ .minus, .VK_OEM_MINUS },
        .{ .period, .VK_OEM_PERIOD },       .{ .slash, .VK_OEM_2 },              .{ .semicolon, .VK_OEM_1 },
        .{ .equal, .VK_OEM_PLUS },          .{ .leftBracket, .VK_OEM_4 },        .{ .backslash, .VK_OEM_5 },
        .{ .rightBracket, .VK_OEM_6 },      .{ .grave, .VK_OEM_3 },              .{ .capsLock, .VK_CAPITAL },
        .{ .scrollLock, .VK_SCROLL },       .{ .numLock, .VK_NUMLOCK },          .{ .printScreen, .VK_SNAPSHOT },
        .{ .pause, .VK_PAUSE },             .{ .keypadDecimal, .VK_DECIMAL },    .{ .keypadDivide, .VK_DIVIDE },
        .{ .keypadMultiply, .VK_MULTIPLY }, .{ .keypadSubtract, .VK_SUBTRACT },  .{ .keypadAdd, .VK_ADD },
        .{ .keypadEnter, .VK_RETURN },      .{ .browserBack, .VK_BROWSER_BACK }, .{ .browserForward, .VK_BROWSER_FORWARD },
        .{ .oem102, .VK_OEM_102 },
    }) |entry| t[input.keyIndex(entry[0])] = @backingInt(entry[1]);
    for (input.members(Ui.Key), t) |key, vk| {
        if (vk == 0) @compileError("no virtual-key code for ." ++ @tagName(key));
    }
    break :blk t;
};

const keys_by_vk: [256]?Ui.Key = blk: {
    @setEvalBranchQuota(20_000);
    var t: [256]?Ui.Key = @splat(null);
    for (input.members(Ui.Key), vk_codes) |key, vk| {
        if (key != .keypadEnter) t[vk] = key;
    }
    break :blk t;
};

pub fn vkOf(key: Ui.Key) u8 {
    return vk_codes[input.keyIndex(key)];
}

pub const Scan = struct { code: u8, extended: bool };

/// Null for a key the keyboard layout has no code for.
pub fn scanOf(key: Ui.Key) ?Scan {
    if (key == .printScreen) return .{ .code = 0x37, .extended = true };
    const scan = sys.Win32.UI.Input.KeyboardAndMouse.MapVirtualKeyW(vkOf(key), .MAPVK_VK_TO_VSC_EX);
    if (scan == 0) return null;
    return .{
        .code = @truncate(scan),
        .extended = switch (key) {
            // Windows answers with the number pad's
            .left, .right, .up, .down, .pageUp, .pageDown, .home, .end, .insert, .delete, .keypadEnter => true,
            else => scan & 0xFF00 == 0xE000,
        },
    };
}

/// The mouse buttons', in `MouseButton`'s order.
pub const button_vks = [_]u8{ @backingInt(VK.VK_LBUTTON), @backingInt(VK.VK_RBUTTON), @backingInt(VK.VK_MBUTTON), @backingInt(VK.VK_XBUTTON1), @backingInt(VK.VK_XBUTTON2) };

const every_button = blk: {
    var t: [button_vks.len]Control = undefined;
    for (input.members(Ui.MouseButton), &t) |b, *c| c.* = .mouseButton(b);
    break :blk t;
};
const every_key = blk: {
    @setEvalBranchQuota(20_000);
    const all = input.members(Ui.Key);
    var t: [all.len]Control = undefined;
    for (all, &t) |k, *c| c.* = .key(k);
    break :blk t;
};

/// What a poll like `GetAsyncKeyState(vk)` asks about. Generic Shift, Ctrl and Alt are either side.
pub fn controlsOfVk(vk: u8) []const Control {
    return switch (@as(VK, @fromBackingInt(vk))) {
        .VK_SHIFT => &.{ .key(.leftShift), .key(.rightShift) },
        .VK_CONTROL => &.{ .key(.leftCtrl), .key(.rightCtrl) },
        .VK_MENU => &.{ .key(.leftAlt), .key(.rightAlt) },
        .VK_RETURN => &.{ .key(.enter), .key(.keypadEnter) },
        else => if (std.mem.indexOfScalar(u8, &button_vks, vk)) |i| every_button[i..][0..1] else if (keys_by_vk[vk]) |k| every_key[input.keyIndex(k)..][0..1] else &.{},
    };
}

/// A raw input record's key, from its `VKey`, `MakeCode` and E0 flag.
pub fn keyOfRaw(vk: u16, make: u16, e0: bool) ?Ui.Key {
    if (vk >= 256) return null;
    return keyOf(vk, (@as(isize, make & 0xFF) << 16) | (if (e0) @as(isize, 1) << 24 else 0));
}

/// A key message's. Generic Shift, Ctrl and Alt get a side, and extended Enter is the keypad's.
pub fn keyOf(wparam: usize, lparam: isize) ?Ui.Key {
    const vk: u8 = @truncate(wparam);
    const extended = lparam & (1 << 24) != 0;
    return switch (@as(VK, @fromBackingInt(vk))) {
        .VK_SHIFT => if ((lparam >> 16) & 0xFF == scancode_right_shift) .rightShift else .leftShift,
        .VK_CONTROL => if (extended) .rightCtrl else .leftCtrl,
        .VK_MENU => if (extended) .rightAlt else .leftAlt,
        .VK_RETURN => if (extended) .keypadEnter else .enter,
        else => keys_by_vk[vk],
    };
}

/// What a window message says, in our terms.
pub const Input = union(enum) {
    press: struct { control: Control, down: bool, repeat: bool = false },

    /// The wheel.
    axis: struct { control: Control, value: f32 },

    /// In client coordinates.
    cursor: math.Point,

    text: u21,

    /// The cursor left the client area.
    leave,

    focus: bool,
};

/// One per window, since a character can come in two halves.
pub const Translator = struct {
    high_surrogate: ?u16 = null,

    pub fn translate(t: *Translator, m: *const Message) ?Input {
        return switch (m.msg) {
            M.WM_KEYDOWN, M.WM_SYSKEYDOWN, M.WM_KEYUP, M.WM_SYSKEYUP => {
                const down = m.msg == M.WM_KEYDOWN or m.msg == M.WM_SYSKEYDOWN;
                return .{ .press = .{
                    .control = .key(keyOf(m.wparam, m.lparam) orelse return null),
                    .down = down,
                    .repeat = down and m.lparam & (1 << 30) != 0,
                } };
            },
            M.WM_CHAR => t.utf16(@truncate(m.wparam)),
            M.WM_UNICHAR => if (m.wparam == unicode_no_char) null else .{ .text = std.math.cast(u21, m.wparam) orelse return null },
            M.WM_MOUSEMOVE => .{ .cursor = point(m.lparam) },
            M.WM_LBUTTONDOWN, M.WM_LBUTTONDBLCLK => button(.left, true),
            M.WM_LBUTTONUP => button(.left, false),
            M.WM_RBUTTONDOWN, M.WM_RBUTTONDBLCLK => button(.right, true),
            M.WM_RBUTTONUP => button(.right, false),
            M.WM_MBUTTONDOWN, M.WM_MBUTTONDBLCLK => button(.middle, true),
            M.WM_MBUTTONUP => button(.middle, false),
            M.WM_XBUTTONDOWN, M.WM_XBUTTONDBLCLK, M.WM_XBUTTONUP => button(
                if ((m.wparam >> 16) & 0xFFFF == 1) .x1 else .x2,
                m.msg != M.WM_XBUTTONUP,
            ),
            M.WM_MOUSEWHEEL => .{ .axis = .{ .control = .mouseAxis(.wheelY), .value = wheelDelta(m.wparam) } },
            M.WM_MOUSEHWHEEL => .{ .axis = .{ .control = .mouseAxis(.wheelX), .value = wheelDelta(m.wparam) } },
            Controls.WM_MOUSELEAVE => .leave,
            M.WM_SETFOCUS => .{ .focus = true },
            M.WM_KILLFOCUS => .{ .focus = false },
            else => null,
        };
    }

    fn utf16(t: *Translator, unit: u16) ?Input {
        if (std.unicode.utf16IsHighSurrogate(unit)) {
            t.high_surrogate = unit;
            return null;
        }
        const high = t.high_surrogate;
        t.high_surrogate = null;
        if (std.unicode.utf16IsLowSurrogate(unit)) {
            const h = high orelse return null;
            return .{ .text = std.unicode.utf16DecodeSurrogatePair(&.{ h, unit }) catch return null };
        }
        return .{ .text = unit };
    }
};

/// The device a message is input from, IME ones counting as the keyboard.
pub fn deviceOf(msg: u32) ?W.InputDevice {
    if (isIme(msg)) return .keyboard;
    return switch (msg) {
        M.WM_KEYDOWN...M.WM_UNICHAR => .keyboard,
        M.WM_MOUSEMOVE...M.WM_MOUSEHWHEEL, Controls.WM_MOUSELEAVE => .mouse,
        else => null,
    };
}

/// From `WM_IME_SETCONTEXT` to `WM_IME_KEYUP`, and the composition ones beside the key messages.
pub fn isIme(msg: u32) bool {
    return (msg >= M.WM_IME_STARTCOMPOSITION and msg <= M.WM_IME_COMPOSITION) or
        (msg >= M.WM_IME_SETCONTEXT and msg <= M.WM_IME_KEYUP);
}

fn point(lparam: isize) math.Point {
    const bits: usize = @bitCast(lparam);
    return .{
        .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))),
        .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))),
    };
}

fn button(b: Ui.MouseButton, down: bool) Input {
    return .{ .press = .{ .control = .mouseButton(b), .down = down } };
}

fn wheelDelta(wparam: usize) f32 {
    const delta: i16 = @bitCast(@as(u16, @truncate(wparam >> 16)));
    return @as(f32, @floatFromInt(delta)) / wheel_delta;
}

const tests = struct {
    const testing = std.testing;

    fn translate(id: u32, wparam: usize, lparam: isize) ?Input {
        var t: Translator = .{};
        return t.translate(&.{ .window = undefined, .msg = id, .wparam = wparam, .lparam = lparam });
    }

    fn expectPress(got: ?Input, control: Control, down: bool, repeat: bool) !void {
        const p = got.?.press;
        try testing.expectEqual(control, p.control);
        try testing.expectEqual(down, p.down);
        try testing.expectEqual(repeat, p.repeat);
    }

    test "key codes round trip" {
        for (input.members(Ui.Key)) |key| {
            const extended: isize = if (key == .keypadEnter) 1 << 24 else 0;
            try testing.expectEqual(key, keyOf(vkOf(key), extended).?);
        }
    }

    const shift = 0x10;

    test "sided modifiers and Enter" {
        try testing.expectEqual(.leftShift, keyOf(shift, 0x2A << 16).?);
        try testing.expectEqual(.rightShift, keyOf(shift, 0x36 << 16).?);
        try testing.expectEqual(.rightCtrl, keyOf(0x11, 1 << 24).?);
        try testing.expectEqual(.rightAlt, keyOfRaw(0x12, 0x38, true).?);
        try testing.expectEqual(.keypadEnter, keyOf(0x0D, 1 << 24).?);
        try testing.expectEqual(null, keyOf(0xFF, 0));
    }

    test "polls ask about either side" {
        try testing.expectEqual(2, controlsOfVk(shift).len);
        try testing.expectEqual(Control.key(.w), controlsOfVk('W')[0]);
        try testing.expectEqual(0, controlsOfVk(0xFF).len);
        for (input.members(Ui.MouseButton), button_vks) |b, vk| try testing.expectEqual(Control.mouseButton(b), controlsOfVk(vk)[0]);
    }

    test "key messages" {
        try expectPress(translate(M.WM_KEYDOWN, 0x2D, 1), .key(.insert), true, false);
        try expectPress(translate(M.WM_KEYDOWN, 0x2D, 1 | (1 << 30)), .key(.insert), true, true);
        try expectPress(translate(M.WM_SYSKEYUP, 'F', 1 << 30), .key(.f), false, false);
    }

    test "surrogate pairs" {
        try testing.expectEqual(Input{ .text = 'é' }, translate(M.WM_CHAR, 'é', 0).?);
        var t: Translator = .{};
        const m = struct {
            fn of(unit: usize) Message {
                return .{ .window = undefined, .msg = M.WM_CHAR, .wparam = unit, .lparam = 0 };
            }
        }.of;
        try testing.expectEqual(null, t.translate(&m(0xD83D)));
        try testing.expectEqual(Input{ .text = 0x1F600 }, t.translate(&m(0xDE00)).?);
        try testing.expectEqual(null, t.translate(&m(0xDE00))); // stray second half
        try testing.expectEqual(null, translate(M.WM_UNICHAR, unicode_no_char, 0));
    }

    test "mouse messages" {
        try testing.expectEqual(Input{ .cursor = .{ .x = -2, .y = 300 } }, translate(M.WM_MOUSEMOVE, 0, (300 << 16) | 0xFFFE).?);
        try expectPress(translate(M.WM_LBUTTONDBLCLK, 0, 0), .mouseButton(.left), true, false);
        try expectPress(translate(M.WM_XBUTTONUP, 2 << 16, 0), .mouseButton(.x2), false, false);
        const wheel = translate(M.WM_MOUSEWHEEL, 0xFF88 << 16, 0).?.axis;
        try testing.expect(wheel.control == Control.mouseAxis(.wheelY) and wheel.value == -1);
        try testing.expectEqual(0.5, translate(M.WM_MOUSEHWHEEL, 60 << 16, 0).?.axis.value);
    }

    test "devices" {
        try testing.expectEqual(.keyboard, deviceOf(M.WM_DEADCHAR).?);
        try testing.expectEqual(.mouse, deviceOf(M.WM_XBUTTONDBLCLK).?);
        try testing.expectEqual(.mouse, deviceOf(Controls.WM_MOUSELEAVE).?);
        try testing.expectEqual(.keyboard, deviceOf(M.WM_IME_COMPOSITION).?);
        try testing.expectEqual(.keyboard, deviceOf(M.WM_IME_SETCONTEXT).?);
        try testing.expectEqual(null, deviceOf(0x0292));
        try testing.expectEqual(null, deviceOf(M.WM_SETFOCUS));
    }
};

test {
    _ = tests;
}
