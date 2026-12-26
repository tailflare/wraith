//! Turns D3D8 and D3D9 fullscreen into a borderless window, by changing present parameters.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const presents = @import("root.zig");

const log = std.log.scoped(.presents);
const sys = os.sys;

/// `api`'s namespace.
fn Of(comptime api: presents.Api) type {
    return switch (api) {
        .d3d8 => sys.Win32.Graphics.Direct3D8,
        .d3d9 => sys.Win32.Graphics.Direct3D9,
        else => @compileError("no present parameters"),
    };
}

/// Makes `params` windowed, and its window, else `focus`, borderless at that size. False if unchanged.
pub fn rewrite(comptime api: presents.Api, params: *Of(api).D3DPRESENT_PARAMETERS, focus: ?window.Handle) bool {
    const D = Of(api);
    if (sys.ok(params.Windowed) or !presents.fullscreen.get().borderless) return false;
    const w = sys.opt(params.hDeviceWindow) orelse focus orelse return false;
    log.info("making its {d}x{d} fullscreen window borderless", .{ params.BackBufferWidth, params.BackBufferHeight });
    params.Windowed = sys.of(true);
    params.FullScreen_RefreshRateInHz = 0;
    if (api == .d3d8) {
        // Windowed back buffers are the desktop's format, which is 32-bit
        params.BackBufferFormat = .D3DFMT_X8R8G8B8;
        const vsync = params.FullScreen_PresentationInterval != D.D3DPRESENT_INTERVAL_IMMEDIATE;
        params.FullScreen_PresentationInterval = 0;
        // Windowed, only this swap effect waits for vsync, which some games are paced by
        if (vsync and params.MultiSampleType == .D3DMULTISAMPLE_NONE) {
            params.SwapEffect = .D3DSWAPEFFECT_COPY_VSYNC;
            params.BackBufferCount = 1;
        }
    } else switch (params.BackBufferFormat) {
        .D3DFMT_X8R8G8B8, .D3DFMT_A8R8G8B8 => {},
        // Others take converting, which not every device does
        else => params.BackBufferFormat = .D3DFMT_UNKNOWN,
    }
    _ = window.makeBorderless(w, params.BackBufferWidth, params.BackBufferHeight, .{});
    return true;
}
