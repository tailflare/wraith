//! D3D10, D3D11 and D3D12 through DXGI. D3D12's present queue is found by watching submissions.

const std = @import("std");
const hook = @import("host_hook");
const window = @import("lib_window");
const os = @import("lib_os");
const StringPool = @import("lib_memory").StringPool;
const gfx = @import("root.zig");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const handed = @import("handed.zig");
const devices = @import("lib_devices").d3d11;
const Tracker = @import("tracker.zig").Tracker;
const Seen = @import("seen/dxgi.zig");

const log = std.log.scoped(.gfx);
const sys = os.sys;
const com = os.com;
const D3D10 = sys.Win32.Graphics.Direct3D10;
const D3D11 = sys.Win32.Graphics.Direct3D11;
const D3D12 = sys.Win32.Graphics.Direct3D12;
const Dxgi = sys.Win32.Graphics.Dxgi;
const F = sys.Win32.Foundation;
const IUnknown = sys.Win32.System.Com.IUnknown;
const HRESULT = F.HRESULT;
const SwapChain = Dxgi.IDXGISwapChain;
const COLOR_SPACE = Dxgi.Common.DXGI_COLOR_SPACE_TYPE;
const FORMAT = Dxgi.Common.DXGI_FORMAT;

const ok: HRESULT = @fromBackingInt(0);

/// The type of interface `I`'s method.
fn Of(comptime I: type, comptime name: []const u8) type {
    return @FieldType(I.VTable, name);
}

/// What it draws with. Null for something else.
pub fn apiOf(swap_chain: *SwapChain) ?gfx.Api {
    if (deviceOf(D3D12.ID3D12Device, swap_chain)) |d| {
        _ = d.Release();
        return .d3d12;
    }
    // Each of these can answer as the other, so D3D11's is told by a level D3D10 can't reach
    const eleven = deviceOf(D3D11.ID3D11Device, swap_chain);
    defer if (eleven) |d| {
        _ = d.Release();
    };
    if (eleven) |d| if (@backingInt(d.GetFeatureLevel()) >= @backingInt(sys.Win32.Graphics.Direct3D.D3D_FEATURE_LEVEL.D3D_FEATURE_LEVEL_11_0)) return .d3d11;
    if (deviceOf(D3D10.ID3D10Device, swap_chain)) |d| {
        _ = d.Release();
        return .d3d10;
    }
    return if (eleven != null) .d3d11 else null;
}

/// Its device, with a reference.
fn deviceOf(comptime T: type, swap_chain: *SwapChain) ?*T {
    var out: *anyopaque = undefined;
    return if (com.ok(swap_chain.GetDevice(@constCast(&T.IID), &out))) @ptrCast(@alignCast(out)) else null;
}

fn descOf(swap_chain: *SwapChain) ?Dxgi.DXGI_SWAP_CHAIN_DESC {
    var desc: Dxgi.DXGI_SWAP_CHAIN_DESC = .{};
    return if (com.ok(swap_chain.GetDesc(&desc))) desc else null;
}

/// Calls nested on a thread, as `Present1` can go through `Present`, so each is reported once.
var presents: os.thread.Count = .{};

var resizes: os.thread.Count = .{};

/// While a thread makes ours, so it isn't taken for the game's.
var probing: os.thread.Count = .{};

const CreateSwapChain = hook.Method(Path.onCreateSwapChain);
const CreateSwapChainForHwnd = hook.Method(Path.onCreateSwapChainForHwnd);
const Present = hook.Method(Path.onPresent);
const Present1 = hook.Method(Path.onPresent1);
const ResizeBuffers = hook.Method(Path.onResizeBuffers);
const ResizeBuffers1 = hook.Method(Path.onResizeBuffers1);
const SetColorSpace1 = hook.Method(Path.onSetColorSpace1);
const SetFullscreenState = hook.Method(Path.onSetFullscreenState);
const GetFullscreenState = hook.Method(Path.onGetFullscreenState);
const ResizeTarget = hook.Method(Path.onResizeTarget);
const ExecuteCommandLists = hook.Method(Path.onExecuteCommandLists);

/// Swap chain creation first, as calls to it can add the others while unhooking.
const methods = .{
    .CreateSwapChain = CreateSwapChain,
    .CreateSwapChainForHwnd = CreateSwapChainForHwnd,
    .Present = Present,
    .Present1 = Present1,
    .ResizeBuffers = ResizeBuffers,
    .ResizeBuffers1 = ResizeBuffers1,
    .SetColorSpace1 = SetColorSpace1,
    .SetFullscreenState = SetFullscreenState,
    .GetFullscreenState = GetFullscreenState,
    .ResizeTarget = ResizeTarget,
    .ExecuteCommandLists = ExecuteCommandLists,
};

/// One at a time, as what `hook.Method` keeps is static.
pub const Path = struct {
    gpa: std.mem.Allocator,
    tracker: Tracker(Source),

    /// What the game's devices make and draw with, where the listener wants it.
    seen: ?Seen,

    /// Held while hooks are added.
    lock: os.sync.Mutex = .{},

    /// Swap chains that are told they're fullscreen.
    fakes: [8]Fake = @splat(.{}),

    fakes_lock: os.sync.RwLock = .{},

    /// The color spaces the game last set.
    color_spaces: [8]Colored = @splat(.{}),

    color_spaces_next: usize = 0,

    /// What the game's presenting with now.
    interval: u32 = 0,

    /// `ExecuteCommandLists` couldn't be hooked, so it isn't tried every frame.
    queue_failed: bool = false,

    /// The direct queue the game last submitted on, with a reference.
    queue: os.atomic.Value(?*D3D12.ID3D12CommandQueue) = .init(null),

    queue_lock: os.sync.RwLock = .{},

    /// A swap chain told it's fullscreen, and how its window was before it went borderless.
    const Fake = struct { swap_chain: ?*SwapChain = null, window: window.Handle = sys.none(window.Handle), shape: window.Shape = .{} };

    const Colored = struct { swap_chain: ?*SwapChain = null, space: COLOR_SPACE = .DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709 };

    /// Hooks methods found on our own swap chain, as they all share a class. Nothing is reported until `enable`.
    pub fn create(gpa: std.mem.Allocator, listener: gfx.Listener) !*Path {
        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        try p.probe();
        return p;
    }

    /// Like `create`, with the previous runtime's state: which swap chains think they're fullscreen, and their color spaces.
    pub fn createFrom(gpa: std.mem.Allocator, listener: gfx.Listener, from: Reader) !*Path {
        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        // Before the hooks that tell of them
        copyInto(Fake, &p.fakes, from.get(Fake, "dxgi.fakes"));
        copyInto(Colored, &p.color_spaces, from.get(Colored, "dxgi.color_spaces"));
        {
            p.lock.lock();
            defer p.lock.unlock();
            handed.take(from, "dxgi.hooks", methods, p);
        }
        if (!p.watching()) try p.probe();
        return p;
    }

    fn copyInto(comptime T: type, into: []T, from: ?[]const T) void {
        const values = from orelse return;
        const n = @min(into.len, values.len);
        @memcpy(into[0..n], values[0..n]);
    }

    /// Saves the hooked addresses and swap chain state for the next runtime. Holds no references.
    pub fn handOver(p: *Path, out: *Writer) error{OutOfMemory}!void {
        {
            p.lock.lock();
            defer p.lock.unlock();
            try handed.leave(out, "dxgi.hooks", methods);
        }
        p.fakes_lock.lockShared();
        defer p.fakes_lock.unlockShared();
        try out.put(Fake, "dxgi.fakes", &p.fakes);
        try out.put(Colored, "dxgi.color_spaces", &p.color_spaces);
    }

    /// Hooks swap chain creation, then each one. Makes none of our own, as overlays could mistake it for the game's.
    pub fn createEarly(gpa: std.mem.Allocator, listener: gfx.Listener) !*Path {
        const dxgi = os.module.findBase("dxgi.dll") orelse return error.NotInUse;
        const make: Dxgi.CreateDXGIFactory1_fn = @ptrFromInt(os.module.findExport(dxgi, "CreateDXGIFactory1") orelse return error.NoCreateDXGIFactory1);
        var out: *anyopaque = undefined;
        if (!com.ok(make(@constCast(&Dxgi.IDXGIFactory1.IID), &out))) return error.CreateFactoryFailed;
        const factory: *Dxgi.IDXGIFactory1 = @ptrCast(@alignCast(out));
        defer _ = factory.Release();

        const p = try init(gpa, listener);
        errdefer _ = p.destroy();
        p.lock.lock();
        defer p.lock.unlock();
        _ = try CreateSwapChain.add(p, @intFromPtr(factory.vtbl.CreateSwapChain), gfx.hooking);
        if (com.query(Dxgi.IDXGIFactory2, factory)) |factory2| {
            defer _ = factory2.Release();
            _ = try CreateSwapChainForHwnd.add(p, @intFromPtr(factory2.vtbl.CreateSwapChainForHwnd), gfx.hooking);
        }
        return p;
    }

    fn init(gpa: std.mem.Allocator, listener: gfx.Listener) !*Path {
        const p = try gpa.create(Path);
        p.* = .{ .gpa = gpa, .tracker = .{ .names = .init(gpa), .listener = listener, .source = .{ .path = p } }, .seen = if (listener.resources) |r| .init(r) else null };
        p.findDevices();
        return p;
    }

    /// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
    pub fn destroy(p: *Path) bool {
        const clear = if (p.seen) |*s| s.close() else true;
        if (!handed.remove(methods) or !clear) return false;
        p.tracker.deinit();
        if (p.queue.load(.acquire)) |q| _ = q.Release();
        p.gpa.destroy(p);
        return true;
    }

    /// Hooks what makes devices, in the DLLs that have loaded since.
    pub fn findDevices(p: *Path) void {
        if (p.seen) |*s| s.findExports();
    }

    pub fn enable(p: *Path) void {
        p.tracker.enable();
    }

    /// Whether presents are hooked, from the game's swap chain or `probe`.
    pub fn watching(p: *Path) bool {
        p.lock.lock();
        defer p.lock.unlock();
        return Present.count() + Present1.count() != 0;
    }

    /// Like `create`, for swap chains the game made before `createEarly`.
    pub fn probe(p: *Path) !void {
        _ = probing.enter();
        defer _ = probing.leave();
        const ours: devices.SwapChain = try .create();
        defer ours.destroy();
        p.watch(ours.swap_chain);
        if (!p.watching()) return error.HookFailed;
    }

    /// Hooks `swap_chain`'s methods, where they aren't yet.
    fn watch(p: *Path, swap_chain: *SwapChain) void {
        if (p.seen) |*s| watchDevice(s, swap_chain);
        p.lock.lock();
        defer p.lock.unlock();
        const v = swap_chain.vtbl;
        p.add(ResizeBuffers, v.ResizeBuffers, "ResizeBuffers");
        p.add(SetFullscreenState, v.SetFullscreenState, "SetFullscreenState");
        p.add(GetFullscreenState, v.GetFullscreenState, "GetFullscreenState");
        p.add(ResizeTarget, v.ResizeTarget, "ResizeTarget");
        // Windows 10's
        if (com.query(Dxgi.IDXGISwapChain3, swap_chain)) |s| {
            defer _ = s.Release();
            p.add(ResizeBuffers1, s.vtbl.ResizeBuffers1, "ResizeBuffers1");
            p.add(SetColorSpace1, s.vtbl.SetColorSpace1, "SetColorSpace1");
        }
        p.add(Present, v.Present, "Present");
        // Windows 8's
        if (com.query(Dxgi.IDXGISwapChain1, swap_chain)) |s| {
            defer _ = s.Release();
            p.add(Present1, s.vtbl.Present1, "Present1");
        }
    }

    /// For a device made before we came.
    fn watchDevice(seen: *Seen, swap_chain: *SwapChain) void {
        switch (apiOf(swap_chain) orelse return) {
            inline .d3d10, .d3d11, .d3d12 => |api| {
                const Device = switch (api) {
                    .d3d10 => D3D10.ID3D10Device,
                    .d3d11 => D3D11.ID3D11Device,
                    .d3d12 => D3D12.ID3D12Device,
                    else => comptime unreachable,
                };
                const device = deviceOf(Device, swap_chain) orelse return;
                defer _ = device.Release();
                @field(seen, @tagName(api)).watch(device);
            },
            else => {},
        }
    }

    fn add(p: *Path, comptime M: type, method: M.Fn, comptime name: []const u8) void {
        const address = @intFromPtr(method);
        const added = M.add(p, address, gfx.hooking) catch |err| return log.warn("can't hook " ++ name ++ " at 0x{x}: {t}", .{ address, err });
        if (added) log.debug("hooked " ++ name ++ " at 0x{x}", .{address});
    }

    // Swap chain creation

    fn onCreateSwapChain(p: *Path, original: Of(Dxgi.IDXGIFactory1, "CreateSwapChain"), factory: *Dxgi.IDXGIFactory1, device: *IUnknown, desc: *Dxgi.DXGI_SWAP_CHAIN_DESC, out: **SwapChain) HRESULT {
        const ours = probing.get() != 0;
        // Made windowed, then told it's fullscreen
        const borderless = !ours and !sys.ok(desc.Windowed) and gfx.fullscreen.get().borderless;
        if (borderless) {
            desc.Windowed = sys.of(true);
            desc.BufferDesc.RefreshRate = .{};
        }
        const hr = original(factory, device, desc, out);
        if (ours) return hr;
        if (borderless and com.ok(hr)) if (sys.opt(desc.OutputWindow)) |w| p.goBorderless(out.*, w, desc.BufferDesc.Width, desc.BufferDesc.Height);
        p.created("CreateSwapChain", hr, out);
        return hr;
    }

    fn onCreateSwapChainForHwnd(p: *Path, original: Of(Dxgi.IDXGIFactory2, "CreateSwapChainForHwnd"), factory: *Dxgi.IDXGIFactory2, device: *IUnknown, w: F.HWND, desc: *Dxgi.DXGI_SWAP_CHAIN_DESC1, asked: ?*Dxgi.DXGI_SWAP_CHAIN_FULLSCREEN_DESC, output: ?*Dxgi.IDXGIOutput, out: **Dxgi.IDXGISwapChain1) HRESULT {
        const ours = probing.get() != 0 or gfx.our_windows.contains(w);
        const borderless = !ours and asked != null and !sys.ok(asked.?.Windowed) and gfx.fullscreen.get().borderless;
        var windowed: Dxgi.DXGI_SWAP_CHAIN_FULLSCREEN_DESC = if (asked) |a| a.* else .{};
        windowed.Windowed = sys.of(true);
        const hr = original(factory, device, w, desc, if (borderless) &windowed else asked, output, out);
        if (ours) return hr;
        if (!com.ok(hr)) describeFailed(device, w, desc, asked != null);
        const made: **SwapChain = @ptrCast(out);
        if (borderless and com.ok(hr)) p.goBorderless(made.*, w, desc.Width, desc.Height);
        p.created("CreateSwapChainForHwnd", hr, made);
        return hr;
    }

    /// `out` is only set if it worked.
    fn created(p: *Path, comptime name: []const u8, hr: HRESULT, out: **SwapChain) void {
        if (!com.ok(hr)) return log.info("the game's " ++ name ++ " failed, 0x{x}", .{com.code(hr)});
        const swap_chain = out.*;
        const desc = descOf(swap_chain) orelse Dxgi.DXGI_SWAP_CHAIN_DESC{};
        log.info("the game made a {s} swap chain, {d}x{d}, format {d}, for window 0x{x}", .{
            if (apiOf(swap_chain)) |a| @tagName(a) else "unknown", desc.BufferDesc.Width, desc.BufferDesc.Height, @backingInt(desc.BufferDesc.Format), @backingInt(desc.OutputWindow),
        });
        p.watch(swap_chain);
    }

    /// What was asked for, as the error alone never says which part it didn't like.
    fn describeFailed(device: *IUnknown, w: F.HWND, desc: *const Dxgi.DXGI_SWAP_CHAIN_DESC1, fullscreen: bool) void {
        // D3D12 makes it on a queue, which has to be a direct one
        const queue = com.query(D3D12.ID3D12CommandQueue, device);
        defer if (queue) |q| {
            _ = q.Release();
        };
        log.info("it asked for {d}x{d}, format {d}, {d} buffers, swap effect {d}, scaling {d}, alpha {d}, flags 0x{x}, usage 0x{x}{s}, for window 0x{x}", .{
            desc.Width,                  desc.Height,                    @backingInt(desc.Format),             desc.BufferCount,                       @backingInt(desc.SwapEffect), @backingInt(desc.Scaling),
            @backingInt(desc.AlphaMode), @as(u32, @bitCast(desc.Flags)), @as(u32, @bitCast(desc.BufferUsage)), if (fullscreen) ", fullscreen" else "", @backingInt(w),
        });
        if (queue) |q| log.info("on a D3D12 queue of type {d}", .{@backingInt(q.GetDesc().Type)});
    }

    // Fullscreen

    /// Makes its window borderless at `width` by `height`, and tells the swap chain it's fullscreen.
    fn goBorderless(p: *Path, swap_chain: *SwapChain, w: window.Handle, width: u32, height: u32) void {
        log.info("making its {d}x{d} fullscreen window borderless", .{ width, height });
        const shape = window.makeBorderless(w, width, height, .{});
        p.fakes_lock.lock();
        defer p.fakes_lock.unlock();
        const slot = for (&p.fakes) |*f| {
            if (f.swap_chain == swap_chain or f.swap_chain == null) break f;
        } else &p.fakes[0];
        // One that was borderless before keeps how it was first
        if (slot.swap_chain != swap_chain) slot.* = .{ .swap_chain = swap_chain, .window = w, .shape = shape };
    }

    fn faked(p: *Path, swap_chain: *SwapChain) ?Fake {
        p.fakes_lock.lockShared();
        defer p.fakes_lock.unlockShared();
        for (p.fakes) |f| if (f.swap_chain == swap_chain) return f;
        return null;
    }

    fn unfake(p: *Path, swap_chain: *SwapChain) ?Fake {
        p.fakes_lock.lock();
        defer p.fakes_lock.unlock();
        for (&p.fakes) |*f| if (f.swap_chain == swap_chain) {
            const was = f.*;
            f.* = .{};
            return was;
        };
        return null;
    }

    /// Exclusive fullscreen, not just told so.
    fn isFullscreen(p: *Path, swap_chain: *SwapChain) bool {
        var on = sys.of(false);
        return p.faked(swap_chain) == null and com.ok(swap_chain.GetFullscreenState(&on, null)) and sys.ok(on);
    }

    fn onSetFullscreenState(p: *Path, original: Of(SwapChain, "SetFullscreenState"), swap_chain: *SwapChain, on: F.BOOL, output: ?*Dxgi.IDXGIOutput) HRESULT {
        if (probing.get() != 0) return original(swap_chain, on, output);
        if (!sys.ok(on)) {
            if (p.unfake(swap_chain)) |f| window.restoreShape(f.window, f.shape);
            return original(swap_chain, on, output);
        }
        if (!gfx.fullscreen.get().borderless) return original(swap_chain, on, output);
        if (p.faked(swap_chain) != null) return ok;
        const desc = descOf(swap_chain) orelse return original(swap_chain, on, output);
        const w = sys.opt(desc.OutputWindow) orelse return original(swap_chain, on, output);
        // Out of it first, if it went before we came
        if (!sys.ok(desc.Windowed)) _ = original(swap_chain, sys.of(false), null);
        p.goBorderless(swap_chain, w, desc.BufferDesc.Width, desc.BufferDesc.Height);
        return ok;
    }

    fn onGetFullscreenState(p: *Path, original: Of(SwapChain, "GetFullscreenState"), swap_chain: *SwapChain, on: ?*F.BOOL, output: ?**Dxgi.IDXGIOutput) HRESULT {
        if (p.faked(swap_chain) == null) return original(swap_chain, on, output);
        if (on) |o| o.* = sys.of(true);
        return if (output) |o| swap_chain.GetContainingOutput(o) else ok;
    }

    /// A display mode, which while it's borderless is its window's size instead.
    fn onResizeTarget(p: *Path, original: Of(SwapChain, "ResizeTarget"), swap_chain: *SwapChain, mode: *Dxgi.Common.DXGI_MODE_DESC) HRESULT {
        const f = p.faked(swap_chain) orelse return original(swap_chain, mode);
        _ = window.makeBorderless(f.window, mode.Width, mode.Height, .{});
        return ok;
    }

    // Presents

    fn onPresent(p: *Path, original: Of(SwapChain, "Present"), swap_chain: *SwapChain, interval: u32, flags: Dxgi.DXGI_PRESENT) HRESULT {
        // Only asks whether it would show
        if (flags.DXGI_PRESENT_TEST) return original(swap_chain, interval, flags);
        const reported = p.beginPresent(swap_chain, interval);
        defer p.endPresent(reported);
        return original(swap_chain, interval, flags);
    }

    fn onPresent1(p: *Path, original: Of(Dxgi.IDXGISwapChain1, "Present1"), swap_chain: *Dxgi.IDXGISwapChain1, interval: u32, flags: Dxgi.DXGI_PRESENT, parameters: *Dxgi.DXGI_PRESENT_PARAMETERS) HRESULT {
        if (flags.DXGI_PRESENT_TEST) return original(swap_chain, interval, flags, parameters);
        const reported = p.beginPresent(@ptrCast(swap_chain), interval);
        defer p.endPresent(reported);
        return original(swap_chain, interval, flags, parameters);
    }

    /// Whether to report this frame. Only the outermost call on a thread does.
    fn beginPresent(p: *Path, swap_chain: *SwapChain, interval: u32) bool {
        if (presents.enter() != 1) return false;
        p.interval = interval;
        const reported = p.tracker.present(swap_chain);
        if (reported) if (p.seen) |*s| s.step(p.tracker.frame.?.device);
        return reported;
    }

    fn endPresent(p: *Path, reported: bool) void {
        if (reported) p.tracker.shown();
        _ = presents.leave();
    }

    fn onResizeBuffers(p: *Path, original: Of(SwapChain, "ResizeBuffers"), swap_chain: *SwapChain, count: u32, width: u32, height: u32, format: FORMAT, flags: u32) HRESULT {
        p.beginResize(swap_chain);
        defer p.endResize(swap_chain);
        return original(swap_chain, count, width, height, format, flags);
    }

    fn onResizeBuffers1(p: *Path, original: Of(Dxgi.IDXGISwapChain3, "ResizeBuffers1"), swap_chain: *Dxgi.IDXGISwapChain3, count: u32, width: u32, height: u32, format: FORMAT, flags: u32, nodes: *u32, queues: **IUnknown) HRESULT {
        p.beginResize(@ptrCast(swap_chain));
        defer p.endResize(@ptrCast(swap_chain));
        return original(swap_chain, count, width, height, format, flags, nodes, queues);
    }

    fn beginResize(p: *Path, swap_chain: *SwapChain) void {
        if (resizes.enter() == 1) p.tracker.resize(swap_chain);
    }

    fn endResize(p: *Path, swap_chain: *SwapChain) void {
        if (resizes.leave() != 0) return;
        if (p.tracker.current(swap_chain)) |f| f.fullscreen = p.isFullscreen(swap_chain);
    }

    // Color

    fn onSetColorSpace1(p: *Path, original: Of(Dxgi.IDXGISwapChain3, "SetColorSpace1"), swap_chain: *Dxgi.IDXGISwapChain3, space: COLOR_SPACE) HRESULT {
        const hr = original(swap_chain, space);
        log.info("the game {s} DXGI color space {d}", .{ if (com.ok(hr)) "set" else "was refused", @backingInt(space) });
        if (com.ok(hr)) p.noteColorSpace(@ptrCast(swap_chain), space);
        return hr;
    }

    fn noteColorSpace(p: *Path, swap_chain: *SwapChain, space: COLOR_SPACE) void {
        const slot = for (&p.color_spaces) |*s| {
            if (s.swap_chain == swap_chain) break s;
        } else blk: {
            defer p.color_spaces_next = (p.color_spaces_next + 1) % p.color_spaces.len;
            break :blk &p.color_spaces[p.color_spaces_next];
        };
        slot.* = .{ .swap_chain = swap_chain, .space = space };
    }

    /// The color space from the game, then its plugin, then SDR. Only FP16 implies HDR, as many games draw SDR in 10 bits.
    fn colorSpaceOf(p: *Path, swap_chain: *SwapChain, format: FORMAT) gfx.ColorSpace {
        switch (format) {
            .DXGI_FORMAT_R16G16B16A16_FLOAT => return .scrgb,
            .DXGI_FORMAT_R10G10B10A2_UNORM => {},
            else => return .srgb,
        }
        for (p.color_spaces) |s| {
            if (s.swap_chain == swap_chain) return if (s.space == .DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020) .hdr10 else .srgb;
        }
        return if (gfx.color_space_hint.get() == .hdr10) .hdr10 else .srgb;
    }

    // D3D12's queue

    fn onExecuteCommandLists(p: *Path, original: Of(D3D12.ID3D12CommandQueue, "ExecuteCommandLists"), queue: *D3D12.ID3D12CommandQueue, count: u32, lists: **D3D12.ID3D12CommandList) void {
        if (p.queue.load(.acquire) != queue and queue.GetDesc().Type == .D3D12_COMMAND_LIST_TYPE_DIRECT) {
            p.queue_lock.lock();
            defer p.queue_lock.unlock();
            _ = queue.AddRef();
            if (p.queue.swap(queue, .acq_rel)) |old| _ = old.Release();
        }
        original(queue, count, lists);
    }

    /// The queue it uses on `device`, with a reference. `error.NotReady` until it's used one.
    fn queueOf(p: *Path, device: *D3D12.ID3D12Device) !*D3D12.ID3D12CommandQueue {
        if (p.queue_failed) return error.CantFindQueue;
        if (ExecuteCommandLists.count() == 0) {
            p.watchQueues(device) catch |err| {
                p.queue_failed = true;
                return err;
            };
            return error.NotReady;
        }
        p.queue_lock.lockShared();
        defer p.queue_lock.unlockShared();
        const queue = p.queue.load(.acquire) orelse return error.NotReady;
        var out: *anyopaque = undefined;
        if (!com.ok(queue.GetDevice(@constCast(&D3D12.ID3D12Device.IID), &out))) return error.NotReady;
        com.release(out);
        if (out != @as(*anyopaque, device)) return error.NotReady;
        _ = queue.AddRef();
        return queue;
    }

    fn watchQueues(p: *Path, device: *D3D12.ID3D12Device) !void {
        var desc: D3D12.D3D12_COMMAND_QUEUE_DESC = .{};
        var out: *anyopaque = undefined;
        if (!com.ok(device.CreateCommandQueue(&desc, @constCast(&D3D12.ID3D12CommandQueue.IID), &out))) return error.CreateQueueFailed;
        const ours: *D3D12.ID3D12CommandQueue = @ptrCast(@alignCast(out));
        defer _ = ours.Release();
        p.lock.lock();
        defer p.lock.unlock();
        // Called many times a frame
        _ = try ExecuteCommandLists.add(p, @intFromPtr(ours.vtbl.ExecuteCommandLists), gfx.hooking);
    }

    const Source = struct {
        pub const Key = *SwapChain;
        pub const noun = "swap chain";

        path: *Path,

        pub fn windowOf(_: Source, swap_chain: Key) ?window.Handle {
            return sys.opt((descOf(swap_chain) orelse return null).OutputWindow);
        }

        pub fn attach(source: Source, swap_chain: Key) !gfx.Frame {
            const api = apiOf(swap_chain) orelse return error.UnknownApi;
            const w = source.windowOf(swap_chain) orelse return error.NoWindow;
            const chain = @intFromPtr(swap_chain);
            const held: gfx.Device = .of(switch (api) {
                .d3d10 => .{ .d3d10 = .{ .device = @intFromPtr(deviceOf(D3D10.ID3D10Device, swap_chain) orelse return error.NoDevice), .swapChain = chain } },
                .d3d11 => blk: {
                    const device = deviceOf(D3D11.ID3D11Device, swap_chain) orelse return error.NoDevice;
                    var context: *D3D11.ID3D11DeviceContext = undefined;
                    device.GetImmediateContext(&context);
                    break :blk .{ .d3d11 = .{ .device = @intFromPtr(device), .context = @intFromPtr(context), .swapChain = chain } };
                },
                .d3d12 => blk: {
                    const device = deviceOf(D3D12.ID3D12Device, swap_chain) orelse return error.NoDevice;
                    errdefer _ = device.Release();
                    break :blk .{ .d3d12 = .{ .device = @intFromPtr(device), .queue = @intFromPtr(try source.path.queueOf(device)), .swapChain = chain } };
                },
                else => unreachable,
            });
            _ = swap_chain.AddRef();
            return .{ .device = held, .window = @bitCast(@backingInt(w)), .fullscreen = source.path.isFullscreen(swap_chain) };
        }

        pub fn describe(_: Source, swap_chain: Key, f: *gfx.Frame, names: *StringPool) !void {
            const adapter = adapterOf(swap_chain, f) orelse return error.NoAdapter;
            defer _ = adapter.Release();
            var desc: Dxgi.DXGI_ADAPTER_DESC = undefined;
            if (!com.ok(adapter.GetDesc(&desc))) return error.NoAdapter;
            var utf8: [desc.Description.len * 3]u8 = undefined;
            f.gpu = .from(try names.intern(utf8[0..std.unicode.wtf16LeToWtf8(&utf8, std.mem.sliceTo(&desc.Description, 0))]));
        }

        /// What its device is on, with a reference.
        fn adapterOf(swap_chain: Key, f: *const gfx.Frame) ?*Dxgi.IDXGIAdapter {
            var out: *anyopaque = undefined;
            switch (f.device.get().?) {
                // D3D12's devices don't give theirs
                .d3d12 => |d| {
                    if (!com.ok(swap_chain.GetParent(@constCast(&Dxgi.IDXGIFactory4.IID), &out))) return null;
                    const factory: *Dxgi.IDXGIFactory4 = @ptrCast(@alignCast(out));
                    defer _ = factory.Release();
                    const device: *D3D12.ID3D12Device = @ptrFromInt(d.device);
                    return if (com.ok(factory.EnumAdapterByLuid(device.GetAdapterLuid(), @constCast(&Dxgi.IDXGIAdapter.IID), &out))) @ptrCast(@alignCast(out)) else null;
                },
                else => {
                    const device = deviceOf(Dxgi.IDXGIDevice, swap_chain) orelse return null;
                    defer _ = device.Release();
                    var adapter: *Dxgi.IDXGIAdapter = undefined;
                    return if (com.ok(device.GetAdapter(&adapter))) adapter else null;
                },
            }
        }

        pub fn measure(source: Source, swap_chain: Key, f: *gfx.Frame) void {
            const desc = descOf(swap_chain) orelse return;
            f.size = .{ .width = desc.BufferDesc.Width, .height = desc.BufferDesc.Height };
            f.colorSpace = source.path.colorSpaceOf(swap_chain, desc.BufferDesc.Format);
            f.format = gfx.nameOf(desc.BufferDesc.Format, "DXGI_FORMAT_");
            f.buffers = desc.BufferCount;
            f.presents = gfx.nameOf(desc.SwapEffect, "DXGI_SWAP_EFFECT_");
            f.interval = .from(source.path.interval);
            f.samples = desc.SampleDesc.Count;
        }

        pub fn release(f: *const gfx.Frame) void {
            switch (f.device.get().?) {
                // Every handle's a COM object's
                inline .d3d10, .d3d11, .d3d12 => |d| inline for (@typeInfo(@TypeOf(d)).@"struct".field_names) |name| com.release(@ptrFromInt(@field(d, name))),
                else => unreachable,
            }
        }
    };
};

test {
    _ = @import("dxgi_tests.zig");
}
