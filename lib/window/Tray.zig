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

/// What the window hears, as `Message.msg`, for each click.
pub const message = W.WM_APP + 0x7A;

pub const Click = enum { select, menu };

/// A key's Enter or Space on it, as version 4 says.
const nin_keyselect = Shell.NIN_SELECT | 1;

/// Shown with `icon` and the tip `tip`, its clicks sent to `window`.
pub fn add(window: root.Handle, icon: ?W.HICON, tip: []const u8) error{Failed}!Tray {
    var t: Tray = .{ .window = window, .data = .{
        .cbSize = @sizeOf(Shell.NOTIFYICONDATAW),
        .hWnd = window,
        .uID = 1,
        .uFlags = .{ .NIF_MESSAGE = true, .NIF_ICON = true, .NIF_TIP = true, .NIF_SHOWTIP = true },
        .uCallbackMessage = message,
        .hIcon = icon orelse sys.none(W.HICON),
    } };
    // By a copy, as it isn't aligned on x86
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

/// Explorer restarted, so it's shown again. True if `m` was the news of it, which every window hears.
pub fn restarted(t: *Tray, m: *const root.Message) bool {
    const taskbar_created = W.RegisterWindowMessageW(std.unicode.utf8ToUtf16LeStringLiteral("TaskbarCreated"));
    if (m.msg != taskbar_created) return false;
    t.show() catch {};
    return true;
}

/// What `m` says was done to it, or null if it isn't its message.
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
