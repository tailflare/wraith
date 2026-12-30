//! Our own D3D8 device, for finding its methods and for tests. Only x86, like Windows' d3d8.dll.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const rows = @import("rows.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D8;

pub const Device = struct {
    window: window.Handle,
    owns_window: bool,
    d3d: *D.IDirect3D8,
    device: *D.IDirect3DDevice8,

    /// What windowed back buffers have to be, the desktop's.
    format: D.D3DFORMAT,

    /// Uses `dll`, or the loaded `d3d8.dll`, or Windows'.
    pub fn create(dll: ?usize) !Device {
        const w = try window.createHidden();
        errdefer window.destroy(w);
        var d = try createOn(w, dll);
        d.owns_window = true;
        return d;
    }

    /// For `w`, which it leaves be. On the GPU, or the reference device.
    pub fn createOn(w: window.Handle, dll: ?usize) !Device {
        const base = dll orelse os.module.findBase("d3d8.dll") orelse try os.module.systemBase("d3d8.dll");
        const make: D.Direct3DCreate8_fn = @ptrFromInt(os.module.findExport(base, "Direct3DCreate8") orelse return error.NoD3D8);
        const d3d = make(D.D3D_SDK_VERSION) orelse return error.NoD3D8;
        errdefer _ = d3d.Release();
        var mode: D.D3DDISPLAYMODE = .{};
        if (!com.ok(d3d.GetAdapterDisplayMode(D.D3DADAPTER_DEFAULT, &mode))) return error.CreateDeviceFailed;
        var d: Device = .{ .window = w, .owns_window = false, .d3d = d3d, .device = undefined, .format = @fromBackingInt(@bitCast(@backingInt(mode.Format))) };

        const behavior = D.D3DCREATE_SOFTWARE_VERTEXPROCESSING | D.D3DCREATE_FPU_PRESERVE;
        for ([_]D.D3DDEVTYPE{ .D3DDEVTYPE_HAL, .D3DDEVTYPE_REF }) |kind| {
            var params = paramsFor(w, 64, 64, d.format);
            if (com.ok(d3d.CreateDevice(D.D3DADAPTER_DEFAULT, kind, w, behavior, &params, &d.device))) return d;
        }
        return error.CreateDeviceFailed;
    }

    pub fn destroy(d: Device) void {
        _ = d.device.Release();
        _ = d.d3d.Release();
        if (d.owns_window) window.destroy(d.window);
    }

    /// For `gpu.read` and `render.Painter`.
    pub fn handles(d: Device) struct { device: usize } {
        return .{ .device = @intFromPtr(d.device) };
    }

    /// Every pixel of its next frame `color`.
    pub fn paint(d: Device, color: [4]f32) !void {
        var argb: u32 = 0;
        for ([_]usize{ 3, 0, 1, 2 }) |i| argb = (argb << 8) | @as(u32, @intFromFloat(@round(color[i] * 255)));
        if (!com.ok(d.device.Clear(0, null, D.D3DCLEAR_TARGET, argb, 1, 0))) return error.ClearFailed;
    }

    /// The next frame so far, RGBA from the top left with no gaps.
    pub fn read(d: Device, a: std.mem.Allocator) ![]u8 {
        var back: *D.IDirect3DSurface8 = undefined;
        if (!com.ok(d.device.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &back))) return error.NoBackBuffer;
        defer com.release(back);
        var desc: D.D3DSURFACE_DESC = .{};
        _ = back.GetDesc(&desc);
        var copy: *D.IDirect3DSurface8 = undefined;
        if (!com.ok(d.device.CreateImageSurface(desc.Width, desc.Height, desc.Format, &copy))) return error.ReadFailed;
        defer com.release(copy);
        if (!com.ok(d.device.CopyRects(back, null, 0, copy, null))) return error.ReadFailed;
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
        var params = paramsFor(d.window, width, height, d.format);
        return com.ok(d.device.Reset(&params));
    }
};

/// Windowed on `w`.
pub fn paramsFor(w: window.Handle, width: u32, height: u32, format: D.D3DFORMAT) D.D3DPRESENT_PARAMETERS {
    return .{
        .BackBufferWidth = width,
        .BackBufferHeight = height,
        .BackBufferFormat = format,
        .BackBufferCount = 1,
        .SwapEffect = .D3DSWAPEFFECT_DISCARD,
        .hDeviceWindow = w,
        .Windowed = sys.of(true),
    };
}

const tests = struct {
    const builtin = @import("builtin");

    test "presents and resets" {
        if (builtin.cpu.arch != .x86) return error.SkipZigTest;
        const d: Device = try .create(null);
        defer d.destroy();
        try std.testing.expect(d.present());
        try std.testing.expect(d.reset(128, 96));
        try std.testing.expect(d.present());
    }
};

test {
    _ = tests;
}
