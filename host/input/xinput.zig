//! XInput: reading a pad in our terms, and hiding parts of one from the game.
const os = @import("lib_os");
const input = @import("root.zig");
const Pad = @import("Pads.zig").Pad;

const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const Error = os.sys.Win32.Foundation.WIN32_ERROR;
const X = os.sys.Win32.UI.Input.XboxController;

pub const Gamepad = X.XINPUT_GAMEPAD;
pub const State = X.XINPUT_STATE;
pub const Keystroke = X.XINPUT_KEYSTROKE;
pub const GetState = X.XInputGetState_fn;
pub const GetKeystroke = X.XInputGetKeystroke_fn;

pub const success = @backingInt(Error.ERROR_SUCCESS);

/// No keystroke waiting.
pub const empty = @backingInt(Error.ERROR_EMPTY);

/// Every DLL games get XInput from, newest first.
pub const dll_names = [_][]const u8{ "xinput1_4.dll", "xinput1_3.dll", "xinput9_1_0.dll", "xinput1_2.dll", "xinput1_1.dll", "xinputuap.dll" };

/// `XInputGetStateEx`, which has no name: `XInputGetState` plus the guide button.
pub const get_state_ex_ordinal = 100;

pub const slots = 4;

/// `XInputGetStateEx`'s guide button, which the header doesn't have.
const guide = 0x0400;

/// Where a trigger counts as pressed.
const trigger_threshold = 30;

/// The button's bit in its state. Triggers are analog, so they have none.
fn maskOf(b: Ui.PadButton) u16 {
    const flags: X.XINPUT_GAMEPAD_BUTTON_FLAGS = switch (b) {
        .a => .{ .XINPUT_GAMEPAD_A = true },
        .b => .{ .XINPUT_GAMEPAD_B = true },
        .x => .{ .XINPUT_GAMEPAD_X = true },
        .y => .{ .XINPUT_GAMEPAD_Y = true },
        .leftShoulder => .{ .XINPUT_GAMEPAD_LEFT_SHOULDER = true },
        .rightShoulder => .{ .XINPUT_GAMEPAD_RIGHT_SHOULDER = true },
        .dpadUp => .{ .XINPUT_GAMEPAD_DPAD_UP = true },
        .dpadDown => .{ .XINPUT_GAMEPAD_DPAD_DOWN = true },
        .dpadLeft => .{ .XINPUT_GAMEPAD_DPAD_LEFT = true },
        .dpadRight => .{ .XINPUT_GAMEPAD_DPAD_RIGHT = true },
        .start => .{ .XINPUT_GAMEPAD_START = true },
        .back => .{ .XINPUT_GAMEPAD_BACK = true },
        .leftStick => .{ .XINPUT_GAMEPAD_LEFT_THUMB = true },
        .rightStick => .{ .XINPUT_GAMEPAD_RIGHT_THUMB = true },
        .guide => @bitCast(@as(u16, guide)),
        else => .{},
    };
    return @bitCast(flags);
}

pub fn padOf(g: Gamepad) Pad {
    const buttons: u16 = @bitCast(g.wButtons);
    var p: Pad = .{ .leftX = stick(g.sThumbLX), .leftY = stick(g.sThumbLY), .rightX = stick(g.sThumbRX), .rightY = stick(g.sThumbRY), .leftTrigger = trigger(g.bLeftTrigger), .rightTrigger = trigger(g.bRightTrigger) };
    for (input.members(Ui.PadButton)) |b| {
        if (buttons & maskOf(b) != 0) p.buttons |= input.padBitOf(b);
    }
    if (g.bLeftTrigger > trigger_threshold) p.buttons |= input.padBitOf(.leftTrigger);
    if (g.bRightTrigger > trigger_threshold) p.buttons |= input.padBitOf(.rightTrigger);
    return p;
}

fn trigger(value: u8) f32 {
    return @as(f32, @floatFromInt(value)) / 255;
}

fn stick(value: i16) f32 {
    return @max(-1, @as(f32, @floatFromInt(value)) / 32767);
}

/// Hidden buttons come out up, and hidden axes at rest. `buttons` is a bit per `PadButton`.
pub fn strip(g: *Gamepad, buttons: u32, axes: bool) void {
    var mask: u16 = 0;
    for (input.members(Ui.PadButton)) |b| {
        if (buttons & input.padBitOf(b) != 0) mask |= maskOf(b);
    }
    g.wButtons = @bitCast(@as(u16, @bitCast(g.wButtons)) & ~mask);
    if (axes) g.* = .{ .wButtons = g.wButtons };
    if (buttons & input.padBitOf(.leftTrigger) != 0) g.bLeftTrigger = 0;
    if (buttons & input.padBitOf(.rightTrigger) != 0) g.bRightTrigger = 0;
}

/// `XInputGetKeystroke`'s. Stick directions have no button, so they're null.
pub fn buttonOfKeystroke(vk: X.XINPUT_VIRTUAL_KEY) ?Ui.PadButton {
    return switch (vk) {
        .VK_PAD_A => .a,
        .VK_PAD_B => .b,
        .VK_PAD_X => .x,
        .VK_PAD_Y => .y,
        .VK_PAD_RSHOULDER => .rightShoulder,
        .VK_PAD_LSHOULDER => .leftShoulder,
        .VK_PAD_LTRIGGER => .leftTrigger,
        .VK_PAD_RTRIGGER => .rightTrigger,
        .VK_PAD_DPAD_UP => .dpadUp,
        .VK_PAD_DPAD_DOWN => .dpadDown,
        .VK_PAD_DPAD_LEFT => .dpadLeft,
        .VK_PAD_DPAD_RIGHT => .dpadRight,
        .VK_PAD_START => .start,
        .VK_PAD_BACK => .back,
        .VK_PAD_LTHUMB_PRESS => .leftStick,
        .VK_PAD_RTHUMB_PRESS => .rightStick,
        else => null,
    };
}

/// `XInputGetStateEx` from the newest DLL there is, or `XInputGetState` without it.
pub fn find() ?GetState {
    for (dll_names) |name| {
        const base = os.module.systemBase(name) catch continue;
        const at = os.module.findOrdinal(base, get_state_ex_ordinal) orelse os.module.findExport(base, "XInputGetState") orelse continue;
        return @ptrFromInt(at);
    }
    return null;
}

/// `XInputSetState` from the newest DLL there is.
pub fn findSet() ?X.XInputSetState_fn {
    for (dll_names) |name| {
        const base = os.module.systemBase(name) catch continue;
        return @ptrFromInt(os.module.findExport(base, "XInputSetState") orelse continue);
    }
    return null;
}

const tests = struct {
    const std = @import("std");

    const testing = std.testing;

    test "a pad in our terms" {
        const p = padOf(.{ .wButtons = @bitCast(@as(u16, 0x1000 | 0x0010 | guide)), .bLeftTrigger = 255, .bRightTrigger = 10, .sThumbLX = -32768, .sThumbRY = 32767 });
        try testing.expectEqual(input.padBitOf(.a) | input.padBitOf(.start) | input.padBitOf(.guide) | input.padBitOf(.leftTrigger), p.buttons);
        try testing.expectEqual(-1, p.leftX);
        try testing.expectEqual(1, p.rightY);
        try testing.expectEqual(1, p.leftTrigger);
        try testing.expect(p.rightTrigger > 0 and p.rightTrigger < 0.1);
    }

    test "stripping" {
        var g: Gamepad = .{ .wButtons = .{ .XINPUT_GAMEPAD_A = true, .XINPUT_GAMEPAD_BACK = true }, .bLeftTrigger = 200, .bRightTrigger = 200, .sThumbLX = 5 };
        strip(&g, input.padBitOf(.back) | input.padBitOf(.leftTrigger), false);
        try testing.expectEqual(Gamepad{ .wButtons = .{ .XINPUT_GAMEPAD_A = true }, .bRightTrigger = 200, .sThumbLX = 5 }, g);
        strip(&g, 0, true);
        try testing.expectEqual(Gamepad{ .wButtons = .{ .XINPUT_GAMEPAD_A = true } }, g);
        try testing.expectEqual(.back, buttonOfKeystroke(.VK_PAD_BACK).?);
        try testing.expectEqual(null, buttonOfKeystroke(.VK_PAD_LTHUMB_UP));
    }
};

test {
    _ = tests;
}
