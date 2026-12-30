//! The D3D9 path.

const std = @import("std");
const hook = @import("host_hook");
const window = @import("lib_window");
const os = @import("lib_os");
const StringPool = @import("lib_memory").StringPool;
const root = @import("../root.zig");
const presents = @import("../presents/root.zig");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const handed = @import("../presents/handed.zig");
const borderless = @import("../presents/borderless.zig");
const Device = @import("lib_devices").d3d9.Device;
const Tracker = @import("../presents/tracker.zig").Tracker;

const log = std.log.scoped(.presents);
const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D9;
const F = sys.Win32.Foundation;
const HRESULT = F.HRESULT;
const RECT = F.RECT;
const RGNDATA = sys.Win32.Graphics.Gdi.RGNDATA;
const IDevice = D.IDirect3DDevice9;
const Params = D.D3DPRESENT_PARAMETERS;

/// The type of interface `I`'s method.
fn Of(comptime I: type, comptime name: []const u8) type {
    return @FieldType(I.VTable, name);
}

/// The one it presents to.
fn windowOf(device: *IDevice) ?window.Handle {
    if (swapChainOf(device)) |s| {
        defer _ = s.Release();
        if (paramsOf(s)) |p| if (sys.opt(p.hDeviceWindow)) |w| return w;
    }
    var made: D.D3DDEVICE_CREATION_PARAMETERS = .{};
    return if (com.ok(device.GetCreationParameters(&made))) sys.opt(made.hFocusWindow) else null;
}

/// Its own swap chain, with a reference.
fn swapChainOf(device: *IDevice) ?*D.IDirect3DSwapChain9 {
    var out: *D.IDirect3DSwapChain9 = undefined;
    return if (com.ok(device.GetSwapChain(0, &out))) out else null;
}

fn isEx(device: *IDevice) bool {
    const ex = com.query(D.IDirect3DDevice9Ex, device) orelse return false;
    com.release(ex);
    return true;
}

fn paramsOf(swap_chain: *D.IDirect3DSwapChain9) ?Params {
    var out: Params = .{};
    return if (com.ok(swap_chain.GetPresentParameters(&out))) out else null;
}

fn isFullscreen(swap_chain: *D.IDirect3DSwapChain9) bool {
    return !sys.ok((paramsOf(swap_chain) orelse return false).Windowed);
}

/// Nested calls on a thread, so one wrapped by another is only reported once.
var presenting: os.thread.Count = .{};

var resets: os.thread.Count = .{};

/// While a thread makes ours, so it isn't taken for the game's.
var probing: os.thread.Count = .{};

const Create9 = hook.Method(Path.onCreate9);
const Create9Ex = hook.Method(Path.onCreate9Ex);
const CreateDevice = hook.Method(Path.onCreateDevice);
const CreateDeviceEx = hook.Method(Path.onCreateDeviceEx);
const Present = hook.Method(Path.onPresent);
const PresentEx = hook.Method(Path.onPresentEx);
const Reset = hook.Method(Path.onReset);
const ResetEx = hook.Method(Path.onResetEx);

const methods = .{
    .Create9 = Create9,
    .Create9Ex = Create9Ex,
    .CreateDevice = CreateDevice,
    .CreateDeviceEx = CreateDeviceEx,
    .Present = Present,
    .PresentEx = PresentEx,
    .Reset = Reset,
    .ResetEx = ResetEx,
};

/// One at a time, as what `hook.Method` keeps is static.
pub const Path = struct {
    gpa: std.mem.Allocator,
    tracker: Tracker(Source),

    /// Held while hooks are added.
    lock: os.sync.Mutex = .{},

    /// Under `lock`, once they're being taken out, as calls still in them could add more.
    closed: bool = false,

    /// Hooks methods found on our own devices, for a game that may already have one. Nothing is reported until `enable`.
    pub fn create(gpa: std.mem.Allocator, listener: presents.Listener) !*Path {
        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        try p.probe();
        return p;
    }

    /// As `create`, where the runtime before us hooked.
    pub fn createFrom(gpa: std.mem.Allocator, listener: presents.Listener, from: Reader) !*Path {
        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        {
            p.lock.lock();
            defer p.lock.unlock();
            handed.take(from, "d3d9.hooks", methods, p);
        }
        if (!p.watching()) try p.probe();
        return p;
    }

    /// Leaves the next runtime where we hooked.
    pub fn handOver(p: *Path, out: *Writer) error{OutOfMemory}!void {
        p.lock.lock();
        defer p.lock.unlock();
        try handed.leave(out, "d3d9.hooks", methods);
    }

    /// Hooks device creation, then each device. Makes none of our own, as overlays could mistake it for the game's.
    pub fn createEarly(gpa: std.mem.Allocator, listener: presents.Listener) !*Path {
        const dll = os.module.findBase("d3d9.dll") orelse return error.NotInUse;
        const create9 = os.module.findExport(dll, "Direct3DCreate9") orelse return error.NoDirect3DCreate9;
        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        p.lock.lock();
        defer p.lock.unlock();
        _ = try Create9.add(p, create9, root.hooking);
        // Some wrappers don't have it
        if (os.module.findExport(dll, "Direct3DCreate9Ex")) |at| _ = try Create9Ex.add(p, at, root.hooking);
        return p;
    }

    fn init(gpa: std.mem.Allocator, listener: presents.Listener) !*Path {
        const p = try gpa.create(Path);
        p.* = .{ .gpa = gpa, .tracker = .{ .names = .init(gpa), .listener = listener, .source = .{} } };
        return p;
    }

    /// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
    pub fn destroy(p: *Path) bool {
        p.lock.lock();
        p.closed = true;
        p.lock.unlock();
        if (!handed.remove(methods)) return false;
        p.tracker.deinit();
        p.gpa.destroy(p);
        return true;
    }

    pub fn enable(p: *Path) void {
        p.tracker.enable();
    }

    /// Whether presents are hooked, from the game's device or `probe`.
    pub fn watching(p: *Path) bool {
        p.lock.lock();
        defer p.lock.unlock();
        return Present.count() + PresentEx.count() != 0;
    }

    /// Like `create`, for a device made before `createEarly`. Uses the game's `d3d9.dll`, and Windows' if that's different.
    pub fn probe(p: *Path) !void {
        _ = probing.enter();
        defer _ = probing.leave();
        // Nor for what's recorded
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const loaded = os.module.findBase("d3d9.dll");
        for ([_]?usize{ loaded, os.module.systemLoaded("d3d9.dll") }, 0..) |dll, i| {
            if (dll == null or (i == 1 and dll == loaded)) continue;
            // Each kind can have its own
            for ([_]bool{ false, true }) |ex| {
                const ours: Device = Device.create(.{ .ex = ex, .dll = dll }) catch continue;
                defer ours.destroy();
                p.watch(ours.device);
            }
        }
        if (!p.watching()) return error.CreateDeviceFailed;
    }

    /// Hooks `device`'s methods, where they aren't yet.
    fn watch(p: *Path, device: *IDevice) void {
        p.lock.lock();
        defer p.lock.unlock();
        p.add(Reset, device.vtbl.Reset, "Reset");
        p.add(Present, device.vtbl.Present, "Present");
        const ex = com.query(D.IDirect3DDevice9Ex, device) orelse return;
        defer _ = ex.Release();
        p.add(ResetEx, ex.vtbl.ResetEx, "ResetEx");
        p.add(PresentEx, ex.vtbl.PresentEx, "PresentEx");
    }

    fn watchDirect3D(p: *Path, d3d: *D.IDirect3D9) void {
        p.lock.lock();
        defer p.lock.unlock();
        p.addCreates(d3d);
    }

    fn addCreates(p: *Path, d3d: *D.IDirect3D9) void {
        p.add(CreateDevice, d3d.vtbl.CreateDevice, "CreateDevice");
        const ex = com.query(D.IDirect3D9Ex, d3d) orelse return;
        defer _ = ex.Release();
        p.add(CreateDeviceEx, ex.vtbl.CreateDeviceEx, "CreateDeviceEx");
    }

    /// Hooks only on the game's device: resets, which compatibility shims can replace, and what makes devices.
    fn watchGames(p: *Path, device: *IDevice) void {
        p.lock.lock();
        defer p.lock.unlock();
        p.add(Reset, device.vtbl.Reset, "Reset");
        if (com.query(D.IDirect3DDevice9Ex, device)) |x| {
            defer _ = x.Release();
            p.add(ResetEx, x.vtbl.ResetEx, "ResetEx");
        }
        var d3d: *D.IDirect3D9 = undefined;
        if (!com.ok(device.GetDirect3D(&d3d))) return;
        defer _ = d3d.Release();
        p.addCreates(d3d);
    }

    fn add(p: *Path, comptime M: type, method: M.Fn, comptime name: []const u8) void {
        if (p.closed) return;
        const address = @intFromPtr(method);
        const added = M.add(p, address, root.hooking) catch |err| return log.warn("can't hook " ++ name ++ " at 0x{x}: {t}", .{ address, err });
        if (added) log.debug("hooked " ++ name ++ " at 0x{x}", .{address});
    }

    // Device creation

    fn onCreate9(p: *Path, original: D.Direct3DCreate9_fn, version: u32) ?*D.IDirect3D9 {
        const d3d = original(version) orelse return null;
        if (probing.get() == 0) p.watchDirect3D(d3d);
        return d3d;
    }

    fn onCreate9Ex(p: *Path, original: D.Direct3DCreate9Ex_fn, version: u32, out: **D.IDirect3D9Ex) HRESULT {
        const hr = original(version, out);
        if (com.ok(hr) and probing.get() == 0) p.watchDirect3D(@ptrCast(out.*));
        return hr;
    }

    fn onCreateDevice(p: *Path, original: Of(D.IDirect3D9, "CreateDevice"), d3d: *D.IDirect3D9, adapter: u32, kind: D.D3DDEVTYPE, focus: F.HWND, behavior: u32, params: *Params, out: **IDevice) HRESULT {
        const ours = probing.get() != 0;
        if (!ours) _ = borderless.rewrite(.d3d9, params, sys.opt(focus));
        const hr = original(d3d, adapter, kind, focus, behavior, params, out);
        if (!ours) p.created("CreateDevice", hr, kind, focus, params, out);
        return hr;
    }

    fn onCreateDeviceEx(p: *Path, original: Of(D.IDirect3D9Ex, "CreateDeviceEx"), d3d: *D.IDirect3D9Ex, adapter: u32, kind: D.D3DDEVTYPE, focus: F.HWND, behavior: u32, params: *Params, mode: ?*D.D3DDISPLAYMODEEX, out: **D.IDirect3DDevice9Ex) HRESULT {
        const ours = probing.get() != 0;
        // Windowed takes no display mode
        const windowed = !ours and borderless.rewrite(.d3d9, params, sys.opt(focus));
        const hr = original(d3d, adapter, kind, focus, behavior, params, if (windowed) null else mode, out);
        if (!ours) p.created("CreateDeviceEx", hr, kind, focus, params, @ptrCast(out));
        return hr;
    }

    /// `out` is only set if it worked.
    fn created(p: *Path, comptime name: []const u8, hr: HRESULT, kind: D.D3DDEVTYPE, focus: F.HWND, params: *const Params, out: **IDevice) void {
        if (!com.ok(hr)) return log.info("the game's " ++ name ++ " failed, 0x{x}", .{com.code(hr)});
        log.info("the game made a d3d9 device, {d}x{d}, {s}, type {d}, for window 0x{x}", .{
            params.BackBufferWidth, params.BackBufferHeight, if (sys.ok(params.Windowed)) "windowed" else "fullscreen", @backingInt(kind), @backingInt(sys.opt(params.hDeviceWindow) orelse focus),
        });
        p.watch(out.*);
    }

    // Presents

    fn onPresent(p: *Path, original: Of(IDevice, "Present"), device: *IDevice, from: ?*RECT, to: ?*RECT, other: F.HWND, dirty: ?*RGNDATA) HRESULT {
        const reported = p.beginPresent(device);
        defer p.endPresent(reported);
        return original(device, from, to, other, dirty);
    }

    fn onPresentEx(p: *Path, original: Of(D.IDirect3DDevice9Ex, "PresentEx"), device: *D.IDirect3DDevice9Ex, from: ?*RECT, to: ?*RECT, other: F.HWND, dirty: ?*RGNDATA, flags: u32) HRESULT {
        const reported = p.beginPresent(@ptrCast(device));
        defer p.endPresent(reported);
        return original(device, from, to, other, dirty, flags);
    }

    /// Whether to report this frame. Only the outermost call on a thread does.
    fn beginPresent(p: *Path, device: *IDevice) bool {
        if (presenting.enter() != 1) return false;
        const known = p.tracker.current(device) != null;
        const reported = p.tracker.present(device);
        if (!known and p.tracker.current(device) != null) p.watchGames(device);
        return reported;
    }

    fn endPresent(p: *Path, reported: bool) void {
        if (reported) p.tracker.shown();
        _ = presenting.leave();
    }

    fn onReset(p: *Path, original: Of(IDevice, "Reset"), device: *IDevice, params: *Params) HRESULT {
        _ = p.beginReset(device, params);
        defer p.endReset(device);
        return original(device, params);
    }

    fn onResetEx(p: *Path, original: Of(D.IDirect3DDevice9Ex, "ResetEx"), device: *D.IDirect3DDevice9Ex, params: *Params, mode: ?*D.D3DDISPLAYMODEEX) HRESULT {
        // Windowed takes no display mode
        const windowed = p.beginReset(@ptrCast(device), params);
        defer p.endReset(@ptrCast(device));
        return original(device, params, if (windowed) null else mode);
    }

    /// Whether `params` were changed to windowed.
    fn beginReset(p: *Path, device: *IDevice, params: *Params) bool {
        if (resets.enter() != 1) return false;
        p.tracker.resize(device);
        return borderless.rewrite(.d3d9, params, windowOf(device));
    }

    /// It can have another swap chain since, or be on another window.
    fn endReset(p: *Path, device: *IDevice) void {
        if (resets.leave() != 0) return;
        const f = p.tracker.current(device) orelse return;
        if (windowOf(device)) |w| f.window = @bitCast(@backingInt(w));
        const swap_chain = swapChainOf(device) orelse return;
        const at = &f.device.payload.d3d9.swapChain;
        com.release(@ptrFromInt(at.*));
        at.* = @intFromPtr(swap_chain);
        f.fullscreen = isFullscreen(swap_chain);
    }

    const Source = struct {
        pub const Key = *IDevice;
        pub const noun = "device";

        pub fn windowOf(_: Source, device: Key) ?window.Handle {
            return ofDevice(device);
        }
        const ofDevice = @import("presents.zig").windowOf;

        pub fn attach(_: Source, device: Key) !presents.Frame {
            const w = ofDevice(device) orelse return error.NoWindow;
            const swap_chain = swapChainOf(device) orelse return error.NoSwapChain;
            _ = device.AddRef();
            return .{ .device = .of(.{ .d3d9 = .{ .device = @intFromPtr(device), .swapChain = @intFromPtr(swap_chain), .isEx = isEx(device) } }), .window = @bitCast(@backingInt(w)), .fullscreen = isFullscreen(swap_chain) };
        }

        pub fn describe(_: Source, device: Key, f: *presents.Frame, names: *StringPool) !void {
            var d3d: *D.IDirect3D9 = undefined;
            if (!com.ok(device.GetDirect3D(&d3d))) return error.NoDirect3D;
            defer _ = d3d.Release();
            var made: D.D3DDEVICE_CREATION_PARAMETERS = .{};
            if (!com.ok(device.GetCreationParameters(&made))) return error.NoAdapter;
            var id: D.D3DADAPTER_IDENTIFIER9 = undefined;
            if (!com.ok(d3d.GetAdapterIdentifier(made.AdapterOrdinal, 0, &id))) return error.NoAdapter;
            const text: *const [id.Description.len]u8 = @ptrCast(&id.Description);
            f.gpu = .from(try names.intern(std.mem.sliceTo(text, 0)));
        }

        pub fn measure(_: Source, _: Key, f: *presents.Frame) void {
            const params = paramsOf(@ptrFromInt(f.device.payload.d3d9.swapChain)) orelse return;
            f.size = .{ .width = params.BackBufferWidth, .height = params.BackBufferHeight };
            f.format = presents.nameOf(params.BackBufferFormat, "D3DFMT_");
            f.buffers = params.BackBufferCount;
            f.presents = presents.nameOf(params.SwapEffect, "D3DSWAPEFFECT_");
            f.interval = .from(presents.intervalOf(params.PresentationInterval));
            f.samples = @max(@as(u32, @intCast(@backingInt(params.MultiSampleType))), 1);
        }

        pub fn release(f: *const presents.Frame) void {
            com.release(@ptrFromInt(f.device.payload.d3d9.swapChain));
            com.release(@ptrFromInt(f.device.payload.d3d9.device));
        }
    };
};

const tests = struct {
    const testing = std.testing;

    fn gone(p: *Path) void {
        if (!p.destroy() or !hook.deinit()) @panic("a call never left a hook");
    }

    test "presents and resets, till it's destroyed" {
        for ([_]bool{ false, true }) |ex| {
            const d: Device = try .create(.{ .ex = ex });
            defer d.destroy();
            var recorder: presents.Recorder = .{};
            const p: *Path = try .create(testing.allocator, .of(presents.Recorder, &recorder));
            {
                defer gone(p);
                p.enable();
                try testing.expect(d.present());
                const again = if (ex) com.ok(@as(*D.IDirect3DDevice9Ex, @ptrCast(d.device)).PresentEx(null, null, sys.none(F.HWND), null, 0)) else d.present();
                try testing.expect(again);
                try testing.expectEqual(1, recorder.attaches);
                try testing.expectEqual(2, recorder.frames);
                try testing.expect(recorder.in_order and recorder.shown == 2);
                const f = recorder.last.?;
                try testing.expectEqual(d.window, presents.windowOf(&f));
                try testing.expectEqual(@intFromPtr(d.device), f.device.get().?.d3d9.device);
                try testing.expectEqual(ex, f.device.get().?.d3d9.isEx);
                try testing.expectEqual(64, f.size.width);

                // Fails if anything in its default pool is still held
                try testing.expect(d.reset(128, 96));
                try testing.expectEqual(1, recorder.resizes);
                try testing.expect(d.present());
                try testing.expectEqual(96, recorder.last.?.size.height);
            }
            try testing.expect(d.present());
            try testing.expectEqual(3, recorder.frames);
        }
    }

    test "devices are hooked as they're made, without any of ours" {
        _ = try os.module.systemBase("d3d9.dll");
        for ([_]bool{ false, true }) |ex| {
            var recorder: presents.Recorder = .{};
            const p: *Path = try .createEarly(testing.allocator, .of(presents.Recorder, &recorder));
            defer gone(p);
            p.enable();
            try testing.expect(!p.watching());
            const d: Device = try .create(.{ .ex = ex });
            defer d.destroy();
            try testing.expect(p.watching());
            try testing.expect(d.present());
            try testing.expectEqual(1, recorder.attaches);
            try testing.expectEqual(@intFromPtr(d.device), recorder.last.?.device.get().?.d3d9.device);
            try testing.expect(d.reset(128, 96));
            try testing.expectEqual(1, recorder.resizes);
        }
    }

    test "the next runtime hooks where this did, without a device of ours" {
        _ = try os.module.systemBase("d3d9.dll");
        var recorder: presents.Recorder = .{};
        const listener: presents.Listener = .of(presents.Recorder, &recorder);
        var p: *Path = try .createEarly(testing.allocator, listener);
        defer gone(p);
        p.enable();
        const d: Device = try .create(.{});
        defer d.destroy();
        try testing.expect(d.present());
        p = try handed.reloaded(p, listener);
        p.enable();
        // Our own device wouldn't have had this hooked
        try testing.expectEqual(1, CreateDevice.count());
        try testing.expect(d.present());
        try testing.expectEqual(2, recorder.attaches);
        try testing.expect(d.reset(128, 96));
        try testing.expectEqual(1, recorder.resizes);
    }

    /// A device with its own Reset, which only records its arguments.
    const Shimmed = struct {
        d: Device,
        real: @FieldType(IDevice, "vtbl"),
        table: D.IDirect3DDevice9Ex.VTable,

        var count: u32 = 0;
        var given: Params = undefined;

        /// Till `undo`, where it stays.
        fn do(s: *Shimmed, d: Device) void {
            count = 0;
            s.* = .{ .d = d, .real = d.device.vtbl, .table = @as(*const D.IDirect3DDevice9Ex.VTable, @ptrCast(d.device.vtbl)).* };
            @as(*IDevice.VTable, @ptrCast(&s.table)).Reset = &reset;
            d.device.vtbl = @ptrCast(&s.table);
        }

        fn undo(s: *Shimmed) void {
            s.d.device.vtbl = s.real;
        }

        noinline fn reset(device: *IDevice, params: *Params) callconv(.winapi) HRESULT {
            std.mem.doNotOptimizeAway(device);
            given = params.*;
            count += 1;
            return sys.none(HRESULT);
        }
    };

    test "a device's own Reset, like a compatibility shim's, is hooked once it presents" {
        const d: Device = try .create(.{});
        defer d.destroy();
        var recorder: presents.Recorder = .{};
        const p: *Path = try .create(testing.allocator, .of(presents.Recorder, &recorder));
        defer gone(p);
        p.enable();

        var shimmed: Shimmed = undefined;
        shimmed.do(d);
        defer shimmed.undo();

        try testing.expect(d.present());
        try testing.expect(d.reset(128, 96));
        try testing.expectEqual(1, Shimmed.count);
        try testing.expectEqual(1, recorder.resizes);
    }

    test "a device taking over a window is the one that's reported, and another window's isn't" {
        const first: Device = try .create(.{});
        defer first.destroy();
        var recorder: presents.Recorder = .{};
        const p: *Path = try .create(testing.allocator, .of(presents.Recorder, &recorder));
        defer gone(p);
        p.enable();
        try testing.expect(first.present());
        const next: Device = try .createOn(first.window, .{});
        defer next.destroy();
        try testing.expect(next.present());
        try testing.expectEqual(1, recorder.detaches);
        try testing.expectEqual(2, recorder.attaches);
        try testing.expectEqual(@intFromPtr(next.device), recorder.last.?.device.get().?.d3d9.device);

        const elsewhere: Device = try .create(.{});
        defer elsewhere.destroy();
        try testing.expect(elsewhere.present());
        try testing.expectEqual(2, recorder.frames);
    }

    test "fullscreen parameters are made a borderless window's" {
        const devices = @import("lib_devices").d3d9;
        const d: Device = try .create(.{});
        defer d.destroy();
        var recorder: presents.Recorder = .{};
        const p: *Path = try .create(testing.allocator, .of(presents.Recorder, &recorder));
        defer gone(p);
        p.enable();
        // Whether a real one works depends on the driver
        var shimmed: Shimmed = undefined;
        shimmed.do(d);
        defer shimmed.undo();
        try testing.expect(d.present());
        var params = devices.paramsFor(d.window, 640, 480);
        params.Windowed = sys.of(false);
        params.FullScreen_RefreshRateInHz = 60;
        params.BackBufferFormat = .D3DFMT_R5G6B5;
        try testing.expect(com.ok(d.device.Reset(&params)));
        try testing.expectEqual(1, Shimmed.count);
        try testing.expect(sys.ok(Shimmed.given.Windowed));
        try testing.expectEqual(0, Shimmed.given.FullScreen_RefreshRateInHz);
        try testing.expectEqual(.D3DFMT_UNKNOWN, Shimmed.given.BackBufferFormat);
        const Ui = sys.Win32.UI.WindowsAndMessaging;
        try testing.expect(@as(Ui.WINDOW_STYLE, @bitCast(Ui.GetWindowLongW(d.window, .GWL_STYLE))).WS_POPUP);
    }
};

test {
    _ = tests;
}
