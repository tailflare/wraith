//! A game for boot tests. Runs until killed, and imports `version.dll` so a proxy loads.
//!
//! - `--exits <ms>` ends it after that long.
//! - `--draws` draws with D3D11.
//! - `--shows [api]` draws in a window with any API in `Game.Api`.
//! - `--fullscreen` goes fullscreen and shows whether it thinks it still is.
//! - `--opens` makes a hidden window once the event `Local\Wraith.Opens.<pid>` is set.
//! - `--wraith-first` exits unless Wraith loaded before its own code ran.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const devices = @import("lib_devices");
const Game = devices.Game;

/// Std's would take a crash before Wraith.
pub const std_options: std.Options = .{ .enable_segfault_handler = false };

extern "version" fn GetFileVersionInfoSizeW(path: [*:0]const u16, handle: ?*u32) callconv(.winapi) u32;

/// Imported by `game_dxgi`, as many games do, so Wraith hooks it before our own code runs.
extern "dxgi" fn CreateDXGIFactory1(iid: *const anyopaque, out: *?*anyopaque) callconv(.winapi) i32;

/// Something to look at in tools, as `game_x64.exe!car`. Drives while drawing.
export var car: Car = .{};

const Car = extern struct {
    speed: f32 = 0,
    top_speed: f32 = 112,
    gear: u32 = 1,
    laps: u32 = 0,
    position: [3]f32 = @splat(0),
    wheels: [4]f32 = @splat(0),

    noinline fn drive(c: *volatile Car, seconds: f32) void {
        if (c.speed < c.top_speed) c.speed += 9.5 * seconds else c.lap();
        c.gear = 1 + @as(u32, @trunc(c.speed / 20));
        c.position[0] += c.speed * seconds;
        for (&c.wheels) |*w| w.* += c.speed * seconds / 0.3;
    }

    noinline fn lap(c: *volatile Car) void {
        c.laps += 1;
        c.speed = 0;
    }
};

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    if (@import("options").imports_dxgi) std.mem.doNotOptimizeAway(&CreateDXGIFactory1);
    if (GetFileVersionInfoSizeW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll"), null) == 0) return error.NotForwarded;
    const flag = args.next() orelse "";
    if (std.mem.eql(u8, flag, "--exits")) return os.thread.sleepMs(try std.fmt.parseInt(u32, args.next() orelse "0", 10));
    if (std.mem.eql(u8, flag, "--wraith-first") and !try wraithIn()) return;
    if (std.mem.eql(u8, flag, "--opens")) try open();
    const shows = std.mem.eql(u8, flag, "--shows");
    const fullscreen = std.mem.eql(u8, flag, "--fullscreen");
    if (shows or fullscreen or std.mem.eql(u8, flag, "--draws")) {
        const api = if (shows) args.next() else null;
        var game: Game = try .create(if (api) |name| std.meta.stringToEnum(Game.Api, name) orelse return error.UnknownApi else .d3d11);
        if (shows) {
            try startMono(init.arena.allocator());
            try show(&game);
        }
        if (fullscreen) _ = game.on.d3d11.swap_chain.SetFullscreenState(os.sys.of(true), null);
        while (true) {
            window.pump();
            car.drive(0.005);
            // A dusk sky, so the overlay stands out
            try game.paint(.{ 0.45, 0.32, 0.45, 1 });
            try game.present();
            if (fullscreen) try tellTitle(game.on.d3d11);
            os.thread.sleepMs(5);
        }
    }
    while (true) os.thread.sleepMs(1000);
}

fn open() !void {
    const Win32 = os.sys.Win32;
    const W = Win32.UI.WindowsAndMessaging;
    var buf: [64]u8 = undefined;
    var name: [64:0]u16 = @splat(0);
    _ = try std.unicode.utf8ToUtf16Le(&name, try std.fmt.bufPrint(&buf, "Local\\Wraith.Opens.{d}", .{std.os.windows.GetCurrentProcessId()}));
    const event = os.sys.opt(Win32.System.Threading.CreateEventW(null, os.sys.of(true), os.sys.of(false), &name)) orelse return error.NoEvent;
    _ = Win32.System.Threading.WaitForSingleObject(event, std.math.maxInt(u32));
    const made = W.CreateWindowExW(.{}, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), null, .{}, 0, 0, 64, 64, os.sys.none(Win32.Foundation.HWND), os.sys.none(W.HMENU), @fromBackingInt(@intCast(os.module.mainBase())), null);
    if (os.sys.isNull(made)) return error.NoWindow;
}

/// Starts our fake Mono, if it's beside the exe.
fn startMono(a: std.mem.Allocator) !void {
    const exe = try os.Library.pathAlloc(null, a);
    const arch = if (@sizeOf(usize) == 8) "x64" else "x86";
    const path = try std.fs.path.join(a, &.{ std.fs.path.dirname(exe).?, "mono_" ++ arch, "mono-2.0-bdwgc.dll" });
    const mono = os.Library.open(a, path) catch return;
    if (mono.find(*const fn () callconv(.c) void, "fake_start")) |start| start();
}

/// At the top left of the screen, over everything.
fn show(game: *Game) !void {
    const W = os.sys.Win32.UI.WindowsAndMessaging;
    const w = game.handle();
    // Its class lets the mouse through without this, `SS_NOTIFY`
    _ = window.setLong(w, .GWL_STYLE, window.getLong(w, .GWL_STYLE) | 0x100);
    if (!window.setSize(w, .{ .width = 1280, .height = 800 })) return error.NoWindow;
    // In front even where Windows won't make it active
    _ = W.SetWindowPos(w, W.HWND_TOPMOST, 0, 0, 0, 0, .{ .SWP_NOMOVE = true, .SWP_NOSIZE = true });
    try game.fit();
    _ = W.ShowWindow(w, .SW_SHOW);
    _ = W.SetForegroundWindow(w);
}

fn tellTitle(drawn: devices.d3d11.SwapChain) !void {
    var on = os.sys.of(false);
    _ = drawn.swap_chain.GetFullscreenState(&on, null);
    var buf: [64]u8 = undefined;
    var wide: [64:0]u16 = @splat(0);
    const title = try std.fmt.bufPrint(&buf, "{s} {d}", .{ if (os.sys.ok(on)) "fullscreen" else "windowed", std.os.windows.GetCurrentProcessId() });
    _ = try std.unicode.utf8ToUtf16Le(&wide, title);
    _ = os.sys.Win32.UI.WindowsAndMessaging.SetWindowTextW(drawn.window, &wide);
}

fn wraithIn() !bool {
    var ms = try os.process.Modules.init(std.os.windows.GetCurrentProcessId());
    defer ms.deinit();
    while (ms.next()) |name| if (std.ascii.startsWithIgnoreCase(name, "wraith_")) return true;
    return false;
}
