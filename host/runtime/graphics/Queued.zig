//! Limits how many of the game's frames wait for the graphics card, on D3D9, D3D10 and D3D11. The render thread's, but for `letGo`.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const W = @import("wraith").Wraith;

const Queued = @This();

const com = os.com;
const D9 = os.sys.Win32.Graphics.Direct3D9;
const Dxgi = os.sys.Win32.Graphics.Dxgi;
const IUnknown = os.sys.Win32.System.Com.IUnknown;

/// The most that can be asked for.
pub const most = 3;

/// How long a frame waits at most, as a lost device never finishes.
const longest = 100 * std.time.ns_per_ms;
const nap = 300 * std.time.ns_per_us;

/// What waiting takes, for the timings.
time: ?*usage.timing.Record = null,

/// A reset can come on another thread.
lock: os.sync.Mutex = .{},
on: On = .none,

const On = union(enum) {
    none,
    dxgi: Set(Dxgi.IDXGIDevice1),
    d3d9ex: Set(D9.IDirect3DDevice9Ex),
    marks: Marks,
};

/// After each present, while the game has `device`. Null `frames` leaves it to the game.
pub fn shown(q: *Queued, device: *const W.Device, frames: ?u32) void {
    q.lock.lock();
    defer q.lock.unlock();
    const n = @min(@max(frames orelse return q.end(), 1), most);
    if (q.on == .none) q.on = begin(device) orelse return;
    switch (q.on) {
        .none => {},
        .marks => |*m| {
            const span = usage.timing.begin(q.time);
            defer _ = span.end();
            if (!m.wait(n)) q.end();
        },
        inline else => |*s| s.keep(n),
    }
}

/// Before the device is reset, or gone.
pub fn letGo(q: *Queued) void {
    q.lock.lock();
    defer q.lock.unlock();
    q.end();
}

fn end(q: *Queued) void {
    switch (q.on) {
        .none => {},
        inline else => |*x| x.end(),
    }
    q.on = .none;
}

fn begin(device: *const W.Device) ?On {
    switch (device.get() orelse return null) {
        .d3d9 => |d| {
            const at: *D9.IDirect3DDevice9 = @ptrFromInt(d.device);
            if (com.query(D9.IDirect3DDevice9Ex, at)) |ex| return .{ .d3d9ex = Set(D9.IDirect3DDevice9Ex).begin(ex) orelse return null };
            return .{ .marks = Marks.begin(at) orelse return null };
        },
        inline .d3d10, .d3d11 => |d| {
            const at: *IUnknown = @ptrFromInt(d.device);
            const one = com.query(Dxgi.IDXGIDevice1, at) orelse return null;
            return .{ .dxgi = Set(Dxgi.IDXGIDevice1).begin(one) orelse return null };
        },
        else => return null,
    }
}

/// Windows' own limit, for devices that have it.
fn Set(comptime Device: type) type {
    return struct {
        const Self = @This();

        device: *Device,

        /// The game's.
        was: u32,

        /// Takes the reference to `device`.
        fn begin(device: *Device) ?Self {
            var was: u32 = 0;
            if (com.ok(device.GetMaximumFrameLatency(&was))) return .{ .device = device, .was = was };
            _ = device.Release();
            return null;
        }

        fn keep(s: *Self, n: u32) void {
            var now: u32 = 0;
            // The game can set it too
            if (com.ok(s.device.GetMaximumFrameLatency(&now)) and now != n) _ = s.device.SetMaximumFrameLatency(n);
        }

        fn end(s: *Self) void {
            _ = s.device.SetMaximumFrameLatency(s.was);
            _ = s.device.Release();
        }
    };
}

/// For a D3D9 device without it: a mark after each frame, which the graphics card reaches as it finishes that one.
const Marks = struct {
    all: [most + 1]*D9.IDirect3DQuery9,

    /// How many frames were marked.
    count: u64 = 0,

    fn begin(device: *D9.IDirect3DDevice9) ?Marks {
        var m: Marks = .{ .all = undefined };
        for (&m.all, 0..) |*to, i| if (!com.ok(device.CreateQuery(.D3DQUERYTYPE_EVENT, to))) {
            for (m.all[0..i]) |x| _ = x.Release();
            return null;
        };
        return m;
    }

    /// Marks this frame, and waits for the one `n` before it. False if the device is lost.
    fn wait(m: *Marks, n: u32) bool {
        if (!com.ok(m.all[@intCast(m.count % m.all.len)].Issue(D9.D3DISSUE_END))) return false;
        m.count += 1;
        if (m.count <= n) return true;
        const before = m.all[@intCast((m.count - 1 - n) % m.all.len)];
        const till = os.time.nanos() + longest;
        while (true) {
            const hr = before.GetData(null, 0, D9.D3DGETDATA_FLUSH);
            if (!com.ok(hr)) return false;
            if (@backingInt(hr) == 0 or os.time.nanos() >= till) return true;
            os.thread.sleepNanos(nap);
        }
    }

    fn end(m: *Marks) void {
        for (m.all) |x| _ = x.Release();
    }
};

const tests = struct {
    const testing = std.testing;
    const devices = @import("lib_devices");

    test "D3D9 marks go before a reset, and frames never wait for one that isn't there" {
        const d: devices.d3d9.Device = try .create(.{});
        defer d.destroy();
        const device: W.Device = .of(.{ .d3d9 = .{ .device = @intFromPtr(d.device), .swapChain = 0, .isEx = false } });
        var q: Queued = .{};
        defer q.letGo();
        for (0..6) |_| q.shown(&device, 1);
        try testing.expect(q.on == .marks);
        try testing.expectEqual(6, q.on.marks.count);
        q.letGo();
        try testing.expect(d.reset(128, 96));
        q.shown(&device, 2);
        try testing.expect(q.on == .marks);
        q.shown(&device, null);
        try testing.expect(q.on == .none);
    }

    test "D3D11's own limit is put back" {
        const game: devices.d3d11.SwapChain = try .create();
        defer game.destroy();
        const one = com.query(Dxgi.IDXGIDevice1, game.device).?;
        defer _ = one.Release();
        const device: W.Device = .of(.{ .d3d11 = .{ .device = @intFromPtr(game.device), .context = 0, .swapChain = 0 } });
        var was: u32 = 0;
        try testing.expect(com.ok(one.GetMaximumFrameLatency(&was)));
        var q: Queued = .{};
        q.shown(&device, 1);
        // The game's
        _ = one.SetMaximumFrameLatency(5);
        q.shown(&device, 1);
        var now: u32 = 0;
        _ = one.GetMaximumFrameLatency(&now);
        try testing.expectEqual(1, now);
        q.shown(&device, null);
        _ = one.GetMaximumFrameLatency(&now);
        try testing.expectEqual(was, now);
    }
};

test {
    _ = tests;
}
