//! Draws with D3D8. Like D3D9, but without scissor rects, so clipping uses the viewport and an adjusted projection. x86 only.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const d3d9 = @import("d3d9.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D8;
const Error = root.Error;

/// ImGui's vertex, transformed, as clipping only applies to those.
const Vertex = extern struct {
    x: f32,
    y: f32,
    z: f32 = 0,
    color: u32,
    u: f32,
    v: f32,
};
const fvf = D.D3DFVF_XYZ | D.D3DFVF_DIFFUSE | D.D3DFVF_TEX1;

const check = d3d9.check;
const n = d3d9.n;

const Matrix = [4][4]f32;
const identity: Matrix = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } };

/// The pixels in `cut` across clip space, so a viewport over it has them where they were.
fn projectionOver(cut: [4]i32) Matrix {
    const l: f32 = @floatFromInt(cut[0]);
    const t: f32 = @floatFromInt(cut[1]);
    const w: f32 = @floatFromInt(cut[2] - cut[0]);
    const h: f32 = @floatFromInt(cut[3] - cut[1]);
    return .{ .{ 2 / w, 0, 0, 0 }, .{ 0, -2 / h, 0, 0 }, .{ 0, 0, 1, 0 }, .{ -2 * l / w - 1, 2 * t / h + 1, 0, 1 } };
}

/// See `root.Guest`.
pub const Guest = struct {
    device: *D.IDirect3DDevice8,

    /// The game's state while ours is set. It holds references, so free it before a reset.
    state: ?u32 = null,

    buffers: d3d9.Buffers(D, "8", Vertex, fvf) = .{},

    pub fn init(_: std.mem.Allocator, handles: anytype) Error!Guest {
        return .{ .device = @ptrFromInt(handles.device) };
    }

    pub fn deinit(g: *Guest) void {
        g.letGo();
    }

    /// Of all in its default pool, which a reset fails with any of.
    pub fn letGo(g: *Guest) void {
        if (g.state) |s| _ = g.device.DeleteStateBlock(s);
        g.state = null;
        g.buffers.letGo();
    }

    // Textures

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        var tex: *D.IDirect3DTexture8 = undefined;
        try check(g.device.CreateTexture(levels[0].width, levels[0].height, @intCast(levels.len), 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, &tex));
        errdefer com.release(tex);
        for (levels, 0..) |l, i| try d3d9.fill(D, tex, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);
        return @intFromPtr(tex);
    }

    pub fn update(_: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        return d3d9.fill(D, textureOf(texture), 0, at, pixels, pitch);
    }

    pub fn destroy(_: *Guest, texture: root.Texture) void {
        com.release(textureOf(texture));
    }

    fn textureOf(texture: root.Texture) *D.IDirect3DTexture8 {
        return @ptrFromInt(@as(usize, @intCast(texture)));
    }

    // Drawing

    pub fn draw(g: *Guest, _: anytype, f: root.Frame) Error!void {
        const d = g.device;
        // Lost until the game resets it
        if (!com.ok(d.TestCooperativeLevel())) return;
        var target: *D.IDirect3DSurface8 = undefined;
        try check(d.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &target));
        defer com.release(target);
        try g.buffers.upload(d, &f);

        if (g.state) |s| try check(d.CaptureStateBlock(s)) else {
            var made: u32 = 0;
            try check(d.CreateStateBlock(.D3DSBT_ALL, &made));
            g.state = made;
        }
        var color: ?*D.IDirect3DSurface8 = null;
        var depth: ?*D.IDirect3DSurface8 = null;
        {
            var out: *D.IDirect3DSurface8 = undefined;
            if (com.ok(d.GetRenderTarget(&out))) color = out;
            if (com.ok(d.GetDepthStencilSurface(&out))) depth = out;
        }
        defer {
            // The game's viewport changes with the target, so restore the state after
            if (color) |c| {
                _ = d.SetRenderTarget(c, depth);
                com.release(c);
            }
            if (depth) |s| com.release(s);
            _ = d.ApplyStateBlock(g.state.?);
        }
        _ = d.SetRenderTarget(target, null);
        g.setPipeline();

        const began = com.ok(d.BeginScene());
        defer if (began) {
            _ = d.EndScene();
        };
        var draws = f.draws();
        while (draws.next()) |one| {
            var view: D.D3DVIEWPORT8 = .{ .X = @intCast(one.cut[0]), .Y = @intCast(one.cut[1]), .Width = @intCast(one.cut[2] - one.cut[0]), .Height = @intCast(one.cut[3] - one.cut[1]), .MaxZ = 1 };
            _ = d.SetViewport(&view);
            g.transform(.D3DTS_PROJECTION, projectionOver(one.cut));
            _ = d.SetTexture(0, @ptrCast(textureOf(one.texture)));
            g.filter(one.sharp);
            _ = d.SetIndices(g.buffers.indices, one.vertex);
            _ = d.DrawIndexedPrimitive(.D3DPT_TRIANGLELIST, 0, one.vertices, one.first, one.count / 3);
        }
    }

    fn transform(g: *Guest, which: D.D3DTRANSFORMSTATETYPE, by: Matrix) void {
        var matrix: D.D3DMATRIX = .{ .Anonymous = .{ .m = @bitCast(by) } };
        _ = g.device.SetTransform(which, &matrix);
    }

    /// Shows its biggest level's pixels as squares, or blends between pixels and levels.
    fn filter(g: *Guest, sharp: bool) void {
        const at: D.D3DTEXTUREFILTERTYPE = if (sharp) .D3DTEXF_POINT else .D3DTEXF_LINEAR;
        for ([_]struct { D.D3DTEXTURESTAGESTATETYPE, D.D3DTEXTUREFILTERTYPE }{ .{ .D3DTSS_MINFILTER, at }, .{ .D3DTSS_MAGFILTER, at }, .{ .D3DTSS_MIPFILTER, if (sharp) .D3DTEXF_NONE else at } }) |s| _ = g.device.SetTextureStageState(0, s[0], @intCast(@backingInt(s[1])));
    }

    /// Straight alpha over, textures by their vertices' colours, and nothing else.
    fn setPipeline(g: *Guest) void {
        const d = g.device;
        _ = d.SetPixelShader(0);
        _ = d.SetVertexShader(fvf);
        _ = d.SetStreamSource(0, g.buffers.vertices, @sizeOf(Vertex));
        // `D3DTS_WORLD`, a macro
        g.transform(@fromBackingInt(256), identity);
        g.transform(.D3DTS_VIEW, identity);
        for ([_]struct { D.D3DRENDERSTATETYPE, u32 }{
            .{ .D3DRS_FILLMODE, n(D.D3DFILLMODE.D3DFILL_SOLID) },
            .{ .D3DRS_SHADEMODE, n(D.D3DSHADEMODE.D3DSHADE_GOURAUD) },
            .{ .D3DRS_CULLMODE, n(D.D3DCULL.D3DCULL_NONE) },
            .{ .D3DRS_ZENABLE, 0 },
            .{ .D3DRS_ZWRITEENABLE, 0 },
            .{ .D3DRS_STENCILENABLE, 0 },
            .{ .D3DRS_ALPHATESTENABLE, 0 },
            .{ .D3DRS_ALPHABLENDENABLE, 1 },
            .{ .D3DRS_BLENDOP, n(D.D3DBLENDOP.D3DBLENDOP_ADD) },
            .{ .D3DRS_SRCBLEND, n(D.D3DBLEND.D3DBLEND_SRCALPHA) },
            .{ .D3DRS_DESTBLEND, n(D.D3DBLEND.D3DBLEND_INVSRCALPHA) },
            .{ .D3DRS_FOGENABLE, 0 },
            .{ .D3DRS_SPECULARENABLE, 0 },
            .{ .D3DRS_LIGHTING, 0 },
            .{ .D3DRS_COLORVERTEX, 1 },
            .{ .D3DRS_VERTEXBLEND, 0 },
            .{ .D3DRS_WRAP0, 0 },
            .{ .D3DRS_DITHERENABLE, 0 },
            .{ .D3DRS_CLIPPING, 1 },
            .{ .D3DRS_COLORWRITEENABLE, 0xF },
        }) |s| _ = d.SetRenderState(s[0], s[1]);
        for ([_]struct { u32, D.D3DTEXTURESTAGESTATETYPE, u32 }{
            .{ 0, .D3DTSS_COLOROP, n(D.D3DTEXTUREOP.D3DTOP_MODULATE) },
            .{ 0, .D3DTSS_COLORARG1, D.D3DTA_TEXTURE },
            .{ 0, .D3DTSS_COLORARG2, D.D3DTA_DIFFUSE },
            .{ 0, .D3DTSS_ALPHAOP, n(D.D3DTEXTUREOP.D3DTOP_MODULATE) },
            .{ 0, .D3DTSS_ALPHAARG1, D.D3DTA_TEXTURE },
            .{ 0, .D3DTSS_ALPHAARG2, D.D3DTA_DIFFUSE },
            .{ 0, .D3DTSS_TEXCOORDINDEX, 0 },
            .{ 0, .D3DTSS_TEXTURETRANSFORMFLAGS, 0 },
            .{ 0, .D3DTSS_ADDRESSU, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
            .{ 0, .D3DTSS_ADDRESSV, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
            .{ 1, .D3DTSS_COLOROP, n(D.D3DTEXTUREOP.D3DTOP_DISABLE) },
            .{ 1, .D3DTSS_ALPHAOP, n(D.D3DTEXTUREOP.D3DTOP_DISABLE) },
        }) |s| _ = d.SetTextureStageState(s[0], s[1], s[2]);
    }
};

test projectionOver {
    const m = projectionOver(.{ 10, 20, 30, 60 });
    // Its corners land on clip space's
    for ([_][4]f32{ .{ 10, 0, -1, 0 }, .{ 30, 0, 1, 0 }, .{ 20, 1, 1, 0 }, .{ 60, 1, -1, 0 } }) |c| {
        const axis: usize = @intFromFloat(c[1]);
        try std.testing.expectApproxEqAbs(c[2], c[0] * m[axis][axis] + m[3][axis], 1e-6);
    }
}

/// See `root.capture`.
pub fn capture(a: std.mem.Allocator, handles: anytype) root.CaptureError!root.Captured {
    const device: *D.IDirect3DDevice8 = @ptrFromInt(handles.device);
    if (!com.ok(device.TestCooperativeLevel())) return error.Failed;
    var back: *D.IDirect3DSurface8 = undefined;
    try check(device.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &back));
    defer com.release(back);
    var desc: D.D3DSURFACE_DESC = .{};
    try check(back.GetDesc(&desc));
    // It can't be copied, and D3D8 can't resolve it
    if (desc.MultiSampleType != .D3DMULTISAMPLE_NONE) return error.Unsupported;
    var copy: *D.IDirect3DSurface8 = undefined;
    try check(device.CreateImageSurface(desc.Width, desc.Height, desc.Format, &copy));
    defer com.release(copy);
    try check(device.CopyRects(back, null, 0, copy, null));
    var locked: D.D3DLOCKED_RECT = .{};
    try check(copy.LockRect(&locked, null, D.D3DLOCK_READONLY));
    defer _ = copy.UnlockRect();
    // D3D9 uses the same format numbers
    return d3d9.read(a, @ptrCast(locked.pBits.?), @intCast(locked.Pitch), desc.Width, desc.Height, @fromBackingInt(@bitCast(@backingInt(desc.Format))));
}

/// See `root.read`. Managed and system memory ones lock as they are, and default pool ones are copied to one in system memory first.
pub fn readTexture(a: std.mem.Allocator, handles: anytype, texture: root.Texture2D, why: *root.Unsupported) root.CaptureError!root.Read {
    const device: *D.IDirect3DDevice8 = @ptrFromInt(handles.device);
    if (texture.handle == 0) return error.Failed;
    const source = com.query(D.IDirect3DTexture8, @ptrFromInt(std.math.cast(usize, texture.handle) orelse return root.unsupported(why, .not_2d))) orelse return root.unsupported(why, .not_2d);
    defer com.release(source);
    const count = source.GetLevelCount();
    var biggest: D.D3DSURFACE_DESC = .{};
    try check(source.GetLevelDesc(0, &biggest));
    const first = texture.first(biggest.Width, biggest.Height, count);
    // Not image surfaces, as software rendering copies no compressed level smaller than a block to one
    var copies: ?*D.IDirect3DTexture8 = null;
    defer if (copies) |c| com.release(c);
    var levels: ?root.Levels = null;
    errdefer if (levels) |*x| x.deinit(a);
    for (first..count) |l| {
        var level: *D.IDirect3DSurface8 = undefined;
        try check(source.GetSurfaceLevel(@intCast(l), &level));
        defer com.release(level);
        var desc: D.D3DSURFACE_DESC = .{};
        try check(level.GetDesc(&desc));
        // D3D9 uses the same format numbers
        const numbered: @FieldType(root.Unsupported, "d3d9") = @fromBackingInt(@bitCast(@backingInt(desc.Format)));
        const what = d3d9.formatOf(numbered) orelse return root.unsupported(why, .{ .d3d9 = numbered });
        if (levels == null) levels = try .init(a, why, what.format, biggest.Width, biggest.Height, count, first);
        const x = &levels.?;
        var copy: ?*D.IDirect3DSurface8 = null;
        defer if (copy) |c| com.release(c);
        if (desc.Pool == .D3DPOOL_DEFAULT) {
            if (copies == null) {
                var made: *D.IDirect3DTexture8 = undefined;
                try check(device.CreateTexture(biggest.Width, biggest.Height, count, 0, biggest.Format, .D3DPOOL_SYSTEMMEM, &made));
                copies = made;
            }
            var to: *D.IDirect3DSurface8 = undefined;
            try check(copies.?.GetSurfaceLevel(@intCast(l), &to));
            copy = to;
            try check(device.CopyRects(level, null, 0, to, null));
        }
        const surface = copy orelse level;
        var locked: D.D3DLOCKED_RECT = .{};
        try check(surface.LockRect(&locked, null, D.D3DLOCK_READONLY));
        defer _ = surface.UnlockRect();
        const at = x.at;
        x.add(@ptrCast(locked.pBits.?), @intCast(locked.Pitch), @intCast(l));
        what.fill(x.read.pixels[at..x.at]);
    }
    return (levels orelse return root.unsupported(why, .{ .size = .{ .width = 0, .height = 0, .levels = 0 } })).read;
}
