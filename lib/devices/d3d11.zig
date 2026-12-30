//! Our own D3D11 device and swap chain, for finding DXGI's methods and for tests.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const rows = @import("rows.zig");
const dxgi = @import("dxgi.zig");

const sys = os.sys;
const com = os.com;
const Dxgi = sys.Win32.Graphics.Dxgi;
const D = sys.Win32.Graphics.Direct3D11;

pub const SwapChain = struct {
    window: window.Handle,
    owns_window: bool,
    swap_chain: *Dxgi.IDXGISwapChain,
    device: *D.ID3D11Device,
    context: *D.ID3D11DeviceContext,

    pub fn create() !SwapChain {
        const w = try window.createHidden();
        errdefer window.destroy(w);
        var s = try createOn(w);
        s.owns_window = true;
        return s;
    }

    /// For `w`, which it leaves be. On the GPU, or WARP without one.
    pub fn createOn(w: window.Handle) !SwapChain {
        const make = os.module.lazy("d3d11.dll", "D3D11CreateDeviceAndSwapChain", D.D3D11CreateDeviceAndSwapChain_fn) orelse return error.NoD3D11;
        var desc = dxgi.descFor(w);
        for ([_]sys.Win32.Graphics.Direct3D.D3D_DRIVER_TYPE{ .D3D_DRIVER_TYPE_HARDWARE, .D3D_DRIVER_TYPE_WARP }) |driver| {
            var s: SwapChain = .{ .window = w, .owns_window = false, .swap_chain = undefined, .device = undefined, .context = undefined };
            const hr = make(null, driver, sys.none(sys.Win32.Foundation.HMODULE), .{}, null, 0, D.D3D11_SDK_VERSION, &desc, &s.swap_chain, &s.device, null, &s.context);
            if (com.ok(hr)) return s;
        }
        return error.CreateDeviceFailed;
    }

    pub fn destroy(s: SwapChain) void {
        _ = s.context.Release();
        _ = s.device.Release();
        _ = s.swap_chain.Release();
        if (s.owns_window) window.destroy(s.window);
    }

    /// For `gpu.read` and `render.Painter`.
    pub fn handles(s: SwapChain) struct { device: usize, context: usize, swapChain: usize } {
        return .{ .device = @intFromPtr(s.device), .context = @intFromPtr(s.context), .swapChain = @intFromPtr(s.swap_chain) };
    }

    fn back(s: SwapChain) !*D.ID3D11Texture2D {
        var out: *anyopaque = undefined;
        if (!com.ok(s.swap_chain.GetBuffer(0, @constCast(&D.ID3D11Texture2D.IID), &out))) return error.NoBackBuffer;
        return @ptrCast(@alignCast(out));
    }

    /// Its next frame's, for the caller to release.
    pub fn target(s: SwapChain) !*D.ID3D11RenderTargetView {
        const texture = try s.back();
        defer com.release(texture);
        var out: *D.ID3D11RenderTargetView = undefined;
        return if (com.ok(s.device.CreateRenderTargetView(@ptrCast(texture), null, &out))) out else error.NoTarget;
    }

    /// Every pixel of its next frame `color`.
    pub fn paint(s: SwapChain, color: [4]f32) !void {
        const into = try s.target();
        defer com.release(into);
        var rgba = color;
        s.context.ClearRenderTargetView(into, &rgba[0]);
    }

    /// The next frame so far, RGBA from the top left with no gaps.
    pub fn read(s: SwapChain, a: std.mem.Allocator) ![]u8 {
        const texture = try s.back();
        defer com.release(texture);
        var desc: D.D3D11_TEXTURE2D_DESC = .{};
        texture.GetDesc(&desc);
        desc.Usage = .D3D11_USAGE_STAGING;
        desc.BindFlags = .{};
        desc.CPUAccessFlags = .{ .D3D11_CPU_ACCESS_READ = true };
        desc.MiscFlags = .{};
        var copy: *D.ID3D11Texture2D = undefined;
        if (!com.ok(s.device.CreateTexture2D(&desc, null, &copy))) return error.ReadFailed;
        defer com.release(copy);
        s.context.CopyResource(@ptrCast(copy), @ptrCast(texture));
        var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
        if (!com.ok(s.context.Map(@ptrCast(copy), 0, .D3D11_MAP_READ, 0, &m))) return error.ReadFailed;
        defer s.context.Unmap(@ptrCast(copy), 0);
        return rows.copied(a, @ptrCast(m.pData.?), m.RowPitch, desc.Width, desc.Height, false);
    }

    /// Through whatever's hooked it.
    pub fn present(s: SwapChain) void {
        _ = s.swap_chain.Present(0, .{});
    }

    /// False if something still holds its buffers.
    pub fn resize(s: SwapChain, width: u32, height: u32) bool {
        return com.ok(s.swap_chain.ResizeBuffers(0, width, height, .DXGI_FORMAT_UNKNOWN, 0));
    }
};

const tests = struct {
    test "presents and resizes" {
        const s: SwapChain = try .create();
        defer s.destroy();
        s.present();
        try std.testing.expect(s.resize(128, 96));
        s.present();
    }
};

test {
    _ = tests;
}
