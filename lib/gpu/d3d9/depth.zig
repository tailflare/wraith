//! Reads a D3D8 or D3D9 depth buffer, which neither can copy, by a draw against it for each of its 16 highest bits.

const os = @import("lib_os");
const root = @import("../root.zig");
const d3d9 = @import("root.zig");

const com = os.com;
const check = d3d9.check;
const n = d3d9.n;
const Failure = root.Failure;

/// ps_1_3: tex t0, texm3x2pad t1, t0, texm3x2depth t2, t0, then mov r0, c0. The depth is t1 dot what's known.
const shader = [_]u32{ 0xFFFF0103, 0x00000042, 0xB00F0000, 0x00000047, 0xB00F0001, 0xB0E40000, 0x00000054, 0xB00F0002, 0xB0E40000, 0x00000001, 0x800F0000, 0xA0E40000, 0x0000FFFF };

const Vertex = extern struct {
    x: f32,
    y: f32,
    z: f32 = 0,
    rhw: f32 = 1,
    u: f32,
    v: f32,

    /// By the known high byte, the low one, and 1.
    by: [3]f32,
    one: [3]f32 = .{ 0, 0, 1 },
};

/// Draws `depth` on `sum`: the high byte in red, the low one in green, and 1 in blue. Its caller puts the device's state back.
pub fn draw(comptime D: type, d: anytype, depth: anytype, sum: @TypeOf(depth), width: u32, height: u32) Failure!void {
    const is_8 = @TypeOf(d) != *os.sys.Win32.Graphics.Direct3D9.IDirect3DDevice9;
    // Sizes 2, 3 and 3
    const format = D.D3DFVF_XYZRHW | D.D3DFVF_TEX3 | (1 << 18) | (1 << 20);

    var known: if (is_8) *D.IDirect3DTexture8 else *D.IDirect3DTexture9 = undefined;
    if (is_8)
        try check(d.CreateTexture(width, height, 1, D.D3DUSAGE_RENDERTARGET, .D3DFMT_A8R8G8B8, .D3DPOOL_DEFAULT, &known))
    else
        try check(d.CreateTexture(width, height, 1, D.D3DUSAGE_RENDERTARGET, .D3DFMT_A8R8G8B8, .D3DPOOL_DEFAULT, &known, null));
    defer com.release(known);
    var known_surface: @TypeOf(depth) = undefined;
    try check(known.GetSurfaceLevel(0, &known_surface));
    defer com.release(known_surface);

    var tokens = shader;
    var made: if (is_8) u32 else *D.IDirect3DPixelShader9 = undefined;
    try check(d.CreatePixelShader(&tokens[0], &made));
    defer if (is_8) {
        _ = d.DeletePixelShader(made);
    } else com.release(made);

    if (is_8) try check(d.SetRenderTarget(sum, depth)) else {
        try check(d.SetRenderTarget(0, sum));
        try check(d.SetDepthStencilSurface(depth));
    }
    var view: if (is_8) D.D3DVIEWPORT8 else D.D3DVIEWPORT9 = .{ .Width = width, .Height = height, .MaxZ = 1 };
    _ = d.SetViewport(&view);
    setStates(D, d, is_8);
    try check(if (is_8) d.SetVertexShader(format) else d.SetFVF(format));
    try check(d.SetPixelShader(made));
    try check(d.SetTexture(0, @ptrCast(known)));
    try check(d.Clear(0, null, D.D3DCLEAR_TARGET, 0x000000FF, 1, 0));

    const right = @as(f32, @floatFromInt(width)) - 0.5;
    const bottom = @as(f32, @floatFromInt(height)) - 0.5;
    var bit: u32 = 0x8000;
    while (bit != 0) : (bit >>= 1) {
        try check(if (is_8) d.CopyRects(sum, null, 0, known_surface, null) else d.StretchRect(sum, null, known_surface, null, .D3DTEXF_NONE));
        const f: f32 = @floatFromInt(if (bit > 0xFF) bit >> 8 else bit);
        var color: [4]f32 = if (bit > 0xFF) .{ f / 255, 0, 0, 0 } else .{ 0, f / 255, 0, 0 };
        try check(if (is_8) d.SetPixelShaderConstant(0, &color, 1) else d.SetPixelShaderConstantF(0, &color[0], 1));
        const by: [3]f32 = .{ 255.0 * 256.0 / 65535.0, 255.0 / 65535.0, @as(f32, @floatFromInt(bit)) / 65535 };
        var corners = [_]Vertex{
            .{ .x = -0.5, .y = -0.5, .u = 0, .v = 0, .by = by },
            .{ .x = right, .y = -0.5, .u = 1, .v = 0, .by = by },
            .{ .x = -0.5, .y = bottom, .u = 0, .v = 1, .by = by },
            .{ .x = right, .y = bottom, .u = 1, .v = 1, .by = by },
        };
        const began = com.ok(d.BeginScene());
        defer if (began) {
            _ = d.EndScene();
        };
        try check(d.DrawPrimitiveUP(.D3DPT_TRIANGLESTRIP, 2, &corners, @sizeOf(Vertex)));
    }
}

/// Adds to what's there wherever it's no deeper than what's in the buffer.
fn setStates(comptime D: type, d: anytype, comptime is_8: bool) void {
    for ([_]struct { D.D3DRENDERSTATETYPE, u32 }{
        .{ .D3DRS_FILLMODE, n(D.D3DFILLMODE.D3DFILL_SOLID) },
        .{ .D3DRS_CULLMODE, n(D.D3DCULL.D3DCULL_NONE) },
        .{ .D3DRS_ZENABLE, 1 },
        .{ .D3DRS_ZWRITEENABLE, 0 },
        .{ .D3DRS_ZFUNC, n(D.D3DCMPFUNC.D3DCMP_LESSEQUAL) },
        .{ .D3DRS_STENCILENABLE, 0 },
        .{ .D3DRS_ALPHATESTENABLE, 0 },
        .{ .D3DRS_ALPHABLENDENABLE, 1 },
        .{ .D3DRS_BLENDOP, n(D.D3DBLENDOP.D3DBLENDOP_ADD) },
        .{ .D3DRS_SRCBLEND, n(D.D3DBLEND.D3DBLEND_ONE) },
        .{ .D3DRS_DESTBLEND, n(D.D3DBLEND.D3DBLEND_ONE) },
        .{ .D3DRS_FOGENABLE, 0 },
        .{ .D3DRS_DITHERENABLE, 0 },
        .{ .D3DRS_WRAP0, 0 },
        .{ .D3DRS_WRAP1, 0 },
        .{ .D3DRS_WRAP2, 0 },
        .{ .D3DRS_CLIPPING, 1 },
        .{ .D3DRS_CLIPPLANEENABLE, 0 },
        .{ .D3DRS_COLORWRITEENABLE, 0xF },
        .{ .D3DRS_MULTISAMPLEMASK, 0xFFFFFFFF },
    }) |s| _ = d.SetRenderState(s[0], s[1]);
    if (is_8) {
        _ = d.SetRenderState(.D3DRS_ZBIAS, 0);
    } else for ([_]D.D3DRENDERSTATETYPE{ .D3DRS_DEPTHBIAS, .D3DRS_SLOPESCALEDEPTHBIAS, .D3DRS_SCISSORTESTENABLE, .D3DRS_SEPARATEALPHABLENDENABLE, .D3DRS_SRGBWRITEENABLE }) |s| {
        _ = d.SetRenderState(s, 0);
    }
    for (0..3) |i| {
        _ = d.SetTextureStageState(@intCast(i), .D3DTSS_TEXCOORDINDEX, @intCast(i));
        _ = d.SetTextureStageState(@intCast(i), .D3DTSS_TEXTURETRANSFORMFLAGS, 0);
    }
    inline for (.{
        .{ "ADDRESSU", n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
        .{ "ADDRESSV", n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
        .{ "MINFILTER", n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
        .{ "MAGFILTER", n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
        .{ "MIPFILTER", n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_NONE) },
        .{ "MAXMIPLEVEL", 0 },
    }) |s| {
        if (is_8)
            _ = d.SetTextureStageState(0, @field(D.D3DTEXTURESTAGESTATETYPE, "D3DTSS_" ++ s[0]), s[1])
        else
            _ = d.SetSamplerState(0, @field(D.D3DSAMPLERSTATETYPE, "D3DSAMP_" ++ s[0]), s[1]);
    }
    if (!is_8) _ = d.SetSamplerState(0, .D3DSAMP_SRGBTEXTURE, 0);
}
