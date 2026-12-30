//! OpenGL. Blocks display mode changes and makes the window borderless instead.

const std = @import("std");
const hook = @import("host_hook");
const window = @import("lib_window");
const os = @import("lib_os");
const math = @import("lib_math");
const StringPool = @import("lib_memory").StringPool;
const root = @import("../root.zig");
const presents = @import("../presents/root.zig");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const handed = @import("../presents/handed.zig");
const devices = @import("lib_devices").opengl;
const Tracker = @import("../presents/tracker.zig").Tracker;

const log = std.log.scoped(.presents);
const sys = os.sys;
const Gl = sys.Win32.Graphics.OpenGL;
const Gdi = sys.Win32.Graphics.Gdi;
const F = sys.Win32.Foundation;
const Result = Gdi.DISP_CHANGE;
const Flags = Gdi.CDS_TYPE;

/// Nested calls on a thread, so one wrapped by another is only reported once.
var swaps: os.thread.Count = .{};

var changes: os.thread.Count = .{};

const sdl_minimizes = std.unicode.utf8ToUtf16LeStringLiteral("SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS");

const SwapBuffers = hook.Method(Path.onSwapBuffers);
const CreateContext = hook.Method(Path.onCreateContext);
const ChangeExW = hook.Method(Path.onChangeExW);
const ChangeExA = hook.Method(Path.onChangeExA);
const ChangeW = hook.Method(Path.onChangeW);
const ChangeA = hook.Method(Path.onChangeA);

const methods = .{ .SwapBuffers = SwapBuffers, .CreateContext = CreateContext, .ChangeExW = ChangeExW, .ChangeExA = ChangeExA, .ChangeW = ChangeW, .ChangeA = ChangeA };

/// One at a time, as what `hook.Method` keeps is static.
pub const Path = struct {
    gpa: std.mem.Allocator,
    tracker: Tracker(Source),

    /// A blocked fullscreen mode. The next swap makes the window borderless at this size.
    pending: os.atomic.Value(u64) = .init(@bitCast(Pending{})),

    /// A mode is being faked, until the game restores the desktop's.
    faking: os.atomic.Value(bool) = .init(false),

    /// The game's window when it last swapped, to see when that's moved.
    was: struct { window: ?window.Handle = null, rect: math.Rect = .{} } = .{},

    /// SDL has been told not to minimize the game.
    is_told: os.atomic.Value(bool) = .init(false),

    const Pending = bitpack struct(u64) { width: u32 = 0, height: u31 = 0, set: bool = false };

    /// Hooks Windows' `opengl32.dll`, which `SwapBuffers` goes through. Nothing is reported until `enable`.
    pub fn create(gpa: std.mem.Allocator, listener: presents.Listener) !*Path {
        return make(gpa, listener, false);
    }

    /// Like `create`, knowing from the previous runtime whether a fullscreen mode was blocked.
    pub fn createFrom(gpa: std.mem.Allocator, listener: presents.Listener, from: Reader) !*Path {
        return make(gpa, listener, from.one(bool, "opengl.faking") orelse false);
    }

    pub fn handOver(p: *Path, out: *Writer) error{OutOfMemory}!void {
        try out.put(bool, "opengl.faking", &.{p.faking.load(.acquire)});
    }

    fn make(gpa: std.mem.Allocator, listener: presents.Listener, faking: bool) !*Path {
        const dll = try os.module.systemBase("opengl32.dll");
        const swap = os.module.findExport(dll, "wglSwapBuffers") orelse return error.NoSwapBuffers;
        const p = try gpa.create(Path);
        p.* = .{ .gpa = gpa, .tracker = .{ .names = .init(gpa), .listener = listener, .source = .{} }, .faking = .init(faking) };
        errdefer _ = p.destroy();
        p.tellSdl();
        _ = try SwapBuffers.add(p, swap, root.hooking);
        if (os.module.findExport(dll, "wglCreateContext")) |at| _ = CreateContext.add(p, at, root.hooking) catch |err| log.warn("can't hook wglCreateContext: {t}", .{err});
        // Without one, fullscreen through it changes the display mode, as it did before
        inline for (.{ ChangeExW, ChangeExA, ChangeW, ChangeA }, .{ "ChangeDisplaySettingsExW", "ChangeDisplaySettingsExA", "ChangeDisplaySettingsW", "ChangeDisplaySettingsA" }) |M, name| {
            _ = M.add(p, @intFromPtr(@field(Gdi, name)), root.hooking) catch |err| log.warn("can't hook " ++ name ++ ": {t}", .{err});
        }
        return p;
    }

    pub fn enable(p: *Path) void {
        p.tracker.enable();
    }

    /// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
    pub fn destroy(p: *Path) bool {
        if (!handed.remove(methods)) return false;
        p.tracker.deinit();
        p.gpa.destroy(p);
        return true;
    }

    /// Any it makes another way needs one of these first.
    fn onCreateContext(p: *Path, original: Gl.wglCreateContext_fn, dc: Gdi.HDC) Gl.HGLRC {
        if (!root.isOurs()) {
            p.tellSdl();
            keepWindowed(sys.opt(Gdi.WindowFromDC(dc)));
        }
        return original(dc);
    }

    fn onSwapBuffers(p: *Path, original: Gl.wglSwapBuffers_fn, dc: Gdi.HDC) F.BOOL {
        const outer = swaps.enter() == 1;
        defer _ = swaps.leave();
        // Ours, like a window's of the UI, is never the game's frame
        const w = sys.opt(Gdi.WindowFromDC(dc));
        if (!outer or (w != null and presents.our_windows.contains(w.?))) return original(dc);
        // The swapping thread has its context current. Without one we can't draw
        const context = sys.opt(devices.wgl("wglGetCurrentContext").?()) orelse return original(dc);
        // After the game's own placing of its window, which follows the mode change
        const pending: Pending = @bitCast(p.pending.swap(@bitCast(Pending{}), .acq_rel));
        if (pending.set) if (w) |x| {
            _ = window.makeBorderless(x, pending.width, pending.height, .{ .overhang = true });
        };
        if (w) |x| {
            const rect = window.outerRect(x);
            if (p.was.window != x or !std.meta.eql(p.was.rect, rect)) {
                p.was = .{ .window = x, .rect = rect };
                keepWindowed(x);
            }
        }
        const key: Source.Key = @ptrFromInt(@as(usize, @bitCast(@backingInt(context))));
        p.tracker.source.dc = dc;
        if (p.tracker.current(key)) |f| f.device.payload.opengl.dc = @bitCast(@backingInt(dc));
        const reported = p.tracker.present(key);
        defer if (reported) p.tracker.shown();
        return original(dc);
    }

    /// NVIDIA's driver makes a window that covers its monitor exactly fullscreen, unasked.
    fn keepWindowed(w: ?window.Handle) void {
        const x = w orelse return;
        if (!presents.fullscreen.get().borderless or presents.our_windows.contains(x)) return;
        if (window.overhang(x)) log.info("its window covers the screen, so it's made a pixel taller to keep the driver from making it fullscreen", .{});
    }

    /// SDL minimizes a fullscreen window that loses the focus, even at the desktop's own mode.
    fn tellSdl(p: *Path) void {
        const on = presents.fullscreen.get().borderless;
        if (p.is_told.swap(on, .acq_rel) == on) return;
        _ = sys.Win32.System.Environment.SetEnvironmentVariableW(sdl_minimizes, if (on) std.unicode.utf8ToUtf16LeStringLiteral("0") else null);
    }

    // Display modes

    /// The fake result for a blocked mode change, or null to allow it.
    fn refused(p: *Path, mode: anytype, flags: Flags) ?Result {
        if (changes.get() != 1 or flags.CDS_TEST or !presents.fullscreen.get().borderless) return null;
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
        p.tellSdl();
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

        pub fn attach(source: Source, context: Key) !presents.Frame {
            const w = source.windowOf(context) orelse return error.NoWindow;
            return .{ .device = .of(.{ .opengl = .{ .context = @intFromPtr(context), .dc = @bitCast(@backingInt(source.dc)) } }), .window = @bitCast(@backingInt(w)) };
        }

        /// Call while its context is current, like during a swap.
        pub fn describe(_: Source, _: Key, f: *presents.Frame, names: *StringPool) !void {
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
        pub fn measure(_: Source, _: Key, f: *presents.Frame) void {
            // Negative also waits, except for late frames
            if (extension("wglGetSwapIntervalEXT")) |get| f.interval = .from(@abs(@as(*const fn () callconv(.winapi) i32, @ptrCast(get))()));
            const size = window.clientSize(presents.windowOf(f));
            f.size = size;
        }

        /// Its handles aren't counted.
        pub fn release(_: *const presents.Frame) void {}
    };
};

const tests = struct {
    const testing = std.testing;

    const Harness = struct {
        recorder: presents.Recorder,
        path: *Path,

        fn init(h: *Harness) !void {
            h.recorder = .{};
            h.path = try .create(testing.allocator, .of(presents.Recorder, &h.recorder));
            h.path.enable();
        }

        fn deinit(h: *Harness) void {
            if (!h.path.destroy() or !hook.deinit()) @panic("a call never left a hook");
        }
    };

    fn expectFrame(f: presents.Frame, c: devices.Context) !void {
        const d = f.device.get().?.opengl;
        try testing.expectEqual(c.window, presents.windowOf(&f));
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
        try presents.our_windows.add(testing.allocator, ours);
        defer presents.our_windows.remove(testing.allocator, ours);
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

        // A remote session's display takes any size
        if (os.sys.Win32.UI.WindowsAndMessaging.GetSystemMetrics(.SM_REMOTESESSION) != 0) return;
        // Not if it should stay fullscreen, so Windows refuses it
        mode.dmFields = .{ .DM_PELSWIDTH = true, .DM_PELSHEIGHT = true };
        presents.fullscreen.set(.{ .borderless = false });
        defer presents.fullscreen.set(.{});
        try testing.expect(Gdi.ChangeDisplaySettingsExW(null, &mode, none, go, null) != .DISP_CHANGE_SUCCESSFUL);
    }

    test "a window that covers its screen hangs a pixel off it, from the start or once it does" {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        const w = try window.createHidden();
        defer window.destroy(w);
        const screen = cover(w);
        const over: math.Rect = .{ .x = screen.x, .y = screen.y - 1, .width = screen.width, .height = screen.height + 1 };
        const c: devices.Context = try .createOn(w);
        defer c.destroy();
        try testing.expectEqual(over, window.outerRect(w));
        _ = c.swap();
        try testing.expectEqual(over, window.outerRect(w));
        // The game puts it back
        _ = cover(w);
        _ = c.swap();
        try testing.expectEqual(over, window.outerRect(w));

        // Smaller ones, and any if it's to stay fullscreen, are left be
        _ = window.setSize(w, .{ .width = 300, .height = 200 });
        const small = window.outerRect(w);
        _ = c.swap();
        try testing.expectEqual(small, window.outerRect(w));
        presents.fullscreen.set(.{ .borderless = false });
        defer presents.fullscreen.set(.{});
        _ = cover(w);
        _ = c.swap();
        try testing.expectEqual(screen, window.outerRect(w));
    }

    test "SDL is told not to minimize the game from the start, unless it's to stay fullscreen" {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        try testing.expect(isSdlTold());
        presents.fullscreen.set(.{ .borderless = false });
        defer presents.fullscreen.set(.{});
        const c: devices.Context = try .create();
        c.destroy();
        try testing.expect(!isSdlTold());
    }

    fn isSdlTold() bool {
        var value: [2:0]u16 = undefined;
        return sys.Win32.System.Environment.GetEnvironmentVariableW(sdl_minimizes, &value[0], value.len) == 1 and value[0] == '0';
    }

    /// Makes `w` cover its monitor exactly, as games do.
    fn cover(w: window.Handle) math.Rect {
        _ = window.makeBorderless(w, 0, 0, .{});
        return window.outerRect(w);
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
        h.path = try handed.reloaded(h.path, .of(presents.Recorder, &h.recorder));
        h.path.enable();
        try testing.expect(h.path.faking.load(.acquire));
        _ = c.swap();
        try testing.expectEqual(2, h.recorder.attaches);
    }
};

test {
    _ = tests;
}
