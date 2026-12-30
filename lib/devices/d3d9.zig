//! Our own D3D9 device, for finding its methods and for tests.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const rows = @import("rows.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D9;

pub const Device = struct {
    window: window.Handle,
    owns_window: bool,
    d3d: *D.IDirect3D9,
    device: *D.IDirect3DDevice9,

    pub const Options = struct {
        /// An `IDirect3DDevice9Ex`.
        ex: bool = false,

        /// The `d3d9.dll` to make it with. Null is the one loaded, or Windows'.
        dll: ?usize = null,
    };

    pub fn create(options: Options) !Device {
        const w = try window.createHidden();
        errdefer window.destroy(w);
        var d = try createOn(w, options);
        d.owns_window = true;
        return d;
    }

    /// For `w`, which it leaves be. On the GPU, or one that draws nothing.
    pub fn createOn(w: window.Handle, options: Options) !Device {
        const dll = options.dll orelse os.module.findBase("d3d9.dll") orelse try os.module.systemBase("d3d9.dll");
        const d3d: *D.IDirect3D9 = if (options.ex) blk: {
            const make: D.Direct3DCreate9Ex_fn = @ptrFromInt(os.module.findExport(dll, "Direct3DCreate9Ex") orelse return error.NoD3D9);
            var ex: *D.IDirect3D9Ex = undefined;
            if (!com.ok(make(D.D3D_SDK_VERSION, &ex))) return error.NoD3D9;
            break :blk @ptrCast(ex);
        } else blk: {
            const make: D.Direct3DCreate9_fn = @ptrFromInt(os.module.findExport(dll, "Direct3DCreate9") orelse return error.NoD3D9);
            break :blk make(D.D3D_SDK_VERSION) orelse return error.NoD3D9;
        };
        errdefer _ = d3d.Release();

        const behavior = D.D3DCREATE_SOFTWARE_VERTEXPROCESSING | D.D3DCREATE_FPU_PRESERVE;
        for ([_]D.D3DDEVTYPE{ .D3DDEVTYPE_HAL, .D3DDEVTYPE_NULLREF }) |kind| {
            var params = paramsFor(w, 64, 64);
            var device: *D.IDirect3DDevice9 = undefined;
            const hr = if (options.ex)
                @as(*D.IDirect3D9Ex, @ptrCast(d3d)).CreateDeviceEx(D.D3DADAPTER_DEFAULT, kind, w, behavior, &params, null, @ptrCast(&device))
            else
                d3d.CreateDevice(D.D3DADAPTER_DEFAULT, kind, w, behavior, &params, &device);
            if (com.ok(hr)) return .{ .window = w, .owns_window = false, .d3d = d3d, .device = device };
        }
        return error.CreateDeviceFailed;
    }

    pub fn destroy(d: Device) void {
        _ = d.device.Release();
        _ = d.d3d.Release();
        if (d.owns_window) window.destroy(d.window);
    }

    /// For `gpu.read` and `render.Painter`.
    pub fn handles(d: Device) struct { device: usize, swapChain: usize } {
        var chain: *D.IDirect3DSwapChain9 = undefined;
        _ = d.device.GetSwapChain(0, &chain);
        defer com.release(chain);
        return .{ .device = @intFromPtr(d.device), .swapChain = @intFromPtr(chain) };
    }

    /// Every pixel of its next frame `color`.
    pub fn paint(d: Device, color: [4]f32) !void {
        var argb: u32 = 0;
        for ([_]usize{ 3, 0, 1, 2 }) |i| argb = (argb << 8) | @as(u32, @intFromFloat(@round(color[i] * 255)));
        if (!com.ok(d.device.Clear(0, null, D.D3DCLEAR_TARGET, argb, 1, 0))) return error.ClearFailed;
    }

    /// The next frame so far, RGBA from the top left with no gaps.
    pub fn read(d: Device, a: std.mem.Allocator) ![]u8 {
        var back: *D.IDirect3DSurface9 = undefined;
        if (!com.ok(d.device.GetBackBuffer(0, 0, .D3DBACKBUFFER_TYPE_MONO, &back))) return error.NoBackBuffer;
        defer com.release(back);
        var desc: D.D3DSURFACE_DESC = .{};
        _ = back.GetDesc(&desc);
        var copy: *D.IDirect3DSurface9 = undefined;
        if (!com.ok(d.device.CreateOffscreenPlainSurface(desc.Width, desc.Height, desc.Format, .D3DPOOL_SYSTEMMEM, &copy, null))) return error.ReadFailed;
        defer com.release(copy);
        if (!com.ok(d.device.GetRenderTargetData(back, copy))) return error.ReadFailed;
        var locked: D.D3DLOCKED_RECT = .{};
        if (!com.ok(copy.LockRect(&locked, null, D.D3DLOCK_READONLY))) return error.ReadFailed;
        defer _ = copy.UnlockRect();
        return rows.copied(a, @ptrCast(locked.pBits.?), @intCast(locked.Pitch), desc.Width, desc.Height, true);
    }

    /// Through whatever's hooked it.
    pub fn present(d: Device) bool {
        return com.ok(d.device.Present(null, null, sys.none(window.Handle), null));
    }

    /// False if something still holds resources from its default pool.
    pub fn reset(d: Device, width: u32, height: u32) bool {
        var params = paramsFor(d.window, width, height);
        return com.ok(d.device.Reset(&params));
    }
};

/// Windowed on `w`.
pub fn paramsFor(w: window.Handle, width: u32, height: u32) D.D3DPRESENT_PARAMETERS {
    return .{
        .BackBufferWidth = width,
        .BackBufferHeight = height,
        .BackBufferCount = 1,
        .SwapEffect = .D3DSWAPEFFECT_DISCARD,
        .hDeviceWindow = w,
        .Windowed = sys.of(true),
        .PresentationInterval = @bitCast(D.D3DPRESENT_INTERVAL_IMMEDIATE),
    };
}

const tests = struct {
    test "presents and resets" {
        for ([_]bool{ false, true }) |ex| {
            const d: Device = try .create(.{ .ex = ex });
            defer d.destroy();
            try std.testing.expect(d.present());
            try std.testing.expect(d.reset(128, 96));
            try std.testing.expect(d.present());
        }
    }
};

test {
    _ = tests;
}
