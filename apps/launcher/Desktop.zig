//! Captures the whole screen in floats by duplicating each display's output. Scales them so SDR white matches. The thread must be per-monitor DPI aware.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const window = @import("lib_window");
const gpu = @import("lib_gpu");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Dxgi = sys.Win32.Graphics.Dxgi;
const check = gpu.dxgi.check;

const Desktop = @This();

a: std.mem.Allocator,
width: u32,
height: u32,

/// Linear RGBA where SDR white is 1, from the top left with no gaps. Black outside displays.
pixels: [][4]f16,

pub const Error = gpu.Failure || error{
    /// No display there can be read, as when the PC's locked.
    NoDisplay,
};

/// How long to wait for a display's contents, in milliseconds.
const within_ms = 250;

/// The contents of `area` of the screen, or all of it. Free it with `deinit`.
pub fn read(a: std.mem.Allocator, area: ?math.Rect) Error!Desktop {
    var displays: std.ArrayList(Display) = .empty;
    defer {
        for (displays.items) |*d| d.deinit();
        displays.deinit(a);
    }
    var why: ?anyerror = null;
    try find(a, &displays, area, &why);
    if (displays.items.len == 0) {
        if (why) |err| std.log.scoped(.desktop).warn("no display can be read: {t}", .{err});
        return error.NoDisplay;
    }
    var all = displays.items[0].at;
    for (displays.items[1..]) |d| all = around(all, d.at);
    const want = if (area) |r| shared(r, all) orelse return error.NoDisplay else all;

    const out: Desktop = .{ .a = a, .width = want.width, .height = want.height, .pixels = try a.alloc([4]f16, @as(usize, want.width) * want.height) };
    errdefer out.deinit();
    @memset(out.pixels, .{ 0, 0, 0, 1 });
    var done = false;
    for (displays.items) |*d| {
        d.take(&out, want) catch |err| {
            why = err;
            continue;
        };
        done = true;
    }
    if (done) return out;
    std.log.scoped(.desktop).warn("no display can be read: {t}", .{why.?});
    return error.NoDisplay;
}

pub fn deinit(d: Desktop) void {
    d.a.free(d.pixels);
}

/// One display's output, being duplicated.
const Display = struct {
    device: *D.ID3D11Device,
    context: *D.ID3D11DeviceContext,
    copy: *Dxgi.IDXGIOutputDuplication,

    /// On the screen.
    at: math.Rect,

    turned: Turned,

    /// What its values are by, for white to be 1.
    scale: f32,

    fn init(adapter: *Dxgi.IDXGIAdapter1, output: *Dxgi.IDXGIOutput, desc: *const Dxgi.DXGI_OUTPUT_DESC) !Display {
        const make = os.module.lazy("d3d11.dll", "D3D11CreateDevice", D.D3D11CreateDevice_fn) orelse return error.Failed;
        const out5 = com.query(Dxgi.IDXGIOutput5, output) orelse return error.Failed;
        defer com.release(out5);
        var device: *D.ID3D11Device = undefined;
        var context: *D.ID3D11DeviceContext = undefined;
        try check(make(@ptrCast(adapter), .D3D_DRIVER_TYPE_UNKNOWN, sys.none(sys.Win32.Foundation.HMODULE), .{}, null, 0, D.D3D11_SDK_VERSION, &device, null, &context));
        errdefer {
            com.release(context);
            com.release(device);
        }
        var format: Dxgi.Common.DXGI_FORMAT = .DXGI_FORMAT_R16G16B16A16_FLOAT;
        var copy: *Dxgi.IDXGIOutputDuplication = undefined;
        try check(out5.DuplicateOutput1(com.unknown(device), 0, 1, &format, &copy));
        const shown = window.display.on(desc.Monitor);
        return .{
            .device = device,
            .context = context,
            .copy = copy,
            .at = rectOf(desc.DesktopCoordinates),
            .turned = switch (desc.Rotation) {
                .DXGI_MODE_ROTATION_ROTATE90 => .right,
                .DXGI_MODE_ROTATION_ROTATE180 => .over,
                .DXGI_MODE_ROTATION_ROTATE270 => .left,
                else => .not,
            },
            // An SDR display's white is 80 nits, whatever it reports
            .scale = if (shown.hdr) 80 / shown.sdr_white else 1,
        };
    }

    fn deinit(d: *Display) void {
        com.release(d.copy);
        com.release(d.context);
        com.release(d.device);
    }

    /// Into `out`, which is `want` of the screen.
    fn take(d: *Display, out: *const Desktop, want: math.Rect) Error!void {
        var read_: ?*D.ID3D11Texture2D = null;
        defer if (read_) |t| com.release(t);
        const till = os.time.nanos() + within_ms * std.time.ns_per_ms;
        // The first can be from before anything was drawn
        while (true) {
            const left = (till -| os.time.nanos()) / std.time.ns_per_ms;
            var info: Dxgi.DXGI_OUTDUPL_FRAME_INFO = .{};
            var resource: *Dxgi.IDXGIResource = undefined;
            const hr = d.copy.AcquireNextFrame(@intCast(left), &info, &resource);
            if (hr == Dxgi.DXGI_ERROR_WAIT_TIMEOUT) break;
            try check(hr);
            defer _ = d.copy.ReleaseFrame();
            defer com.release(resource);
            const texture = com.query(D.ID3D11Texture2D, resource) orelse return error.Failed;
            defer com.release(texture);
            if (read_ == null) {
                var desc: D.D3D11_TEXTURE2D_DESC = .{};
                texture.GetDesc(&desc);
                if (desc.Format != .DXGI_FORMAT_R16G16B16A16_FLOAT) return error.Failed;
                desc.Usage = .D3D11_USAGE_STAGING;
                desc.BindFlags = .{};
                desc.CPUAccessFlags = .{ .D3D11_CPU_ACCESS_READ = true };
                desc.MiscFlags = .{};
                var made: *D.ID3D11Texture2D = undefined;
                try check(d.device.CreateTexture2D(&desc, null, &made));
                read_ = made;
            }
            d.context.CopyResource(@ptrCast(read_.?), @ptrCast(texture));
            if (info.LastPresentTime != 0 or left == 0) break;
        }
        const from = read_ orelse return error.Failed;
        var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
        try check(d.context.Map(@ptrCast(from), 0, .D3D11_MAP_READ, 0, &m));
        defer d.context.Unmap(@ptrCast(from), 0);
        put(out, want, d.at, d.turned, d.scale, @ptrCast(m.pData.?), m.RowPitch);
    }
};

/// How a display is rotated.
const Turned = enum {
    not,
    right,
    over,
    left,

    /// Converts pixel `x`, `y` of a `width` by `height` display to where it is in its unrotated image.
    fn sent(t: Turned, x: usize, y: usize, width: usize, height: usize) [2]usize {
        return switch (t) {
            .not => .{ x, y },
            .right => .{ y, width - 1 - x },
            .over => .{ width - 1 - x, height - 1 - y },
            .left => .{ height - 1 - y, x },
        };
    }
};

/// Copies a display's rows, `pitch` bytes each, to its place in `out`, which covers `want` of the screen.
fn put(out: *const Desktop, want: math.Rect, at: math.Rect, turned: Turned, scale: f32, rows: [*]const u8, pitch: usize) void {
    const seen = shared(want, at) orelse return;
    for (0..seen.height) |row| {
        const y: usize = @intCast(seen.y - at.y + @as(i32, @intCast(row)));
        const x0: usize = @intCast(seen.x - at.x);
        const to = out.pixels[@as(usize, @intCast(seen.y - want.y)) * out.width + row * out.width + @as(usize, @intCast(seen.x - want.x)) ..][0..seen.width];
        for (to, 0..) |*pixel, i| {
            const x, const line = turned.sent(x0 + i, y, at.width, at.height);
            const from: *const [4]f16 = @ptrCast(@alignCast(rows + line * pitch + x * 8));
            const v: @Vector(3, f32) = .{ from[0], from[1], from[2] };
            const scaled: [3]f32 = v * @as(@Vector(3, f32), @splat(scale));
            pixel.* = .{ @floatCast(scaled[0]), @floatCast(scaled[1]), @floatCast(scaled[2]), 1 };
        }
    }
}

/// Duplicates every display in `area`.
fn find(a: std.mem.Allocator, to: *std.ArrayList(Display), area: ?math.Rect, why: *?anyerror) Error!void {
    const make = os.module.lazy("dxgi.dll", "CreateDXGIFactory1", Dxgi.CreateDXGIFactory1_fn) orelse return error.Failed;
    var out: *anyopaque = undefined;
    try check(make(@constCast(&Dxgi.IDXGIFactory1.IID), &out));
    const factory: *Dxgi.IDXGIFactory1 = @ptrCast(@alignCast(out));
    defer com.release(factory);
    var i: u32 = 0;
    while (true) : (i += 1) {
        var adapter: *Dxgi.IDXGIAdapter1 = undefined;
        if (!com.ok(factory.EnumAdapters1(i, &adapter))) return;
        defer com.release(adapter);
        var n: u32 = 0;
        while (true) : (n += 1) {
            var output: *Dxgi.IDXGIOutput = undefined;
            if (!com.ok(adapter.EnumOutputs(n, &output))) break;
            defer com.release(output);
            var desc: Dxgi.DXGI_OUTPUT_DESC = .{};
            try check(output.GetDesc(&desc));
            if (!sys.ok(desc.AttachedToDesktop)) continue;
            if (area) |r| if (shared(r, rectOf(desc.DesktopCoordinates)) == null) continue;
            try to.ensureUnusedCapacity(a, 1);
            to.appendAssumeCapacity(Display.init(adapter, output, &desc) catch |err| {
                why.* = err;
                continue;
            });
        }
    }
}

fn rectOf(r: sys.Win32.Foundation.RECT) math.Rect {
    return .{ .x = r.left, .y = r.top, .width = @intCast(r.right - r.left), .height = @intCast(r.bottom - r.top) };
}

/// The least that has both.
fn around(a: math.Rect, b: math.Rect) math.Rect {
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{ .x = x, .y = y, .width = @intCast(@max(rightOf(a), rightOf(b)) - x), .height = @intCast(@max(bottomOf(a), bottomOf(b)) - y) };
}

/// The overlap, or null if there's none.
fn shared(a: math.Rect, b: math.Rect) ?math.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    const right = @min(rightOf(a), rightOf(b));
    const bottom = @min(bottomOf(a), bottomOf(b));
    return if (right > x and bottom > y) .{ .x = x, .y = y, .width = @intCast(right - x), .height = @intCast(bottom - y) } else null;
}

fn rightOf(r: math.Rect) i32 {
    return r.x + @as(i32, @intCast(r.width));
}

fn bottomOf(r: math.Rect) i32 {
    return r.y + @as(i32, @intCast(r.height));
}

const tests = struct {
    const testing = std.testing;

    test "two displays in one picture, one turned and one brighter, and only what's wanted of them" {
        // 2 by 1, and a rotated one that's shown as 1 by 2 but sent as 2 by 1
        const first = [_][4]f16{ .{ 1, 0, 0, 0 }, .{ 2, 0, 0, 0 } };
        const second = [_][4]f16{ .{ 4, 0, 0, 0 }, .{ 8, 0, 0, 0 } };
        const at = [_]math.Rect{ .{ .x = -2, .y = 0, .width = 2, .height = 1 }, .{ .x = 0, .y = 0, .width = 1, .height = 2 } };
        const all = around(at[0], at[1]);
        try testing.expectEqual(math.Rect{ .x = -2, .y = 0, .width = 3, .height = 2 }, all);
        const right: math.Rect = .{ .x = -1, .y = 0, .width = 2, .height = 2 };
        for ([_]math.Rect{ all, right }, [_][]const f16{ &.{ 1, 2, 2, 0, 0, 4 }, &.{ 2, 2, 0, 4 } }) |want, red| {
            var pixels: [6][4]f16 = @splat(.{ 0, 0, 0, 1 });
            const out: Desktop = .{ .a = testing.failing_allocator, .width = want.width, .height = want.height, .pixels = pixels[0 .. want.width * want.height] };
            put(&out, want, at[0], .not, 1, @ptrCast(&first), 16);
            put(&out, want, at[1], .right, 0.5, @ptrCast(&second), 16);
            for (red, out.pixels) |r, p| try testing.expectEqual([4]f16{ r, 0, 0, 1 }, p);
        }
        try testing.expectEqual(null, shared(at[0], at[1]));
    }

    test "each way a display's turned is undone" {
        // As shown, 2 wide and 3 high
        for ([_]Turned{ .not, .right, .over, .left }, [_][2]usize{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } }) |t, corner| {
            try testing.expectEqual(corner, t.sent(0, 0, 2, 3));
        }
    }
};

test {
    _ = tests;
}
