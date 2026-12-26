//! The DXGI path over swap chains of our own.

const std = @import("std");
const hook = @import("host_hook");
const os = @import("lib_os");
const presents = @import("../presents/root.zig");
const dxgi = @import("presents.zig");
const handed = @import("../presents/handed.zig");

const testing = std.testing;
const sys = os.sys;
const com = os.com;
const Dxgi = sys.Win32.Graphics.Dxgi;
const Ui = sys.Win32.UI.WindowsAndMessaging;
const devices = @import("lib_devices");

/// A path that came late, recording.
const Harness = struct {
    recorder: presents.Recorder,
    path: *dxgi.Path,

    fn init(h: *Harness) !void {
        h.recorder = .{};
        h.path = try .create(testing.allocator, .of(presents.Recorder, &h.recorder));
        h.path.enable();
    }

    fn deinit(h: *Harness) void {
        gone(h.path);
    }

    fn frame(h: *Harness) presents.Frame {
        return h.recorder.last.?;
    }
};

fn gone(p: *dxgi.Path) void {
    if (!p.destroy() or !hook.deinit()) @panic("a call never left a hook");
}

fn expectFrame(f: presents.Frame, comptime api: presents.Api, s: anytype) !void {
    try testing.expectEqual(s.window, presents.windowOf(&f));
    const d = @field(f.device.get().?, @tagName(api));
    try testing.expectEqual(@intFromPtr(s.swap_chain), d.swapChain);
    try testing.expectEqual(@intFromPtr(s.device), d.device);
}

test "which API a swap chain's for" {
    const ten: devices.d3d10.SwapChain = try .create();
    defer ten.destroy();
    try testing.expectEqual(.d3d10, dxgi.apiOf(ten.swap_chain));
    const eleven: devices.d3d11.SwapChain = try .create();
    defer eleven.destroy();
    try testing.expectEqual(.d3d11, dxgi.apiOf(eleven.swap_chain));
    const twelve: devices.d3d12.SwapChain = try .create();
    defer twelve.destroy();
    try testing.expectEqual(.d3d12, dxgi.apiOf(@ptrCast(twelve.swap_chain)));
}

test "D3D11's frames and resizes, till it's destroyed" {
    const s: devices.d3d11.SwapChain = try .create();
    defer s.destroy();
    var h: Harness = undefined;
    try h.init();
    {
        defer h.deinit();
        s.present();
        s.present();
        try testing.expectEqual(1, h.recorder.attaches);
        try testing.expectEqual(2, h.recorder.frames);
        try testing.expectEqual(2, h.recorder.shown);
        try testing.expect(h.recorder.in_order);
        try expectFrame(h.frame(), .d3d11, s);
        try testing.expectEqual(@intFromPtr(s.context), h.frame().device.get().?.d3d11.context);
        try testing.expectEqual(64, h.frame().size.width);
        try testing.expect(h.frame().dpiScale >= 1 and h.frame().sdrWhite >= 80);

        try testing.expect(s.resize(128, 96));
        try testing.expectEqual(1, h.recorder.resizes);
        s.present();
        try testing.expectEqual(128, h.frame().size.width);
        try testing.expectEqual(96, h.frame().size.height);

        // Asking whether it would show isn't a frame
        _ = s.swap_chain.Present(0, .{ .DXGI_PRESENT_TEST = true });
        try testing.expectEqual(3, h.recorder.frames);
    }
    s.present();
    try testing.expectEqual(3, h.recorder.frames);
}

test "D3D10's, and one taking over its window" {
    const s: devices.d3d10.SwapChain = try .create();
    defer s.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    s.present();
    try expectFrame(h.frame(), .d3d10, s);
    try testing.expect(s.resize(128, 96));
    try testing.expectEqual(1, h.recorder.resizes);

    const next: devices.d3d11.SwapChain = try .createOn(s.window);
    defer next.destroy();
    next.present();
    try testing.expectEqual(1, h.recorder.detaches);
    try expectFrame(h.frame(), .d3d11, next);

    // Another window's isn't followed
    const elsewhere: devices.d3d11.SwapChain = try .create();
    defer elsewhere.destroy();
    elsewhere.present();
    try testing.expectEqual(2, h.recorder.attaches);
    try testing.expectEqual(2, h.recorder.frames);
}

test "D3D12's, once it's submitted on its queue" {
    const s: devices.d3d12.SwapChain = try .create();
    defer s.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    s.present();
    try testing.expectEqual(0, h.recorder.attaches);
    s.present();
    s.submit();
    var parameters: Dxgi.DXGI_PRESENT_PARAMETERS = .{};
    _ = s.swap_chain.Present1(0, .{}, &parameters);
    try testing.expectEqual(1, h.recorder.attaches);
    try testing.expectEqual(2, h.recorder.frames);
    try expectFrame(h.frame(), .d3d12, s);
    try testing.expectEqual(@intFromPtr(s.queue), h.frame().device.get().?.d3d12.queue);

    s.waitIdle();
    const count = devices.d3d12.SwapChain.buffer_count;
    var nodes: [count]u32 = @splat(1);
    var queues: [count]*sys.Win32.System.Com.IUnknown = @splat(com.unknown(s.queue));
    try testing.expect(com.ok(s.swap_chain.ResizeBuffers1(count, 128, 96, .DXGI_FORMAT_UNKNOWN, 0, &nodes[0], &queues[0])));
    try testing.expectEqual(1, h.recorder.resizes);
    try testing.expect(s.resize(64, 64));
    try testing.expectEqual(2, h.recorder.resizes);
}

test "the color space goes by the format, what the game set and what its plugin says" {
    const s: devices.d3d12.SwapChain = try .create();
    defer s.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    s.present();
    s.present();
    try testing.expectEqual(.srgb, h.frame().colorSpace);
    try testing.expect(s.reformat(0, 0, .DXGI_FORMAT_R16G16B16A16_FLOAT));
    s.present();
    try testing.expectEqual(.scrgb, h.frame().colorSpace);
    try testing.expectEqualStrings("R16G16B16A16_FLOAT", h.frame().format.slice());
    try testing.expect(std.mem.startsWith(u8, h.frame().presents.slice(), "FLIP_"));
    try testing.expect(h.frame().buffers >= 2 and h.frame().gpu.len > 0);

    try testing.expect(s.reformat(0, 0, .DXGI_FORMAT_R10G10B10A2_UNORM));
    s.present();
    try testing.expectEqual(.srgb, h.frame().colorSpace);
    presents.color_space_hint.set(.hdr10);
    defer presents.color_space_hint.set(null);
    s.present();
    try testing.expectEqual(.hdr10, h.frame().colorSpace);

    // What the game sets wins. Not every display has HDR10
    try testing.expect(com.ok(s.swap_chain.SetColorSpace1(.DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709)));
    s.present();
    try testing.expectEqual(.srgb, h.frame().colorSpace);
    if (com.ok(s.swap_chain.SetColorSpace1(.DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020))) {
        s.present();
        try testing.expectEqual(.hdr10, h.frame().colorSpace);
    }
}

test "swap chains are hooked as they're made, without any of ours" {
    _ = try os.module.systemBase("dxgi.dll");
    var recorder: presents.Recorder = .{};
    const p: *dxgi.Path = try .createEarly(testing.allocator, .of(presents.Recorder, &recorder));
    defer gone(p);
    p.enable();
    try testing.expect(!p.watching());

    // Through D3D11's own factory
    const eleven: devices.d3d11.SwapChain = try .create();
    defer eleven.destroy();
    try testing.expect(p.watching());
    eleven.present();
    try testing.expectEqual(1, recorder.attaches);
    try testing.expectEqual(.d3d11, recorder.last.?.device.tag);

    // Through `CreateSwapChainForHwnd`. 10 bits means SDR until set otherwise
    const twelve: devices.d3d12.SwapChain = try .create();
    defer twelve.destroy();
    twelve.present();
    try testing.expectEqual(1, recorder.attaches);
}

test "fullscreen is a borderless window it's told is fullscreen, and back" {
    const eleven: devices.d3d11.SwapChain = try .create();
    defer eleven.destroy();
    try borderlessAndBack(eleven);
    const twelve: devices.d3d12.SwapChain = try .create();
    defer twelve.destroy();
    try borderlessAndBack(twelve);
}

fn borderlessAndBack(s: anytype) !void {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const style = Ui.GetWindowLongW(s.window, .GWL_STYLE);
    try testing.expect(com.ok(s.swap_chain.SetFullscreenState(sys.of(true), null)));
    var on = sys.of(false);
    try testing.expect(com.ok(s.swap_chain.GetFullscreenState(&on, null)) and sys.ok(on));
    try testing.expect(@as(Ui.WINDOW_STYLE, @bitCast(Ui.GetWindowLongW(s.window, .GWL_STYLE))).WS_POPUP);
    s.present();
    s.present();
    try testing.expect(!h.frame().fullscreen);

    try testing.expect(com.ok(s.swap_chain.SetFullscreenState(sys.of(false), null)));
    try testing.expect(com.ok(s.swap_chain.GetFullscreenState(&on, null)) and !sys.ok(on));
    try testing.expectEqual(style, Ui.GetWindowLongW(s.window, .GWL_STYLE));
}

test "a swap chain told it's fullscreen still is to the next runtime, its color space known" {
    const s: devices.d3d11.SwapChain = try .create();
    defer s.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const style = Ui.GetWindowLongW(s.window, .GWL_STYLE);
    try testing.expect(com.ok(s.swap_chain.SetFullscreenState(sys.of(true), null)));
    s.present();
    h.path = try handed.reloaded(h.path, .of(presents.Recorder, &h.recorder));
    h.path.enable();
    var on = sys.of(false);
    try testing.expect(com.ok(s.swap_chain.GetFullscreenState(&on, null)) and sys.ok(on));
    s.present();
    try testing.expectEqual(2, h.recorder.attaches);
    try testing.expect(!h.frame().fullscreen);
    // Restores its window to before the first
    try testing.expect(com.ok(s.swap_chain.SetFullscreenState(sys.of(false), null)));
    try testing.expectEqual(style, Ui.GetWindowLongW(s.window, .GWL_STYLE));
}

test "our own windows are never the game's" {
    const ours: devices.d3d11.SwapChain = try .create();
    defer ours.destroy();
    try presents.our_windows.add(testing.allocator, ours.window);
    defer presents.our_windows.remove(testing.allocator, ours.window);
    const game: devices.d3d11.SwapChain = try .create();
    defer game.destroy();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    ours.present();
    try testing.expectEqual(0, h.recorder.attaches);
    game.present();
    try expectFrame(h.frame(), .d3d11, game);
}

test "a window of ours that's presented meanwhile doesn't say the game's frame is shown" {
    const ours: devices.d3d11.SwapChain = try .create();
    defer ours.destroy();
    try presents.our_windows.add(testing.allocator, ours.window);
    defer presents.our_windows.remove(testing.allocator, ours.window);
    const game: devices.d3d11.SwapChain = try .create();
    defer game.destroy();
    const Between = struct {
        const Between = @This();

        ours: *const devices.d3d11.SwapChain,
        counts: presents.Recorder = .{},
        early: bool = false,

        pub fn onAttach(b: *Between, f: *const presents.Frame) void {
            b.counts.onAttach(f);
        }

        pub fn onFrame(b: *Between, f: *const presents.Frame) void {
            b.counts.onFrame(f);
            const t = std.Thread.spawn(.{}, devices.d3d11.SwapChain.present, .{b.ours.*}) catch unreachable;
            t.join();
            if (b.counts.shown == b.counts.frames) b.early = true;
        }

        pub fn onShown(b: *Between, f: *const presents.Frame) void {
            b.counts.onShown(f);
        }

        pub fn onResize(b: *Between, f: *const presents.Frame) void {
            b.counts.onResize(f);
        }

        pub fn onDetach(b: *Between, f: *const presents.Frame) void {
            b.counts.onDetach(f);
        }
    };
    var between: Between = .{ .ours = &ours };
    const path: *dxgi.Path = try .create(testing.allocator, .of(Between, &between));
    defer gone(path);
    path.enable();
    for (0..3) |_| game.present();
    try testing.expectEqual(3, between.counts.frames);
    try testing.expectEqual(3, between.counts.shown);
    try testing.expect(!between.early);
}

test "ours isn't made while the game makes one, nor after" {
    var recorder: presents.Recorder = .{};
    const p: *dxgi.Path = try .createEarly(testing.allocator, .of(presents.Recorder, &recorder));
    defer gone(p);
    p.enable();
    const Other = struct {
        done: os.sync.Signal = .{},

        fn run(x: *@This(), path: *dxgi.Path) void {
            path.probe() catch {};
            x.done.set();
        }
    };
    var other: Other = .{};
    p.making.lockShared();
    const thread = try std.Thread.spawn(.{}, Other.run, .{ &other, p });
    const early = other.done.wait(50);
    const hooked = p.watching();
    p.making.unlockShared();
    thread.join();
    try testing.expect(!early and !hooked);
    try testing.expect(p.watching());

    // The game's come first now, and still through
    const s: devices.d3d11.SwapChain = try .create();
    defer s.destroy();
    s.present();
    try testing.expectEqual(1, recorder.attaches);
}
