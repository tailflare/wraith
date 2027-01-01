//! A window's client area, with its own swap chain.
const os = @import("lib_os");
const root = @import("../root.zig");
const drawing = @import("drawing.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Dxgi = sys.Win32.Graphics.Dxgi;
const Composition = sys.Win32.Graphics.DirectComposition;
const HWND = sys.Win32.Foundation.HWND;
const HANDLE = sys.Win32.Foundation.HANDLE;
const Error = root.Failure;
const check = @import("../dxgi.zig").check;
const On = drawing.On;
const Target = drawing.Target;
const Screen = @This();

on: On,
chain: *Dxgi.IDXGISwapChain1,

/// Shows `chain` in a transparent window.
composed: ?Composed = null,

/// Signalled when a frame can be presented.
turn: HANDLE,

/// `turn` was signalled for the next frame.
is_ready: bool = false,

back: ?*Target = null,
width: u32,
height: u32,

const Composed = struct {
    device: *Composition.IDCompositionDevice,
    target: *Composition.IDCompositionTarget,
    visual: *Composition.IDCompositionVisual,

    fn init(with: *Dxgi.IDXGIDevice, window: HWND, chain: *Dxgi.IDXGISwapChain1) Error!Composed {
        const make = os.module.lazy("dcomp.dll", "DCompositionCreateDevice", Composition.DCompositionCreateDevice_fn) orelse return error.Failed;
        var out: *anyopaque = undefined;
        try check(make(with, @constCast(&Composition.IDCompositionDevice.IID), &out));
        const device: *Composition.IDCompositionDevice = @ptrCast(@alignCast(out));
        errdefer com.release(device);
        var to: *Composition.IDCompositionTarget = undefined;
        try check(device.CreateTargetForHwnd(window, sys.of(true), &to));
        errdefer com.release(to);
        var visual: *Composition.IDCompositionVisual = undefined;
        try check(device.CreateVisual(&visual));
        errdefer com.release(visual);
        try check(visual.SetContent(com.unknown(chain)));
        try check(to.SetRoot(visual));
        try check(device.Commit());
        return .{ .device = device, .target = to, .visual = visual };
    }

    fn deinit(c: Composed) void {
        com.release(c.visual);
        com.release(c.target);
        com.release(c.device);
    }
};

pub const Options = struct {
    width: u32,
    height: u32,

    /// The window is see-through where the drawing is clear. Needs `WS_EX_NOREDIRECTIONBITMAP`.
    clear: bool = false,
};

pub fn init(on: On, window: HWND, options: Options) Error!Screen {
    const device = com.query(Dxgi.IDXGIDevice, on.device) orelse return error.Failed;
    defer com.release(device);
    var adapter: *Dxgi.IDXGIAdapter = undefined;
    try check(device.GetAdapter(&adapter));
    defer com.release(adapter);
    var out: *anyopaque = undefined;
    try check(adapter.GetParent(@constCast(&Dxgi.IDXGIFactory2.IID), &out));
    const factory: *Dxgi.IDXGIFactory2 = @ptrCast(@alignCast(out));
    defer com.release(factory);
    var desc: Dxgi.DXGI_SWAP_CHAIN_DESC1 = .{
        .Width = @max(options.width, 1),
        .Height = @max(options.height, 1),
        .Format = .DXGI_FORMAT_B8G8R8A8_UNORM,
        .SampleDesc = .{ .Count = 1 },
        .BufferUsage = .{ .DXGI_USAGE_RENDER_TARGET_OUTPUT = true },
        .BufferCount = 2,
        // Keeps its size instead of stretching while the window is resized. DirectComposition does that too, but only accepts stretch mode
        .Scaling = if (options.clear) .DXGI_SCALING_STRETCH else .DXGI_SCALING_NONE,
        .SwapEffect = .DXGI_SWAP_EFFECT_FLIP_DISCARD,
        .AlphaMode = if (options.clear) .DXGI_ALPHA_MODE_PREMULTIPLIED else .DXGI_ALPHA_MODE_UNSPECIFIED,
        .Flags = flags,
    };
    var chain: *Dxgi.IDXGISwapChain1 = undefined;
    if (options.clear) {
        try check(factory.CreateSwapChainForComposition(com.unknown(on.device), &desc, null, &chain));
        errdefer com.release(chain);
        const turn = try turnOf(chain);
        errdefer _ = sys.Win32.Foundation.CloseHandle(turn);
        return .{ .on = on, .chain = chain, .turn = turn, .composed = try .init(device, window, chain), .width = desc.Width, .height = desc.Height };
    }
    try check(factory.CreateSwapChainForHwnd(com.unknown(on.device), window, &desc, null, null, &chain));
    errdefer com.release(chain);
    // Leave Alt+Enter alone
    _ = factory.MakeWindowAssociation(window, .{ .DXGI_MWA_NO_WINDOW_CHANGES = true, .DXGI_MWA_NO_ALT_ENTER = true });
    return .{ .on = on, .chain = chain, .turn = try turnOf(chain), .width = desc.Width, .height = desc.Height };
}

const flags: Dxgi.DXGI_SWAP_CHAIN_FLAG = .{ .DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT = true };

fn turnOf(chain: *Dxgi.IDXGISwapChain1) Error!HANDLE {
    const newer = com.query(Dxgi.IDXGISwapChain2, chain) orelse return error.Failed;
    defer com.release(newer);
    return sys.opt(newer.GetFrameLatencyWaitableObject()) orelse error.Failed;
}

pub fn deinit(s: *Screen) void {
    s.letGo();
    _ = sys.Win32.Foundation.CloseHandle(s.turn);
    if (s.composed) |d| d.deinit();
    com.release(s.chain);
    s.* = undefined;
}

fn letGo(s: *Screen) void {
    if (s.back) |b| com.release(b);
    s.back = null;
    // The buffers only go once nothing is bound
    s.on.context.ClearState();
    s.on.context.Flush();
}

/// Does nothing if the size is the same.
pub fn resize(s: *Screen, width: u32, height: u32) Error!void {
    const w, const h = .{ @max(width, 1), @max(height, 1) };
    if (w == s.width and h == s.height) return;
    s.letGo();
    try check(s.chain.ResizeBuffers(0, w, h, .DXGI_FORMAT_UNKNOWN, @bitCast(flags)));
    s.width = w;
    s.height = h;
}

/// What the next `present` will show. Valid until then, or until `resize`.
pub fn target(s: *Screen) Error!*Target {
    if (s.back) |b| return b;
    var out: *anyopaque = undefined;
    try check(s.chain.GetBuffer(0, @constCast(&D.ID3D11Texture2D.IID), &out));
    defer com.release(out);
    s.back = try s.on.view(@ptrCast(@alignCast(out)));
    return s.back.?;
}

/// Waits until a frame can be presented. NVIDIA's driver spins if `present` waits instead.
pub fn ready(s: *Screen, ms: u32) bool {
    if (!s.is_ready) s.is_ready = sys.Win32.System.Threading.WaitForSingleObject(s.turn, ms) == .WAIT_OBJECT_0;
    return s.is_ready;
}

/// Waits for the display if `wait`, else skips the frame while the last is still going out.
pub fn present(s: *Screen, wait: bool) Error!bool {
    const hr = s.chain.Present(@intFromBool(wait), .{ .DXGI_PRESENT_DO_NOT_WAIT = !wait });
    if (hr == Dxgi.DXGI_ERROR_WAS_STILL_DRAWING) return false;
    try check(hr);
    // Nothing was shown, so the turn isn't used up
    if (hr == sys.Win32.Foundation.DXGI_STATUS_OCCLUDED) return false;
    s.is_ready = false;
    return true;
}

const tests = struct {
    const std = @import("std");

    const testing = std.testing;

    test "a window's shown, and drawn on again at another size, whether or not it's clear" {
        const window = @import("lib_window");
        const device: On = try .create();
        defer device.release();
        for ([_]bool{ false, true }) |clear| {
            const w = try window.createHidden();
            defer window.destroy(w);
            var s: Screen = try .init(device, w, .{ .width = 64, .height = 64, .clear = clear });
            defer s.deinit();
            for ([_]u32{ 64, 64, 96, 0 }) |size| {
                try s.resize(size, size);
                var d: drawing.Drawer = try .init(device);
                defer d.deinit();
                try testing.expect(s.ready(1000));
                d.clear(try s.target(), .{ 0.5, 0, 0, 0.5 });
                _ = try s.present(false);
            }
            try testing.expectEqual(1, s.width);
        }
    }
};

test {
    _ = tests;
}
