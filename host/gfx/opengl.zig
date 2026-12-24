//! OpenGL. Blocks display mode changes and makes the window borderless instead.

const std = @import("std");
const hook = @import("host_hook");
const window = @import("lib_window");
const os = @import("lib_os");
const math = @import("lib_math");
const StringPool = @import("lib_memory").StringPool;
const gfx = @import("root.zig");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const handed = @import("handed.zig");
const devices = @import("lib_devices").opengl;
const Tracker = @import("tracker.zig").Tracker;
const Seen = @import("seen/opengl.zig");

const log = std.log.scoped(.gfx);
const sys = os.sys;
const Gl = sys.Win32.Graphics.OpenGL;
const Gdi = sys.Win32.Graphics.Gdi;
const F = sys.Win32.Foundation;
const Result = Gdi.DISP_CHANGE;
const Flags = Gdi.CDS_TYPE;

/// Nested calls on a thread, so one wrapped by another is only reported once.
var swaps: os.thread.Count = .{};

var changes: os.thread.Count = .{};

const SwapBuffers = hook.Method(Path.onSwapBuffers);
const ChangeExW = hook.Method(Path.onChangeExW);
const ChangeExA = hook.Method(Path.onChangeExA);
const ChangeW = hook.Method(Path.onChangeW);
const ChangeA = hook.Method(Path.onChangeA);

const methods = .{ .SwapBuffers = SwapBuffers, .ChangeExW = ChangeExW, .ChangeExA = ChangeExA, .ChangeW = ChangeW, .ChangeA = ChangeA };

/// One at a time, as what `hook.Method` keeps is static.
pub const Path = struct {
    gpa: std.mem.Allocator,
    tracker: Tracker(Source),

    /// What the game makes and draws with, where the listener wants it.
    seen: ?Seen,

    /// A blocked fullscreen mode. The next swap makes the window borderless at this size.
    pending: os.atomic.Value(u64) = .init(@bitCast(Pending{})),

    /// A mode is being faked, until the game restores the desktop's.
    faking: os.atomic.Value(bool) = .init(false),

    const Pending = bitpack struct(u64) { width: u32 = 0, height: u31 = 0, set: bool = false };

    /// Hooks Windows' `opengl32.dll`, which `SwapBuffers` goes through. Nothing is reported until `enable`.
    pub fn create(gpa: std.mem.Allocator, listener: gfx.Listener) !*Path {
        return make(gpa, listener, false);
    }

    /// Like `create`, knowing from the previous runtime whether a fullscreen mode was blocked.
    pub fn createFrom(gpa: std.mem.Allocator, listener: gfx.Listener, from: Reader) !*Path {
        return make(gpa, listener, from.one(bool, "opengl.faking") orelse false);
    }

    pub fn handOver(p: *Path, out: *Writer) error{OutOfMemory}!void {
        try out.put(bool, "opengl.faking", &.{p.faking.load(.acquire)});
    }

    fn make(gpa: std.mem.Allocator, listener: gfx.Listener, faking: bool) !*Path {
        const dll = try os.module.systemBase("opengl32.dll");
        const swap = os.module.findExport(dll, "wglSwapBuffers") orelse return error.NoSwapBuffers;
        const p = try gpa.create(Path);
        p.* = .{ .gpa = gpa, .tracker = .{ .names = .init(gpa), .listener = listener, .source = .{} }, .seen = if (listener.resources) |r| .{ .seen = r } else null, .faking = .init(faking) };
        errdefer _ = p.destroy();
        if (p.seen) |*s| s.watch(dll);
        _ = try SwapBuffers.add(p, swap, gfx.hooking);
        // Without one, fullscreen through it changes the display mode, as it did before
        inline for (.{ ChangeExW, ChangeExA, ChangeW, ChangeA }, .{ "ChangeDisplaySettingsExW", "ChangeDisplaySettingsExA", "ChangeDisplaySettingsW", "ChangeDisplaySettingsA" }) |M, name| {
            _ = M.add(p, @intFromPtr(@field(Gdi, name)), gfx.hooking) catch |err| log.warn("can't hook " ++ name ++ ": {t}", .{err});
        }
        return p;
    }

    pub fn enable(p: *Path) void {
        p.tracker.enable();
    }

    /// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
    pub fn destroy(p: *Path) bool {
        const clear = if (p.seen) |*s| s.close() else true;
        if (!handed.remove(methods) or !clear) return false;
        p.tracker.deinit();
        p.gpa.destroy(p);
        return true;
    }

    fn onSwapBuffers(p: *Path, original: Gl.wglSwapBuffers_fn, dc: Gdi.HDC) F.BOOL {
        const outer = swaps.enter() == 1;
        defer _ = swaps.leave();
        // Ours, like a window's of the UI, is never the game's frame
        const w = sys.opt(Gdi.WindowFromDC(dc));
        if (!outer or (w != null and gfx.our_windows.contains(w.?))) return original(dc);
        // The swapping thread has its context current. Without one we can't draw
        const context = sys.opt(devices.wgl("wglGetCurrentContext").?()) orelse return original(dc);
        // After the game's own placing of its window, which follows the mode change
        const pending: Pending = @bitCast(p.pending.swap(@bitCast(Pending{}), .acq_rel));
        if (pending.set) if (w) |x| {
            _ = window.makeBorderless(x, pending.width, pending.height, .{ .overhang = true });
        };
        const key: Source.Key = @ptrFromInt(@as(usize, @bitCast(@backingInt(context))));
        p.tracker.source.dc = dc;
        if (p.tracker.current(key)) |f| f.device.payload.opengl.dc = @bitCast(@backingInt(dc));
        const reported = p.tracker.present(key);
        defer if (reported) p.tracker.shown();
        if (reported) if (p.seen) |*s| s.step(@intFromPtr(key));
        return original(dc);
    }

    // Display modes

    /// The fake result for a blocked mode change, or null to allow it.
    fn refused(p: *Path, mode: anytype, flags: Flags) ?Result {
        if (changes.get() != 1 or flags.CDS_TEST or !gfx.fullscreen.get().borderless) return null;
        const m = mode orelse {
            // Back to the desktop's, which it never left. Its window's its own to put back
            if (!p.faking.swap(false, .acq_rel)) return null;
            p.pending.store(@bitCast(Pending{}), .release);
            return .DISP_CHANGE_SUCCESSFUL;
        };
        if (!flags.CDS_FULLSCREEN) return null;
        // Older ones are shorter
        if (m.dmSize < @offsetOf(@TypeOf(m.*), "dmPelsHeight") + @sizeOf(u32)) return null;
        const size: Pending = .{
            .width = if (m.dmFields.DM_PELSWIDTH) m.dmPelsWidth else 0,
            .height = if (m.dmFields.DM_PELSHEIGHT) @truncate(m.dmPelsHeight) else 0,
            .set = true,
        };
        log.info("blocking its {d}x{d} display mode and making the window borderless", .{ size.width, size.height });
        p.faking.store(true, .release);
        // SDL minimizes windows it thinks are exclusive when they lose focus, unless this is set
        const name = std.unicode.utf8ToUtf16LeStringLiteral("SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS");
        _ = sys.Win32.System.Environment.SetEnvironmentVariableW(name, std.unicode.utf8ToUtf16LeStringLiteral("0"));
        p.pending.store(@bitCast(size), .release);
        return .DISP_CHANGE_SUCCESSFUL;
    }

    fn onChangeExW(p: *Path, original: Gdi.ChangeDisplaySettingsExW_fn, device: ?[*:0]const u16, mode: ?*Gdi.DEVMODEW, w: F.HWND, flags: Flags, param: ?*anyopaque) Result {
        _ = changes.enter();
        defer _ = changes.leave();
        return p.refused(mode, flags) orelse original(device, mode, w, flags, param);
    }

    fn onChangeExA(p: *Path, original: Gdi.ChangeDisplaySettingsExA_fn, device: ?[*:0]const u8, mode: ?*Gdi.DEVMODEA, w: F.HWND, flags: Flags, param: ?*anyopaque) Result {
        _ = changes.enter();
        defer _ = changes.leave();
        return p.refused(mode, flags) orelse original(device, mode, w, flags, param);
    }

    fn onChangeW(p: *Path, original: Gdi.ChangeDisplaySettingsW_fn, mode: ?*Gdi.DEVMODEW, flags: Flags) Result {
        _ = changes.enter();
        defer _ = changes.leave();
        return p.refused(mode, flags) orelse original(mode, flags);
    }

    fn onChangeA(p: *Path, original: Gdi.ChangeDisplaySettingsA_fn, mode: ?*Gdi.DEVMODEA, flags: Flags) Result {
        _ = changes.enter();
        defer _ = changes.leave();
        return p.refused(mode, flags) orelse original(mode, flags);
    }

    const Source = struct {
        /// An `HGLRC`.
        pub const Key = *opaque {};

        pub const noun = "context";

        /// The one being swapped.
        dc: Gdi.HDC = sys.none(Gdi.HDC),

        pub fn windowOf(source: Source, _: Key) ?window.Handle {
            return sys.opt(Gdi.WindowFromDC(source.dc));
        }

        pub fn attach(source: Source, context: Key) !gfx.Frame {
            const w = source.windowOf(context) orelse return error.NoWindow;
            return .{ .device = .of(.{ .opengl = .{ .context = @intFromPtr(context), .dc = @bitCast(@backingInt(source.dc)) } }), .window = @bitCast(@backingInt(w)) };
        }

        /// Call while its context is current, like during a swap.
        pub fn describe(_: Source, _: Key, f: *gfx.Frame, names: *StringPool) !void {
            if (devices.wgl("glGetString").?(Gl.GL_RENDERER)) |text| f.gpu = .from(try names.intern(std.mem.span(@as([*:0]const u8, @ptrCast(text)))));
            const dc: Gdi.HDC = @fromBackingInt(@bitCast(f.device.payload.opengl.dc));
            const index = Gl.GetPixelFormat(dc);
            var format: Gl.PIXELFORMATDESCRIPTOR = .{};
            if (Gl.DescribePixelFormat(dc, index, @sizeOf(Gl.PIXELFORMATDESCRIPTOR), &format) == 0) return error.NoPixelFormat;
            f.buffers = @intFromBool(format.dwFlags.PFD_DOUBLEBUFFER);
            f.presents = .from(if (format.dwFlags.PFD_SWAP_EXCHANGE) "EXCHANGE" else if (format.dwFlags.PFD_SWAP_COPY) "COPY" else "");
            f.samples = @intCast(@max(attribute(dc, index, samples_arb) orelse 0, 1));
            const is_float = attribute(dc, index, pixel_type_arb) == type_float_arb;
            var buf: [64]u8 = undefined;
            f.format = .from(try names.intern(std.fmt.bufPrint(&buf, "R{d}G{d}B{d}A{d}{s}", .{ format.cRedBits, format.cGreenBits, format.cBlueBits, format.cAlphaBits, if (is_float) "_FLOAT" else "" }) catch unreachable));
        }

        const samples_arb = 0x2042;
        const pixel_type_arb = 0x2013;
        const type_float_arb = 0x21A0;

        /// What Windows' own description leaves out, if the driver says.
        fn attribute(dc: Gdi.HDC, index: i32, which: i32) ?i32 {
            const get: *const fn (Gdi.HDC, i32, i32, u32, *const i32, *i32) callconv(.winapi) F.BOOL = @ptrCast(extension("wglGetPixelFormatAttribivARB") orelse return null);
            var value: i32 = 0;
            return if (sys.ok(get(dc, index, 0, 1, &which, &value))) value else null;
        }

        /// The current context's.
        fn extension(name: [*:0]const u8) ?*const anyopaque {
            return @ptrCast(devices.wgl("wglGetProcAddress").?(name));
        }

        /// Its back buffer is its window's size.
        pub fn measure(_: Source, _: Key, f: *gfx.Frame) void {
            // Negative also waits, except for late frames
            if (extension("wglGetSwapIntervalEXT")) |get| f.interval = .from(@abs(@as(*const fn () callconv(.winapi) i32, @ptrCast(get))()));
            const size = window.clientSize(gfx.windowOf(f));
            f.size = size;
        }

        /// Its handles aren't counted.
        pub fn release(_: *const gfx.Frame) void {}
    };
};

const testing = std.testing;

const Harness = struct {
    recorder: gfx.Recorder,
    path: *Path,

    fn init(h: *Harness) !void {
        h.recorder = .{};
        h.path = try .create(testing.allocator, .of(gfx.Recorder, &h.recorder));
        h.path.enable();
    }

    fn deinit(h: *Harness) void {
        if (!h.path.destroy() or !hook.deinit()) @panic("a call never left a hook");
    }
};

fn expectFrame(f: gfx.Frame, c: devices.Context) !void {
    const d = f.device.get().?.opengl;
    try testing.expectEqual(c.window, gfx.windowOf(&f));
    try testing.expectEqual(@as(usize, @bitCast(@backingInt(c.context))), d.context);
    try testing.expectEqual(@as(usize, @bitCast(@backingInt(c.dc))), d.dc);
}

test "each swap is reported once, with a context current, till it's destroyed" {
    const c: devices.Context = try .create();
    defer c.destroy();
    var h: Harness = undefined;
    try h.init();
    {
        defer h.deinit();
        devices.clearCurrent();
        _ = c.swap();
        try testing.expectEqual(0, h.recorder.frames);
        try testing.expect(c.makeCurrent());
        try testing.expect(c.swap());
        try testing.expect(sys.ok(devices.wgl("wglSwapBuffers").?(c.dc)));
        try testing.expectEqual(1, h.recorder.attaches);
        try testing.expectEqual(2, h.recorder.frames);
        try testing.expect(h.recorder.in_order and h.recorder.shown == 2);
        try expectFrame(h.recorder.last.?, c);
        const size = window.clientSize(c.window);
        try testing.expectEqual(size.width, h.recorder.last.?.size.width);
        try testing.expectEqualStrings("R8G8B8A8", h.recorder.last.?.format.slice());
        try testing.expect(h.recorder.last.?.gpu.len > 0);
        try testing.expectEqual(1, h.recorder.last.?.buffers);
    }
    _ = c.swap();
    try testing.expectEqual(2, h.recorder.frames);
}

test "a context taking over a window is reported, and one on another window isn't" {
    const first: devices.Context = try .create();
    defer first.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    _ = first.swap();
    const next: devices.Context = try .createOn(first.window);
    defer next.destroy();
    _ = next.swap();
    try testing.expectEqual(1, h.recorder.detaches);
    try expectFrame(h.recorder.last.?, next);
    const elsewhere: devices.Context = try .create();
    defer elsewhere.destroy();
    _ = elsewhere.swap();
    try testing.expectEqual(2, h.recorder.frames);
}

test "swaps on our own windows aren't the game's, even with its context current" {
    const c: devices.Context = try .create();
    defer c.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    _ = c.swap();
    const ours = try window.createHidden();
    defer window.destroy(ours);
    try gfx.our_windows.add(testing.allocator, ours);
    defer gfx.our_windows.remove(testing.allocator, ours);
    const dc = Gdi.GetDC(ours);
    defer _ = Gdi.ReleaseDC(ours, dc);
    try devices.setFormat(dc);
    _ = Gl.SwapBuffers(dc);
    try testing.expectEqual(1, h.recorder.frames);
    try expectFrame(h.recorder.last.?, c);
}

test "a fullscreen display mode doesn't happen, and the window's borderless at its size" {
    const c: devices.Context = try .create();
    defer c.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    // One no display has, which Windows would refuse
    var mode: Gdi.DEVMODEW = .{ .dmSize = @sizeOf(Gdi.DEVMODEW), .dmFields = .{ .DM_PELSWIDTH = true, .DM_PELSHEIGHT = true }, .dmPelsWidth = 323, .dmPelsHeight = 77 };
    const go: Flags = .{ .CDS_FULLSCREEN = true };
    const none = sys.none(F.HWND);
    try testing.expectEqual(.DISP_CHANGE_SUCCESSFUL, Gdi.ChangeDisplaySettingsExW(null, &mode, none, go, null));
    _ = c.swap();
    try testing.expectEqual(math.Size{ .width = 323, .height = 77 }, try settled(c.window, 323));
    // Put back, which never changed
    try testing.expectEqual(.DISP_CHANGE_SUCCESSFUL, Gdi.ChangeDisplaySettingsA(null, .{}));
    try testing.expect(!h.path.faking.load(.acquire));

    // No size, so over the monitor, hanging a pixel off its top
    var info: Gdi.MONITORINFO = .{ .cbSize = @sizeOf(Gdi.MONITORINFO) };
    try testing.expect(sys.ok(Gdi.GetMonitorInfoW(Gdi.MonitorFromWindow(c.window, .MONITOR_DEFAULTTONEAREST), &info)));
    const monitor = info.rcMonitor;
    mode.dmFields = .{};
    try testing.expectEqual(.DISP_CHANGE_SUCCESSFUL, Gdi.ChangeDisplaySettingsW(&mode, go));
    _ = c.swap();
    const size = try settled(c.window, @intCast(monitor.right - monitor.left));
    try testing.expectEqual(@as(u32, @intCast(monitor.bottom - monitor.top)) + 1, size.height);
    try testing.expectEqual(monitor.top - 1, window.screenRect(c.window).y);
    _ = Gdi.ChangeDisplaySettingsW(null, .{});

    // Not if it should stay fullscreen, so Windows refuses it
    mode.dmFields = .{ .DM_PELSWIDTH = true, .DM_PELSHEIGHT = true };
    gfx.fullscreen.set(.{ .borderless = false });
    defer gfx.fullscreen.set(.{});
    try testing.expect(Gdi.ChangeDisplaySettingsExW(null, &mode, none, go, null) != .DISP_CHANGE_SUCCESSFUL);
}

/// Its size once it's `width` wide, as it isn't waited for.
fn settled(w: window.Handle, width: u32) !math.Size {
    for (0..100) |_| {
        const size = window.clientSize(w);
        if (size.width == width) return size;
        os.thread.sleepMs(10);
    }
    return error.NeverResized;
}

test "a display mode that never happened still hasn't for the next runtime" {
    const c: devices.Context = try .create();
    defer c.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var mode: Gdi.DEVMODEW = .{ .dmSize = @sizeOf(Gdi.DEVMODEW), .dmFields = .{ .DM_PELSWIDTH = true, .DM_PELSHEIGHT = true }, .dmPelsWidth = 323, .dmPelsHeight = 77 };
    try testing.expectEqual(.DISP_CHANGE_SUCCESSFUL, Gdi.ChangeDisplaySettingsW(&mode, .{ .CDS_FULLSCREEN = true }));
    _ = c.swap();
    h.path = try handed.reloaded(h.path, .of(gfx.Recorder, &h.recorder));
    h.path.enable();
    try testing.expect(h.path.faking.load(.acquire));
    _ = c.swap();
    try testing.expectEqual(2, h.recorder.attaches);
}
