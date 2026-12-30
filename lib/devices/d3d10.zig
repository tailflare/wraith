//! Our own D3D10 device and swap chain, for tests.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const rows = @import("rows.zig");
const dxgi = @import("dxgi.zig");

const sys = os.sys;
const com = os.com;
const Dxgi = sys.Win32.Graphics.Dxgi;
const D = sys.Win32.Graphics.Direct3D10;

pub const SwapChain = struct {
    window: window.Handle,
    swap_chain: *Dxgi.IDXGISwapChain,
    device: *D.ID3D10Device,

    /// On the GPU, or WARP without one.
    pub fn create() !SwapChain {
        const make = os.module.lazy("d3d10.dll", "D3D10CreateDeviceAndSwapChain", D.D3D10CreateDeviceAndSwapChain_fn) orelse return error.NoD3D10;
        const w = try window.createHidden();
        errdefer window.destroy(w);
        var desc = dxgi.descFor(w);
        for ([_]D.D3D10_DRIVER_TYPE{ .D3D10_DRIVER_TYPE_HARDWARE, .D3D10_DRIVER_TYPE_WARP }) |driver| {
            var s: SwapChain = .{ .window = w, .swap_chain = undefined, .device = undefined };
            const hr = make(null, driver, sys.none(sys.Win32.Foundation.HMODULE), 0, D.D3D10_SDK_VERSION, &desc, &s.swap_chain, &s.device);
            if (com.ok(hr)) return s;
        }
        return error.CreateDeviceFailed;
    }

    pub fn destroy(s: SwapChain) void {
        _ = s.device.Release();
        _ = s.swap_chain.Release();
        window.destroy(s.window);
    }

    /// For `gpu.read` and `render.Painter`.
    pub fn handles(s: SwapChain) struct { device: usize, swapChain: usize } {
        return .{ .device = @intFromPtr(s.device), .swapChain = @intFromPtr(s.swap_chain) };
    }

    fn back(s: SwapChain) !*D.ID3D10Texture2D {
        var out: *anyopaque = undefined;
        if (!com.ok(s.swap_chain.GetBuffer(0, @constCast(&D.ID3D10Texture2D.IID), &out))) return error.NoBackBuffer;
        return @ptrCast(@alignCast(out));
    }

    /// Every pixel of its next frame `color`.
    pub fn paint(s: SwapChain, color: [4]f32) !void {
        const texture = try s.back();
        defer com.release(texture);
        var target: *D.ID3D10RenderTargetView = undefined;
        if (!com.ok(s.device.CreateRenderTargetView(@ptrCast(texture), null, &target))) return error.ClearFailed;
        defer com.release(target);
        var rgba = color;
        s.device.ClearRenderTargetView(target, &rgba[0]);
    }

    /// The next frame so far, RGBA from the top left with no gaps.
    pub fn read(s: SwapChain, a: std.mem.Allocator) ![]u8 {
        const texture = try s.back();
        defer com.release(texture);
        var desc: D.D3D10_TEXTURE2D_DESC = .{};
        texture.GetDesc(&desc);
        desc.Usage = .D3D10_USAGE_STAGING;
        desc.BindFlags = 0;
        desc.CPUAccessFlags = @intCast(@backingInt(D.D3D10_CPU_ACCESS_FLAG.D3D10_CPU_ACCESS_READ));
        desc.MiscFlags = 0;
        var copy: *D.ID3D10Texture2D = undefined;
        if (!com.ok(s.device.CreateTexture2D(&desc, null, &copy))) return error.ReadFailed;
        defer com.release(copy);
        s.device.CopyResource(@ptrCast(copy), @ptrCast(texture));
        var m: D.D3D10_MAPPED_TEXTURE2D = .{};
        if (!com.ok(copy.Map(0, .D3D10_MAP_READ, 0, &m))) return error.ReadFailed;
        defer copy.Unmap(0);
        return rows.copied(a, @ptrCast(m.pData.?), m.RowPitch, desc.Width, desc.Height, false);
    }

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
