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

fn check(hr: sys.Win32.Foundation.HRESULT) Error!void {
    if (!com.ok(hr)) return error.Failed;
}

fn n(v: anytype) u32 {
    return @intCast(if (@typeInfo(@TypeOf(v)) == .@"enum") @backingInt(v) else v);
}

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

    // Remade bigger when needed
    vertices: ?*D.IDirect3DVertexBuffer8 = null,
    indices: ?*D.IDirect3DIndexBuffer8 = null,
    vertices_room: usize = 0,
    indices_room: usize = 0,

    pub fn init(_: std.mem.Allocator, handles: anytype) Error!Guest {
        return .{ .device = @ptrFromInt(handles.device) };
    }

    pub fn deinit(g: *Guest) void {
        g.letGo();
    }

    /// Of all in its default pool, which a reset fails with any of.
    pub fn letGo(g: *Guest) void {
        if (g.state) |s| _ = g.device.DeleteStateBlock(s);
        if (g.vertices) |b| com.release(b);
        if (g.indices) |b| com.release(b);
        g.* = .{ .device = g.device };
    }

    // Textures

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        var tex: *D.IDirect3DTexture8 = undefined;
        try check(g.device.CreateTexture(levels[0].width, levels[0].height, @intCast(levels.len), 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, &tex));
        errdefer com.release(tex);
        for (levels, 0..) |l, i| try fill(tex, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);
        return @intFromPtr(tex);
    }

    pub fn update(_: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        return fill(textureOf(texture), 0, at, pixels, pitch);
    }

    fn fill(tex: *D.IDirect3DTexture8, level: u32, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        var rect: sys.Win32.Foundation.RECT = .{ .left = @intCast(at.x), .top = @intCast(at.y), .right = @intCast(at.x + at.width), .bottom = @intCast(at.y + at.height) };
        var locked: D.D3DLOCKED_RECT = .{};
        try check(tex.LockRect(level, &locked, &rect, 0));
        defer _ = tex.UnlockRect(level);
        d3d9.copySwapped(@ptrCast(locked.pBits.?), @intCast(locked.Pitch), pixels, pitch, at.width, at.height);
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
        try g.upload(&f);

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
            _ = d.SetIndices(g.indices, one.vertex);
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
        _ = d.SetStreamSource(0, g.vertices, @sizeOf(Vertex));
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

    fn upload(g: *Guest, f: *const root.Frame) Error!void {
        const want = f.count();
        const usage = n(D.D3DUSAGE_DYNAMIC) | n(D.D3DUSAGE_WRITEONLY);
        if (want.vertices > g.vertices_room) {
            const room = root.roomFor(want.vertices);
            var made: *D.IDirect3DVertexBuffer8 = undefined;
            try check(g.device.CreateVertexBuffer(@intCast(room * @sizeOf(Vertex)), usage, fvf, .D3DPOOL_DEFAULT, &made));
            if (g.vertices) |old| com.release(old);
            g.vertices = made;
            g.vertices_room = room;
        }
        if (want.indices > g.indices_room) {
            const room = root.roomFor(want.indices);
            var made: *D.IDirect3DIndexBuffer8 = undefined;
            try check(g.device.CreateIndexBuffer(@intCast(room * @sizeOf(root.Index)), usage, .D3DFMT_INDEX32, .D3DPOOL_DEFAULT, &made));
            if (g.indices) |old| com.release(old);
            g.indices = made;
            g.indices_room = room;
        }
        {
            const out = try lock(Vertex, g.vertices.?);
            defer _ = g.vertices.?.Unlock();
            var i: usize = 0;
            // Its pixels' centres are on whole numbers
            for (f.lists) |l| for (l.vertices) |v| {
                out[i] = .{ .x = (v.x - f.origin[0]) * f.scale - 0.5, .y = (v.y - f.origin[1]) * f.scale - 0.5, .color = d3d9.swapped(v.color), .u = v.u, .v = v.v };
                i += 1;
            };
        }
        const out = try lock(root.Index, g.indices.?);
        defer _ = g.indices.?.Unlock();
        f.gatherIndices(out);
    }

    fn lock(comptime T: type, buffer: anytype) Error![*]T {
        var out: ?[*]u8 = null;
        try check(buffer.Lock(0, 0, @ptrCast(&out), n(D.D3DLOCK_DISCARD)));
        return @ptrCast(@alignCast(out.?));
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
