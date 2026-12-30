//! The D3D8 path. x86 alone, as Windows' d3d8.dll is.

const std = @import("std");
const builtin = @import("builtin");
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
const devices = @import("lib_devices").d3d8;
const Tracker = @import("../presents/tracker.zig").Tracker;

const log = std.log.scoped(.presents);
const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D8;
const F = sys.Win32.Foundation;
const HRESULT = F.HRESULT;
const RECT = F.RECT;
const RGNDATA = sys.Win32.Graphics.Gdi.RGNDATA;
const IDevice = D.IDirect3DDevice8;
const Params = D.D3DPRESENT_PARAMETERS;

pub const Path = if (builtin.cpu.arch == .x86) X86 else struct {
    pub fn create(_: std.mem.Allocator, _: presents.Listener) anyerror!*Path {
        return error.NotInUse;
    }

    pub fn createFrom(_: std.mem.Allocator, _: presents.Listener, _: Reader) anyerror!*Path {
        return error.NotInUse;
    }

    pub fn handOver(_: *Path, _: *Writer) error{OutOfMemory}!void {}

    pub fn enable(_: *Path) void {}

    pub fn destroy(_: *Path) bool {
        return true;
    }
};

/// The type of interface `I`'s method.
fn Of(comptime I: type, comptime name: []const u8) type {
    return @FieldType(I.VTable, name);
}

/// Each device's window and mode, from its parameters, as D3D8 can't be asked. Any thread.
const windows = struct {
    const Slot = struct { device: ?*IDevice = null, window: window.Handle = sys.none(window.Handle), how: How = .{} };

    /// `buffers` is 0 if it isn't known.
    const How = struct {
        buffers: u32 = 0,
        effect: D.D3DSWAPEFFECT = .D3DSWAPEFFECT_DISCARD,
        interval: u32 = 0,

        fn of(params: *const Params) How {
            // In a window only one kind of copy waits
            const interval = if (!sys.ok(params.Windowed)) presents.intervalOf(params.FullScreen_PresentationInterval) else @intFromBool(params.SwapEffect == .D3DSWAPEFFECT_COPY_VSYNC);
            return .{ .buffers = @max(params.BackBufferCount, 1), .effect = params.SwapEffect, .interval = interval };
        }
    };

    var slots: [8]Slot = @splat(.{});
    var next: usize = 0;
    var lock: os.sync.RwLock = .{};

    /// With no window, it's on the one it was.
    fn set(device: *IDevice, w: window.Handle, how: How) void {
        lock.lock();
        defer lock.unlock();
        const slot = for (&slots) |*s| {
            if (s.device == device) break s;
        } else blk: {
            defer next = (next + 1) % slots.len;
            break :blk &slots[next];
        };
        const was = if (slot.device == device) slot.window else sys.none(window.Handle);
        slot.* = .{ .device = device, .window = if (sys.isNull(w)) was else w, .how = how };
    }

    fn handOver(out: *Writer) error{OutOfMemory}!void {
        lock.lockShared();
        defer lock.unlockShared();
        try out.put(Slot, "d3d8.windows", &slots);
    }

    fn take(from: Reader) void {
        for (from.get(Slot, "d3d8.windows") orelse return) |s| if (s.device) |d| set(d, s.window, s.how);
    }

    fn get(device: *IDevice) ?window.Handle {
        lock.lockShared();
        defer lock.unlockShared();
        for (slots) |s| if (s.device == device) return sys.opt(s.window);
        return null;
    }

    fn howOf(device: *IDevice) How {
        lock.lockShared();
        defer lock.unlockShared();
        for (slots) |s| if (s.device == device) return s.how;
        return .{};
    }
};

/// The window it presents to, or was made for if that was before us.
fn windowOf(device: *IDevice) ?window.Handle {
    if (windows.get(device)) |w| return w;
    var made: D.D3DDEVICE_CREATION_PARAMETERS = .{};
    return if (com.ok(device.GetCreationParameters(&made))) sys.opt(made.hFocusWindow) else null;
}

/// Whether it's exclusive fullscreen. D3D8 won't say, but makes no windowed swap chain beside one.
fn isFullscreen(device: *IDevice, w: window.Handle) bool {
    var mode: D.D3DDISPLAYMODE = .{};
    if (!com.ok(device.GetDisplayMode(&mode))) return false;
    var params = devices.paramsFor(w, 1, 1, @fromBackingInt(@bitCast(@backingInt(mode.Format))));
    var chain: *D.IDirect3DSwapChain8 = undefined;
    if (!com.ok(device.CreateAdditionalSwapChain(&params, &chain))) return true;
    _ = chain.Release();
    return false;
}

/// Nested calls on a thread, so one wrapped by another is only reported once.
var presenting: os.thread.Count = .{};

var resets: os.thread.Count = .{};

/// While a thread makes ours, so it isn't taken for the game's.
var probing: os.thread.Count = .{};

const Create8 = hook.Method(X86.onCreate8);
const CreateDevice = hook.Method(X86.onCreateDevice);
const Present = hook.Method(X86.onPresent);
const Reset = hook.Method(X86.onReset);

const methods = .{ .Create8 = Create8, .CreateDevice = CreateDevice, .Present = Present, .Reset = Reset };

/// One at a time, as what `hook.Method` keeps is static.
const X86 = struct {
    gpa: std.mem.Allocator,
    tracker: Tracker(Source),

    /// Held while hooks are added.
    lock: os.sync.Mutex = .{},

    /// Under `lock`, once they're being taken out, as calls still in them could add more.
    closed: bool = false,

    /// Hooks methods found on our own device, for a game that may already have one. Nothing is reported until `enable`.
    pub fn create(gpa: std.mem.Allocator, listener: presents.Listener) !*X86 {
        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        try p.probe();
        return p;
    }

    /// As `create`, where the runtime before us hooked, knowing which windows it saw devices given.
    pub fn createFrom(gpa: std.mem.Allocator, listener: presents.Listener, from: Reader) !*X86 {
        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        windows.take(from);
        {
            p.lock.lock();
            defer p.lock.unlock();
            handed.take(from, "d3d8.hooks", methods, p);
        }
        if (!p.watching()) try p.probe();
        return p;
    }

    /// Leaves the next runtime where we hooked, and which windows devices present to.
    pub fn handOver(p: *X86, out: *Writer) error{OutOfMemory}!void {
        {
            p.lock.lock();
            defer p.lock.unlock();
            try handed.leave(out, "d3d8.hooks", methods);
        }
        try windows.handOver(out);
    }

    /// Hooks device creation, then each device. Makes none of our own, as overlays could mistake it for the game's.
    pub fn createEarly(gpa: std.mem.Allocator, listener: presents.Listener) !*X86 {
        const dll = os.module.findBase("d3d8.dll") orelse return error.NotInUse;
        const create8 = os.module.findExport(dll, "Direct3DCreate8") orelse return error.NoDirect3DCreate8;
        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        p.lock.lock();
        defer p.lock.unlock();
        _ = try Create8.add(p, create8, root.hooking);
        return p;
    }

    fn init(gpa: std.mem.Allocator, listener: presents.Listener) !*X86 {
        const p = try gpa.create(X86);
        p.* = .{ .gpa = gpa, .tracker = .{ .names = .init(gpa), .listener = listener, .source = .{} } };
        return p;
    }

    /// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
    pub fn destroy(p: *X86) bool {
        p.lock.lock();
        p.closed = true;
        p.lock.unlock();
        if (!handed.remove(methods)) return false;
        p.tracker.deinit();
        p.gpa.destroy(p);
        return true;
    }

    pub fn enable(p: *X86) void {
        p.tracker.enable();
    }

    /// Whether presents are hooked, from the game's device or `probe`.
    pub fn watching(p: *X86) bool {
        p.lock.lock();
        defer p.lock.unlock();
        return Present.count() != 0;
    }

    /// Like `create`, for a device made before `createEarly`. Uses the game's `d3d8.dll`, and Windows' if that's different.
    pub fn probe(p: *X86) !void {
        _ = probing.enter();
        defer _ = probing.leave();
        // Nor for what's recorded
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const loaded = os.module.findBase("d3d8.dll");
        for ([_]?usize{ loaded, os.module.systemLoaded("d3d8.dll") }, 0..) |dll, i| {
            if (dll == null or (i == 1 and dll == loaded)) continue;
            const ours: devices.Device = devices.Device.create(dll) catch continue;
            defer ours.destroy();
            p.watch(ours.device);
        }
        if (!p.watching()) return error.CreateDeviceFailed;
    }

    /// Hooks `device`'s methods, where they aren't yet.
    fn watch(p: *X86, device: *IDevice) void {
        p.lock.lock();
        defer p.lock.unlock();
        p.add(Reset, device.vtbl.Reset, "Reset");
        p.add(Present, device.vtbl.Present, "Present");
    }

    /// Hooks only on the game's device: reset, which compatibility shims can replace, and what makes devices.
    fn watchGames(p: *X86, device: *IDevice) void {
        p.lock.lock();
        defer p.lock.unlock();
        p.add(Reset, device.vtbl.Reset, "Reset");
        var d3d: *D.IDirect3D8 = undefined;
        if (!com.ok(device.GetDirect3D(&d3d))) return;
        defer _ = d3d.Release();
        p.add(CreateDevice, d3d.vtbl.CreateDevice, "CreateDevice");
    }

    fn add(p: *X86, comptime M: type, method: M.Fn, comptime name: []const u8) void {
        if (p.closed) return;
        const address = @intFromPtr(method);
        const added = M.add(p, address, root.hooking) catch |err| return log.warn("can't hook " ++ name ++ " at 0x{x}: {t}", .{ address, err });
        if (added) log.debug("hooked " ++ name ++ " at 0x{x}", .{address});
    }

    fn onCreate8(p: *X86, original: D.Direct3DCreate8_fn, version: u32) ?*D.IDirect3D8 {
        const d3d = original(version) orelse return null;
        if (probing.get() != 0) return d3d;
        p.lock.lock();
        defer p.lock.unlock();
        p.add(CreateDevice, d3d.vtbl.CreateDevice, "CreateDevice");
        return d3d;
    }

    fn onCreateDevice(p: *X86, original: Of(D.IDirect3D8, "CreateDevice"), d3d: *D.IDirect3D8, adapter: u32, kind: D.D3DDEVTYPE, focus: F.HWND, behavior: u32, given: ?*Params, out: **IDevice) HRESULT {
        const params = given orelse return original(d3d, adapter, kind, focus, behavior, given, out);
        const ours = probing.get() != 0;
        if (!ours) _ = borderless.rewrite(.d3d8, params, sys.opt(focus));
        const hr = original(d3d, adapter, kind, focus, behavior, params, out);
        if (ours) return hr;
        if (!com.ok(hr)) {
            log.info("the game's CreateDevice failed, 0x{x}", .{com.code(hr)});
            return hr;
        }
        const w = sys.opt(params.hDeviceWindow) orelse focus;
        windows.set(out.*, w, .of(params));
        log.info("the game made a d3d8 device, {d}x{d}, {s}, type {d}, for window 0x{x}", .{
            params.BackBufferWidth, params.BackBufferHeight, if (sys.ok(params.Windowed)) "windowed" else "fullscreen", @backingInt(kind), @backingInt(w),
        });
        p.watch(out.*);
        return hr;
    }

    fn onPresent(p: *X86, original: Of(IDevice, "Present"), device: *IDevice, from: ?*RECT, to: ?*RECT, other: F.HWND, dirty: ?*RGNDATA) HRESULT {
        const outer = presenting.enter() == 1;
        defer _ = presenting.leave();
        var reported = false;
        if (outer) {
            const known = p.tracker.current(device) != null;
            reported = p.tracker.present(device);
            if (!known and p.tracker.current(device) != null) p.watchGames(device);
        }
        defer if (reported) p.tracker.shown();
        return original(device, from, to, other, dirty);
    }

    fn onReset(p: *X86, original: Of(IDevice, "Reset"), device: *IDevice, given: ?*Params) HRESULT {
        const outer = resets.enter() == 1;
        defer _ = resets.leave();
        const params = given orelse return original(device, given);
        if (!outer) return original(device, params);
        p.tracker.resize(device);
        _ = borderless.rewrite(.d3d8, params, windowOf(device));
        const hr = original(device, params);
        if (!com.ok(hr)) return hr;
        // It can be on another window since
        windows.set(device, params.hDeviceWindow, .of(params));
        if (p.tracker.current(device)) |f| {
            if (windowOf(device)) |w| f.window = @bitCast(@backingInt(w));
            f.fullscreen = !sys.ok(params.Windowed);
        }
        return hr;
    }

    const Source = struct {
        pub const Key = *IDevice;
        pub const noun = "device";

        pub fn windowOf(_: Source, device: Key) ?window.Handle {
            return ofDevice(device);
        }
        const ofDevice = @import("presents8.zig").windowOf;

        /// Its swap chain is its own, with nothing to hold.
        pub fn attach(_: Source, device: Key) !presents.Frame {
            const w = ofDevice(device) orelse return error.NoWindow;
            _ = device.AddRef();
            return .{ .device = .of(.{ .d3d8 = .{ .device = @intFromPtr(device) } }), .window = @bitCast(@backingInt(w)), .fullscreen = isFullscreen(device, w) };
        }

        pub fn describe(_: Source, device: Key, f: *presents.Frame, names: *StringPool) !void {
            var d3d: *D.IDirect3D8 = undefined;
            if (!com.ok(device.GetDirect3D(&d3d))) return error.NoDirect3D;
            defer _ = d3d.Release();
            var made: D.D3DDEVICE_CREATION_PARAMETERS = .{};
            if (!com.ok(device.GetCreationParameters(&made))) return error.NoAdapter;
            // Checking its driver's signature can take a second or two
            const no_whql = 2;
            var id: D.D3DADAPTER_IDENTIFIER8 = undefined;
            if (!com.ok(d3d.GetAdapterIdentifier(made.AdapterOrdinal, no_whql, &id))) return error.NoAdapter;
            const text: *const [id.Description.len]u8 = @ptrCast(&id.Description);
            f.gpu = .from(try names.intern(std.mem.sliceTo(text, 0)));
        }

        pub fn measure(_: Source, device: Key, f: *presents.Frame) void {
            var buffer: *D.IDirect3DSurface8 = undefined;
            if (!com.ok(device.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &buffer))) return;
            defer _ = buffer.Release();
            var desc: D.D3DSURFACE_DESC = .{};
            if (!com.ok(buffer.GetDesc(&desc))) return;
            f.size = .{ .width = desc.Width, .height = desc.Height };
            f.format = presents.nameOf(desc.Format, "D3DFMT_");
            const how = windows.howOf(device);
            f.buffers = how.buffers;
            if (how.buffers > 0) {
                f.presents = presents.nameOf(how.effect, "D3DSWAPEFFECT_");
                f.interval = .from(how.interval);
            }
            f.samples = @max(@as(u32, @intCast(@backingInt(desc.MultiSampleType))), 1);
        }

        pub fn release(f: *const presents.Frame) void {
            com.release(@ptrFromInt(f.device.payload.d3d8.device));
        }
    };
};

const tests = struct {
    const testing = std.testing;

    fn gone(p: *Path) void {
        if (!p.destroy() or !hook.deinit()) @panic("a call never left a hook");
    }

    test "presents and resets, till it's destroyed" {
        if (builtin.cpu.arch != .x86) return error.SkipZigTest;
        const d: devices.Device = try .create(null);
        defer d.destroy();
        var recorder: presents.Recorder = .{};
        const p: *Path = try .create(testing.allocator, .of(presents.Recorder, &recorder));
        {
            defer gone(p);
            p.enable();
            try testing.expect(d.present() and d.present());
            try testing.expectEqual(1, recorder.attaches);
            try testing.expectEqual(2, recorder.frames);
            try testing.expect(recorder.in_order and recorder.shown == 2);
            const f = recorder.last.?;
            try testing.expectEqual(d.window, presents.windowOf(&f));
            try testing.expectEqual(@intFromPtr(d.device), f.device.get().?.d3d8.device);
            try testing.expectEqual(64, f.size.width);
            try testing.expect(!f.fullscreen);

            // Fails if anything in its default pool is still held
            try testing.expect(d.reset(128, 96));
            try testing.expectEqual(1, recorder.resizes);
            try testing.expect(d.present());
            try testing.expectEqual(96, recorder.last.?.size.height);
        }
        try testing.expect(d.present());
        try testing.expectEqual(3, recorder.frames);
    }

    test "devices are hooked as they're made, and one taking over a window is reported" {
        if (builtin.cpu.arch != .x86) return error.SkipZigTest;
        _ = try os.module.systemBase("d3d8.dll");
        var recorder: presents.Recorder = .{};
        const p: *Path = try .createEarly(testing.allocator, .of(presents.Recorder, &recorder));
        defer gone(p);
        p.enable();
        try testing.expect(!p.watching());
        const first: devices.Device = try .create(null);
        defer first.destroy();
        try testing.expect(p.watching());
        try testing.expect(first.present());
        try testing.expectEqual(@intFromPtr(first.device), recorder.last.?.device.get().?.d3d8.device);
        try testing.expectEqual(first.window, presents.windowOf(&recorder.last.?));

        const next: devices.Device = try .createOn(first.window, null);
        defer next.destroy();
        try testing.expect(next.present());
        try testing.expectEqual(1, recorder.detaches);
        try testing.expectEqual(@intFromPtr(next.device), recorder.last.?.device.get().?.d3d8.device);
    }

    test "fullscreen parameters are made a borderless window's" {
        if (builtin.cpu.arch != .x86) return error.SkipZigTest;
        const d: devices.Device = try .create(null);
        defer d.destroy();
        var recorder: presents.Recorder = .{};
        const p: *Path = try .create(testing.allocator, .of(presents.Recorder, &recorder));
        defer gone(p);
        p.enable();
        var params = devices.paramsFor(d.window, 640, 480, .D3DFMT_R5G6B5);
        params.Windowed = sys.of(false);
        params.FullScreen_RefreshRateInHz = 60;
        try testing.expect(com.ok(d.device.Reset(&params)));
        try testing.expect(sys.ok(params.Windowed));
        try testing.expectEqual(.D3DSWAPEFFECT_COPY_VSYNC, params.SwapEffect);
        try testing.expect(d.present());
        try testing.expect(!recorder.last.?.fullscreen);
    }

    test "the next runtime hooks where this did, and knows a device's window" {
        if (builtin.cpu.arch != .x86) return error.SkipZigTest;
        _ = try os.module.systemBase("d3d8.dll");
        var recorder: presents.Recorder = .{};
        const listener: presents.Listener = .of(presents.Recorder, &recorder);
        var p: *Path = try .createEarly(testing.allocator, listener);
        defer gone(p);
        p.enable();
        const d: devices.Device = try .create(null);
        defer d.destroy();
        try testing.expect(d.present());
        p = try handed.reloaded(p, listener);
        p.enable();
        try testing.expect(d.present());
        try testing.expectEqual(2, recorder.attaches);
        try testing.expectEqual(d.window, presents.windowOf(&recorder.last.?));
        try testing.expect(d.reset(128, 96));
        try testing.expectEqual(1, recorder.resizes);
    }
};

test {
    _ = tests;
}
