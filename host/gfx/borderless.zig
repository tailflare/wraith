//! Turns D3D8 and D3D9 fullscreen into a borderless window, by changing present parameters. Fakes an alt-tab for devices already in fullscreen.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const gfx = @import("root.zig");

const log = std.log.scoped(.gfx);
const sys = os.sys;
const WM_ACTIVATEAPP = sys.Win32.UI.WindowsAndMessaging.WM_ACTIVATEAPP;

/// `api`'s namespace.
fn Of(comptime api: gfx.Api) type {
    return switch (api) {
        .d3d8 => sys.Win32.Graphics.Direct3D8,
        .d3d9 => sys.Win32.Graphics.Direct3D9,
        else => @compileError("no present parameters"),
    };
}

/// Makes `params` windowed, and the window borderless at that size. `focus` is the window if `params` has none. False if unchanged.
pub fn rewrite(comptime api: gfx.Api, params: *Of(api).D3DPRESENT_PARAMETERS, focus: ?window.Handle) bool {
    const D = Of(api);
    if (sys.ok(params.Windowed) or !gfx.fullscreen.get().borderless) return false;
    const w = sys.opt(params.hDeviceWindow) orelse focus orelse return false;
    log.info("making its {d}x{d} fullscreen window borderless", .{ params.BackBufferWidth, params.BackBufferHeight });
    params.Windowed = sys.of(true);
    params.FullScreen_RefreshRateInHz = 0;
    if (api == .d3d8) {
        // Windowed back buffers are the desktop's format, 32-bit nowadays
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

/// How long a game gets to reset its device once it's told it's lost.
const give_up_ns = 5 * std.time.ns_per_s;

/// Fakes an alt-tab so a fullscreen D3D9 device gets reset as borderless: deactivate, device lost, reset, activate. Render thread.
pub const Loss = struct {
    /// The device that seems lost, 0 for none.
    device: usize = 0,
    window: window.Handle = sys.none(window.Handle),
    since: u64 = 0,

    /// The last it was acted out for, so each is tried once.
    tried: usize = 0,

    /// Starts one if `device` is fullscreen and `gfx.fullscreen` allows it. Call each frame, as plugins may allow it later.
    pub fn check(l: *Loss, device: *anyopaque, w: window.Handle, fullscreen: bool) void {
        const at = @intFromPtr(device);
        if (!fullscreen or l.tried == at or l.device != 0) return;
        const how = gfx.fullscreen.get();
        if (!how.borderless or !how.resetLate) return;
        log.info("its device is fullscreen, so sending a fake alt-tab to make it reset", .{});
        l.* = .{ .device = at, .window = w, .since = os.time.nanos(), .tried = at };
        window.passing_activation.store(true, .release);
        _ = window.post(w, WM_ACTIVATEAPP, 0, 0);
    }

    /// Whether `device` should look lost, going by its presents and cooperative level.
    pub fn lost(l: *Loss, device: *anyopaque) bool {
        if (l.device != @intFromPtr(device)) return false;
        if (os.time.nanos() -| l.since < give_up_ns) return true;
        log.info("the game didn't reset its device, so it stays fullscreen", .{});
        l.end();
        return false;
    }

    /// Once the game's reset `device`.
    pub fn reset(l: *Loss, device: *anyopaque) void {
        if (l.device != @intFromPtr(device)) return;
        log.info("the game reset its device", .{});
        l.end();
    }

    /// Nothing seems lost any more.
    pub fn end(l: *Loss) void {
        if (l.device == 0) return;
        l.device = 0;
        _ = window.post(l.window, WM_ACTIVATEAPP, 1, 0);
        window.passing_activation.store(false, .release);
    }
};

test "an alt-tab's acted out once for a device, and only if it's asked for" {
    const w = try window.createHidden();
    defer window.destroy(w);
    var device: u32 = 0;
    var l: Loss = .{};
    l.check(&device, w, true);
    try std.testing.expect(!l.lost(&device));

    gfx.fullscreen.set(.{ .resetLate = true });
    defer gfx.fullscreen.set(.{});
    l.check(&device, w, false);
    try std.testing.expect(!l.lost(&device));
    l.check(&device, w, true);
    try std.testing.expect(l.lost(&device));
    try std.testing.expect(window.passing_activation.load(.acquire));
    l.reset(&device);
    try std.testing.expect(!l.lost(&device));
    try std.testing.expect(!window.passing_activation.load(.acquire));
    l.check(&device, w, true);
    try std.testing.expect(!l.lost(&device));
}
