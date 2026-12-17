//! Native windows: subclassing others, making our own on their own threads, tray icons, file pickers and single instances. Generic.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");

const Size = math.Size;
const Point = math.Point;
const Rect = math.Rect;
const sys = os.sys;
const F = sys.Win32.Foundation;
const W = sys.Win32.UI.WindowsAndMessaging;
const Gdi = sys.Win32.Graphics.Gdi;
const Ime = sys.Win32.UI.Input.Ime;
const Properties = sys.Win32.UI.Shell.PropertiesSystem;
const Variant = sys.Win32.System.Variant.VARENUM;
const Structured = sys.Win32.System.Com.StructuredStorage;

pub const Subclass = @import("Subclass.zig");
pub const Thread = @import("Thread.zig");
pub const Window = @import("Window.zig");
pub const Tray = @import("Tray.zig");
pub const Single = @import("Single.zig");
pub const pick = @import("pick.zig");
pub const display = @import("display.zig");

pub const Handle = F.HWND;

/// A display, where it is on the screen.
pub const Monitor = struct {
    area: Rect,

    /// Less the taskbar and docked bars.
    work: Rect,

    /// Windows' scale for it, 1 at 96 DPI.
    dpi_scale: f32,
    primary: bool,
    handle: Gdi.HMONITOR,
};

/// One window message.
pub const Message = struct { window: Handle, msg: u32, wparam: usize, lparam: isize };

/// Sees a window's messages. A result eats one, and is what its proc returns.
pub const Handler = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, m: *const Message) ?isize,
};

pub fn wparam(v: usize) F.WPARAM {
    return @fromBackingInt(v);
}

pub fn lparam(v: isize) F.LPARAM {
    return @fromBackingInt(v);
}

/// The thread that owns `window`, which its messages run on.
pub fn threadOf(window: Handle) u32 {
    return W.GetWindowThreadProcessId(window, null);
}

/// Runs it through the window proc and waits.
pub fn send(window: Handle, msg: u32, w: usize, l: isize) isize {
    return @backingInt(W.SendMessageW(window, msg, wparam(w), lparam(l)));
}

/// Queues it. False if the queue's full or the window's gone.
pub fn post(window: Handle, msg: u32, w: usize, l: isize) bool {
    return sys.ok(W.PostMessageW(window, msg, wparam(w), lparam(l)));
}

/// Set while faking an alt-tab for the game, so its deactivation messages aren't blocked. Any thread.
pub var passing_activation: os.atomic.Value(bool) = .init(false);

/// What Windows does with a message nobody handles.
pub fn defaultProc(m: *const Message) isize {
    return @backingInt(W.DefWindowProcW(m.window, m.msg, wparam(m.wparam), lparam(m.lparam)));
}

/// Dispatches this thread's queued messages, without waiting.
pub fn pump() void {
    var m: W.MSG = .{};
    while (sys.ok(W.PeekMessageW(&m, sys.none(F.HWND), 0, 0, .{ .PM_REMOVE = true }))) {
        _ = W.TranslateMessage(&m);
        _ = W.DispatchMessageW(&m);
    }
}

/// A window's long, its proc or user data: `SetWindowLongPtrW`, `SetWindowLongW` on x86.
pub fn setLong(window: Handle, index: W.WINDOW_LONG_PTR_INDEX, value: isize) isize {
    if (@import("builtin").cpu.arch == .x86) return W.SetWindowLongW(window, index, value);
    return W.SetWindowLongPtrW(window, index, value);
}

pub fn getLong(window: Handle, index: W.WINDOW_LONG_PTR_INDEX) isize {
    if (@import("builtin").cpu.arch == .x86) return W.GetWindowLongW(window, index);
    return W.GetWindowLongPtrW(window, index);
}

pub fn destroy(window: Handle) void {
    _ = W.DestroyWindow(window);
}

pub fn clientSize(window: Handle) Size {
    var rect: F.RECT = .{};
    if (!sys.ok(W.GetClientRect(window, &rect))) return .{ .width = 0, .height = 0 };
    return .{ .width = @intCast(@max(0, rect.right - rect.left)), .height = @intCast(@max(0, rect.bottom - rect.top)) };
}

/// Invisible, for tests and for finding things out. `destroy` it, from this thread.
pub fn createHidden() error{CreateWindowFailed}!Handle {
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const made = W.CreateWindowExW(.{}, class, null, W.WINDOW_STYLE.WS_OVERLAPPEDWINDOW, 0, 0, 64, 64, sys.none(Handle), sys.none(W.HMENU), sys.none(F.HINSTANCE), null);
    return sys.opt(made) orelse error.CreateWindowFailed;
}

/// Frame included, without moving it. False if it failed.
pub fn setSize(window: Handle, size: Size) bool {
    return sys.ok(W.SetWindowPos(window, sys.none(Handle), 0, 0, @intCast(size.width), @intCast(size.height), .{ .SWP_NOMOVE = true, .SWP_NOZORDER = true, .SWP_NOACTIVATE = true }));
}

/// The window's DPI scale, 1 at 96 DPI. Always 1 in a process that isn't DPI aware, as Windows stretches it.
pub fn dpiScale(window: Handle) f32 {
    const dpi = sys.Win32.UI.HiDpi.GetDpiForWindow(window);
    return if (dpi == 0) 1 else @as(f32, @floatFromInt(dpi)) / 96;
}

/// How a window was before `makeBorderless`, for `restoreShape`.
pub const Shape = struct { style: i32 = 0, ex_style: i32 = 0, rect: Rect = .{} };

pub const Borderless = struct {
    /// When covering a monitor, extends a pixel past its top so NVIDIA's OpenGL driver doesn't treat it as exclusive fullscreen and turn off HDR.
    overhang: bool = false,
};

/// Makes it borderless with a `width` by `height` client area on its current monitor. Covers the monitor if that big or 0, else centres. Doesn't wait for a busy owner thread. Returns its previous state.
pub fn makeBorderless(window: Handle, width: u32, height: u32, how: Borderless) Shape {
    var was: Shape = .{};
    var outer: F.RECT = .{};
    if (sys.ok(W.GetWindowRect(window, &outer))) was.rect = rectOf(outer);
    was.style = W.GetWindowLongW(window, .GWL_STYLE);
    const framed: i32 = @bitCast(W.WINDOW_STYLE.WS_OVERLAPPEDWINDOW);
    _ = W.SetWindowLongW(window, .GWL_STYLE, (was.style & ~framed) | @as(i32, @bitCast(W.WINDOW_STYLE{ .WS_POPUP = true })));
    was.ex_style = W.GetWindowLongW(window, .GWL_EXSTYLE);
    const edges: i32 = @bitCast(W.WINDOW_EX_STYLE{ .WS_EX_WINDOWEDGE = true, .WS_EX_CLIENTEDGE = true, .WS_EX_DLGMODALFRAME = true, .WS_EX_STATICEDGE = true });
    _ = W.SetWindowLongW(window, .GWL_EXSTYLE, was.ex_style & ~edges);
    var info: Gdi.MONITORINFO = .{ .cbSize = @sizeOf(Gdi.MONITORINFO) };
    if (!sys.ok(Gdi.GetMonitorInfoW(Gdi.MonitorFromWindow(window, .MONITOR_DEFAULTTONEAREST), &info))) return was;
    const area = rectOf(info.rcMonitor);
    const w = if (width == 0) area.width else @min(width, area.width);
    const h = if (height == 0) area.height else @min(height, area.height);
    const x = area.x + @as(i32, @intCast((area.width - w) / 2));
    const y = area.y + @as(i32, @intCast((area.height - h) / 2));
    const over: u32 = @intFromBool(how.overhang and w == area.width and h == area.height);
    place(window, .{ .x = x, .y = y - @as(i32, @intCast(over)), .width = w, .height = h + over });
    return was;
}

/// Back as `makeBorderless` found it. Doesn't wait either.
pub fn restoreShape(window: Handle, shape: Shape) void {
    if (shape.style == 0) return;
    _ = W.SetWindowLongW(window, .GWL_STYLE, shape.style);
    _ = W.SetWindowLongW(window, .GWL_EXSTYLE, shape.ex_style);
    place(window, shape.rect);
}

fn place(window: Handle, r: Rect) void {
    _ = W.SetWindowPos(window, sys.none(Handle), r.x, r.y, @intCast(r.width), @intCast(r.height), .{ .SWP_NOZORDER = true, .SWP_NOACTIVATE = true, .SWP_DRAWFRAME = true, .SWP_ASYNCWINDOWPOS = true });
}

/// Its client area on the screen.
pub fn screenRect(window: Handle) Rect {
    var rect: F.RECT = .{};
    if (!sys.ok(W.GetClientRect(window, &rect))) return .{};
    var at: F.POINT = .{};
    _ = Gdi.ClientToScreen(window, &at);
    return .{ .x = at.x, .y = at.y, .width = @intCast(@max(0, rect.right - rect.left)), .height = @intCast(@max(0, rect.bottom - rect.top)) };
}

/// A point in its client area, on the screen.
pub fn toScreen(window: Handle, at: Point) Point {
    var p: F.POINT = .{ .x = at.x, .y = at.y };
    _ = Gdi.ClientToScreen(window, &p);
    return .{ .x = p.x, .y = p.y };
}

/// Where it is on the screen.
pub fn cursor() Point {
    var p: F.POINT = .{};
    _ = W.GetCursorPos(&p);
    return .{ .x = p.x, .y = p.y };
}

/// Whatever's under the cursor, any process's.
pub fn underCursor() ?Handle {
    var p: F.POINT = .{};
    if (!sys.ok(W.GetCursorPos(&p))) return null;
    return sys.opt(W.WindowFromPoint(p));
}

pub fn isChild(parent: Handle, window: Handle) bool {
    return sys.ok(W.IsChild(parent, window));
}

pub fn isVisible(window: Handle) bool {
    return sys.ok(W.IsWindowVisible(window));
}

pub fn isTopmost(window: Handle) bool {
    return @as(W.WINDOW_EX_STYLE, @bitCast(W.GetWindowLongW(window, .GWL_EXSTYLE))).WS_EX_TOPMOST;
}

/// Doesn't wait for a busy thread that owns it.
const raise: W.SET_WINDOW_POS_FLAGS = .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true, .SWP_NOACTIVATE = true, .SWP_ASYNCWINDOWPOS = true };

/// Puts `window` on top without activating it, topmost if `over` is. For an active one. Undo with `leaveFront`.
pub fn bringToFront(window: Handle, over: ?Handle) void {
    const topmost = if (over) |o| isTopmost(o) else false;
    _ = W.SetWindowPos(window, if (topmost) W.HWND_TOPMOST else W.HWND_TOP, 0, 0, 0, 0, raise);
}

/// `window` over every other, the topmost too, without activating it.
pub fn toTop(window: Handle) void {
    _ = W.SetWindowPos(window, W.HWND_TOPMOST, 0, 0, 0, 0, raise);
}

/// Hides `window` from screenshots and recordings. False if Windows can't, before Windows 10 2004.
pub fn leaveOut(window: Handle) bool {
    return sys.ok(W.SetWindowDisplayAffinity(window, .WDA_EXCLUDEFROMCAPTURE));
}

/// Puts `windows` just above the active `over`, the last on top, without activating them. Undo with `leaveFront`.
/// Each goes after a window already there, as `HWND_TOP` doesn't work unless this process can have the foreground.
pub fn bringOver(windows: []const Handle, over: Handle) void {
    var above = before(over);
    while (above) |a| : (above = before(a)) if (std.mem.findScalar(Handle, windows, a) == null) break;
    const topmost = isTopmost(over);
    for (windows) |w| {
        if (topmost and !isTopmost(w)) _ = W.SetWindowPos(w, W.HWND_TOPMOST, 0, 0, 0, 0, raise);
        _ = W.SetWindowPos(w, above orelse W.HWND_TOP, 0, 0, 0, 0, raise);
    }
    // There's no window above to follow, so put it below them
    if (above == null and windows.len > 0) _ = W.SetWindowPos(over, windows[0], 0, 0, 0, 0, raise);
}

/// The one just above it.
fn before(window: Handle) ?Handle {
    return sys.opt(W.GetWindow(window, .GW_HWNDPREV));
}

/// Makes `window` no longer topmost, behind `behind` if given.
pub fn leaveFront(window: Handle, behind: ?Handle) void {
    _ = W.SetWindowPos(window, W.HWND_NOTOPMOST, 0, 0, 0, 0, raise);
    const b = behind orelse return;
    // Put after a topmost one, like the taskbar, it'd be topmost too
    if (!isTopmost(b)) _ = W.SetWindowPos(window, b, 0, 0, 0, 0, raise);
}

/// Whether `window` is above `other`.
pub fn isAbove(window: Handle, other: Handle) bool {
    var at: ?Handle = window;
    while (at) |w| : (at = before(w)) if (w == other) return false;
    return true;
}

/// A text caret, in a window's client area.
pub const Caret = struct { at: Point, line_height: i32 };

/// Puts the IME's windows at `caret`. Call on `window`'s thread, as IMM only works there.
pub fn placeIme(window: Handle, caret: Caret) void {
    const context = sys.opt(Ime.ImmGetContext(window)) orelse return;
    defer _ = Ime.ImmReleaseContext(window, context);
    const at: F.POINT = .{ .x = caret.at.x, .y = caret.at.y };
    var composition: Ime.COMPOSITIONFORM = .{ .dwStyle = Ime.CFS_FORCE_POSITION, .ptCurrentPos = at };
    _ = Ime.ImmSetCompositionWindow(context, &composition);
    // Below the line, not over it
    var candidates: Ime.CANDIDATEFORM = .{ .dwStyle = Ime.CFS_EXCLUDE, .ptCurrentPos = at, .rcArea = .{ .left = at.x, .top = at.y, .right = at.x, .bottom = at.y + caret.line_height } };
    _ = Ime.ImmSetCandidateWindow(context, &candidates);
}

/// Gives `window` its own taskbar group, `id` like `Example.Tools`, or null for the process's. Windows wants it set back to null before it's destroyed.
pub fn setAppId(window: Handle, id: ?[]const u8) void {
    var wide: [128:0]u16 = undefined;
    const store = propertiesOf(window) orelse return;
    defer _ = store.Release();
    var value: Structured.PROPVARIANT = std.mem.zeroes(Structured.PROPVARIANT);
    if (id) |t| {
        if (t.len > wide.len) return;
        const n = std.unicode.utf8ToUtf16Le(&wide, t) catch return;
        wide[n] = 0;
        value.Anonymous.Anonymous.vt = Variant.VT_LPWSTR;
        value.Anonymous.Anonymous.Anonymous = .{ .pwszVal = &wide[0] };
    }
    var key = Properties.PKEY_AppUserModel_ID;
    if (os.com.ok(store.SetValue(&key, &value))) _ = store.Commit();
}

/// Its taskbar group, as `setAppId` set it, into `buf`. Null for the process's.
pub fn appId(window: Handle, buf: []u8) ?[]const u8 {
    const store = propertiesOf(window) orelse return null;
    defer _ = store.Release();
    var value: Structured.PROPVARIANT = std.mem.zeroes(Structured.PROPVARIANT);
    var key = Properties.PKEY_AppUserModel_ID;
    if (!os.com.ok(store.GetValue(&key, &value))) return null;
    defer _ = Structured.PropVariantClear(&value);
    if (value.Anonymous.Anonymous.vt != Variant.VT_LPWSTR) return null;
    const text: [*:0]const u16 = @ptrCast(value.Anonymous.Anonymous.Anonymous.pwszVal orelse return null);
    const wide = std.mem.span(text);
    if (wide.len * 3 > buf.len) return null;
    return buf[0 .. std.unicode.utf16LeToUtf8(buf, wide) catch return null];
}

fn propertiesOf(window: Handle) ?*Properties.IPropertyStore {
    var out: *anyopaque = undefined;
    if (!os.com.ok(Properties.SHGetPropertyStoreForWindow(window, @constCast(&Properties.IPropertyStore.IID), &out))) return null;
    return @ptrCast(@alignCast(out));
}

/// A dark title bar, as Windows 10 20H1 and later draw.
pub fn setDarkTitle(window: Handle, dark: bool) void {
    var on = sys.of(dark);
    _ = sys.Win32.Graphics.Dwm.DwmSetWindowAttribute(window, @intCast(@backingInt(sys.Win32.Graphics.Dwm.DWMWINDOWATTRIBUTE.DWMWA_USE_IMMERSIVE_DARK_MODE)), &on, @sizeOf(F.BOOL));
}

/// Removes Windows' own border, shadow and round corners, for windows with a drawn frame.
pub fn leaveFrame(window: Handle) void {
    const Dwm = sys.Win32.Graphics.Dwm;
    const none: u32 = 0xFFFFFFFE;
    // Windows ignores ones it doesn't know
    for ([_]Dwm.DWMWINDOWATTRIBUTE{ .DWMWA_NCRENDERING_POLICY, .DWMWA_WINDOW_CORNER_PREFERENCE, .DWMWA_BORDER_COLOR }, [_]u32{
        @intCast(@backingInt(Dwm.DWMNCRENDERINGPOLICY.DWMNCRP_DISABLED)),
        @intCast(@backingInt(Dwm.DWM_WINDOW_CORNER_PREFERENCE.DWMWCP_DONOTROUND)),
        none,
    }) |what, to| {
        var value = to;
        _ = Dwm.DwmSetWindowAttribute(window, @intCast(@backingInt(what)), &value, @sizeOf(u32));
    }
}

/// See-through where its drawing is clear, using DirectComposition. Can't be changed later.
pub fn isClear(window: Handle) bool {
    return @as(W.WINDOW_EX_STYLE, @bitCast(W.GetWindowLongW(window, .GWL_EXSTYLE))).WS_EX_NOREDIRECTIONBITMAP;
}

/// Sets the cursor to one of Windows' `IDC_`s, or null to hide it. Call on `WM_SETCURSOR`.
pub fn showCursor(id: ?u32) void {
    // By number, as an odd one can't be a pointer to text
    const load: *const fn (?*anyopaque, usize) callconv(.winapi) W.HCURSOR = @ptrCast(W.LoadCursorW);
    _ = W.SetCursor(if (id) |i| load(null, i) else sys.none(W.HCURSOR));
}

/// A window's icon: big for Alt+Tab, small for its title bar and the taskbar. Its owner destroys it.
pub const Icon = struct {
    big: ?W.HICON = null,
    small: ?W.HICON = null,

    /// Loads icon `name` from our own exe or DLL, at the system's sizes. Empty if missing.
    pub fn load(name: [*:0]const u16) Icon {
        const ours: F.HINSTANCE = @fromBackingInt(@bitCast(os.module.selfBase()));
        return .{
            .big = sys.opt(sys.as(W.HICON, W.LoadImageW(ours, name, .IMAGE_ICON, W.GetSystemMetrics(.SM_CXICON), W.GetSystemMetrics(.SM_CYICON), .{}))),
            .small = sys.opt(sys.as(W.HICON, W.LoadImageW(ours, name, .IMAGE_ICON, W.GetSystemMetrics(.SM_CXSMICON), W.GetSystemMetrics(.SM_CYSMICON), .{}))),
        };
    }

    pub fn deinit(i: *Icon) void {
        if (i.big) |b| _ = W.DestroyIcon(b);
        if (i.small) |s| _ = W.DestroyIcon(s);
        i.* = .{};
    }
};

/// `width` by `height` before the primary display's scale, as much of it as fits, in its middle.
pub fn centred(width: u32, height: u32) Rect {
    var buf: [16]Monitor = undefined;
    const all = monitors(&buf);
    const area: Rect = if (all.len != 0) all[0].work else .{ .width = 1920, .height = 1080 };
    const scale = if (all.len != 0) all[0].dpi_scale else 1;
    const w = @min(scaled(width, scale), area.width);
    const h = @min(scaled(height, scale), area.height);
    return .{ .x = area.x + @as(i32, @intCast((area.width - w) / 2)), .y = area.y + @as(i32, @intCast((area.height - h) / 2)), .width = w, .height = h };
}

fn scaled(n: u32, by: f32) u32 {
    return std.math.lossyCast(u32, @as(f32, @floatFromInt(n)) * by);
}

/// The display `at` is on, or the primary.
pub fn monitorAt(at: Point) Monitor {
    var buf: [16]Monitor = undefined;
    const all = monitors(&buf);
    for (all) |one| if (at.x >= one.area.x and at.y >= one.area.y and at.x < one.area.x + @as(i32, @intCast(one.area.width)) and at.y < one.area.y + @as(i32, @intCast(one.area.height))) return one;
    const usual: Rect = .{ .width = 1920, .height = 1080 };
    return if (all.len > 0) all[0] else .{ .area = usual, .work = usual, .dpi_scale = 1, .primary = true, .handle = sys.none(Gdi.HMONITOR) };
}

/// Every display, as many as fit, the primary first.
pub fn monitors(out: []Monitor) []Monitor {
    var list: MonitorList = .{ .out = out };
    _ = Gdi.EnumDisplayMonitors(sys.none(Gdi.HDC), null, MonitorList.add, lparam(@bitCast(@intFromPtr(&list))));
    return out[0..list.len];
}

const MonitorList = struct {
    out: []Monitor,
    len: usize = 0,

    fn add(monitor: Gdi.HMONITOR, _: Gdi.HDC, _: *F.RECT, data: F.LPARAM) callconv(.winapi) F.BOOL {
        const list: *MonitorList = @ptrFromInt(@as(usize, @bitCast(@backingInt(data))));
        if (list.len == list.out.len) return sys.of(false);
        var info: Gdi.MONITORINFO = .{ .cbSize = @sizeOf(Gdi.MONITORINFO) };
        if (!sys.ok(Gdi.GetMonitorInfoW(monitor, &info))) return sys.of(true);
        var dpi: u32 = 96;
        var unused: u32 = 96;
        if (@backingInt(sys.Win32.UI.HiDpi.GetDpiForMonitor(monitor, .MDT_EFFECTIVE_DPI, &dpi, &unused)) < 0) dpi = 96;
        const primary = info.dwFlags & 1 != 0;
        const entry: Monitor = .{ .area = rectOf(info.rcMonitor), .work = rectOf(info.rcWork), .dpi_scale = @as(f32, @floatFromInt(dpi)) / 96, .primary = primary, .handle = monitor };
        if (primary) {
            std.mem.copyBackwards(Monitor, list.out[1 .. list.len + 1], list.out[0..list.len]);
            list.out[0] = entry;
        } else list.out[list.len] = entry;
        list.len += 1;
        return sys.of(true);
    }
};

fn rectOf(r: F.RECT) Rect {
    return .{ .x = r.left, .y = r.top, .width = @intCast(@max(0, r.right - r.left)), .height = @intCast(@max(0, r.bottom - r.top)) };
}

test "borderless over its monitor or centred, and back" {
    const window = try createHidden();
    defer destroy(window);
    try std.testing.expect(setSize(window, .{ .width = 300, .height = 200 }));
    const style = W.GetWindowLongW(window, .GWL_STYLE);
    const was = makeBorderless(window, 64, 32, .{});
    pump();
    try std.testing.expectEqual(Size{ .width = 64, .height = 32 }, clientSize(window));
    try std.testing.expect(@as(W.WINDOW_STYLE, @bitCast(W.GetWindowLongW(window, .GWL_STYLE))).WS_POPUP);
    _ = makeBorderless(window, 0, 0, .{});
    pump();
    try std.testing.expect(clientSize(window).width > 64);
    restoreShape(window, was);
    pump();
    try std.testing.expectEqual(style, W.GetWindowLongW(window, .GWL_STYLE));
    try std.testing.expectEqual(300, was.rect.width);
    try std.testing.expect(dpiScale(window) >= 1);
}

test "brought to front above a topmost window, and back out from among them" {
    const over = try createHidden();
    defer destroy(over);
    const w = try createHidden();
    defer destroy(w);
    _ = W.SetWindowPos(over, W.HWND_TOPMOST, 0, 0, 0, 0, raise);
    try std.testing.expect(isTopmost(over));
    try std.testing.expect(!isAbove(w, over));
    bringToFront(w, over);
    pump();
    try std.testing.expect(isTopmost(w));
    try std.testing.expect(isAbove(w, over));
    leaveFront(w, null);
    pump();
    try std.testing.expect(!isTopmost(w));
    // Over one that isn't, it stays out
    bringToFront(w, null);
    pump();
    try std.testing.expect(!isTopmost(w));
}

test "left behind the taskbar, it isn't among the topmost" {
    const bar = sys.opt(W.FindWindowW(std.unicode.utf8ToUtf16LeStringLiteral("Shell_TrayWnd"), null)) orelse return error.SkipZigTest;
    const w = try createHidden();
    defer destroy(w);
    leaveFront(w, bar);
    pump();
    try std.testing.expect(!isTopmost(w));
}

test "brought over a window in order, among the topmost if it is, and back out" {
    const over = try createHidden();
    defer destroy(over);
    const first = try createHidden();
    defer destroy(first);
    const second = try createHidden();
    defer destroy(second);
    // Asked again, as it may have been raised since, they keep their order
    for ([_]bool{ false, true, true, false }) |topmost| {
        _ = W.SetWindowPos(over, if (topmost) W.HWND_TOPMOST else W.HWND_NOTOPMOST, 0, 0, 0, 0, raise);
        if (!topmost) for ([_]Handle{ first, second }) |w| leaveFront(w, over);
        pump();
        try std.testing.expectEqual(topmost, isTopmost(over));
        try std.testing.expect(!isAbove(first, over) and !isAbove(second, over));
        for (0..2) |_| {
            bringOver(&.{ first, second }, over);
            pump();
            try std.testing.expect(isAbove(first, over) and isAbove(second, first));
            try std.testing.expect(isTopmost(first) == topmost and isTopmost(second) == topmost);
        }
    }
    leaveFront(first, null);
    pump();
    try std.testing.expect(!isTopmost(first));
}

test "a window's taskbar group, set and taken off" {
    const w = try createHidden();
    defer destroy(w);
    var buf: [128]u8 = undefined;
    setAppId(w, "Example.Tools");
    try std.testing.expectEqualStrings("Example.Tools", appId(w, &buf) orelse return error.NoAppId);
    setAppId(w, null);
    try std.testing.expectEqual(null, appId(w, &buf));
}

test "a cursor by an odd number, and none" {
    showCursor(W.IDC_HAND);
    try std.testing.expect(!sys.isNull(W.GetCursor()));
    showCursor(null);
    try std.testing.expect(sys.isNull(W.GetCursor()));
}

test "monitors, the primary first" {
    var buf: [16]Monitor = undefined;
    const all = monitors(&buf);
    if (all.len == 0) return error.SkipZigTest;
    try std.testing.expect(all[0].primary);
    try std.testing.expectEqual(0, all[0].area.x);
    try std.testing.expectEqual(0, all[0].area.y);
    try std.testing.expect(all[0].dpi_scale >= 1);
}

test {
    _ = Subclass;
    _ = Thread;
    _ = Window;
    _ = Single;
    _ = Tray;
    _ = display;
}
