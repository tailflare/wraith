//! A console window for this process, opened if it has none.

const std = @import("std");
const sys = @import("sys.zig");
const F = sys.Win32.Foundation;
const C = sys.Win32.System.Console;
const Wm = sys.Win32.UI.WindowsAndMessaging;

const Console = @This();

out: F.HANDLE,

/// The process's original handles, restored when ours closes. Null if it had a console, which is left alone.
was: ?[std_handles.len]F.HANDLE,

const std_handles = [_]C.STD_HANDLE{ .STD_INPUT_HANDLE, .STD_OUTPUT_HANDLE, .STD_ERROR_HANDLE };

/// Titled `title`. Closing it and Ctrl+C are disabled, as they'd end the process, but closing a terminal tab still does.
pub fn open(title: [:0]const u16) error{Unexpected}!Console {
    var was: [std_handles.len]F.HANDLE = undefined;
    for (std_handles, &was) |which, *h| h.* = C.GetStdHandle(which);
    const ours = sys.ok(C.AllocConsole());
    errdefer if (ours) free(was);
    const name = std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$");
    const access: F.GENERIC_ACCESS_RIGHTS = .{ .GENERIC_READ = true, .GENERIC_WRITE = true };
    const out = sys.Win32.Storage.FileSystem.CreateFileW(name, @bitCast(access), .{ .FILE_SHARE_READ = true, .FILE_SHARE_WRITE = true }, null, .OPEN_EXISTING, .{}, sys.none(F.HANDLE));
    if (@backingInt(out) == @backingInt(F.INVALID_HANDLE_VALUE)) return error.Unexpected;
    var mode: C.CONSOLE_MODE = .{};
    if (sys.ok(C.GetConsoleMode(out, &mode))) _ = C.SetConsoleMode(out, mode.with(C.CONSOLE_MODE.ENABLE_PROCESSED_OUTPUT).with(C.CONSOLE_MODE.ENABLE_VIRTUAL_TERMINAL_PROCESSING));
    if (ours) {
        _ = C.SetConsoleOutputCP(sys.Win32.Globalization.CP_UTF8);
        _ = C.SetConsoleCtrlHandler(null, sys.of(true));
        _ = C.SetConsoleTitleW(title);
        if (sys.opt(C.GetConsoleWindow())) |w| if (sys.opt(Wm.GetSystemMenu(w, sys.of(false)))) |menu| {
            _ = Wm.DeleteMenu(menu, Wm.SC_CLOSE, .{});
        };
    }
    return .{ .out = out, .was = if (ours) was else null };
}

/// Closes the window too, if it's ours.
pub fn close(c: Console) void {
    _ = F.CloseHandle(c.out);
    if (c.was) |was| free(was);
}

fn free(was: [std_handles.len]F.HANDLE) void {
    _ = C.SetConsoleCtrlHandler(null, sys.of(false));
    _ = C.FreeConsole();
    for (std_handles, was) |which, h| _ = C.SetStdHandle(which, h);
}

/// UTF-8. Blocks while the console's paused, as when text's being selected.
pub fn write(c: Console, text: []const u8) void {
    var left = text;
    while (left.len > 0) {
        var n: u32 = 0;
        const all: u32 = @intCast(@min(left.len, 16 << 10));
        if (!sys.ok(sys.Win32.Storage.FileSystem.WriteFile(c.out, @constCast(&left[0]), all, &n, null)) or n == 0) return;
        left = left[n..];
    }
}
