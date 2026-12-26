//! What a game's D3D9 device has set, put back once we've drawn with its fixed functions.

const os = @import("lib_os");
const root = @import("../root.zig");
const d3d9 = @import("root.zig");

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D9;
const check = d3d9.check;
const n = d3d9.n;
const Failure = root.Failure;
const State = @This();

/// In target pixels.
pub const Vertex = extern struct {
    x: f32,
    y: f32,
    z: f32 = 0,
    rhw: f32 = 1,
    color: u32,
    u: f32,
    v: f32,

    pub const format = D.D3DFVF_XYZRHW | D.D3DFVF_DIFFUSE | D.D3DFVF_TEX1;
};

/// Null until it's entered. It holds what the game has set, so free it before a reset.
block: ?Block = null,

/// A state block, and the offsets of vertex buffers, which one keeps from when it's made.
pub const Block = struct {
    it: *D.IDirect3DStateBlock9,
    offsets: [16]u32 = @splat(0),

    pub fn create(d: *D.IDirect3DDevice9) Failure!Block {
        var it: *D.IDirect3DStateBlock9 = undefined;
        try check(d.CreateStateBlock(.D3DSBT_ALL, &it));
        var b: Block = .{ .it = it };
        b.findOffsets(d);
        return b;
    }

    pub fn drop(b: *const Block) void {
        com.release(b.it);
    }

    pub fn capture(b: *Block, d: *D.IDirect3DDevice9) Failure!void {
        try check(b.it.Capture());
        b.findOffsets(d);
    }

    pub fn apply(b: *const Block, d: *D.IDirect3DDevice9) void {
        _ = b.it.Apply();
        for (b.offsets, 0..) |offset, i| {
            const x = Stream.of(d, @intCast(i)) orelse continue;
            defer com.release(x.buffer);
            if (x.offset != offset) _ = d.SetStreamSource(@intCast(i), x.buffer, offset, x.stride);
        }
    }

    fn findOffsets(b: *Block, d: *D.IDirect3DDevice9) void {
        for (&b.offsets, 0..) |*to, i| {
            to.* = 0;
            const x = Stream.of(d, @intCast(i)) orelse continue;
            com.release(x.buffer);
            to.* = x.offset;
        }
    }

    const Stream = struct {
        buffer: *D.IDirect3DVertexBuffer9,
        offset: u32,
        stride: u32,

        fn of(d: *D.IDirect3DDevice9, i: u32) ?Stream {
            var buffer: ?*D.IDirect3DVertexBuffer9 = null;
            var x: Stream = undefined;
            if (!com.ok(d.GetStreamSource(i, @ptrCast(&buffer), &x.offset, &x.stride))) return null;
            x.buffer = buffer orelse return null;
            return x;
        }
    };
};

pub fn letGo(s: *State) void {
    if (s.block) |*b| b.drop();
    s.block = null;
}

/// Has the device draw all over `target`, `width` by `height`. Give what it gives to `leave`.
pub fn enter(s: *State, d: *D.IDirect3DDevice9, target: *D.IDirect3DSurface9, width: u32, height: u32) Failure!Targets {
    if (s.block) |*b| try b.capture(d) else s.block = try .create(d);
    const theirs: Targets = .of(d);
    _ = d.SetRenderTarget(0, target);
    for (1..4) |i| if (theirs.color[i] != null) {
        _ = d.SetRenderTarget(@intCast(i), null);
    };
    _ = d.SetDepthStencilSurface(null);
    var view: D.D3DVIEWPORT9 = .{ .Width = width, .Height = height, .MaxZ = 1 };
    _ = d.SetViewport(&view);
    setPipeline(d);
    return theirs;
}

pub fn leave(s: *State, d: *D.IDirect3DDevice9, theirs: *const Targets) void {
    theirs.restore(d);
    // Last, as the viewport changes with the target
    s.block.?.apply(d);
}

/// What the game draws on, which a state block doesn't hold.
pub const Targets = struct {
    color: [4]?*D.IDirect3DSurface9 = @splat(null),
    depth: ?*D.IDirect3DSurface9 = null,

    pub fn of(d: *D.IDirect3DDevice9) Targets {
        var t: Targets = .{};
        for (&t.color, 0..) |*c, i| {
            var out: *D.IDirect3DSurface9 = undefined;
            if (com.ok(d.GetRenderTarget(@intCast(i), &out))) c.* = out;
        }
        var out: *D.IDirect3DSurface9 = undefined;
        if (com.ok(d.GetDepthStencilSurface(&out))) t.depth = out;
        return t;
    }

    pub fn restore(t: *const Targets, d: *D.IDirect3DDevice9) void {
        // The first can't be none
        for (t.color, 0..) |c, i| if (c != null or i != 0) {
            _ = d.SetRenderTarget(@intCast(i), c);
        };
        _ = d.SetDepthStencilSurface(t.depth);
        for (t.color) |c| if (c) |s| com.release(s);
        if (t.depth) |s| com.release(s);
    }
};

/// Straight alpha over, textures by their vertices' colors, and nothing else.
pub fn setPipeline(d: *D.IDirect3DDevice9) void {
    _ = d.SetPixelShader(null);
    _ = d.SetVertexShader(null);
    _ = d.SetFVF(Vertex.format);
    // Not drawn many times over
    _ = d.SetStreamSourceFreq(0, 1);
    d3d9.setFixed(D, d);
    for ([_]struct { D.D3DRENDERSTATETYPE, u32 }{
        .{ .D3DRS_SEPARATEALPHABLENDENABLE, 1 },
        .{ .D3DRS_BLENDOPALPHA, n(D.D3DBLENDOP.D3DBLENDOP_ADD) },
        .{ .D3DRS_SRCBLENDALPHA, n(D.D3DBLEND.D3DBLEND_ONE) },
        .{ .D3DRS_DESTBLENDALPHA, n(D.D3DBLEND.D3DBLEND_INVSRCALPHA) },
        .{ .D3DRS_SRGBWRITEENABLE, 0 },
    }) |s| _ = d.SetRenderState(s[0], s[1]);
    for ([_]struct { D.D3DSAMPLERSTATETYPE, u32 }{
        .{ .D3DSAMP_ADDRESSU, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
        .{ .D3DSAMP_ADDRESSV, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
        .{ .D3DSAMP_SRGBTEXTURE, 0 },
    }) |s| _ = d.SetSamplerState(0, s[0], s[1]);
}
