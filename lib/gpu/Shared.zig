//! A copy of a game's texture or frame that its device and ours both have. Nothing else leaves the game's device. Reference counted. Any thread.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const root = @import("root.zig");
const dxgi = @import("dxgi.zig");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

const Shared = @This();

/// How long a free one can be reused, in nanoseconds.
const spare_for = std.time.ns_per_s;

var last_turn: os.atomic.Value(u32) = .init(0);
var last_number: os.atomic.Value(u32) = .init(0);

a: std.mem.Allocator,

/// One for its device, and one for each reader.
refs: os.atomic.RefCount(u32) = .init(1),

shape: Shape,

/// Never repeats, unlike the handle.
turn: u32,

/// For our device, an NT handle or Direct3D's own. 0 if it's in memory.
handle: usize = 0,
is_nt: bool = false,

/// Different for every copy.
number: u32 = 0,

of: Of = undefined,

state: os.atomic.Value(State) = .init(.coming),
done: os.sync.Signal = .{},

/// Guards `memory` and `fenced`.
lock: os.sync.Mutex = .{},

/// Its bytes, where the API can't share it. Null once the game's device is gone.
memory: ?Memory = null,

/// Ready once this reaches `at`. Null where only the game's thread can tell.
fenced: ?struct { by: Fence, at: u64 } = null,

/// Tells how far a game's GPU got, on any thread. Holds a reference.
pub const Fence = union(enum) {
    d3d11: *os.sys.Win32.Graphics.Direct3D11.ID3D11Fence,
    d3d12: *os.sys.Win32.Graphics.Direct3D12.ID3D12Fence,

    /// By the numbers of its submits.
    vulkan: *root.vulkan.Device,

    fn hold(f: Fence) void {
        switch (f) {
            .vulkan => |x| x.ref(),
            inline else => |x| os.com.addRef(x),
        }
    }

    fn drop(f: Fence) void {
        switch (f) {
            .vulkan => |x| x.unref(),
            inline else => |x| os.com.release(x),
        }
    }

    /// False for a lost device, whose fence says everything is done.
    fn isAt(f: Fence, at: u64) bool {
        const reached = switch (f) {
            .vulkan => |x| return x.isAt(at),
            inline else => |x| x.GetCompletedValue(),
        };
        return reached >= at and reached != std.math.maxInt(u64);
    }
};

/// `gone` if its device went first.
pub const State = enum(u8) { coming, ready, gone };

pub const Memory = struct { bytes: [*]const u8, row: u32 };

/// Ones of the same shape can replace each other.
pub const Shape = struct {
    /// In pixels, or whole blocks of them.
    size: [2]u32,

    format: root.Dxgi,
    samples: u32 = 1,
    quality: u32 = 0,

    /// The game's D3D8 or D3D9 format, if its bytes are in memory.
    native: u32 = 0,

    /// A D3D8 texture's size in pixels, if it isn't whole blocks.
    part: ?[2]u32 = null,

    /// Roughly.
    pub fn bytes(s: *const Shape) u64 {
        const f = root.fromDxgi(s.format) orelse return 0;
        const block = f.block() orelse return 0;
        const wide = std.math.divCeil(u32, s.size[0], block.width) catch unreachable;
        const high = std.math.divCeil(u32, s.size[1], block.height) catch unreachable;
        return @as(u64, wide) * high * block.bytes * s.samples;
    }
};

/// What was copied.
pub const Of = struct {
    /// Of the level, one of `levels` in a texture of size `full`.
    size: [2]u32,
    full: [2]u32,
    level: u32 = 0,
    levels: u32 = 1,

    /// The game's format.
    format: ?root.Format,

    form: dxgi.Form,

    /// How shaders read it, and how they convert that.
    view: root.Dxgi,
    unpack: Shaders.Unpack = .none,

    /// Rows go from the bottom up.
    is_up: bool = false,

    frame: ?Frame = null,

    /// `level`, or the texture's last one, as in Direct3D.
    pub fn init(format: root.Dxgi, full: [2]u32, levels: u32, level: u32) error{Unsupported}!Of {
        const as = dxgi.Seen.of(format) orelse return error.Unsupported;
        const form = dxgi.Form.of(format) orelse return error.Unsupported;
        return .{ .size = sizeOf(full, level), .full = full, .level = level, .levels = levels, .format = form.format(), .form = form, .view = as.view };
    }

    /// In the texture's pixels.
    pub fn shape(o: *const Of, format: root.Dxgi, samples: u32) Shape {
        const block = o.form.format().block().?;
        return .{ .size = .{ std.mem.alignForward(u32, o.size[0], block.width), std.mem.alignForward(u32, o.size[1], block.height) }, .format = format, .samples = samples };
    }

    /// For a copy D3D11 opens by an NT handle. Formats it can't open are carried as whole numbers.
    pub fn carry(o: *Of) Shape {
        const block = o.form.format().block().?;
        var out = o.shape(o.view, 1);
        out.size = .{ out.size[0] / block.width, out.size[1] / block.height };
        out.format, o.unpack = switch (o.view) {
            .DXGI_FORMAT_R32_FLOAT_X8X24_TYPELESS => .{ .DXGI_FORMAT_R32_FLOAT, .none },
            .DXGI_FORMAT_R24_UNORM_X8_TYPELESS => .{ .DXGI_FORMAT_R32_UINT, .depth24 },
            .DXGI_FORMAT_R32G32_FLOAT => .{ .DXGI_FORMAT_R16G16B16A16_UINT, .rg32Float },
            .DXGI_FORMAT_R32G32_UINT => .{ .DXGI_FORMAT_R16G16B16A16_UINT, .rg32Uint },
            .DXGI_FORMAT_R32G32_SINT => .{ .DXGI_FORMAT_R16G16B16A16_UINT, .rg32Sint },
            .DXGI_FORMAT_R32G32B32_FLOAT => .{ .DXGI_FORMAT_R32_UINT, .rgb32Float },
            .DXGI_FORMAT_R32G32B32_UINT => .{ .DXGI_FORMAT_R32_UINT, .rgb32Whole },
            .DXGI_FORMAT_R32G32B32_SINT => .{ .DXGI_FORMAT_R32_SINT, .rgb32Whole },
            .DXGI_FORMAT_B5G6R5_UNORM => .{ .DXGI_FORMAT_R16_UINT, .b5g6r5 },
            .DXGI_FORMAT_B5G5R5A1_UNORM => .{ .DXGI_FORMAT_R16_UINT, .b5g5r5a1 },
            .DXGI_FORMAT_B4G4R4A4_UNORM => .{ .DXGI_FORMAT_R16_UINT, .b4g4r4a4 },
            .DXGI_FORMAT_A8_UNORM => .{ .DXGI_FORMAT_R8_UINT, .a8 },
            .DXGI_FORMAT_R8G8_B8G8_UNORM => .{ .DXGI_FORMAT_R32_UINT, .rgbg },
            .DXGI_FORMAT_G8R8_G8B8_UNORM => .{ .DXGI_FORMAT_R32_UINT, .grgb },
            .DXGI_FORMAT_R10G10B10_XR_BIAS_A2_UNORM => .{ .DXGI_FORMAT_R10G10B10A2_UINT, .xrBias },
            .DXGI_FORMAT_R9G9B9E5_SHAREDEXP => .{ .DXGI_FORMAT_R32_UINT, .none },
            else => .{ if (block.bytes == 16 or dxgi.isBlocks(o.view)) .DXGI_FORMAT_R16G16B16A16_UINT else o.view, .none },
        };
        // Some take several of the carrier's texels
        out.size[0] *= switch (block.bytes) {
            16 => 2,
            12 => 3,
            else => 1,
        };
        // The stencil isn't copied
        if (o.form == .depth32) {
            o.form = .{ .plain = .r32_sfloat };
            o.view = out.format;
        }
        if (o.unpack != .none) o.view = out.format;
        return out;
    }

    /// The channel to show as grey, if it only has red or alpha.
    pub fn grey(o: *const Of) enum(u32) { none, red, alpha } {
        const name = @tagName(o.format orelse return .none);
        if (name[0] == 'a' and std.mem.startsWith(u8, name, "a8_")) return .alpha;
        const colors = name[0 .. std.mem.findScalar(u8, name, '_') orelse name.len];
        return if (std.mem.eql(u8, colors, "bc4") or (name[0] == 'r' and std.mem.findAny(u8, colors, "gba") == null)) .red else .none;
    }

    /// A depth or whole numbers, which look mostly black or white as they are.
    pub fn isData(o: *const Of) bool {
        const format = o.format orelse return false;
        if (format == .r32_sfloat or format == .r16_unorm) return true;
        const info = format.info() orelse return false;
        return info.numeric == .uint or info.numeric == .sint;
    }

    /// Linear with 1 as white, so it can go brighter than white.
    pub fn isHdr(o: *const Of) bool {
        const info = (o.format orelse return false).info() orelse return false;
        return o.grey() == .none and (info.numeric == .ufloat or info.numeric == .sfloat);
    }
};

/// How a finished frame is shown, and where its camera was.
pub const Frame = struct {
    output: root.drawing.Output = .srgb,

    /// SDR white in nits, for HDR.
    white: f32 = 80,

    /// When it was copied, in nanoseconds.
    at: u64 = 0,

    seen: ?Seen = null,

    pub const Seen = struct {
        /// From the world to the camera, and from there to clip space.
        view: math.Mat4d,
        projection: math.Mat4d,
    };
};

pub const Part = struct {
    level: union(enum) {
        at: u32,

        /// The smallest level at least this long.
        for_side: u32,

        /// The biggest level up to this size, or the last. Goes up a few if it isn't whole blocks.
        within: u32,
    } = .{ .at = 0 },

    /// Of an array, or the depth in a 3D texture.
    layer: u32 = 0,

    /// Wants the exact bytes, which D3D8 and D3D9 have a slower way for.
    is_exact: bool = false,

    /// In a texture of `size`.
    pub fn levelOf(p: Part, size: [2]u32, levels: u32) u32 {
        return switch (p.level) {
            .at => |l| @min(l, @max(levels, 1) - 1),
            .for_side => |side| root.levelFor(size[0], size[1], levels, side),
            .within => |side| {
                var l: u32 = 0;
                while (l + 1 < levels and @max(size[0], size[1]) >> @intCast(l) > side) l += 1;
                while (l > 0 and ((size[0] >> @intCast(l)) % 4 != 0 or (size[1] >> @intCast(l)) % 4 != 0)) l -= 1;
                return l;
            },
        };
    }
};

pub fn sizeOf(full: [2]u32, level: u32) [2]u32 {
    return .{ @max(full[0] >> @intCast(level), 1), @max(full[1] >> @intCast(level), 1) };
}

pub fn retain(x: *Shared) void {
    x.refs.retain();
}

pub fn release(x: *Shared) void {
    if (!x.refs.release()) return;
    // A ready one can be opened for as long as someone holds it
    if (x.is_nt) _ = os.sys.Win32.Foundation.CloseHandle(@fromBackingInt(@bitCast(x.handle)));
    x.a.destroy(x);
}

pub fn isReady(x: *const Shared) bool {
    return x.state.load(.acquire) == .ready;
}

/// Like `isReady`, but asks the GPU where this thread can.
pub fn hasArrived(x: *Shared) bool {
    if (x.isReady()) return true;
    x.lock.lock();
    defer x.lock.unlock();
    const f = x.fenced orelse return x.isReady();
    if (!f.by.isAt(f.at)) return false;
    x.unfence();
    x.finish(.ready);
    return true;
}

/// Under the lock.
fn unfence(x: *Shared) void {
    if (x.fenced) |f| f.by.drop();
    x.fenced = null;
}

/// False if it isn't ready in time, or never will be.
pub fn wait(x: *Shared, ms: u32) bool {
    if (x.state.load(.acquire) == .coming) {
        _ = x.done.wait(ms);
        // Others may be waiting too
        if (x.state.load(.acquire) != .coming) x.done.set();
    }
    return x.isReady();
}

/// One of our own, which takes over `handle`. The caller calls `finish` and `release`.
pub fn create(a: std.mem.Allocator, shape: Shape, of: Of, handle: usize) error{OutOfMemory}!*Shared {
    const x = try a.create(Shared);
    x.* = .{ .a = a, .shape = shape, .turn = last_turn.fetchAdd(1, .monotonic) +% 1, .handle = handle, .is_nt = true, .number = last_number.fetchAdd(1, .monotonic) +% 1, .of = of };
    return x;
}

/// Ready at once, over bytes that last until `forget`. The caller releases it.
pub fn lent(a: std.mem.Allocator, shape: Shape, of: Of, memory: Memory) error{OutOfMemory}!*Shared {
    const x = try create(a, shape, of, 0);
    x.is_nt = false;
    x.memory = memory;
    x.finish(.ready);
    return x;
}

/// Call before the lent bytes go.
pub fn forget(x: *Shared) void {
    x.lock.lock();
    defer x.lock.unlock();
    x.memory = null;
}

pub fn finish(x: *Shared, state: State) void {
    x.state.store(state, .release);
    x.done.set();
}

/// A game device's copies, used again once free. `Device` numbers the GPU's work with `mark()`, and says how far it got with `reached()`.
pub fn Shares(comptime Device: type) type {
    return struct {
        const Self = @This();

        lock: os.sync.Mutex = .{},
        all: std.ArrayList(*One) = .empty,

        pub const One = struct {
            it: *Shared,
            held: Device.Held,

            fence: ?Fence,

            /// The mark after its copy. Null until the GPU has it.
            sent: ?u64 = null,

            /// When its last reader let go, in nanoseconds.
            freed: u64 = 0,

            fn isFree(o: *const One) bool {
                return o.it.refs.holders() == 1;
            }
        };

        /// The caller copies `of` into it, then calls `sent`. Any thread its API allows.
        pub fn take(s: *Self, d: *Device, shape: Shape, of: Of) root.Failure!*One {
            s.lock.lock();
            defer s.lock.unlock();
            const o = for (s.all.items) |o| {
                if (o.isFree() and o.it.isReady() and std.meta.eql(o.it.shape, shape)) break o;
            } else try s.add(d, shape);
            const x = o.it;
            o.freed = os.time.nanos();
            if (@hasDecl(Device, "again")) {
                x.lock.lock();
                defer x.lock.unlock();
                if (x.memory != null) d.again(&o.held);
                x.memory = null;
            }
            x.state.store(.coming, .monotonic);
            x.done = .{};
            x.of = of;
            x.number = last_number.fetchAdd(1, .monotonic) +% 1;
            o.sent = null;
            x.retain();
            return o;
        }

        fn add(s: *Self, d: *Device, shape: Shape) root.Failure!*One {
            if (os.memory.isShort()) return error.OutOfMemory;
            try s.all.ensureUnusedCapacity(d.a, 1);
            const o = try d.a.create(One);
            errdefer d.a.destroy(o);
            const x = try d.a.create(Shared);
            errdefer d.a.destroy(x);
            x.* = .{ .a = d.a, .shape = shape, .turn = last_turn.fetchAdd(1, .monotonic) +% 1 };
            o.* = .{ .it = x, .held = try d.makeShared(&shape, x), .fence = if (@hasDecl(Device, "fenceOf")) d.fenceOf() else null };
            s.all.appendAssumeCapacity(o);
            return o;
        }

        pub fn find(s: *Self, x: *const Shared) ?*One {
            s.lock.lock();
            defer s.lock.unlock();
            return for (s.all.items) |o| {
                if (o.it == x) break o;
            } else null;
        }

        /// The GPU has `x`'s commands by mark `at`.
        pub fn sent(s: *Self, x: *const Shared, at: u64) void {
            const o = s.find(x) orelse return;
            o.sent = at;
            const by = o.fence orelse return;
            // Only `arrived` fills in the ones in memory
            if (o.it.handle == 0) return;
            o.it.lock.lock();
            defer o.it.lock.unlock();
            o.it.unfence();
            by.hold();
            o.it.fenced = .{ .by = by, .at = at };
        }

        /// Waits for the GPU and reads `x` now, for an API whose `arrived` can.
        pub fn arrive(s: *Self, d: *Device, x: *const Shared) root.Failure!void {
            const o = s.find(x) orelse return;
            try d.arrived(o.it, &o.held);
            o.it.finish(.ready);
        }

        /// Call once a frame, on the thread the game presents on.
        pub fn step(s: *Self, d: *Device) root.Failure!void {
            s.lock.lock();
            defer s.lock.unlock();
            const now = os.time.nanos();
            var reached: ?u64 = null;
            var marked: ?u64 = null;
            var i: usize = 0;
            while (i < s.all.items.len) {
                const o = s.all.items[i];
                if (!o.it.isReady()) {
                    // It was dropped before its copy was sent
                    if (o.sent == null and o.isFree()) {
                        marked = marked orelse try d.mark();
                        o.sent = marked;
                    }
                    reached = reached orelse try d.reached();
                    if (o.sent) |at| if (at <= reached.?) {
                        if (@hasDecl(Device, "arrived")) try d.arrived(o.it, &o.held);
                        o.freed = now;
                        o.it.lock.lock();
                        defer o.it.lock.unlock();
                        o.it.unfence();
                        o.it.finish(.ready);
                    }
                } else if (!o.isFree()) o.freed = now else if (now -| o.freed > spare_for) {
                    s.free(d, o);
                    _ = s.all.swapRemove(i);
                    continue;
                }
                i += 1;
            }
        }

        fn free(_: *Self, d: *Device, o: *One) void {
            {
                o.it.lock.lock();
                defer o.it.lock.unlock();
                o.it.memory = null;
                o.it.unfence();
                d.freeShared(&o.held);
            }
            if (!o.it.isReady()) o.it.finish(.gone);
            o.it.release();
            d.a.destroy(o);
        }

        /// Call before the device goes. Ready ones can still be opened, but not read from memory.
        pub fn deinit(s: *Self, d: *Device) void {
            for (s.all.items) |o| s.free(d, o);
            s.all.deinit(d.a);
        }
    };
}

/// Numbers the GPU's work, for an API without fences.
pub fn Marks(comptime Device: type, comptime Mark: type) type {
    return struct {
        const Self = @This();

        /// Oldest first.
        waiting: std.ArrayList(Mark) = .empty,

        /// The last mark made, and the last one reached.
        last: u64 = 0,
        done: u64 = 0,

        pub fn mark(m: *Self, d: *Device) root.Failure!u64 {
            try m.waiting.ensureUnusedCapacity(d.a, 1);
            m.waiting.appendAssumeCapacity(try .init(d));
            m.last += 1;
            return m.last;
        }

        pub fn reached(m: *Self) root.Failure!u64 {
            while (m.waiting.items.len != 0 and try m.waiting.items[0].isReached()) {
                m.waiting.orderedRemove(0).deinit();
                m.done += 1;
            }
            return m.done;
        }

        pub fn deinit(m: *Self, d: *Device) void {
            for (m.waiting.items) |x| x.deinit();
            m.waiting.deinit(d.a);
        }
    };
}

const tests = struct {
    test Part {
        const small: Part = .{ .level = .{ .within = 64 } };
        try std.testing.expectEqual(4, small.levelOf(.{ 1024, 512 }, 11));
        try std.testing.expectEqual(1, small.levelOf(.{ 1024, 512 }, 2));
        // 1000 / 8 is 125, which isn't whole blocks
        try std.testing.expectEqual(1, small.levelOf(.{ 1000, 1000 }, 10));
    }
};

test {
    _ = tests;
}
