//! `Device` for D3D11, on the game's own context, so on the thread the game presents on.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const pending = @import("../pending.zig");
const Shared = @import("../Shared.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Dxgi = sys.Win32.Graphics.Dxgi;
const Error = root.Error;
const Failure = root.Failure;
const Form = dxgi.Form;
const check = dxgi.check;

pub const drawing = @import("drawing.zig");
pub const Painter = @import("Painter.zig");
pub const State = @import("State.zig");
pub const Viewer = @import("Viewer.zig");

/// The frame about to be shown, which the caller releases.
pub fn backOf(chain: *Dxgi.IDXGISwapChain) Failure!*D.ID3D11Texture2D {
    var out: *anyopaque = undefined;
    try check(chain.GetBuffer(0, @constCast(&D.ID3D11Texture2D.IID), &out));
    return @ptrCast(@alignCast(out));
}

pub fn describe(texture: *D.ID3D11Texture2D) D.D3D11_TEXTURE2D_DESC {
    var desc: D.D3D11_TEXTURE2D_DESC = .{};
    texture.GetDesc(&desc);
    return desc;
}

pub fn queryOn(device: *D.ID3D11Device, what: D.D3D11_QUERY) Failure!*D.ID3D11Query {
    var desc: D.D3D11_QUERY_DESC = .{ .Query = what };
    var out: *D.ID3D11Query = undefined;
    try check(device.CreateQuery(&desc, &out));
    return out;
}

/// False if the GPU isn't there yet. Doesn't send the game's work off early.
pub fn isTold(context: *D.ID3D11DeviceContext, query: *D.ID3D11Query, out: anytype) Failure!bool {
    const no_flush: u32 = @intCast(@backingInt(D.D3D11_ASYNC_GETDATA_FLAG.D3D11_ASYNC_GETDATA_DONOTFLUSH));
    const is_empty = @TypeOf(out) == @TypeOf(null);
    const hr = context.GetData(@ptrCast(query), out, if (is_empty) 0 else @sizeOf(@typeInfo(@TypeOf(out)).pointer.child), no_flush);
    try check(hr);
    // Not yet isn't a failure either
    return @backingInt(hr) == 0;
}

/// Which API a game's device is.
pub const Of = enum {
    d3d10,
    d3d11,

    /// Only D3D10's needs one to copy.
    pub fn state(of: Of, device: *D.ID3D11Device, context: *D.ID3D11DeviceContext) Failure!?State {
        return if (of == .d3d10) try .init(device, context) else null;
    }
};

pub const Spots = @import("Spots.zig");

/// Everything's on the thread the game presents on.
pub const Device = struct {
    a: std.mem.Allocator,
    device: *D.ID3D11Device,
    context: *D.ID3D11DeviceContext,

    /// What it copies in on a D3D10 device. Null on others.
    state: ?State,

    /// Those that aren't dropped.
    readings: std.ArrayList(*Reading) = .empty,

    timings: std.ArrayList(*Times) = .empty,
    shares: Shared.Shares(Device) = .{},
    fence: Fence,

    /// With references of its own to both.
    pub fn create(a: std.mem.Allocator, device: *D.ID3D11Device, context: *D.ID3D11DeviceContext, of: Of) Failure!*Device {
        const d = try a.create(Device);
        errdefer a.destroy(d);
        var fence: Fence = try .init(device, context);
        errdefer fence.deinit();
        d.* = .{ .a = a, .device = device, .context = context, .state = try of.state(device, context), .fence = fence };
        com.addRef(device);
        com.addRef(context);
        return d;
    }

    pub fn release(d: *Device) void {
        pending.closeAll(d.a, &d.readings);
        pending.closeAll(d.a, &d.timings);
        d.shares.deinit(d);
        d.fence.deinit();
        if (d.state) |*s| s.deinit();
        com.release(d.context);
        com.release(d.device);
        d.a.destroy(d);
    }

    pub fn isOf(d: *const Device, device: *D.ID3D11Device, context: *D.ID3D11DeviceContext) bool {
        return d.device == device and d.context == context;
    }

    /// Lets what the GPU's done with be got, and frees what was dropped.
    pub fn step(d: *Device) Failure!void {
        pending.step(&d.readings);
        pending.step(&d.timings);
        try d.shares.step(d);
    }

    pub fn sendOff(d: *Device) void {
        d.context.Flush();
    }

    /// A `Shared` one there.
    pub const Held = *D.ID3D11Texture2D;

    pub fn makeShared(d: *Device, shape: *const Shared.Shape, x: *Shared) Failure!Held {
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = shape.size[0], .Height = shape.size[1], .MipLevels = 1, .ArraySize = 1, .Format = shape.format, .SampleDesc = .{ .Count = shape.samples, .Quality = shape.quality }, .Usage = .D3D11_USAGE_DEFAULT, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true }, .MiscFlags = .{ .D3D11_RESOURCE_MISC_SHARED = true } };
        var texture: Held = undefined;
        try check(d.device.CreateTexture2D(&desc, null, &texture));
        errdefer com.release(texture);
        const resource = com.query(Dxgi.IDXGIResource, texture) orelse return error.Failed;
        defer com.release(resource);
        var handle: sys.Win32.Foundation.HANDLE = undefined;
        try check(resource.GetSharedHandle(&handle));
        x.handle = @bitCast(@backingInt(handle));
        return texture;
    }

    pub fn freeShared(_: *Device, held: *Held) void {
        com.release(held.*);
    }

    pub fn mark(d: *Device) Failure!u64 {
        const theirs = if (d.state) |*s| s.enter() else null;
        defer if (d.state) |*s| s.leave(theirs.?);
        return d.fence.mark();
    }

    pub fn reached(d: *Device) Failure!u64 {
        // The fence says all's done then too
        try check(d.device.GetDeviceRemovedReason());
        return d.fence.reached();
    }

    pub fn fenceOf(d: *Device) ?Shared.Fence {
        return .{ .d3d11 = d.fence.fence };
    }

    /// The mark after all that's been shared, which it has the GPU start on.
    pub fn send(d: *Device) Failure!u64 {
        const at = try d.mark();
        // Ours can't have it before it's all been sent
        d.context.Flush();
        return at;
    }

    /// Copies `part` of a texture with `context`, which can be a deferred one. Any thread.
    pub fn share(d: *Device, context: *D.ID3D11DeviceContext, texture: root.Texture, part: Shared.Part, why: *root.Unsupported) Error!*Shared {
        const object: *anyopaque = @ptrFromInt(std.math.cast(usize, texture.handle) orelse return error.Failed);
        if (texture.handle == 0) return error.Failed;
        if (com.query(D.ID3D11Texture3D, object)) |deep| {
            defer com.release(deep);
            var desc: D.D3D11_TEXTURE3D_DESC = .{};
            deep.GetDesc(&desc);
            return d.copyPart(context, @ptrCast(deep), desc.Format, .{ desc.Width, desc.Height }, desc.MipLevels, 1, desc.Depth, part, why);
        }
        const source = try textureOf(texture, why);
        defer com.release(source);
        const desc = describe(source);
        var its = part;
        its.layer = @min(part.layer, desc.ArraySize - 1);
        return d.copyPart(context, @ptrCast(source), desc.Format, .{ desc.Width, desc.Height }, desc.MipLevels, desc.SampleDesc.Count, null, its, why);
    }

    /// `depth` is null for one that isn't 3D.
    fn copyPart(d: *Device, context: *D.ID3D11DeviceContext, source: *D.ID3D11Resource, format: root.Dxgi, full: [2]u32, levels: u32, samples: u32, depth: ?u32, part: Shared.Part, why: *root.Unsupported) Error!*Shared {
        const level = part.levelOf(full, levels);
        const of: Shared.Of = Shared.Of.init(format, full, levels, level) catch return root.unsupported(why, .{ .dxgi = format });
        const to = try d.shares.take(d, of.shape(dxgi.Seen.of(format).?.copy, samples), of);
        const theirs = if (d.state) |*s| s.enter() else null;
        defer if (d.state) |*s| s.leave(theirs.?);
        const index = level + if (depth == null) part.layer * levels else 0;
        const at = if (depth) |all| @min(part.layer, @max(all >> @intCast(level), 1) - 1) else 0;
        var box: D.D3D11_BOX = .{ .left = 0, .top = 0, .front = at, .right = to.it.shape.size[0], .bottom = to.it.shape.size[1], .back = at + 1 };
        // Only all of one with samples can be, and blocks end where it does
        context.CopySubresourceRegion(@ptrCast(to.held), 0, 0, 0, 0, source, index, if (depth == null) null else &box);
        return to.it;
    }

    /// The frame about to be shown.
    pub fn shareFrame(d: *Device, chain: *Dxgi.IDXGISwapChain, why: *root.Unsupported) Error!*Shared {
        const back = try backOf(chain);
        defer com.release(back);
        return d.share(d.context, .{ .handle = @intFromPtr(back), .states = .{ .all = .{ .access = 0 } } }, .{}, why);
    }

    /// All of `texture`, a single level whose bytes are `form` and `size` pixels.
    pub fn readAll(d: *Device, texture: *D.ID3D11Texture2D, form: Form, size: [2]u32) Error!*Reading {
        const desc = describe(texture);
        const staging = try (drawing.On{ .device = d.device, .context = d.context }).texture(desc.Width, desc.Height, 1, desc.Format, .D3D11_USAGE_STAGING, .{}, .{ .D3D11_CPU_ACCESS_READ = true });
        d.context.CopyResource(@ptrCast(staging), @ptrCast(texture));
        errdefer com.release(staging);
        try d.readings.ensureUnusedCapacity(d.a, 1);
        const r = try d.a.create(Reading);
        r.* = .{ .a = d.a, .device = d, .thread = os.thread.currentId(), .form = form, .size = size, .texture = staging };
        d.readings.appendAssumeCapacity(r);
        return r;
    }
};

/// The game's, which the caller releases.
fn textureOf(texture: root.Texture, why: *root.Unsupported) Error!*D.ID3D11Texture2D {
    if (texture.handle == 0) return error.Failed;
    return com.query(D.ID3D11Texture2D, @ptrFromInt(std.math.cast(usize, texture.handle) orelse return error.Failed)) orelse root.unsupported(why, .not_2d);
}

/// Numbers what the GPU's given, on the context's thread.
pub const Fence = struct {
    fence: *D.ID3D11Fence,
    context: *D.ID3D11DeviceContext4,
    last: u64 = 0,

    pub fn init(device: *D.ID3D11Device, context: *D.ID3D11DeviceContext) Failure!Fence {
        const newer = com.query(D.ID3D11Device5, device) orelse return error.Failed;
        defer com.release(newer);
        var out: *anyopaque = undefined;
        try check(newer.CreateFence(0, .{}, @constCast(&D.ID3D11Fence.IID), &out));
        errdefer com.release(out);
        return .{ .fence = @ptrCast(@alignCast(out)), .context = com.query(D.ID3D11DeviceContext4, context) orelse return error.Failed };
    }

    pub fn deinit(f: *const Fence) void {
        com.release(f.context);
        com.release(f.fence);
    }

    /// What it comes to once the GPU's done with all it's been given.
    pub fn mark(f: *Fence) Failure!u64 {
        try f.signal(f.last + 1);
        return f.last;
    }

    /// Has it come to `at` then.
    pub fn signal(f: *Fence, at: u64) Failure!void {
        try check(f.context.Signal(f.fence, at));
        f.last = at;
    }

    pub fn reached(f: *const Fence) u64 {
        return f.fence.GetCompletedValue();
    }
};

/// A copy that's on its way. It gets there in the device's `step`.
pub const Reading = struct {
    /// The device's reference, and whoever asked for it.
    refs: os.atomic.RefCount(u32) = .init(2),
    a: std.mem.Allocator,

    /// Good until it's done, on `thread`, which is the device's.
    device: *Device,
    thread: u32,

    form: Form,

    size: [2]u32,

    is_done: os.atomic.Value(bool) = .init(false),
    done: os.sync.Signal = .{},
    is_dropped: os.atomic.Value(bool) = .init(false),

    /// The device's until it's done.
    mapped: D.D3D11_MAPPED_SUBRESOURCE = .{},

    /// Held while it's copied from. For what follows.
    lock: os.sync.Mutex = .{},

    /// What it's copied into, until it's closed.
    texture: ?*D.ID3D11Texture2D = null,

    failure: ?Failure = null,

    /// Maps what's been copied by now.
    pub fn look(r: *Reading) void {
        if (r.is_done.load(.monotonic)) return;
        const context = r.device.context;
        const texture: *D.ID3D11Resource = @ptrCast(r.texture.?);
        const hr = context.Map(texture, 0, .D3D11_MAP_READ, @intCast(@backingInt(D.D3D11_MAP_FLAG.D3D11_MAP_FLAG_DO_NOT_WAIT)), &r.mapped);
        if (hr == Dxgi.DXGI_ERROR_WAS_STILL_DRAWING) return;
        check(hr) catch |err| return r.close(err);
        r.finish();
    }

    fn finish(r: *Reading) void {
        r.is_done.store(true, .release);
        r.done.set();
    }

    /// Lets go of its texture. Gives `failure` from then on.
    pub fn close(r: *Reading, failure: Failure) void {
        {
            r.lock.lock();
            defer r.lock.unlock();
            const texture = r.texture orelse return;
            if (r.mapped.pData != null) r.device.context.Unmap(@ptrCast(texture), 0);
            com.release(texture);
            r.texture = null;
            r.failure = failure;
        }
        r.finish();
    }

    pub fn release(r: *Reading) void {
        if (!r.refs.release()) return;
        r.a.destroy(r);
    }

    pub fn isDone(r: *const Reading) bool {
        return r.is_done.load(.acquire);
    }

    /// See `pending.wait`.
    pub fn wait(r: *Reading, ms: u32) bool {
        return pending.wait(r, ms);
    }

    /// What was read, allocated with `a`. Only once it's done.
    pub fn get(r: *Reading, a: std.mem.Allocator) Error!root.Read {
        r.lock.lock();
        defer r.lock.unlock();
        if (r.failure) |x| return x;
        const format = r.form.format();
        const rows: root.Rows = .of(format, r.size[0], r.size[1], 0);
        const pixels = try a.alloc(u8, rows.bytes());
        const from: [*]const u8 = @ptrCast(r.mapped.pData.?);
        for (0..rows.count) |y| {
            const row = from[y * r.mapped.RowPitch ..];
            const to = pixels[y * rows.row ..][0..rows.row];
            if (r.form == .depth32) {
                for (0..rows.row / 4) |x| to[x * 4 ..][0..4].* = row[x * 8 ..][0..4].*;
            } else @memcpy(to, row[0..rows.row]);
        }
        r.form.finish(pixels);
        return .{ .width = r.size[0], .height = r.size[1], .levels = 1, .format = format, .pixels = pixels };
    }

    /// Its texture goes at the device's next `step`.
    pub fn drop(r: *Reading) void {
        r.is_dropped.store(true, .release);
        r.release();
    }
};

const timed = @import("../timing.zig").Timing(Device, struct {
    pub const Query = *D.ID3D11Query;
    pub const On = *D.ID3D11DeviceContext;

    pub fn make(d: *Device) Failure!Query {
        return queryOn(d.device, .D3D11_QUERY_TIMESTAMP);
    }

    pub fn mark(q: Query, _: *Device, on: On) void {
        on.End(@ptrCast(q));
    }

    pub fn told(q: Query, d: *Device) Failure!?u64 {
        var ticks: u64 = 0;
        // One whose list wasn't run never is
        _ = try isTold(d.context, q, &ticks);
        return ticks;
    }

    pub fn drop(_: *Device, queries: []const Query) void {
        for (queries) |q| com.release(q);
    }

    pub const Speed = struct {
        query: Query,

        pub fn begin(d: *Device) Failure!Speed {
            const q = try queryOn(d.device, .D3D11_QUERY_TIMESTAMP_DISJOINT);
            d.context.Begin(@ptrCast(q));
            return .{ .query = q };
        }

        pub fn end(s: *const Speed, d: *Device) void {
            d.context.End(@ptrCast(s.query));
        }

        pub fn get(s: *const Speed, d: *Device) Failure!?u64 {
            var it: D.D3D11_QUERY_DATA_TIMESTAMP_DISJOINT = .{};
            if (!try isTold(d.context, s.query, &it)) return null;
            return if (sys.ok(it.Disjoint)) 0 else it.Frequency;
        }

        pub fn drop(s: *const Speed) void {
            com.release(s.query);
        }
    };
});

pub const Clock = timed.Clock;
pub const Times = timed.Times;
