//! Keys a window was told are held, so it can be told they're released when the input is taken away.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const input = @import("root.zig");
const messages = @import("messages.zig");

const M = os.sys.Win32.UI.WindowsAndMessaging;
const Message = window.Message;

/// A message for the window, sent as its own would be.
pub const Up = struct { msg: u32, wparam: usize, lparam: isize };

pub const Held = struct {
    keys: input.KeySet = .empty,

    /// Each held key's down, which its up copies.
    downs: input.ForKeys(struct { vk: u8 = 0, sys: bool = false, lparam: isize = 0 }) = @splat(.{}),

    /// A bit per `MouseButton`.
    buttons: u8 = 0,

    /// Where the cursor was last, as a mouse message's lParam.
    mouse_lparam: isize = 0,

    /// A message about to go to the window.
    pub fn observe(self: *Held, m: *const Message) void {
        switch (m.msg) {
            M.WM_KEYDOWN, M.WM_SYSKEYDOWN, M.WM_KEYUP, M.WM_SYSKEYUP => {
                const i = input.keyIndex(messages.keyOf(m.wparam, m.lparam) orelse return);
                const down = m.msg == M.WM_KEYDOWN or m.msg == M.WM_SYSKEYDOWN;
                self.keys.setValue(i, down);
                if (down) self.downs[i] = .{ .vk = @truncate(m.wparam), .sys = m.msg == M.WM_SYSKEYDOWN, .lparam = m.lparam };
            },
            M.WM_MOUSEMOVE => self.mouse_lparam = m.lparam,
            else => {
                var t: messages.Translator = .{};
                // Text, the wheel and the rest aren't held
                const p = switch (t.translate(m) orelse return) {
                    .press => |p| p,
                    else => return,
                };
                const b = p.control.asMouseButton() orelse return;
                self.mouse_lparam = m.lparam;
                const bit = input.bitOf(b);
                self.buttons = if (p.down) self.buttons | bit else self.buttons & ~bit;
            },
        }
    }

    /// The message telling the window `control`'s up, if it thinks it's held. It's forgotten.
    pub fn take(self: *Held, control: input.Control) ?Up {
        if (control.asKey()) |key| {
            const i = input.keyIndex(key);
            if (!self.keys.isSet(i)) return null;
            self.keys.unset(i);
            const d = self.downs[i];
            // One press, was down, going up
            const bits: usize = (@as(usize, @bitCast(d.lparam)) & 0x01FF_0000) | 1 | (1 << 30) | (1 << 31);
            return .{ .msg = if (d.sys) M.WM_SYSKEYUP else M.WM_KEYUP, .wparam = d.vk, .lparam = @bitCast(bits) };
        }
        const b = control.asMouseButton() orelse return null;
        const bit = input.bitOf(b);
        if (self.buttons & bit == 0) return null;
        self.buttons &= ~bit;
        return .{ .msg = switch (b) {
            .left => M.WM_LBUTTONUP,
            .right => M.WM_RBUTTONUP,
            .middle => M.WM_MBUTTONUP,
            else => M.WM_XBUTTONUP,
        }, .wparam = switch (b) {
            .x1 => 1 << 16,
            .x2 => 2 << 16,
            else => 0,
        }, .lparam = self.mouse_lparam };
    }
};

const tests = struct {
    const testing = std.testing;

    fn observe(held: *Held, msg: u32, wparam: usize, lparam: isize) void {
        held.observe(&.{ .window = undefined, .msg = msg, .wparam = wparam, .lparam = lparam });
    }

    test "characters, the wheel and focus aren't held" {
        var held: Held = .{};
        observe(&held, M.WM_CHAR, 0x1B, 0x0001_0001);
        observe(&held, M.WM_MOUSEWHEEL, 120 << 16, 0);
        observe(&held, M.WM_SETFOCUS, 0, 0);
        try testing.expect(held.keys.count() == 0 and held.buttons == 0);
    }

    test "ups for what's held, each once" {
        var held: Held = .{};
        observe(&held, M.WM_KEYDOWN, 'W', 0x0011_0001);
        observe(&held, M.WM_SYSKEYDOWN, 0x12, 0x2038_0001); // left Alt
        observe(&held, M.WM_KEYDOWN, 'Q', 0x0010_0001);
        observe(&held, M.WM_KEYUP, 'Q', @bitCast(@as(usize, 0xC010_0001)));
        observe(&held, M.WM_RBUTTONDOWN, 0, 0x0014_000A);
        observe(&held, M.WM_XBUTTONDOWN, 2 << 16, 0x0014_000A);

        const alt = held.take(.key(.leftAlt)).?;
        try testing.expectEqual(M.WM_SYSKEYUP, alt.msg);
        try testing.expectEqual(0x12, alt.wparam);
        const w = held.take(.key(.w)).?;
        try testing.expectEqual(M.WM_KEYUP, w.msg);
        try testing.expectEqual('W', w.wparam);
        try testing.expectEqual(0x11, (@as(usize, @bitCast(w.lparam)) >> 16) & 0xFF);
        try testing.expect(@as(usize, @bitCast(w.lparam)) & (1 << 31) != 0);
        try testing.expectEqual(null, held.take(.key(.w)));
        try testing.expectEqual(null, held.take(.key(.q)));

        const right = held.take(.mouseButton(.right)).?;
        try testing.expectEqual(M.WM_RBUTTONUP, right.msg);
        try testing.expectEqual(0x0014_000A, right.lparam);
        const x2 = held.take(.mouseButton(.x2)).?;
        try testing.expectEqual(M.WM_XBUTTONUP, x2.msg);
        try testing.expectEqual(2 << 16, x2.wparam);
        try testing.expectEqual(null, held.take(.mouseButton(.left)));
    }
};

test {
    _ = tests;
}
