//! `Device` for D3D8, which only x86 games have. On the thread the game presents on.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const Shared = @import("../Shared.zig");
const d3d9 = @import("../d3d9/root.zig");

const com = os.com;
const sys = os.sys;
const D = os.sys.Win32.Graphics.Direct3D8;
const Error = root.Error;
const Failure = root.Failure;
const Form = d3d9.format.Form;
const check = d3d9.check;
const n = d3d9.n;
const Source = d3d9.sources.Source(D);

pub const Painter = @import("Painter.zig");

/// How many frames until the GPU's done with a copy, as D3D8 can't tell. Reading one sooner waits.
const frames_late = 2;

/// The frame about to be shown, which the caller releases.
pub fn backOf(device: *D.IDirect3DDevice8) Failure!*D.IDirect3DSurface8 {
    var out: *D.IDirect3DSurface8 = undefined;
    try check(device.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &out));
    return out;
}

pub const Spots = @import("../d3d9/Spots.zig").Spots(D, Device, Painter.Targets);

/// Before a reset, it's released.
pub const Device = struct {
    /// Nothing tells how far the GPU is.
    pub const can_only_wait = {};

    a: std.mem.Allocator,
    shares: Shared.Shares(Device) = .{},
    device: *D.IDirect3DDevice8,

    /// How many there have been.
    frame: u64 = 0,

    /// For what's to be drawn that shaders can't read, and what it's drawn on.
    between: Source.Between = .{},

    drawn: Source.Between = .{},

    /// With a reference of its own.
    pub fn create(a: std.mem.Allocator, device: *D.IDirect3DDevice8) Failure!*Device {
        const d = try a.create(Device);
        d.* = .{ .a = a, .device = device };
        com.addRef(device);
        return d;
    }

    pub fn release(d: *Device) void {
        d.shares.deinit(d);
        d.between.letGo();
        d.drawn.letGo();
        com.release(d.device);
        d.a.destroy(d);
    }

    pub fn isOf(d: *const Device, device: *D.IDirect3DDevice8) bool {
        return d.device == device;
    }

    /// A `Shared` one there, in memory.
    pub const Held = *D.IDirect3DSurface8;

    pub fn makeShared(d: *Device, shape: *const Shared.Shape, _: *Shared) Failure!Held {
        var out: Held = undefined;
        // Software rendering copies no part of a block to an image surface, so it's a texture's
        if (shape.part) |size| {
            const w, const h = size;
            var level: u5 = 1;
            while ((w << level) % 4 != 0 or (h << level) % 4 != 0) level += 1;
            var texture: *D.IDirect3DTexture8 = undefined;
            try check(d.device.CreateTexture(w << level, h << level, level + 1, 0, @fromBackingInt(@bitCast(shape.native)), .D3DPOOL_SYSTEMMEM, &texture));
            defer com.release(texture);
            return Source.levelOf(texture, level);
        }
        try check(d.device.CreateImageSurface(shape.size[0], shape.size[1], if (shape.native == 0) .D3DFMT_A8R8G8B8 else @fromBackingInt(@bitCast(shape.native)), &out));
        return out;
    }

    pub fn freeShared(d: *Device, held: *Held) void {
        d.again(held);
        com.release(held.*);
    }

    pub fn arrived(_: *Device, x: *Shared, held: *Held) Failure!void {
        try Source.lend(x, held.*);
    }

    pub fn again(_: *Device, held: *Held) void {
        _ = held.*.UnlockRect();
    }

    pub fn mark(d: *Device) Failure!u64 {
        return d.frame + frames_late;
    }

    pub fn reached(d: *Device) Failure!u64 {
        return d.frame;
    }

    pub fn send(d: *Device) Failure!u64 {
        return d.mark();
    }

    /// Copies `part` of a texture as it is, or draws it where it can't be.
    pub fn share(d: *Device, texture: root.Texture, part: Shared.Part, why: *root.Unsupported) Error!*Shared {
        try check(d.device.TestCooperativeLevel());
        var s: Source = try .of(texture, part, why);
        defer s.release();
        if (d.shareAsIs(&s, part.is_exact)) |x| return x else |err| if (err != error.Failed) return err;
        const its = s.format();
        const of = s.shown(.DXGI_FORMAT_B8G8R8A8_UNORM);
        const to = try d.shares.take(d, of.shape(of.view, 1), of);
        errdefer to.it.release();
        d.drawTo(&s, to.held) catch |err| return if (err == error.Failed and Form.of(its) == null and !s.isDepth()) root.unsupported(why, .{ .d3d9 = its }) else err;
        return to.it;
    }

    /// With its own bytes. Fails if it can't be.
    fn shareAsIs(d: *Device, s: *Source, is_exact: bool) Failure!*Shared {
        const x = s.asIs(is_exact) orelse return error.Failed;
        // Copied to memory, it'd have no alpha
        if (s.desc.MultiSampleType != .D3DMULTISAMPLE_NONE) try d.toTexture(s);
        var shape = x.shape;
        const size = [2]u32{ s.desc.Width, s.desc.Height };
        if (root.isCompressed(x.of.form.format()) and !std.meta.eql(size, shape.size)) shape.part = size;
        const to = try d.shares.take(d, shape, x.of);
        errdefer to.it.release();
        if (s.isOnGpu()) try check(d.device.CopyRects(s.surface, null, 0, to.held, null)) else try s.fill(to.held);
        return to.it;
    }

    /// Copies one the GPU has to a target that's a texture, which resolves it.
    fn toTexture(d: *Device, s: *Source) Failure!void {
        const between = try d.between.get(d.device, &s.desc, s.desc.Format);
        errdefer com.release(between);
        const into = try Source.levelOf(between, 0);
        errdefer com.release(into);
        try check(d.device.CopyRects(s.surface, null, 0, into, null));
        s.become(between, into);
    }

    /// As `share`, of the frame about to be shown.
    pub fn shareFrame(d: *Device, why: *root.Unsupported) Error!*Shared {
        const back = try backOf(d.device);
        defer com.release(back);
        return d.share(.{ .handle = @intFromPtr(back), .states = .{ .all = .{ .access = 0 } } }, .{}, why);
    }

    /// `to` is as big, and is BGRA.
    fn drawTo(d: *Device, s: *Source, to: *D.IDirect3DSurface8) Failure!void {
        const cx = d.device;
        const is_depth = s.isDepth();
        if (!is_depth) {
            if (s.isAway()) try s.upload(cx) else if (s.texture == null) try d.toTexture(s);
        }
        const drawn = try d.drawn.get(cx, &s.desc, .D3DFMT_A8R8G8B8);
        defer com.release(drawn);
        const target = try Source.levelOf(drawn, 0);
        defer com.release(target);
        if (is_depth) try d.copyDepth(s.surface.?, target, &s.desc) else try d.draw(s, target);
        try check(cx.CopyRects(target, null, 0, to, null));
    }

    /// The mean of a multisampled one's samples.
    fn copyDepth(d: *Device, from: *D.IDirect3DSurface8, to: *D.IDirect3DSurface8, desc: *const D.D3DSURFACE_DESC) Failure!void {
        if (desc.MultiSampleType == .D3DMULTISAMPLE_NONE) return d.drawDepth(from, to, desc);
        var sampled: *D.IDirect3DSurface8 = undefined;
        try check(d.device.CreateRenderTarget(desc.Width, desc.Height, .D3DFMT_A8R8G8B8, desc.MultiSampleType, sys.of(false), &sampled));
        defer com.release(sampled);
        try d.drawDepth(from, sampled, desc);
        try check(d.device.CopyRects(sampled, null, 0, to, null));
    }

    const Vertex = extern struct {
        x: f32,
        y: f32,
        z: f32 = 0,
        rhw: f32 = 1,
        at: [3]f32,

        /// Size 3.
        const format = D.D3DFVF_XYZRHW | D.D3DFVF_TEX1 | (1 << 16);
    };

    /// Fills `target` with a level of the same size, whatever its format.
    fn draw(d: *Device, s: *const Source, target: *D.IDirect3DSurface8) Failure!void {
        const cx = d.device;
        const theirs: Theirs = try .of(cx);
        defer theirs.restore(cx);
        try check(cx.SetTexture(0, null));
        try check(cx.SetRenderTarget(target, null));
        var view: D.D3DVIEWPORT8 = .{ .Width = s.desc.Width, .Height = s.desc.Height, .MaxZ = 1 };
        try check(cx.SetViewport(&view));
        Painter.setPipeline(cx);
        try check(cx.SetVertexShader(Vertex.format));
        _ = cx.SetRenderState(.D3DRS_ALPHABLENDENABLE, 0);
        for ([_]struct { D.D3DTEXTURESTAGESTATETYPE, u32 }{
            .{ .D3DTSS_COLOROP, n(D.D3DTEXTUREOP.D3DTOP_SELECTARG1) },
            .{ .D3DTSS_ALPHAOP, n(D.D3DTEXTUREOP.D3DTOP_SELECTARG1) },
            .{ .D3DTSS_ADDRESSW, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
            .{ .D3DTSS_MINFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
            .{ .D3DTSS_MAGFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
            // It's always the level asked for, as no smaller one is wanted
            .{ .D3DTSS_MIPFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
            .{ .D3DTSS_MIPMAPLODBIAS, @bitCast(@as(f32, -16)) },
            .{ .D3DTSS_MAXMIPLEVEL, s.level },
        }) |x| _ = cx.SetTextureStageState(0, x[0], x[1]);
        try check(cx.SetTexture(0, s.texture));
        // Pixels are at whole numbers
        const right = @as(f32, @floatFromInt(s.desc.Width)) - 0.5;
        const bottom = @as(f32, @floatFromInt(s.desc.Height)) - 0.5;
        var corners: [4]Vertex = undefined;
        for (&corners, s.corners, 0..) |*c, at, i| c.* = .{ .x = if (i % 2 == 0) -0.5 else right, .y = if (i < 2) -0.5 else bottom, .at = at };
        const began = com.ok(cx.BeginScene());
        defer if (began) {
            _ = cx.EndScene();
        };
        try check(cx.DrawPrimitiveUP(.D3DPT_TRIANGLESTRIP, 2, &corners, @sizeOf(Vertex)));
    }

    /// Once a frame.
    pub fn step(d: *Device) Failure!void {
        d.frame += 1;
        d.between.tidy();
        d.drawn.tidy();
        try d.shares.step(d);
    }

    fn drawDepth(d: *Device, surface: *D.IDirect3DSurface8, target: *D.IDirect3DSurface8, desc: *const D.D3DSURFACE_DESC) Failure!void {
        const theirs: Theirs = try .of(d.device);
        defer theirs.restore(d.device);
        try d3d9.depth.draw(D, d.device, surface, target, desc.Width, desc.Height);
    }
};

/// What the game has set, to be put back.
const Theirs = struct {
    state: u32,
    targets: Painter.Targets,

    fn of(d: *D.IDirect3DDevice8) Failure!Theirs {
        var state: u32 = 0;
        try check(d.CreateStateBlock(.D3DSBT_ALL, &state));
        return .{ .state = state, .targets = .of(d) };
    }

    fn restore(t: *const Theirs, d: *D.IDirect3DDevice8) void {
        t.targets.restore(d);
        // Last, as the viewport changes with the target
        _ = d.ApplyStateBlock(t.state);
        _ = d.DeleteStateBlock(t.state);
    }
};

test {
    _ = Painter;
    _ = @import("tests.zig");
}
