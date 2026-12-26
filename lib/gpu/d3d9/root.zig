//! `Device` for D3D9. On the thread the game presents on.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const Shared = @import("../Shared.zig");
const pending = @import("../pending.zig");
const sharing = @import("sharing.zig");
const Viewer = @import("../d3d11/Viewer.zig");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D9;
const Error = root.Error;
const Failure = root.Failure;

pub const buffers = @import("Buffers.zig");
pub const depth = @import("depth.zig");
pub const format = @import("format.zig");
pub const Painter = @import("Painter.zig");
pub const sources = @import("Source.zig");
pub const State = @import("State.zig");
const Source = sources.Source(D);
const Form = format.Form;

pub fn check(hr: sys.Win32.Foundation.HRESULT) Failure!void {
    if (com.ok(hr)) return;
    for ([_]sys.Win32.Foundation.HRESULT{ D.D3DERR_DEVICELOST, D.D3DERR_DEVICENOTRESET, D.D3DERR_DEVICEREMOVED, D.D3DERR_DEVICEHUNG }) |lost| if (hr == lost) return error.DeviceLost;
    return error.Failed;
}

/// A constant's value.
pub fn n(v: anytype) u32 {
    return @intCast(if (@typeInfo(@TypeOf(v)) == .@"enum") @backingInt(v) else v);
}

/// What `setPipeline` sets on both D3D8 and D3D9. `Api` is the one's bindings.
pub fn setFixed(comptime Api: type, d: anytype) void {
    for ([_]struct { Api.D3DRENDERSTATETYPE, u32 }{
        .{ .D3DRS_FILLMODE, n(Api.D3DFILLMODE.D3DFILL_SOLID) },
        .{ .D3DRS_SHADEMODE, n(Api.D3DSHADEMODE.D3DSHADE_GOURAUD) },
        .{ .D3DRS_CULLMODE, n(Api.D3DCULL.D3DCULL_NONE) },
        .{ .D3DRS_ZENABLE, 0 },
        .{ .D3DRS_ZWRITEENABLE, 0 },
        .{ .D3DRS_STENCILENABLE, 0 },
        .{ .D3DRS_ALPHATESTENABLE, 0 },
        .{ .D3DRS_ALPHABLENDENABLE, 1 },
        .{ .D3DRS_BLENDOP, n(Api.D3DBLENDOP.D3DBLENDOP_ADD) },
        .{ .D3DRS_SRCBLEND, n(Api.D3DBLEND.D3DBLEND_SRCALPHA) },
        .{ .D3DRS_DESTBLEND, n(Api.D3DBLEND.D3DBLEND_INVSRCALPHA) },
        .{ .D3DRS_FOGENABLE, 0 },
        .{ .D3DRS_SPECULARENABLE, 0 },
        .{ .D3DRS_LIGHTING, 0 },
        .{ .D3DRS_CLIPPING, 1 },
        .{ .D3DRS_CLIPPLANEENABLE, 0 },
        .{ .D3DRS_COLORWRITEENABLE, 0xF },
    }) |s| _ = d.SetRenderState(s[0], s[1]);
    for ([_]struct { u32, Api.D3DTEXTURESTAGESTATETYPE, u32 }{
        .{ 0, .D3DTSS_COLOROP, n(Api.D3DTEXTUREOP.D3DTOP_MODULATE) },
        .{ 0, .D3DTSS_COLORARG1, Api.D3DTA_TEXTURE },
        .{ 0, .D3DTSS_COLORARG2, Api.D3DTA_DIFFUSE },
        .{ 0, .D3DTSS_ALPHAOP, n(Api.D3DTEXTUREOP.D3DTOP_MODULATE) },
        .{ 0, .D3DTSS_ALPHAARG1, Api.D3DTA_TEXTURE },
        .{ 0, .D3DTSS_ALPHAARG2, Api.D3DTA_DIFFUSE },
        .{ 0, .D3DTSS_TEXCOORDINDEX, 0 },
        .{ 0, .D3DTSS_TEXTURETRANSFORMFLAGS, 0 },
        .{ 1, .D3DTSS_COLOROP, n(Api.D3DTEXTUREOP.D3DTOP_DISABLE) },
        .{ 1, .D3DTSS_ALPHAOP, n(Api.D3DTEXTUREOP.D3DTOP_DISABLE) },
    }) |s| _ = d.SetTextureStageState(s[0], s[1], s[2]);
}

/// The frame about to be shown, which the caller releases.
pub fn backOf(chain: *D.IDirect3DSwapChain9) Failure!*D.IDirect3DSurface9 {
    var out: *D.IDirect3DSurface9 = undefined;
    try check(chain.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &out));
    return out;
}

pub fn queryOn(device: *D.IDirect3DDevice9, what: D.D3DQUERYTYPE) Failure!*D.IDirect3DQuery9 {
    var out: *D.IDirect3DQuery9 = undefined;
    try check(device.CreateQuery(what, &out));
    return out;
}

/// False if the GPU isn't there yet. `out` is null for one that only says that. Flushes, as presenting may not.
pub fn isTold(query: *D.IDirect3DQuery9, out: anytype) Failure!bool {
    const hr = query.GetData(out, if (@TypeOf(out) == @TypeOf(null)) 0 else @sizeOf(@typeInfo(@TypeOf(out)).pointer.child), D.D3DGETDATA_FLUSH);
    try check(hr);
    // Not yet isn't a failure either
    return @backingInt(hr) == 0;
}

pub const Spots = @import("Spots.zig").Spots(D, Device, State.Targets);

/// Everything's on the thread the game presents on. Before a reset, it's released.
pub const Device = struct {
    a: std.mem.Allocator,
    shares: Shared.Shares(Device) = .{},
    marks: Shared.Marks(Device, Mark) = .{},
    device: *D.IDirect3DDevice9,

    /// The game's, while a texture that can't be copied is drawn.
    state: State = .{},

    /// Null till something's drawn.
    programs: ?Programs = null,

    /// For what's to be drawn that shaders can't read.
    between: Source.Between = .{},

    /// Those that aren't dropped.
    timings: std.ArrayList(*Times) = .empty,

    /// With a reference of its own.
    pub fn create(a: std.mem.Allocator, device: *D.IDirect3DDevice9) Failure!*Device {
        const d = try a.create(Device);
        d.* = .{ .a = a, .device = device };
        com.addRef(device);
        return d;
    }

    pub fn release(d: *Device) void {
        pending.closeAll(d.a, &d.timings);
        d.shares.deinit(d);
        d.marks.deinit(d);
        d.between.letGo();
        if (d.programs) |*x| x.deinit();
        d.state.letGo();
        com.release(d.device);
        d.a.destroy(d);
    }

    pub fn isOf(d: *const Device, device: *D.IDirect3DDevice9) bool {
        return d.device == device;
    }

    /// A `Shared` one there, or in memory for one with the game's own bytes.
    pub const Held = *D.IDirect3DSurface9;

    pub fn makeShared(d: *Device, shape: *const Shared.Shape, x: *Shared) Failure!Held {
        if (shape.native != 0) {
            // Only some can be plain surfaces, and those the GPU doesn't have are only in scratch
            const texture = memoryOn(d.device, shape, .D3DPOOL_SYSTEMMEM) catch try memoryOn(d.device, shape, .D3DPOOL_SCRATCH);
            defer com.release(texture);
            return Source.levelOf(texture, 0);
        }
        const texture = try sharing.create(d.device, shape.size[0], shape.size[1], format.fromDxgi(shape.format), &x.handle);
        // Its surface holds it
        defer com.release(texture);
        return Source.levelOf(texture, 0);
    }

    fn memoryOn(device: *D.IDirect3DDevice9, shape: *const Shared.Shape, pool: D.D3DPOOL) Failure!*D.IDirect3DTexture9 {
        var out: *D.IDirect3DTexture9 = undefined;
        try check(device.CreateTexture(shape.size[0], shape.size[1], 1, 0, @fromBackingInt(@bitCast(shape.native)), pool, &out, null));
        return out;
    }

    pub fn freeShared(d: *Device, held: *Held) void {
        d.again(held);
        com.release(held.*);
    }

    pub fn arrived(_: *Device, x: *Shared, held: *Held) Failure!void {
        if (x.handle == 0) try Source.lend(x, held.*);
    }

    pub fn again(_: *Device, held: *Held) void {
        _ = held.*.UnlockRect();
    }

    pub fn mark(d: *Device) Failure!u64 {
        return d.marks.mark(d);
    }

    pub fn reached(d: *Device) Failure!u64 {
        return d.marks.reached();
    }

    /// The mark after all that's been shared, which it has the GPU start on.
    pub fn send(d: *Device) Failure!u64 {
        const at = try d.mark();
        // Ours can't have it before it's all been sent
        _ = try d.marks.waiting.items[d.marks.waiting.items.len - 1].isReached();
        return at;
    }

    /// Copies `part` of a texture, or draws it where it can't be.
    pub fn share(d: *Device, texture: root.Texture, part: Shared.Part, why: *root.Unsupported) Error!*Shared {
        try check(d.device.TestCooperativeLevel());
        var s: Source = try .of(texture, part, why);
        defer s.release();
        if (part.is_exact) if (d.shareAsIs(&s)) |x| return x else |err| if (err != error.Failed) return err;
        const its = s.format();
        const as = if (s.isDepth()) .DXGI_FORMAT_B8G8R8A8_UNORM else format.toDxgi(its) orelse switch (Viewer.Plain.Form.of(&s.shown(.DXGI_FORMAT_B8G8R8A8_UNORM))) {
            .rgba8 => .DXGI_FORMAT_B8G8R8A8_UNORM,
            else => |f| f.dxgiOf(),
        };
        const of = s.shown(as);
        const to = try d.shares.take(d, of.shape(as, 1), of);
        errdefer to.it.release();
        d.copy(&s, to.held, format.fromDxgi(as)) catch |err| return if (err == error.Failed and Form.of(its) == null and !s.isDepth()) root.unsupported(why, .{ .d3d9 = its }) else err;
        return to.it;
    }

    /// In memory, with its own bytes. Fails if it can't be, or if a shared one has them too.
    fn shareAsIs(d: *Device, s: *Source) Failure!*Shared {
        const x = s.asIs(true) orelse return error.Failed;
        if (s.isOnGpu()) {
            if (format.toDxgi(s.format()) != null) return error.Failed;
            // Only a target's can be had
            try d.toTexture(s);
        }
        const to = try d.shares.take(d, x.shape, x.of);
        errdefer to.it.release();
        if (s.isOnGpu()) try check(d.device.GetRenderTargetData(s.surface.?, to.held)) else try s.fill(to.held);
        return to.it;
    }

    /// Copies one the GPU has to a target that's a texture.
    fn toTexture(d: *Device, s: *Source) Failure!void {
        const between = try d.between.get(d.device, &s.desc, s.desc.Format);
        errdefer com.release(between);
        const into = try Source.levelOf(between, 0);
        errdefer com.release(into);
        try check(d.device.StretchRect(s.surface.?, null, into, null, .D3DTEXF_NONE));
        s.become(between, into);
    }

    /// As `share`, of the frame about to be shown.
    pub fn shareFrame(d: *Device, chain: *D.IDirect3DSwapChain9, why: *root.Unsupported) Error!*Shared {
        const back = try backOf(chain);
        defer com.release(back);
        return d.share(.{ .handle = @intFromPtr(back), .states = .{ .all = .{ .access = 0 } } }, .{}, why);
    }

    /// `to` is as big, and is `as`.
    fn copy(d: *Device, s: *Source, to: *D.IDirect3DSurface9, as: D.D3DFORMAT) Failure!void {
        const cx = d.device;
        if (s.isDepth()) return d.copyDepth(s.surface.?, to, &s.desc);
        if (s.isAway()) try s.upload(cx) else if (s.surface) |from| {
            // Which resolves a multisampled one
            if (as == s.desc.Format and com.ok(cx.StretchRect(from, null, to, null, .D3DTEXF_NONE))) return;
            if (s.texture == null) try d.toTexture(s);
        }
        try d.draw(s, to);
    }

    /// The mean of a multisampled one's samples.
    fn copyDepth(d: *Device, from: *D.IDirect3DSurface9, to: *D.IDirect3DSurface9, desc: *const D.D3DSURFACE_DESC) Failure!void {
        if (desc.MultiSampleType == .D3DMULTISAMPLE_NONE) return d.drawDepth(from, to, desc);
        var sampled: *D.IDirect3DSurface9 = undefined;
        try check(d.device.CreateRenderTarget(desc.Width, desc.Height, .D3DFMT_A8R8G8B8, desc.MultiSampleType, desc.MultiSampleQuality, sys.of(false), &sampled, null));
        defer com.release(sampled);
        try d.drawDepth(from, sampled, desc);
        try check(d.device.StretchRect(sampled, null, to, null, .D3DTEXF_NONE));
    }

    /// Lets each `Times` that the GPU's done with be got, and frees those that were dropped.
    pub fn step(d: *Device) Failure!void {
        pending.step(&d.timings);
        d.between.tidy();
        try d.shares.step(d);
    }

    /// Has the GPU start on what it's been given.
    pub fn sendOff(d: *Device) void {
        const q = queryOn(d.device, .D3DQUERYTYPE_EVENT) catch return;
        defer com.release(q);
        _ = q.Issue(D.D3DISSUE_END);
        _ = isTold(q, null) catch {};
    }

    fn drawDepth(d: *Device, surface: *D.IDirect3DSurface9, target: *D.IDirect3DSurface9, desc: *const D.D3DSURFACE_DESC) Failure!void {
        const theirs = try d.state.enter(d.device, target, desc.Width, desc.Height);
        defer {
            d.state.leave(d.device, &theirs);
            // It'd keep what the game has set
            d.state.letGo();
        }
        try depth.draw(D, d.device, surface, target, desc.Width, desc.Height);
    }

    /// Fills `target` with a level of the same size, whatever its format.
    fn draw(d: *Device, s: *const Source, target: *D.IDirect3DSurface9) Failure!void {
        const cx = d.device;
        if (d.programs == null) d.programs = try .init(cx);
        const theirs = try d.state.enter(cx, target, s.desc.Width, s.desc.Height);
        defer {
            d.state.leave(cx, &theirs);
            // It'd keep what the game has set
            d.state.letGo();
        }
        for ([_]D.D3DRENDERSTATETYPE{ .D3DRS_SCISSORTESTENABLE, .D3DRS_ALPHABLENDENABLE, .D3DRS_WRAP0 }) |x| _ = cx.SetRenderState(x, 0);
        const code = root.shaders.d3d9;
        const at: u32 = switch (s.kind) {
            .flat => code.psCopyAt.tex,
            .deep => code.psCopyDeepAt.tex,
            .cube => code.psCopyCubeAt.tex,
        };
        for ([_]struct { D.D3DSAMPLERSTATETYPE, u32 }{
            .{ .D3DSAMP_ADDRESSU, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
            .{ .D3DSAMP_ADDRESSV, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
            .{ .D3DSAMP_ADDRESSW, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
            .{ .D3DSAMP_MINFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
            .{ .D3DSAMP_MAGFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
            .{ .D3DSAMP_MIPFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
            .{ .D3DSAMP_MIPMAPLODBIAS, 0 },
            .{ .D3DSAMP_MAXMIPLEVEL, 0 },
            .{ .D3DSAMP_SRGBTEXTURE, 0 },
        }) |x| _ = cx.SetSamplerState(at, x[0], x[1]);
        // Size 4
        try check(cx.SetFVF(D.D3DFVF_XYZ | D.D3DFVF_TEX1 | (2 << 16)));
        try check(cx.SetVertexShader(d.programs.?.vs));
        try check(cx.SetPixelShader(d.programs.?.ps[@backingInt(s.kind)]));
        try check(cx.SetTexture(at, s.texture));
        // Pixels are at whole numbers, half a pixel off
        const left = -1 - 1 / @as(f32, @floatFromInt(s.desc.Width));
        const top = 1 + 1 / @as(f32, @floatFromInt(s.desc.Height));
        var corners: [4]Shaders.Corner = undefined;
        for (&corners, s.corners, 0..) |*c, place, i| c.* = .{
            .pos = .{ if (i % 2 == 0) left else left + 2, if (i < 2) top else top - 2, 0 },
            .at = place ++ .{@as(f32, @floatFromInt(s.level))},
        };
        const began = com.ok(cx.BeginScene());
        defer if (began) {
            _ = cx.EndScene();
        };
        try check(cx.DrawPrimitiveUP(.D3DPT_TRIANGLESTRIP, 2, &corners, @sizeOf(Shaders.Corner)));
    }
};

/// What `Device.draw` draws with.
const Programs = struct {
    vs: *D.IDirect3DVertexShader9,

    /// By `Source.Kind`.
    ps: [3]*D.IDirect3DPixelShader9,

    fn init(d: *D.IDirect3DDevice9) Failure!Programs {
        const code = root.shaders.d3d9;
        const vs align(4) = code.vsCorner.*;
        var p: Programs = undefined;
        try check(d.CreateVertexShader(@ptrCast(@constCast(&vs)), &p.vs));
        errdefer com.release(p.vs);
        var made: usize = 0;
        errdefer for (p.ps[0..made]) |x| com.release(x);
        inline for (.{ code.psCopy, code.psCopyDeep, code.psCopyCube }, &p.ps) |c, *to| {
            const ps align(4) = c.*;
            try check(d.CreatePixelShader(@ptrCast(@constCast(&ps)), to));
            made += 1;
        }
        return p;
    }

    fn deinit(p: *const Programs) void {
        for (p.ps) |x| com.release(x);
        com.release(p.vs);
    }
};

/// Tells once the GPU's done with what came before it.
const Mark = struct {
    query: *D.IDirect3DQuery9,

    pub fn init(d: *Device) Failure!Mark {
        const q = try queryOn(d.device, .D3DQUERYTYPE_EVENT);
        errdefer com.release(q);
        try check(q.Issue(D.D3DISSUE_END));
        return .{ .query = q };
    }

    pub fn deinit(m: Mark) void {
        com.release(m.query);
    }

    pub fn isReached(m: *const Mark) Failure!bool {
        return isTold(m.query, null);
    }
};

const timed = @import("../timing.zig").Timing(Device, struct {
    pub const Query = *D.IDirect3DQuery9;
    pub const On = void;

    pub fn make(d: *Device) Failure!Query {
        return queryOn(d.device, .D3DQUERYTYPE_TIMESTAMP);
    }

    pub fn mark(q: Query, _: *Device, _: void) void {
        _ = q.Issue(D.D3DISSUE_END);
    }

    pub fn told(q: Query, _: *Device) Failure!?u64 {
        var ticks: u64 = 0;
        return if (try isTold(q, &ticks)) ticks else null;
    }

    pub fn drop(_: *Device, queries: []const Query) void {
        for (queries) |q| com.release(q);
    }

    pub const Speed = struct {
        /// Whether they can't be compared.
        apart: Query,

        frequency: Query,

        pub fn begin(d: *Device) Failure!Speed {
            const apart = try queryOn(d.device, .D3DQUERYTYPE_TIMESTAMPDISJOINT);
            errdefer com.release(apart);
            const s: Speed = .{ .apart = apart, .frequency = try queryOn(d.device, .D3DQUERYTYPE_TIMESTAMPFREQ) };
            _ = s.apart.Issue(D.D3DISSUE_BEGIN);
            _ = s.frequency.Issue(D.D3DISSUE_END);
            return s;
        }

        pub fn end(s: *const Speed, _: *Device) void {
            _ = s.apart.Issue(D.D3DISSUE_END);
        }

        pub fn get(s: *const Speed, _: *Device) Failure!?u64 {
            var apart = sys.of(false);
            var frequency: u64 = 0;
            if (!try isTold(s.apart, &apart) or !try isTold(s.frequency, &frequency)) return null;
            return if (sys.ok(apart)) 0 else frequency;
        }

        pub fn drop(s: *const Speed) void {
            com.release(s.apart);
            com.release(s.frequency);
        }
    };
});

pub const Clock = timed.Clock;
pub const Times = timed.Times;

test {
    _ = buffers;
    _ = @import("tests.zig");
}
