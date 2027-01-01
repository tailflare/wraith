//! An icon in the notification area that tells our window when it's clicked. Use only on that window's thread.

const Tray = @This();

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");

const sys = os.sys;
const W = sys.Win32.UI.WindowsAndMessaging;
const Shell = sys.Win32.UI.Shell;

window: root.Handle,
data: Shell.NOTIFYICONDATAW,

/// Sent for each click, as `Message.msg`.
pub const message = W.WM_APP + 0x7A;

pub const Click = enum { select, menu };

/// Enter or Space on the icon, in version 4 of the API.
const nin_keyselect = Shell.NIN_SELECT | 1;

/// Sends its clicks to `window`.
pub fn add(window: root.Handle, icon: ?W.HICON, tip: []const u8) error{Failed}!Tray {
    var t: Tray = .{ .window = window, .data = .{
        .cbSize = @sizeOf(Shell.NOTIFYICONDATAW),
        .hWnd = window,
        .uID = 1,
        .uFlags = .{ .NIF_MESSAGE = true, .NIF_ICON = true, .NIF_TIP = true, .NIF_SHOWTIP = true },
        .uCallbackMessage = message,
        .hIcon = icon orelse sys.none(W.HICON),
    } };
    // Through a copy, as it isn't aligned on x86
    var text: @TypeOf(t.data.szTip) = @splat(0);
    _ = std.unicode.utf8ToUtf16Le(text[0 .. text.len - 1], tip) catch 0;
    t.data.szTip = text;
    try t.show();
    return t;
}

fn show(t: *Tray) error{Failed}!void {
    if (!sys.ok(Shell.Shell_NotifyIconW(.NIM_ADD, &t.data))) return error.Failed;
    t.data.Anonymous = .{ .uVersion = Shell.NOTIFYICON_VERSION_4 };
    _ = Shell.Shell_NotifyIconW(.NIM_SETVERSION, &t.data);
}

pub fn remove(t: *Tray) void {
    _ = Shell.Shell_NotifyIconW(.NIM_DELETE, &t.data);
}

/// Shows it again if `m` says Explorer restarted, which every window hears.
pub fn restarted(t: *Tray, m: *const root.Message) bool {
    const taskbar_created = W.RegisterWindowMessageW(std.unicode.utf8ToUtf16LeStringLiteral("TaskbarCreated"));
    if (m.msg != taskbar_created) return false;
    t.show() catch {};
    return true;
}

pub fn clickOf(m: *const root.Message) ?Click {
    if (m.msg != message) return null;
    // Version 4 puts the event in the low word of lparam
    const event: u32 = @truncate(@as(usize, @bitCast(m.lparam)) & 0xFFFF);
    return switch (event) {
        Shell.NIN_SELECT, nin_keyselect => .select,
        W.WM_CONTEXTMENU => .menu,
        else => null,
    };
}
