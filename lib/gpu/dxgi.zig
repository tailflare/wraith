//! What D3D10, D3D11 and D3D12 have in common.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const Live = @import("Live.zig");

const sys = os.sys;
const com = os.com;
const Error = root.Error;
const Dxgi = sys.Win32.Graphics.Dxgi;
const HRESULT = sys.Win32.Foundation.HRESULT;

pub fn check(hr: HRESULT) root.Error!void {
    if (os.com.ok(hr)) return;
    const lost = [_]HRESULT{ Dxgi.DXGI_ERROR_DEVICE_REMOVED, Dxgi.DXGI_ERROR_DEVICE_RESET, Dxgi.DXGI_ERROR_DEVICE_HUNG };
    return for (lost) |l| {
        if (hr == l) break error.DeviceLost;
    } else error.Failed;
}

/// A view that encodes to sRGB when drawn on.
pub fn encodes(format: Dxgi.Common.DXGI_FORMAT) bool {
    return switch (format) {
        .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, .DXGI_FORMAT_B8G8R8A8_UNORM_SRGB => true,
        else => false,
    };
}

/// `format`, without decoding it when it's read.
pub fn plain(format: Dxgi.Common.DXGI_FORMAT) Dxgi.Common.DXGI_FORMAT {
    return switch (format) {
        .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB => .DXGI_FORMAT_R8G8B8A8_UNORM,
        .DXGI_FORMAT_B8G8R8A8_UNORM_SRGB => .DXGI_FORMAT_B8G8R8A8_UNORM,
        else => |f| f,
    };
}

/// False if another device has it.
pub fn takeNow(mutex: *Dxgi.IDXGIKeyedMutex) Error!bool {
    const hr = mutex.AcquireSync(0, 0);
    try check(hr);
    // Finding it taken isn't a failure either
    return @backingInt(hr) == 0;
}

/// A `Live`'s textures, `T`, for APIs with a shared lock on each texture, so the GPU finishes with one before another device uses it.
pub fn Locked(comptime T: type) type {
    return struct {
        const Self = @This();

        textures: [places]Texture,
        given: Live.Given,
        last: u8 = 0,

        /// Copied since `arrived`.
        copied: ?Live.Arrived = null,

        /// The newest, one being read and one to copy to.
        const places = 3;

        pub const Texture = struct {
            texture: *T,
            mutex: *Dxgi.IDXGIKeyedMutex,

            fn deinit(t: Texture) void {
                com.release(t.mutex);
                com.release(t.texture);
            }
        };

        /// `with.texture()` makes each.
        pub fn init(with: anytype) Error!Self {
            var s: Self = .{ .textures = undefined, .given = .init() };
            var n: usize = 0;
            errdefer for (s.textures[0..n]) |t| t.deinit();
            while (n < places) : (n += 1) {
                const texture: *T = try with.texture();
                errdefer com.release(texture);
                const resource = com.query(Dxgi.IDXGIResource, texture) orelse return error.Failed;
                defer com.release(resource);
                var handle: sys.Win32.Foundation.HANDLE = undefined;
                try check(resource.GetSharedHandle(&handle));
                s.given.handles[n] = @bitCast(@backingInt(handle));
                s.textures[n] = .{ .texture = texture, .mutex = com.query(Dxgi.IDXGIKeyedMutex, texture) orelse return error.Failed };
            }
            return s;
        }

        pub fn deinit(s: *Self) void {
            for (s.textures) |t| t.deinit();
        }

        /// Takes one to copy to until `done`, or null if all but the newest are being read.
        pub fn take(s: *Self) Error!?*T {
            for (1..places) |i| {
                const p: u8 = @intCast((s.last + i) % places);
                if (!try takeNow(s.textures[p].mutex)) continue;
                s.last = p;
                return s.textures[p].texture;
            }
            return null;
        }

        pub fn done(s: *Self, sent: Live.Sent) void {
            _ = s.textures[s.last].mutex.ReleaseSync(0);
            s.copied = .{ .place = s.last, .sent = sent };
        }

        pub fn arrived(s: *Self) ?Live.Arrived {
            defer s.copied = null;
            return s.copied;
        }
    };
}

/// Measures GPU time, one piece of work at a time. `Api` provides `Query`, `Apart` and how to make, begin, end and read one.
pub fn Timer(comptime Api: type) type {
    return struct {
        const Self = @This();

        /// Whether the two can be told apart, then from and to.
        queries: [3]*Api.Query,
        waiting: bool = false,

        pub fn init(on: Api) Error!Self {
            var t: Self = .{ .queries = undefined };
            var n: usize = 0;
            errdefer for (t.queries[0..n]) |q| com.release(q);
            while (n < t.queries.len) : (n += 1) try check(on.make(n == 0, &t.queries[n]));
            return t;
        }

        pub fn deinit(t: *Self) void {
            for (t.queries) |q| com.release(q);
        }

        /// False if the last isn't known yet.
        pub fn begin(t: *Self, on: Api) bool {
            if (t.waiting) return false;
            on.begin(t.queries[0]);
            on.end(t.queries[1]);
            return true;
        }

        pub fn end(t: *Self, on: Api) void {
            on.end(t.queries[2]);
            on.end(t.queries[0]);
            t.waiting = true;
        }

        /// In nanoseconds, once each time it's known.
        pub fn read(t: *Self, on: Api) ?u64 {
            if (!t.waiting) return null;
            var by: Api.Apart = .{};
            var from: u64 = 0;
            var to: u64 = 0;
            if (!given(on, t.queries[0], &by) or !given(on, t.queries[1], &from) or !given(on, t.queries[2], &to)) return null;
            t.waiting = false;
            if (sys.ok(by.Disjoint) or by.Frequency == 0) return null;
            return @intCast(@as(u128, to -| from) * std.time.ns_per_s / by.Frequency);
        }

        fn given(on: Api, query: *Api.Query, out: anytype) bool {
            // Without sending the game's work off early
            return @backingInt(on.get(query, out, @sizeOf(@TypeOf(out.*)), 1)) == 0;
        }
    };
}
