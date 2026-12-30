//! Native windows: subclassing others, making our own on their own threads, tray icons and single instances. Generic.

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
    return createHiddenAs(.{});
}

/// Topmost from the start.
pub fn createHiddenTopmost() error{CreateWindowFailed}!Handle {
    return createHiddenAs(.{ .WS_EX_TOPMOST = true });
}

/// Shown but clear, for tests that raise it.
pub fn createClear() error{CreateWindowFailed}!Handle {
    const w = try createHiddenAs(.{ .WS_EX_LAYERED = true, .WS_EX_TRANSPARENT = true, .WS_EX_TOOLWINDOW = true, .WS_EX_NOACTIVATE = true });
    _ = W.SetLayeredWindowAttributes(w, sys.none(F.COLORREF), 0, .{ .LWA_ALPHA = true });
    _ = W.ShowWindow(w, .SW_SHOWNOACTIVATE);
    return w;
}

fn createHiddenAs(style: W.WINDOW_EX_STYLE) error{CreateWindowFailed}!Handle {
    const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    const made = W.CreateWindowExW(style, class, null, W.WINDOW_STYLE.WS_OVERLAPPEDWINDOW, 0, 0, 64, 64, sys.none(Handle), sys.none(W.HMENU), sys.none(F.HINSTANCE), null);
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

/// As `Borderless.overhang`, for one that covers its monitor exactly without a frame. False for any other.
pub fn overhang(window: Handle) bool {
    var info: Gdi.MONITORINFO = .{ .cbSize = @sizeOf(Gdi.MONITORINFO) };
    if (!sys.ok(Gdi.GetMonitorInfoW(Gdi.MonitorFromWindow(window, .MONITOR_DEFAULTTONEAREST), &info))) return false;
    const area = rectOf(info.rcMonitor);
    if (!std.meta.eql(outerRect(window), area) or !std.meta.eql(screenRect(window), area)) return false;
    place(window, .{ .x = area.x, .y = area.y - 1, .width = area.width, .height = area.height + 1 });
    return true;
}

/// Where it is on the screen, with its frame.
pub fn outerRect(window: Handle) Rect {
    var rect: F.RECT = .{};
    return if (sys.ok(W.GetWindowRect(window, &rect))) rectOf(rect) else .{};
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
    if (topmost) toTop(window) else _ = W.SetWindowPos(window, W.HWND_TOP, 0, 0, 0, 0, raise);
}

/// `window` over every other, the topmost too, without activating it.
pub fn toTop(window: Handle) void {
    // After a key press elsewhere, Windows ignores `HWND_TOPMOST` unless it's in front of our others
    if (!isTopmost(window)) _ = W.SetWindowPos(window, W.HWND_TOP, 0, 0, 0, 0, raise);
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
        if (topmost and !isTopmost(w)) toTop(w);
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

/// Whether the player turned off Windows' own animations.
pub fn isMotionReduced() bool {
    var animates = sys.of(true);
    return sys.ok(W.SystemParametersInfoW(.SPI_GETCLIENTAREAANIMATION, 0, &animates, .{})) and !sys.ok(animates);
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

/// Whether a cursor's picture has nothing in it, as games that draw their own may set.
pub fn isBlankCursor(shown: W.HCURSOR) bool {
    const icon: W.HICON = @bitCast(shown);
    var info: W.ICONINFO = .{};
    if (!sys.ok(W.GetIconInfo(icon, &info))) return false;
    defer for ([_]Gdi.HBITMAP{ info.hbmMask, info.hbmColor }) |b| if (!sys.isNull(b)) {
        _ = Gdi.DeleteObject(@bitCast(b));
    };
    var mask: Gdi.BITMAP = .{};
    if (Gdi.GetObjectW(@bitCast(info.hbmMask), @sizeOf(Gdi.BITMAP), &mask) == 0) return false;
    // With no colours, the mask has two pictures, one above the other
    const height = if (sys.isNull(info.hbmColor)) @divTrunc(mask.bmHeight, 2) else mask.bmHeight;
    if (mask.bmWidth <= 0 or height <= 0) return false;

    const dc = Gdi.CreateCompatibleDC(sys.none(Gdi.HDC));
    if (sys.isNull(dc)) return false;
    defer _ = Gdi.DeleteDC(dc);
    const format: Gdi.BITMAPINFO = .{ .bmiHeader = .{ .biSize = @sizeOf(Gdi.BITMAPINFOHEADER), .biWidth = mask.bmWidth, .biHeight = height, .biPlanes = 1, .biBitCount = 32 } };
    var bits: ?*anyopaque = null;
    const picture = Gdi.CreateDIBSection(dc, @constCast(&format), .DIB_RGB_COLORS, @ptrCast(&bits), sys.none(F.HANDLE), 0);
    if (sys.isNull(picture)) return false;
    defer _ = Gdi.DeleteObject(@bitCast(picture));
    const old = Gdi.SelectObject(dc, @bitCast(picture));
    defer _ = Gdi.SelectObject(dc, old);

    const pixels = @as([*]u32, @ptrCast(@alignCast(bits orelse return false)))[0 .. @as(usize, @intCast(mask.bmWidth)) * @as(usize, @intCast(height))];
    // Blank if it changes neither black nor white
    for ([_]u32{ 0, 0xFFFFFF }) |under| {
        @memset(pixels, under);
        if (!sys.ok(W.DrawIconEx(dc, 0, 0, icon, 0, 0, 0, sys.none(Gdi.HBRUSH), W.DI_FLAGS.DI_NORMAL))) return false;
        _ = Gdi.GdiFlush();
        for (pixels) |p| if (p & 0xFFFFFF != under) return false;
    }
    return true;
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
    // It's at the origin
    const primary = monitorAt(.{ .x = 0, .y = 0 });
    const area = primary.work;
    const w = @min(scaled(width, primary.dpi_scale), area.width);
    const h = @min(scaled(height, primary.dpi_scale), area.height);
    return .{ .x = area.x + @as(i32, @intCast((area.width - w) / 2)), .y = area.y + @as(i32, @intCast((area.height - h) / 2)), .width = w, .height = h };
}

/// `r`, or in view on the nearest display if its top can't be reached or it's too big for them.
pub fn fitted(a: std.mem.Allocator, r: Rect) error{OutOfMemory}!Rect {
    const all = try monitors(a);
    defer a.free(all);
    return fittedIn(all, r);
}

/// How much of a window's top has to be seen for it to be moved by.
const least_top: Size = .{ .width = 100, .height = 16 };

fn fittedIn(all: []const Monitor, r: Rect) Rect {
    var on: ?*const Monitor = null;
    var nearest: u64 = 0;
    var seen: u64 = 0;
    var reached = false;
    for (all) |*m| {
        const top = overlap(.{ .x = r.x, .y = r.y, .width = r.width, .height = @min(r.height, 32) }, m.work);
        reached = reached or (top.width >= @min(least_top.width, r.width) and top.height >= @min(least_top.height, r.height));
        const in = overlap(r, m.area);
        seen += @as(u64, in.width) * in.height;
        const from = apart(r, m.area);
        if (on != null and (from > nearest or (from == nearest and @as(u64, in.width) * in.height <= size: {
            const best = overlap(r, on.?.area);
            break :size @as(u64, best.width) * best.height;
        }))) continue;
        on = m;
        nearest = from;
    }
    const work = (on orelse return r).work;
    const fits = r.width <= work.width and r.height <= work.height;
    if (reached and (fits or seen == @as(u64, r.width) * r.height)) return r;
    const width = @min(r.width, work.width);
    const height = @min(r.height, work.height);
    return .{
        .x = std.math.clamp(r.x, work.x, work.x + @as(i32, @intCast(work.width - width))),
        .y = std.math.clamp(r.y, work.y, work.y + @as(i32, @intCast(work.height - height))),
        .width = width,
        .height = height,
    };
}

fn overlap(a: Rect, b: Rect) Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .width = @intCast(@max(@min(endOf(a.x, a.width), endOf(b.x, b.width)) - x, 0)), .height = @intCast(@max(@min(endOf(a.y, a.height), endOf(b.y, b.height)) - y, 0)) };
}

/// How far, across and down.
fn apart(a: Rect, b: Rect) u64 {
    const x = @max(b.x - endOf(a.x, a.width), a.x - endOf(b.x, b.width), 0);
    const y = @max(b.y - endOf(a.y, a.height), a.y - endOf(b.y, b.height), 0);
    return @as(u64, @intCast(x)) + @as(u64, @intCast(y));
}

fn endOf(at: i32, size: u32) i32 {
    return at + @as(i32, @intCast(size));
}

fn scaled(n: u32, by: f32) u32 {
    return std.math.lossyCast(u32, @as(f32, @floatFromInt(n)) * by);
}

/// The display `at` is on, or the primary.
pub fn monitorAt(at: Point) Monitor {
    const usual: Rect = .{ .width = 1920, .height = 1080 };
    return monitorOf(Gdi.MonitorFromPoint(.{ .x = at.x, .y = at.y }, .MONITOR_DEFAULTTOPRIMARY)) orelse .{ .area = usual, .work = usual, .dpi_scale = 1, .primary = true, .handle = sys.none(Gdi.HMONITOR) };
}

/// Every display, the primary first, in `a`.
pub fn monitors(a: std.mem.Allocator) error{OutOfMemory}![]Monitor {
    var list: MonitorList = .{ .a = a };
    errdefer list.all.deinit(a);
    _ = Gdi.EnumDisplayMonitors(sys.none(Gdi.HDC), null, MonitorList.add, lparam(@bitCast(@intFromPtr(&list))));
    if (list.failed) return error.OutOfMemory;
    return list.all.toOwnedSlice(a);
}

/// Null once it's gone.
fn monitorOf(monitor: Gdi.HMONITOR) ?Monitor {
    var info: Gdi.MONITORINFO = .{ .cbSize = @sizeOf(Gdi.MONITORINFO) };
    if (!sys.ok(Gdi.GetMonitorInfoW(monitor, &info))) return null;
    var dpi: u32 = 96;
    var unused: u32 = 96;
    if (@backingInt(sys.Win32.UI.HiDpi.GetDpiForMonitor(monitor, .MDT_EFFECTIVE_DPI, &dpi, &unused)) < 0) dpi = 96;
    return .{ .area = rectOf(info.rcMonitor), .work = rectOf(info.rcWork), .dpi_scale = @as(f32, @floatFromInt(dpi)) / 96, .primary = info.dwFlags & 1 != 0, .handle = monitor };
}

const MonitorList = struct {
    a: std.mem.Allocator,
    all: std.ArrayList(Monitor) = .empty,
    failed: bool = false,

    fn add(monitor: Gdi.HMONITOR, _: Gdi.HDC, _: *F.RECT, data: F.LPARAM) callconv(.winapi) F.BOOL {
        const list: *MonitorList = @ptrFromInt(@as(usize, @bitCast(@backingInt(data))));
        const one = monitorOf(monitor) orelse return sys.of(true);
        list.all.insert(list.a, if (one.primary) 0 else list.all.items.len, one) catch {
            list.failed = true;
        };
        return sys.of(!list.failed);
    }
};

fn rectOf(r: F.RECT) Rect {
    return .{ .x = r.left, .y = r.top, .width = @intCast(@max(0, r.right - r.left)), .height = @intCast(@max(0, r.bottom - r.top)) };
}

const tests = struct {
    test "a saved place stays if it can be reached, over two displays too, and else is on the nearest" {
        const one: Rect = .{ .width = 1920, .height = 1080 };
        const two: Rect = .{ .x = 1920, .width = 1920, .height = 1080 };
        var all: [2]Monitor = undefined;
        for (&all, [_]Rect{ one, two }) |*m, area| m.* = .{ .area = area, .work = .{ .x = area.x, .width = area.width, .height = 1040 }, .dpi_scale = 1, .primary = area.x == 0, .handle = sys.none(Gdi.HMONITOR) };
        const expect = std.testing.expectEqual;
        for ([_]Rect{
            .{ .x = 100, .y = 100, .width = 800, .height = 600 },
            // Partly off
            .{ .x = -500, .y = 900, .width = 800, .height = 600 },
            .{ .x = 200, .y = 0, .width = 3000, .height = 1000 },
        }) |r| try expect(r, fittedIn(&all, r));
        // That display's gone
        try expect(Rect{ .x = 1120, .y = 100, .width = 800, .height = 600 }, fittedIn(all[0..1], .{ .x = 2500, .y = 100, .width = 800, .height = 600 }));
        try expect(Rect{ .x = 0, .y = 0, .width = 1920, .height = 1040 }, fittedIn(all[0..1], .{ .x = 200, .y = 0, .width = 3000, .height = 1200 }));
        // Its top's above them
        try expect(Rect{ .x = 2000, .y = 0, .width = 800, .height = 600 }, fittedIn(&all, .{ .x = 2000, .y = -300, .width = 800, .height = 600 }));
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

    fn setTopmost(window: Handle, on: bool) !void {
        if (on) toTop(window) else leaveFront(window, null);
        try std.testing.expectEqual(on, isTopmost(window));
    }

    test "brought to front above a topmost window, and back out from among them" {
        const over = try createClear();
        defer destroy(over);
        const w = try createClear();
        defer destroy(w);
        try setTopmost(over, true);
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

    test "topmost after a key press elsewhere, with another made since" {
        const Keys = sys.Win32.UI.Input.KeyboardAndMouse;
        const f24 = 0x87;
        Keys.keybd_event(f24, 0, .{}, 0);
        Keys.keybd_event(f24, 0, .{ .KEYEVENTF_KEYUP = true }, 0);
        // Till Windows has seen it
        os.thread.sleepMs(50);
        const w = try createClear();
        defer destroy(w);
        const since = try createClear();
        defer destroy(since);
        try setTopmost(w, true);
    }

    test "left behind the taskbar, it isn't among the topmost" {
        const bar = sys.opt(W.FindWindowW(std.unicode.utf8ToUtf16LeStringLiteral("Shell_TrayWnd"), null)) orelse return error.SkipZigTest;
        const w = try createClear();
        defer destroy(w);
        leaveFront(w, bar);
        pump();
        try std.testing.expect(!isTopmost(w));
    }

    test "brought over a window in order, among the topmost if it is, and back out" {
        const over = try createClear();
        defer destroy(over);
        const first = try createClear();
        defer destroy(first);
        const second = try createClear();
        defer destroy(second);
        // Asked again, as it may have been raised since, they keep their order
        for ([_]bool{ false, true, true, false }) |topmost| {
            try setTopmost(over, topmost);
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

    test "a cursor with nothing in it is blank, in one colour or many" {
        showCursor(W.IDC_ARROW);
        try std.testing.expect(!isBlankCursor(W.GetCursor()));
        showCursor(null);

        var clear: [32 * 4]u8 = @splat(0xFF);
        var none: [32 * 4]u8 = @splat(0);
        const mono = W.CreateCursor(sys.none(F.HINSTANCE), 0, 0, 32, 32, &clear, &none);
        defer _ = W.DestroyCursor(mono);
        try std.testing.expect(isBlankCursor(mono));
        // One pixel that inverts
        none[0] = 0x80;
        const dot = W.CreateCursor(sys.none(F.HINSTANCE), 0, 0, 32, 32, &clear, &none);
        defer _ = W.DestroyCursor(dot);
        try std.testing.expect(!isBlankCursor(dot));

        // As Baldur's Gate 3's is
        var colours: [21 * 21]u32 = @splat(0);
        var mask: [21 * 4]u8 = @splat(0xFF);
        for ([_]u32{ 0, 0xFFFFFFFF }) |first| {
            colours[0] = first;
            var info: W.ICONINFO = .{ .hbmMask = Gdi.CreateBitmap(21, 21, 1, 1, &mask), .hbmColor = Gdi.CreateBitmap(21, 21, 1, 32, &colours) };
            defer for ([_]Gdi.HBITMAP{ info.hbmMask, info.hbmColor }) |b| {
                _ = Gdi.DeleteObject(@bitCast(b));
            };
            const made = W.CreateIconIndirect(&info);
            defer _ = W.DestroyIcon(made);
            try std.testing.expectEqual(first == 0, isBlankCursor(@bitCast(made)));
        }
    }

    test "monitors, the primary first" {
        const all = try monitors(std.testing.allocator);
        defer std.testing.allocator.free(all);
        if (all.len == 0) return error.SkipZigTest;
        try std.testing.expect(all[0].primary);
        try std.testing.expectEqual(0, all[0].area.x);
        try std.testing.expectEqual(0, all[0].area.y);
        try std.testing.expect(all[0].dpi_scale >= 1);
        for (all) |one| try std.testing.expectEqual(one.area, monitorAt(.{ .x = one.area.x, .y = one.area.y }).area);
    }
};

test {
    _ = tests;
    _ = Subclass;
    _ = Thread;
    _ = Window;
    _ = Single;
    _ = Tray;
    _ = display;
}
