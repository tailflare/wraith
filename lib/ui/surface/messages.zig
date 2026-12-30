//! A window's messages, as what a `Surface` hears.

const std = @import("std");
const os = @import("lib_os");
const native = @import("lib_window");
const c = @import("lib_imgui").c;
const Surface = @import("Surface.zig");

const sys = os.sys;
const W = sys.Win32.UI.WindowsAndMessaging;
const Keys = sys.Win32.UI.Input.KeyboardAndMouse;
const VK = Keys.VIRTUAL_KEY;

/// Passes `m` to `s`, on its thread. A result is what the window's proc should return.
pub fn give(s: *Surface, m: *const native.Message) ?isize {
    switch (m.msg) {
        W.WM_MOUSEMOVE => moved(s, m),
        sys.Win32.UI.Controls.WM_MOUSELEAVE => s.mouse(null),
        W.WM_LBUTTONDOWN, W.WM_LBUTTONDBLCLK, W.WM_LBUTTONUP => click(s, m, .left, m.msg != W.WM_LBUTTONUP),
        W.WM_RBUTTONDOWN, W.WM_RBUTTONDBLCLK, W.WM_RBUTTONUP => click(s, m, .right, m.msg != W.WM_RBUTTONUP),
        W.WM_MBUTTONDOWN, W.WM_MBUTTONDBLCLK, W.WM_MBUTTONUP => click(s, m, .middle, m.msg != W.WM_MBUTTONUP),
        W.WM_XBUTTONDOWN, W.WM_XBUTTONDBLCLK, W.WM_XBUTTONUP => click(s, m, if (high(m.wparam) == 1) .x1 else .x2, m.msg != W.WM_XBUTTONUP),
        W.WM_MOUSEWHEEL => s.wheel(0, notches(m.wparam)),
        W.WM_MOUSEHWHEEL => s.wheel(notches(m.wparam), 0),
        W.WM_KEYDOWN, W.WM_SYSKEYDOWN, W.WM_KEYUP, W.WM_SYSKEYUP => pressed(s, m),
        W.WM_CHAR => s.charUtf16(@truncate(m.wparam)),
        W.WM_SETFOCUS, W.WM_KILLFOCUS => s.focus(m.msg == W.WM_SETFOCUS),
        W.WM_SETCURSOR => if (low(m.lparam) == W.HTCLIENT) {
            showCursor(s.cursor());
            return 1;
        },
        // Alt on its own, which would wait for a menu there isn't
        W.WM_SYSCOMMAND => if (m.wparam & 0xFFF0 == W.SC_KEYMENU) return 0,
        else => {},
    }
    return null;
}

fn moved(s: *Surface, m: *const native.Message) void {
    s.mouse(.{ .x = @floatFromInt(low(m.lparam)), .y = @floatFromInt(low(m.lparam >> 16)) });
}

/// Where it says it was, as its move can come after it.
fn click(s: *Surface, m: *const native.Message, button: Surface.Button, down: bool) void {
    moved(s, m);
    s.button(button, down);
}

fn pressed(s: *Surface, m: *const native.Message) void {
    const down = m.msg == W.WM_KEYDOWN or m.msg == W.WM_SYSKEYDOWN;
    s.mods(.{ .ctrl = isHeld(.VK_CONTROL), .shift = isHeld(.VK_SHIFT), .alt = isHeld(.VK_MENU), .super = isHeld(.VK_LWIN) or isHeld(.VK_RWIN) });
    const k = keyOf(m.wparam, m.lparam);
    if (k == c.ImGuiKey_None) return;
    // Windows only reports the release
    if (k == c.ImGuiKey_PrintScreen and !down) s.key(k, true);
    s.key(k, down);
}

/// Releases keys Windows never reported as released, like one of two Shifts or a system shortcut's. Every frame, on the window's thread.
pub fn letGo(s: *Surface) void {
    for ([_]struct { c.ImGuiKey, VK }{ .{ c.ImGuiKey_LeftShift, .VK_LSHIFT }, .{ c.ImGuiKey_RightShift, .VK_RSHIFT }, .{ c.ImGuiKey_LeftSuper, .VK_LWIN }, .{ c.ImGuiKey_RightSuper, .VK_RWIN } }) |k| {
        const data = s.io.KeysData[@intCast(k[0] - c.ImGuiKey_NamedKey_BEGIN)];
        if (data.Down and !isHeld(k[1])) s.key(k[0], false);
    }
}

/// As this thread's messages have got to.
fn isHeld(vk: VK) bool {
    return Keys.GetKeyState(@intCast(@backingInt(vk))) < 0;
}

/// What the mouse shows, one of ImGui's.
pub fn showCursor(cursor: c.ImGuiMouseCursor) void {
    native.showCursor(switch (cursor) {
        c.ImGuiMouseCursor_None => null,
        c.ImGuiMouseCursor_TextInput => W.IDC_IBEAM,
        c.ImGuiMouseCursor_ResizeAll => W.IDC_SIZEALL,
        c.ImGuiMouseCursor_ResizeNS => W.IDC_SIZENS,
        c.ImGuiMouseCursor_ResizeEW => W.IDC_SIZEWE,
        c.ImGuiMouseCursor_ResizeNESW => W.IDC_SIZENESW,
        c.ImGuiMouseCursor_ResizeNWSE => W.IDC_SIZENWSE,
        c.ImGuiMouseCursor_Hand => W.IDC_HAND,
        c.ImGuiMouseCursor_Wait => W.IDC_WAIT,
        c.ImGuiMouseCursor_Progress => W.IDC_APPSTARTING,
        c.ImGuiMouseCursor_NotAllowed => W.IDC_NO,
        else => W.IDC_ARROW,
    });
}

fn low(l: isize) i16 {
    return @truncate(l);
}

fn high(w: usize) u16 {
    return @truncate(w >> 16);
}

fn notches(w: usize) f32 {
    return @as(f32, @floatFromInt(@as(i16, @bitCast(high(w))))) / W.WHEEL_DELTA;
}

/// A key message's. Punctuation's by where it is on the keyboard, as its codes differ by layout.
fn keyOf(w: usize, l: isize) c.ImGuiKey {
    const extended = l & (1 << 24) != 0;
    const scan: u8 = @truncate(@as(usize, @bitCast(l >> 16)));
    const vk: u8 = std.math.cast(u8, w) orelse return c.ImGuiKey_None;
    const from = struct {
        fn f(first: c_int, at: u8, base: u8) c.ImGuiKey {
            return first + @as(c_int, at - base);
        }
    }.f;
    return switch (vk) {
        '0'...'9' => from(c.ImGuiKey_0, vk, '0'),
        'A'...'Z' => from(c.ImGuiKey_A, vk, 'A'),
        @backingInt(VK.VK_NUMPAD0)...@backingInt(VK.VK_NUMPAD9) => from(c.ImGuiKey_Keypad0, vk, @backingInt(VK.VK_NUMPAD0)),
        @backingInt(VK.VK_F1)...@backingInt(VK.VK_F24) => from(c.ImGuiKey_F1, vk, @backingInt(VK.VK_F1)),
        else => switch (@as(VK, @fromBackingInt(vk))) {
            .VK_TAB => c.ImGuiKey_Tab,
            .VK_LEFT => c.ImGuiKey_LeftArrow,
            .VK_RIGHT => c.ImGuiKey_RightArrow,
            .VK_UP => c.ImGuiKey_UpArrow,
            .VK_DOWN => c.ImGuiKey_DownArrow,
            .VK_PRIOR => c.ImGuiKey_PageUp,
            .VK_NEXT => c.ImGuiKey_PageDown,
            .VK_HOME => c.ImGuiKey_Home,
            .VK_END => c.ImGuiKey_End,
            .VK_INSERT => c.ImGuiKey_Insert,
            .VK_DELETE => c.ImGuiKey_Delete,
            .VK_BACK => c.ImGuiKey_Backspace,
            .VK_SPACE => c.ImGuiKey_Space,
            .VK_RETURN => if (extended) c.ImGuiKey_KeypadEnter else c.ImGuiKey_Enter,
            .VK_ESCAPE => c.ImGuiKey_Escape,
            .VK_SHIFT => if (scan == 0x36) c.ImGuiKey_RightShift else c.ImGuiKey_LeftShift,
            .VK_CONTROL => if (extended) c.ImGuiKey_RightCtrl else c.ImGuiKey_LeftCtrl,
            .VK_MENU => if (extended) c.ImGuiKey_RightAlt else c.ImGuiKey_LeftAlt,
            .VK_LWIN => c.ImGuiKey_LeftSuper,
            .VK_RWIN => c.ImGuiKey_RightSuper,
            .VK_APPS => c.ImGuiKey_Menu,
            .VK_CAPITAL => c.ImGuiKey_CapsLock,
            .VK_SCROLL => c.ImGuiKey_ScrollLock,
            .VK_NUMLOCK => c.ImGuiKey_NumLock,
            .VK_SNAPSHOT => c.ImGuiKey_PrintScreen,
            .VK_PAUSE => c.ImGuiKey_Pause,
            .VK_DECIMAL => c.ImGuiKey_KeypadDecimal,
            .VK_DIVIDE => c.ImGuiKey_KeypadDivide,
            .VK_MULTIPLY => c.ImGuiKey_KeypadMultiply,
            .VK_SUBTRACT => c.ImGuiKey_KeypadSubtract,
            .VK_ADD => c.ImGuiKey_KeypadAdd,
            .VK_BROWSER_BACK => c.ImGuiKey_AppBack,
            .VK_BROWSER_FORWARD => c.ImGuiKey_AppForward,
            else => switch (scan) {
                12 => c.ImGuiKey_Minus,
                13 => c.ImGuiKey_Equal,
                26 => c.ImGuiKey_LeftBracket,
                27 => c.ImGuiKey_RightBracket,
                39 => c.ImGuiKey_Semicolon,
                40 => c.ImGuiKey_Apostrophe,
                41 => c.ImGuiKey_GraveAccent,
                43 => c.ImGuiKey_Backslash,
                51 => c.ImGuiKey_Comma,
                52 => c.ImGuiKey_Period,
                53 => c.ImGuiKey_Slash,
                86 => c.ImGuiKey_Oem102,
                else => c.ImGuiKey_None,
            },
        },
    };
}

const tests = struct {
    test keyOf {
        for ([_]struct { usize, isize, c.ImGuiKey }{
            .{ 'Q', 16 << 16, c.ImGuiKey_Q },
            .{ 0x7B, 88 << 16, c.ImGuiKey_F12 },
            .{ 0x69, 73 << 16, c.ImGuiKey_Keypad9 },
            .{ 0x0D, (28 << 16) | (1 << 24), c.ImGuiKey_KeypadEnter },
            .{ 0x10, 0x36 << 16, c.ImGuiKey_RightShift },
            .{ 0x11, 1 << 24, c.ImGuiKey_RightCtrl },
            // The key left of 1, whatever it types
            .{ 0xDE, 41 << 16, c.ImGuiKey_GraveAccent },
            .{ 0xFF, 0, c.ImGuiKey_None },
        }) |k| try std.testing.expectEqual(k[2], keyOf(k[0], k[1]));
    }
};

test {
    _ = tests;
}
