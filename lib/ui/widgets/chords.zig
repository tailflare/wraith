//! `Wraith.Ui`'s keys as ImGui's.
const c = @import("lib_imgui").c;
const Ui = @import("wraith_ui").Wraith.Ui;

/// ImGui's for one, or 0 for a controller's or an axis.
pub fn of(chord: Ui.Chord) c.ImGuiKeyChord {
    var out: c.ImGuiKeyChord = switch (chord.control.get() orelse return 0) {
        .key => |k| keyOf(k),
        .mouseButton => |b| switch (b) {
            .left => c.ImGuiKey_MouseLeft,
            .right => c.ImGuiKey_MouseRight,
            .middle => c.ImGuiKey_MouseMiddle,
            .x1 => c.ImGuiKey_MouseX1,
            .x2 => c.ImGuiKey_MouseX2,
            else => 0,
        },
        else => 0,
    };
    if (out == 0) return 0;
    if (chord.mods.ctrl) out |= c.ImGuiMod_Ctrl;
    if (chord.mods.shift) out |= c.ImGuiMod_Shift;
    if (chord.mods.alt) out |= c.ImGuiMod_Alt;
    if (chord.mods.super) out |= c.ImGuiMod_Super;
    return out;
}

/// A text box being typed in uses it, so commands can't.
pub fn isTyping(chord: c.ImGuiKeyChord) bool {
    const key = chord & ~@as(c.ImGuiKeyChord, c.ImGuiMod_Mask_);
    const ctrl = chord & c.ImGuiMod_Ctrl != 0;
    const alt = chord & c.ImGuiMod_Alt != 0;
    // F3 finds the next one
    if (key >= c.ImGuiKey_F1 and key <= c.ImGuiKey_F24) return key == c.ImGuiKey_F3;
    // Both are AltGr, which types letters
    if (ctrl == alt) return true;
    if (alt) return false;
    if (key == c.ImGuiKey_Enter) return false;
    // With Shift too, only redoing is
    if (chord & c.ImGuiMod_Shift != 0 and key >= c.ImGuiKey_A and key <= c.ImGuiKey_Z) return key == c.ImGuiKey_Z;
    if (key < c.ImGuiKey_A or key > c.ImGuiKey_Z) return key < c.ImGuiKey_0 or key > c.ImGuiKey_9;
    return switch (key) {
        c.ImGuiKey_A, c.ImGuiKey_C, c.ImGuiKey_F, c.ImGuiKey_V, c.ImGuiKey_X, c.ImGuiKey_Y, c.ImGuiKey_Z => true,
        else => false,
    };
}

pub fn keyOf(key: Ui.Key) c.ImGuiKey {
    const from = struct {
        fn f(k: Ui.Key, first: Ui.Key, to: c.ImGuiKey) c.ImGuiKey {
            return to + @as(c.ImGuiKey, @intCast(@backingInt(k) - @backingInt(first)));
        }
    }.f;
    const in = struct {
        fn f(k: Ui.Key, first: Ui.Key, last: Ui.Key) bool {
            return @backingInt(k) >= @backingInt(first) and @backingInt(k) <= @backingInt(last);
        }
    }.f;
    if (in(key, .digit0, .digit9)) return from(key, .digit0, c.ImGuiKey_0);
    if (in(key, .a, .z)) return from(key, .a, c.ImGuiKey_A);
    if (in(key, .f1, .f24)) return from(key, .f1, c.ImGuiKey_F1);
    if (in(key, .keypad0, .keypad9)) return from(key, .keypad0, c.ImGuiKey_Keypad0);
    return switch (key) {
        .tab => c.ImGuiKey_Tab,
        .left => c.ImGuiKey_LeftArrow,
        .right => c.ImGuiKey_RightArrow,
        .up => c.ImGuiKey_UpArrow,
        .down => c.ImGuiKey_DownArrow,
        .pageUp => c.ImGuiKey_PageUp,
        .pageDown => c.ImGuiKey_PageDown,
        .home => c.ImGuiKey_Home,
        .end => c.ImGuiKey_End,
        .insert => c.ImGuiKey_Insert,
        .delete => c.ImGuiKey_Delete,
        .backspace => c.ImGuiKey_Backspace,
        .space => c.ImGuiKey_Space,
        .enter => c.ImGuiKey_Enter,
        .escape => c.ImGuiKey_Escape,
        .leftCtrl => c.ImGuiKey_LeftCtrl,
        .leftShift => c.ImGuiKey_LeftShift,
        .leftAlt => c.ImGuiKey_LeftAlt,
        .leftSuper => c.ImGuiKey_LeftSuper,
        .rightCtrl => c.ImGuiKey_RightCtrl,
        .rightShift => c.ImGuiKey_RightShift,
        .rightAlt => c.ImGuiKey_RightAlt,
        .rightSuper => c.ImGuiKey_RightSuper,
        .menu => c.ImGuiKey_Menu,
        .apostrophe => c.ImGuiKey_Apostrophe,
        .comma => c.ImGuiKey_Comma,
        .minus => c.ImGuiKey_Minus,
        .period => c.ImGuiKey_Period,
        .slash => c.ImGuiKey_Slash,
        .semicolon => c.ImGuiKey_Semicolon,
        .equal => c.ImGuiKey_Equal,
        .leftBracket => c.ImGuiKey_LeftBracket,
        .backslash => c.ImGuiKey_Backslash,
        .rightBracket => c.ImGuiKey_RightBracket,
        .grave => c.ImGuiKey_GraveAccent,
        .capsLock => c.ImGuiKey_CapsLock,
        .scrollLock => c.ImGuiKey_ScrollLock,
        .numLock => c.ImGuiKey_NumLock,
        .printScreen => c.ImGuiKey_PrintScreen,
        .pause => c.ImGuiKey_Pause,
        .keypadDecimal => c.ImGuiKey_KeypadDecimal,
        .keypadDivide => c.ImGuiKey_KeypadDivide,
        .keypadMultiply => c.ImGuiKey_KeypadMultiply,
        .keypadSubtract => c.ImGuiKey_KeypadSubtract,
        .keypadAdd => c.ImGuiKey_KeypadAdd,
        .keypadEnter => c.ImGuiKey_KeypadEnter,
        .browserBack => c.ImGuiKey_AppBack,
        .browserForward => c.ImGuiKey_AppForward,
        .oem102 => c.ImGuiKey_Oem102,
        else => c.ImGuiKey_None,
    };
}

const tests = struct {
    const std = @import("std");
    const fixed = @import("lib_view").keys.fixed;

    test isTyping {
        inline for (.{ "A", "Enter", "Escape", "Delete", "Ctrl+A", "Ctrl+Z", "Ctrl+Shift+Z", "Ctrl+Left", "Ctrl+Space", "Ctrl+Alt+E", "F3" }) |keys| try std.testing.expect(isTyping(of(fixed(keys).slice()[0])));
        inline for (.{ "Ctrl+S", "Ctrl+L", "Ctrl+Enter", "Ctrl+Shift+A", "Alt+Enter", "Ctrl+1", "F5", "Ctrl+F8" }) |keys| try std.testing.expect(!isTyping(of(fixed(keys).slice()[0])));
    }

    test "every key has its own" {
        var seen: std.hash_map.Auto(c.ImGuiKey, Ui.Key) = .empty;
        defer seen.deinit(std.testing.allocator);
        for (std.enums.values(Ui.Key)) |k| {
            try std.testing.expect(keyOf(k) != c.ImGuiKey_None);
            const got = try seen.getOrPut(std.testing.allocator, keyOf(k));
            try std.testing.expect(!got.found_existing);
        }
        try std.testing.expectEqual(c.ImGuiKey_F12, keyOf(.f12));
        try std.testing.expectEqual(c.ImGuiMod_Ctrl | c.ImGuiKey_S, of(fixed("Ctrl+S").slice()[0]));
        try std.testing.expectEqual(0, of(fixed("Pad1.A").slice()[0]));
    }
};

test {
    _ = tests;
}
