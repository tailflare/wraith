//! Keeps a program to one instance per user session. Later ones pass their arguments to the first through its marked window.

const Single = @This();

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const W = sys.Win32.UI.WindowsAndMessaging;

event: F.HANDLE,

/// Marks our messages, so no other `WM_COPYDATA` is mistaken for one.
const tag: usize = 0x5752_4149;

/// The first one called `name` in this session, or null if another is running.
pub fn claim(comptime name: []const u8) error{Unexpected}!?Single {
    const event = sys.opt(sys.Win32.System.Threading.CreateEventW(null, sys.of(true), sys.of(false), std.unicode.utf8ToUtf16LeStringLiteral("Local\\" ++ name))) orelse return error.Unexpected;
    if (F.GetLastError() == .ERROR_ALREADY_EXISTS) {
        _ = F.CloseHandle(event);
        return null;
    }
    return .{ .event = event };
}

pub fn release(s: *Single) void {
    _ = F.CloseHandle(s.event);
}

/// `window` as the one later instances of `name` hand over to.
pub fn mark(window: root.Handle, comptime name: []const u8) void {
    _ = W.SetPropW(window, std.unicode.utf8ToUtf16LeStringLiteral(name), @fromBackingInt(1));
}

/// Sends `data` to the window marked `name`, and lets it take the foreground. False if there isn't one or it refused.
pub fn handOver(comptime name: []const u8, data: []const u8) bool {
    var find: Find = .{ .prop = std.unicode.utf8ToUtf16LeStringLiteral(name) };
    _ = W.EnumWindows(Find.each, root.lparam(@bitCast(@intFromPtr(&find))));
    const window = find.found orelse return false;
    var pid: u32 = 0;
    _ = W.GetWindowThreadProcessId(window, &pid);
    _ = W.AllowSetForegroundWindow(pid);
    var copy: sys.Win32.System.DataExchange.COPYDATASTRUCT = .{ .dwData = tag, .cbData = @intCast(data.len), .lpData = @constCast(data.ptr) };
    var result: usize = 0;
    const sent = W.SendMessageTimeoutW(window, W.WM_COPYDATA, root.wparam(0), root.lparam(@bitCast(@intFromPtr(&copy))), .{ .SMTO_ABORTIFHUNG = true }, 5000, &result);
    return @backingInt(sent) != 0 and result == 1;
}

/// What a later instance handed over, if `m` is that. Good only while it's handled, which answers 1.
pub fn received(m: *const root.Message) ?[]const u8 {
    if (m.msg != W.WM_COPYDATA or m.lparam == 0) return null;
    const copy: *const sys.Win32.System.DataExchange.COPYDATASTRUCT = @ptrFromInt(@as(usize, @bitCast(m.lparam)));
    if (copy.dwData != tag) return null;
    const data: [*]const u8 = @ptrCast(copy.lpData orelse return "");
    return data[0..copy.cbData];
}

const Find = struct {
    prop: [*:0]const u16,
    found: ?F.HWND = null,

    fn each(window: F.HWND, context: F.LPARAM) callconv(.winapi) F.BOOL {
        const f: *Find = @ptrFromInt(@as(usize, @bitCast(@backingInt(context))));
        if (sys.isNull(W.GetPropW(window, f.prop))) return sys.of(true);
        f.found = window;
        return sys.of(false);
    }
};

const tests = struct {
    test "the first claims the name, and the next hands over to its window" {
        // The x86 and x64 tests can run at once
        const name = "WraithSingleTest." ++ @tagName(@import("builtin").cpu.arch);
        var first = (try claim(name)) orelse return error.TestUnexpectedResult;
        defer first.release();
        try std.testing.expectEqual(null, try claim(name));
        try std.testing.expect(!handOver(name, "nobody's marked"));

        const Got = struct {
            text: [32]u8 = undefined,
            len: usize = 0,

            fn event(ctx: *anyopaque, _: *root.Window, m: *const root.Message) ?isize {
                const g: *@This() = @ptrCast(@alignCast(ctx));
                const data = received(m) orelse return null;
                @memcpy(g.text[0..data.len], data);
                g.len = data.len;
                return 1;
            }
        };
        var got: Got = .{};
        const thread = try root.Thread.start(std.testing.allocator, .{});
        defer thread.stop();
        const made = try root.Window.create(std.testing.allocator, thread, .{ .width = 10, .height = 10 }, .{ .ctx = &got, .func = Got.event });
        defer made.destroy();
        mark(made.handle, name);
        try std.testing.expect(handOver(name, "wraith://example"));
        try std.testing.expectEqualStrings("wraith://example", got.text[0..got.len]);
    }
};

test {
    _ = tests;
}
