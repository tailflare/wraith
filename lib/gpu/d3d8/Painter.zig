//! Draws on D3D8 frames with its fixed functions, by the game's own device. It has no scissor, so the viewport cuts instead.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const drawing = @import("../drawing.zig");
const d3d8 = @import("root.zig");
const d3d9 = @import("../d3d9/root.zig");

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D8;
const check = d3d9.check;
const n = d3d9.n;
const Failure = root.Failure;
const Painter = @This();

/// In target pixels, but transformed, as only those are cut by a viewport.
const Vertex = extern struct {
    x: f32,
    y: f32,
    z: f32 = 0,
    color: u32,
    u: f32,
    v: f32,

    const format = D.D3DFVF_XYZ | D.D3DFVF_DIFFUSE | D.D3DFVF_TEX1;
};

const Matrix = [4][4]f32;
const identity: Matrix = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } };

device: *D.IDirect3DDevice8,

/// Null until it's drawn. It holds what the game has set, so free it before a reset.
state: ?u32 = null,

buffers: d3d9.buffers.Buffers(D, "8", Vertex, Vertex.format) = .{},

/// `on` has the game's handles.
pub fn init(_: std.mem.Allocator, on: anytype) Failure!Painter {
    return .{ .device = @ptrFromInt(on.device) };
}

/// After its textures are destroyed.
pub fn deinit(p: *Painter) void {
    p.letGo();
}

/// Of all in its default pool, which a reset fails with any of.
pub fn letGo(p: *Painter) void {
    if (p.state) |s| _ = p.device.DeleteStateBlock(s);
    p.state = null;
    p.buffers.letGo();
}

/// From full size on, each level half the last.
pub fn create(p: *Painter, levels: []const drawing.Pixels) Failure!drawing.Texture {
    var texture: *D.IDirect3DTexture8 = undefined;
    try check(p.device.CreateTexture(levels[0].width, levels[0].height, @intCast(levels.len), 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, &texture));
    errdefer com.release(texture);
    for (levels, 0..) |l, i| try d3d9.buffers.fill(D, texture, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);
    return @intFromPtr(texture);
}

/// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
pub fn update(_: *Painter, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    return d3d9.buffers.fill(D, textureOf(texture), 0, at, pixels, pitch);
}

pub fn destroy(_: *Painter, texture: drawing.Texture) void {
    com.release(textureOf(texture));
}

fn textureOf(texture: drawing.Texture) *D.IDirect3DTexture8 {
    return @ptrFromInt(@as(usize, @intCast(texture)));
}

/// Over the frame about to be shown.
pub fn draw(p: *Painter, f: drawing.Frame) Failure!void {
    const d = p.device;
    // Lost until the game resets it
    if (!com.ok(d.TestCooperativeLevel())) return;
    const target = try d3d8.backOf(d);
    defer com.release(target);
    try p.buffers.upload(d, &f);
    if (p.state) |s| try check(d.CaptureStateBlock(s)) else {
        var made: u32 = 0;
        try check(d.CreateStateBlock(.D3DSBT_ALL, &made));
        p.state = made;
    }
    // Which it doesn't hold
    const theirs: Targets = .of(d);
    defer {
        theirs.restore(d);
        // Last, as the viewport changes with the target
        _ = d.ApplyStateBlock(p.state.?);
    }
    _ = d.SetRenderTarget(target, null);
    setPipeline(d);
    _ = d.SetStreamSource(0, p.buffers.vertices, @sizeOf(Vertex));

    const began = com.ok(d.BeginScene());
    defer if (began) {
        _ = d.EndScene();
    };
    var draws = f.draws();
    while (draws.next()) |one| {
        var view: D.D3DVIEWPORT8 = .{ .X = @intCast(one.cut[0]), .Y = @intCast(one.cut[1]), .Width = @intCast(one.cut[2] - one.cut[0]), .Height = @intCast(one.cut[3] - one.cut[1]), .MaxZ = 1 };
        _ = d.SetViewport(&view);
        transform(d, .D3DTS_PROJECTION, projectionOver(one.cut));
        _ = d.SetTexture(0, @ptrCast(textureOf(one.texture)));
        p.filter(one.sharp);
        _ = d.SetIndices(p.buffers.indices, one.vertex);
        _ = d.DrawIndexedPrimitive(.D3DPT_TRIANGLELIST, 0, one.vertices, one.first, one.count / 3);
    }
}

pub const Targets = struct {
    color: ?*D.IDirect3DSurface8 = null,
    depth: ?*D.IDirect3DSurface8 = null,

    pub fn of(d: *D.IDirect3DDevice8) Targets {
        var t: Targets = .{};
        var out: *D.IDirect3DSurface8 = undefined;
        if (com.ok(d.GetRenderTarget(&out))) t.color = out;
        if (com.ok(d.GetDepthStencilSurface(&out))) t.depth = out;
        return t;
    }

    pub fn restore(t: *const Targets, d: *D.IDirect3DDevice8) void {
        if (t.color) |c| {
            _ = d.SetRenderTarget(c, t.depth);
            com.release(c);
        }
        if (t.depth) |s| com.release(s);
    }
};

/// The pixels in `cut` across clip space, so a viewport over it has them where they were.
fn projectionOver(cut: [4]i32) Matrix {
    const l: f32 = @floatFromInt(cut[0]);
    const t: f32 = @floatFromInt(cut[1]);
    const w: f32 = @floatFromInt(cut[2] - cut[0]);
    const h: f32 = @floatFromInt(cut[3] - cut[1]);
    return .{ .{ 2 / w, 0, 0, 0 }, .{ 0, -2 / h, 0, 0 }, .{ 0, 0, 1, 0 }, .{ -2 * l / w - 1, 2 * t / h + 1, 0, 1 } };
}

fn transform(d: *D.IDirect3DDevice8, which: D.D3DTRANSFORMSTATETYPE, by: Matrix) void {
    var matrix: D.D3DMATRIX = .{ .Anonymous = .{ .m = @bitCast(by) } };
    _ = d.SetTransform(which, &matrix);
}

/// Shows its biggest level's pixels as squares, or blends between pixels and levels.
fn filter(p: *Painter, sharp: bool) void {
    const at: D.D3DTEXTUREFILTERTYPE = if (sharp) .D3DTEXF_POINT else .D3DTEXF_LINEAR;
    for ([_]struct { D.D3DTEXTURESTAGESTATETYPE, D.D3DTEXTUREFILTERTYPE }{ .{ .D3DTSS_MINFILTER, at }, .{ .D3DTSS_MAGFILTER, at }, .{ .D3DTSS_MIPFILTER, if (sharp) .D3DTEXF_NONE else at } }) |s| _ = p.device.SetTextureStageState(0, s[0], n(s[1]));
}

/// Straight alpha over, textures by their vertices' colors, and nothing else.
pub fn setPipeline(d: *D.IDirect3DDevice8) void {
    _ = d.SetPixelShader(0);
    _ = d.SetVertexShader(Vertex.format);
    // `D3DTS_WORLD`, a macro
    transform(d, @fromBackingInt(256), identity);
    transform(d, .D3DTS_VIEW, identity);
    d3d9.setFixed(D, d);
    for ([_]struct { D.D3DRENDERSTATETYPE, u32 }{
        .{ .D3DRS_COLORVERTEX, 1 },
        .{ .D3DRS_VERTEXBLEND, 0 },
        .{ .D3DRS_WRAP0, 0 },
        .{ .D3DRS_DITHERENABLE, 0 },
    }) |s| _ = d.SetRenderState(s[0], s[1]);
    for ([_]struct { D.D3DTEXTURESTAGESTATETYPE, u32 }{
        .{ .D3DTSS_ADDRESSU, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
        .{ .D3DTSS_ADDRESSV, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
    }) |s| _ = d.SetTextureStageState(0, s[0], s[1]);
}

const tests = struct {
    test projectionOver {
        const m = projectionOver(.{ 10, 20, 30, 60 });
        // Its corners land on clip space's
        for ([_][4]f32{ .{ 10, 0, -1, 0 }, .{ 30, 0, 1, 0 }, .{ 20, 1, 1, 0 }, .{ 60, 1, -1, 0 } }) |c| {
            const axis: usize = @intFromFloat(c[1]);
            try std.testing.expectApproxEqAbs(c[2], c[0] * m[axis][axis] + m[3][axis], 1e-6);
        }
    }
};

test {
    _ = tests;
}
