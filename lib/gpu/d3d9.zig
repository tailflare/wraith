//! Draws with D3D9's fixed-function pipeline, as it can't run our shaders. Textures are converted to BGRA. No HDR.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const Live = @import("Live.zig");
const Awaited = @import("awaited.zig").Awaited;

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D9;
const Error = root.Error;

/// ImGui's vertex in target pixels, for the pipeline.
const Vertex = extern struct {
    x: f32,
    y: f32,
    z: f32 = 0,
    rhw: f32 = 1,
    color: u32,
    u: f32,
    v: f32,
};
const fvf = D.D3DFVF_XYZRHW | D.D3DFVF_DIFFUSE | D.D3DFVF_TEX1;

/// RGBA, red lowest, as ARGB, and back.
pub fn swapped(rgba: u32) u32 {
    return (rgba & 0xFF00FF00) | ((rgba & 0xFF) << 16) | ((rgba >> 16) & 0xFF);
}

/// `height` rows of `width` pixels, red and blue swapped.
pub fn copySwapped(to: [*]u8, to_pitch: usize, from: [*]const u8, from_pitch: usize, width: usize, height: usize) void {
    for (0..height) |y| {
        const out: [*]align(1) u32 = @ptrCast(to + y * to_pitch);
        const in: [*]align(1) const u32 = @ptrCast(from + y * from_pitch);
        for (0..width) |x| out[x] = swapped(in[x]);
    }
}

pub fn check(hr: sys.Win32.Foundation.HRESULT) Error!void {
    if (!com.ok(hr)) return error.Failed;
}

/// A constant's value.
pub fn n(v: anytype) u32 {
    return @intCast(if (@typeInfo(@TypeOf(v)) == .@"enum") @backingInt(v) else v);
}

/// Writes `pixels` to `at` in level `level` of `tex`, a texture of `D3d`'s.
pub fn fill(comptime D3d: type, tex: anytype, level: u32, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
    var rect: sys.Win32.Foundation.RECT = .{ .left = @intCast(at.x), .top = @intCast(at.y), .right = @intCast(at.x + at.width), .bottom = @intCast(at.y + at.height) };
    var locked: D3d.D3DLOCKED_RECT = .{};
    try check(tex.LockRect(level, &locked, &rect, 0));
    defer _ = tex.UnlockRect(level);
    copySwapped(@ptrCast(locked.pBits.?), @intCast(locked.Pitch), pixels, pitch, at.width, at.height);
}

/// The vertices and indices of `D3d`'s frames, whose interfaces' names end with `v`, remade bigger when needed.
pub fn Buffers(comptime D3d: type, comptime v: []const u8, comptime OneVertex: type, comptime format: u32) type {
    return struct {
        const Self = @This();
        const Device = @field(D3d, "IDirect3DDevice" ++ v);
        const Vertices = @field(D3d, "IDirect3DVertexBuffer" ++ v);
        const Indices = @field(D3d, "IDirect3DIndexBuffer" ++ v);

        /// Its functions that make them can share them.
        const shares = @hasDecl(D3d, "IDirect3DDevice9");

        vertices: ?*Vertices = null,
        indices: ?*Indices = null,
        vertices_room: usize = 0,
        indices_room: usize = 0,

        pub fn letGo(b: *Self) void {
            if (b.vertices) |x| com.release(x);
            if (b.indices) |x| com.release(x);
            b.* = .{};
        }

        pub fn upload(b: *Self, device: *Device, f: *const root.Frame) Error!void {
            const want = f.count();
            const usage = n(D3d.D3DUSAGE_DYNAMIC) | n(D3d.D3DUSAGE_WRITEONLY);
            if (want.vertices > b.vertices_room) {
                const room = root.roomFor(want.vertices);
                var made: *Vertices = undefined;
                const size: u32 = @intCast(room * @sizeOf(OneVertex));
                try check(if (shares) device.CreateVertexBuffer(size, usage, format, .D3DPOOL_DEFAULT, &made, null) else device.CreateVertexBuffer(size, usage, format, .D3DPOOL_DEFAULT, &made));
                if (b.vertices) |old| com.release(old);
                b.vertices = made;
                b.vertices_room = room;
            }
            if (want.indices > b.indices_room) {
                const room = root.roomFor(want.indices);
                var made: *Indices = undefined;
                const size: u32 = @intCast(room * @sizeOf(root.Index));
                try check(if (shares) device.CreateIndexBuffer(size, usage, .D3DFMT_INDEX32, .D3DPOOL_DEFAULT, &made, null) else device.CreateIndexBuffer(size, usage, .D3DFMT_INDEX32, .D3DPOOL_DEFAULT, &made));
                if (b.indices) |old| com.release(old);
                b.indices = made;
                b.indices_room = room;
            }
            {
                const out = try lock(OneVertex, b.vertices.?);
                defer _ = b.vertices.?.Unlock();
                var i: usize = 0;
                // Its pixels' centres are on whole numbers
                for (f.lists) |l| for (l.vertices) |x| {
                    out[i] = .{ .x = (x.x - f.origin[0]) * f.scale - 0.5, .y = (x.y - f.origin[1]) * f.scale - 0.5, .color = swapped(x.color), .u = x.u, .v = x.v };
                    i += 1;
                };
            }
            const out = try lock(root.Index, b.indices.?);
            defer _ = b.indices.?.Unlock();
            f.gatherIndices(out);
        }

        fn lock(comptime T: type, buffer: anytype) Error![*]T {
            var out: *anyopaque = undefined;
            try check(buffer.Lock(0, 0, @ptrCast(&out), n(D3d.D3DLOCK_DISCARD)));
            return @ptrCast(@alignCast(out));
        }
    };
}

/// See `root.Guest`.
pub const Guest = struct {
    device: *D.IDirect3DDevice9,
    chain: *D.IDirect3DSwapChain9,

    /// Its default pool survives a reset, and it has no managed one.
    ex: bool,

    /// The game's state while ours is set. It holds references, so free it before a reset.
    state: ?*D.IDirect3DStateBlock9 = null,

    buffers: Buffers(D, "9", Vertex, fvf) = .{},

    pub fn init(_: std.mem.Allocator, handles: anytype) Error!Guest {
        const device: *D.IDirect3DDevice9 = @ptrFromInt(handles.device);
        const ex = com.query(D.IDirect3DDevice9Ex, device);
        if (ex) |d| com.release(d);
        return .{ .device = device, .chain = @ptrFromInt(handles.swapChain), .ex = ex != null };
    }

    pub fn deinit(g: *Guest) void {
        g.letGo();
    }

    /// Of all in its default pool, which a reset fails with any of.
    pub fn letGo(g: *Guest) void {
        if (g.state) |s| com.release(s);
        g.state = null;
        g.buffers.letGo();
    }

    // Textures

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        var tex: *D.IDirect3DTexture9 = undefined;
        try check(g.device.CreateTexture(levels[0].width, levels[0].height, @intCast(levels.len), if (g.ex) n(D.D3DUSAGE_DYNAMIC) else 0, .D3DFMT_A8R8G8B8, if (g.ex) .D3DPOOL_DEFAULT else .D3DPOOL_MANAGED, &tex, null));
        errdefer com.release(tex);
        for (levels, 0..) |l, i| try fill(D, tex, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);
        return @intFromPtr(tex);
    }

    pub fn update(_: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        return fill(D, textureOf(texture), 0, at, pixels, pitch);
    }

    pub fn destroy(_: *Guest, texture: root.Texture) void {
        com.release(textureOf(texture));
    }

    fn textureOf(texture: root.Texture) *D.IDirect3DTexture9 {
        return @ptrFromInt(@as(usize, @intCast(texture)));
    }

    // Drawing

    pub fn draw(g: *Guest, _: anytype, f: root.Frame) Error!void {
        const d = g.device;
        // Lost until the game resets it
        if (!com.ok(d.TestCooperativeLevel())) return;
        var target: *D.IDirect3DSurface9 = undefined;
        try check(g.chain.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &target));
        defer com.release(target);
        try g.buffers.upload(d, &f);

        if (g.state) |s| try check(s.Capture()) else {
            var made: *D.IDirect3DStateBlock9 = undefined;
            try check(d.CreateStateBlock(.D3DSBT_ALL, &made));
            g.state = made;
        }
        const theirs: Targets = .save(d);
        defer {
            theirs.restore(d);
            _ = g.state.?.Apply();
        }
        _ = d.SetRenderTarget(0, target);
        for (1..4) |i| if (theirs.color[i] != null) {
            _ = d.SetRenderTarget(@intCast(i), null);
        };
        _ = d.SetDepthStencilSurface(null);
        var view: D.D3DVIEWPORT9 = .{ .Width = f.width, .Height = f.height, .MaxZ = 1 };
        _ = d.SetViewport(&view);
        setPipeline(d);
        _ = d.SetStreamSource(0, g.buffers.vertices, 0, @sizeOf(Vertex));
        _ = d.SetIndices(g.buffers.indices);
        _ = d.SetRenderState(.D3DRS_SCISSORTESTENABLE, 1);

        const began = com.ok(d.BeginScene());
        defer if (began) {
            _ = d.EndScene();
        };
        var draws = f.draws();
        while (draws.next()) |one| {
            var rect: sys.Win32.Foundation.RECT = .{ .left = one.cut[0], .top = one.cut[1], .right = one.cut[2], .bottom = one.cut[3] };
            _ = d.SetScissorRect(&rect);
            _ = d.SetTexture(0, @ptrCast(textureOf(one.texture)));
            g.filter(one.sharp);
            _ = d.DrawIndexedPrimitive(.D3DPT_TRIANGLELIST, @intCast(one.vertex), 0, one.vertices, one.first, one.count / 3);
        }
    }

    /// Shows its biggest level's pixels as squares, or blends between pixels and levels.
    fn filter(g: *Guest, sharp: bool) void {
        const at: D.D3DTEXTUREFILTERTYPE = if (sharp) .D3DTEXF_POINT else .D3DTEXF_LINEAR;
        for ([_]struct { D.D3DSAMPLERSTATETYPE, D.D3DTEXTUREFILTERTYPE }{ .{ .D3DSAMP_MINFILTER, at }, .{ .D3DSAMP_MAGFILTER, at }, .{ .D3DSAMP_MIPFILTER, if (sharp) .D3DTEXF_NONE else at } }) |s| _ = g.device.SetSamplerState(0, s[0], @intCast(@backingInt(s[1])));
    }
};

/// Straight alpha over, textures by their vertices' colours, and nothing else.
fn setPipeline(d: *D.IDirect3DDevice9) void {
    _ = d.SetPixelShader(null);
    _ = d.SetVertexShader(null);
    _ = d.SetFVF(fvf);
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
        .{ .D3DRS_SEPARATEALPHABLENDENABLE, 1 },
        .{ .D3DRS_BLENDOPALPHA, n(D.D3DBLENDOP.D3DBLENDOP_ADD) },
        .{ .D3DRS_SRCBLENDALPHA, n(D.D3DBLEND.D3DBLEND_ONE) },
        .{ .D3DRS_DESTBLENDALPHA, n(D.D3DBLEND.D3DBLEND_INVSRCALPHA) },
        .{ .D3DRS_FOGENABLE, 0 },
        .{ .D3DRS_SPECULARENABLE, 0 },
        .{ .D3DRS_LIGHTING, 0 },
        .{ .D3DRS_CLIPPING, 1 },
        .{ .D3DRS_COLORWRITEENABLE, 0xF },
        .{ .D3DRS_SRGBWRITEENABLE, 0 },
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
        .{ 1, .D3DTSS_COLOROP, n(D.D3DTEXTUREOP.D3DTOP_DISABLE) },
        .{ 1, .D3DTSS_ALPHAOP, n(D.D3DTEXTUREOP.D3DTOP_DISABLE) },
    }) |s| _ = d.SetTextureStageState(s[0], s[1], s[2]);
    for ([_]struct { D.D3DSAMPLERSTATETYPE, u32 }{
        .{ .D3DSAMP_ADDRESSU, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
        .{ .D3DSAMP_ADDRESSV, n(D.D3DTEXTUREADDRESS.D3DTADDRESS_CLAMP) },
        .{ .D3DSAMP_SRGBTEXTURE, 0 },
    }) |s| _ = d.SetSamplerState(0, s[0], s[1]);
}

/// What they draw on, which a state block doesn't hold.
const Targets = struct {
    color: [4]?*D.IDirect3DSurface9 = @splat(null),
    depth: ?*D.IDirect3DSurface9 = null,

    fn save(d: *D.IDirect3DDevice9) Targets {
        var t: Targets = .{};
        for (&t.color, 0..) |*c, i| {
            var out: *D.IDirect3DSurface9 = undefined;
            if (com.ok(d.GetRenderTarget(@intCast(i), &out))) c.* = out;
        }
        var out: *D.IDirect3DSurface9 = undefined;
        if (com.ok(d.GetDepthStencilSurface(&out))) t.depth = out;
        return t;
    }

    fn restore(t: *const Targets, d: *D.IDirect3DDevice9) void {
        // The first can't be none
        for (t.color, 0..) |c, i| if (c != null or i != 0) {
            _ = d.SetRenderTarget(@intCast(i), c);
        };
        _ = d.SetDepthStencilSurface(t.depth);
        for (t.color) |c| if (c) |s| com.release(s);
        if (t.depth) |s| com.release(s);
    }
};

test swapped {
    try std.testing.expectEqual(0x80332211, swapped(0x80112233));
}

/// A game's frames, in textures our own device opens.
pub const Shared = struct {
    device: *D.IDirect3DDevice9,
    desc: D.D3DSURFACE_DESC,
    awaited: Awaited(Texture),
    timer: ?Timer,

    const Texture = struct {
        surface: *D.IDirect3DSurface9,

        /// Whether the GPU's done with the last copy.
        done: *D.IDirect3DQuery9,

        pub fn deinit(t: Texture) void {
            com.release(t.done);
            com.release(t.surface);
        }

        pub fn arrived(t: *const Texture) Error!bool {
            // Sent off if it's still here, as a present to a window that isn't seen doesn't
            const hr = t.done.GetData(null, 0, D.D3DGETDATA_FLUSH);
            try check(hr);
            return @backingInt(hr) == 0;
        }
    };

    const Make = struct {
        device: *D.IDirect3DDevice9,
        width: u32,
        height: u32,
        format: D.D3DFORMAT,

        pub fn texture(m: Make, handle: *usize) Error!Texture {
            const made = try share(m.device, m.width, m.height, m.format, handle);
            // Its surface holds it
            defer com.release(made);
            var surface: *D.IDirect3DSurface9 = undefined;
            try check(made.GetSurfaceLevel(0, &surface));
            errdefer com.release(surface);
            var done: *D.IDirect3DQuery9 = undefined;
            try check(m.device.CreateQuery(.D3DQUERYTYPE_EVENT, &done));
            return .{ .surface = surface, .done = done };
        }
    };

    /// The frame about to be shown.
    pub const Back = struct {
        device: *D.IDirect3DDevice9,
        surface: *D.IDirect3DSurface9,
        desc: D.D3DSURFACE_DESC,

        pub fn of(handles: anytype) Error!Back {
            const device: *D.IDirect3DDevice9 = @ptrFromInt(handles.device);
            const chain: *D.IDirect3DSwapChain9 = @ptrFromInt(handles.swapChain);
            if (!com.ok(device.TestCooperativeLevel())) return error.DeviceLost;
            var b: Back = .{ .device = device, .surface = undefined, .desc = .{} };
            try check(chain.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &b.surface));
            errdefer com.release(b.surface);
            try check(b.surface.GetDesc(&b.desc));
            return b;
        }

        pub fn release(b: *const Back) void {
            com.release(b.surface);
        }
    };

    pub fn init(back: *const Back) Error!Shared {
        const format: D.D3DFORMAT = switch (back.desc.Format) {
            // The one of the two that D3D11 has
            .D3DFMT_A2R10G10B10, .D3DFMT_A2B10G10R10 => .D3DFMT_A2B10G10R10,
            .D3DFMT_A16B16G16R16F => .D3DFMT_A16B16G16R16F,
            else => .D3DFMT_A8R8G8B8,
        };
        var s: Shared = .{ .device = back.device, .desc = back.desc, .awaited = try .init(Make{ .device = back.device, .width = back.desc.Width, .height = back.desc.Height, .format = format }), .timer = null };
        s.timer = Timer.init(back.device) catch null;
        com.addRef(back.device);
        return s;
    }

    pub fn deinit(s: *Shared) void {
        if (s.timer) |*t| t.deinit();
        s.awaited.deinit();
        com.release(s.device);
        s.* = undefined;
    }

    /// It's for frames like `back`.
    pub fn fits(s: *const Shared, back: *const Back) bool {
        return s.device == back.device and s.desc.Width == back.desc.Width and s.desc.Height == back.desc.Height and s.desc.Format == back.desc.Format;
    }

    /// False if there's no free texture to copy to.
    pub fn copy(s: *Shared, back: *const Back, sent: Live.Sent, reading: [Live.most]bool) Error!bool {
        const t = s.awaited.take(reading) orelse return false;
        const timed = if (s.timer) |*x| x.begin() else false;
        // Which resolves a multisampled one
        const hr = s.device.StretchRect(back.surface, null, t.surface, null, .D3DTEXF_NONE);
        if (timed) s.timer.?.end();
        try check(hr);
        try check(t.done.Issue(D.D3DISSUE_END));
        s.awaited.sent(sent);
        return true;
    }

    pub fn arrived(s: *Shared) Error!?Live.Arrived {
        return s.awaited.arrived();
    }

    pub fn given(s: *const Shared) Live.Given {
        return s.awaited.given;
    }

    /// What one took of the GPU, in nanoseconds, once each time it's known.
    pub fn took(s: *Shared) ?u64 {
        return if (s.timer) |*t| t.read() else null;
    }
};

/// How long some of a device's work takes the GPU, one lot at a time.
const Timer = struct {
    disjoint: *D.IDirect3DQuery9,
    frequency: *D.IDirect3DQuery9,
    from: *D.IDirect3DQuery9,
    to: *D.IDirect3DQuery9,
    waiting: bool = false,

    fn init(device: *D.IDirect3DDevice9) Error!Timer {
        var made: [4]*D.IDirect3DQuery9 = undefined;
        var i: usize = 0;
        errdefer for (made[0..i]) |q| com.release(q);
        for ([_]D.D3DQUERYTYPE{ .D3DQUERYTYPE_TIMESTAMPDISJOINT, .D3DQUERYTYPE_TIMESTAMPFREQ, .D3DQUERYTYPE_TIMESTAMP, .D3DQUERYTYPE_TIMESTAMP }) |kind| {
            try check(device.CreateQuery(kind, &made[i]));
            i += 1;
        }
        return .{ .disjoint = made[0], .frequency = made[1], .from = made[2], .to = made[3] };
    }

    fn deinit(t: *Timer) void {
        for ([_]*D.IDirect3DQuery9{ t.disjoint, t.frequency, t.from, t.to }) |q| com.release(q);
    }

    /// False if the last isn't known yet.
    fn begin(t: *Timer) bool {
        if (t.waiting) return false;
        _ = t.disjoint.Issue(D.D3DISSUE_BEGIN);
        _ = t.frequency.Issue(D.D3DISSUE_END);
        _ = t.from.Issue(D.D3DISSUE_END);
        return true;
    }

    fn end(t: *Timer) void {
        _ = t.to.Issue(D.D3DISSUE_END);
        _ = t.disjoint.Issue(D.D3DISSUE_END);
        t.waiting = true;
    }

    fn read(t: *Timer) ?u64 {
        if (!t.waiting) return null;
        var apart: sys.Win32.Foundation.BOOL = sys.of(false);
        var frequency: u64 = 0;
        var from: u64 = 0;
        var to: u64 = 0;
        if (!known(t.disjoint, &apart) or !known(t.frequency, &frequency) or !known(t.from, &from) or !known(t.to, &to)) return null;
        t.waiting = false;
        if (sys.ok(apart) or frequency == 0) return null;
        return @intCast(@as(u128, to -| from) * std.time.ns_per_s / frequency);
    }

    fn known(query: *D.IDirect3DQuery9, out: anytype) bool {
        return @backingInt(query.GetData(out, @sizeOf(@TypeOf(out.*)), 0)) == 0;
    }
};

/// A target other devices can open by `handle`. D3D9 only allows it on Ex devices, so its check is patched out during the call.
fn share(device: *D.IDirect3DDevice9, width: u32, height: u32, format: D.D3DFORMAT, handle: *usize) Error!*D.IDirect3DTexture9 {
    return shareAsIs(device, width, height, format, handle) catch |err| {
        const found = ExCheck.find(os.module.systemLoaded("d3d9.dll") orelse return err) orelse return err;
        found.set(false) catch return err;
        defer found.set(true) catch {};
        return shareAsIs(device, width, height, format, handle);
    };
}

fn shareAsIs(device: *D.IDirect3DDevice9, width: u32, height: u32, format: D.D3DFORMAT, handle: *usize) Error!*D.IDirect3DTexture9 {
    var out: sys.Win32.Foundation.HANDLE = @fromBackingInt(0);
    // If one exists already, share that
    var made: ?*D.IDirect3DTexture9 = null;
    try check(device.CreateTexture(width, height, 1, n(D.D3DUSAGE_RENDERTARGET), format, .D3DPOOL_DEFAULT, @ptrCast(&made), &out));
    const texture = made orelse return error.Failed;
    handle.* = @bitCast(@backingInt(out));
    if (handle.* != 0) return texture;
    com.release(texture);
    return error.Failed;
}

/// The check in `CreateTexture` that refuses shared handles on non-Ex devices. One byte of a branch only calls with a handle reach, so it's safe to patch while running.
const ExCheck = struct {
    at: usize,

    const is64 = @sizeOf(usize) == 8;

    // mov rax, [rcx + direct3d]; cmp [rax + isEx], ebx; je refuse; jmp on
    // cmp [esi + caps2], 0; jge refuse; mov eax, [esi + direct3d]; cmp [eax + isEx], 0; jne on; push 0x30
    const any = null;
    const sig: []const ?u8 = if (is64)
        &.{ 0x48, 0x8B, 0x81, any, any, any, any, 0x39, 0x98, any, any, any, any, 0x0F, 0x84, any, any, any, any, 0xE9 }
    else
        &.{ 0x83, 0xBE, any, any, any, any, 0x00, 0x7D, 0x0F, 0x8B, 0x86, any, any, any, any, 0x83, 0xB8, any, any, any, any, 0x00, 0x75, 0x0C, 0x6A, 0x30 };
    const offset = if (is64) 14 else 22;

    /// Never taken after a compare with 0 as `jo`, or always as `jmp`.
    const off: u8 = if (is64) 0x80 else 0xEB;

    /// Null if it isn't found exactly once.
    fn find(dll: usize) ?ExCheck {
        const text = (os.module.section(dll, ".text") catch return null) orelse return null;
        const code = @as([*]const u8, @ptrFromInt(text.start))[0..text.len];
        var found: ?usize = null;
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, code, i, sig[0].?)) |at| : (i = at + 1) {
            if (at + sig.len > code.len) break;
            const same = for (sig, code[at..][0..sig.len]) |want, got| {
                if (want) |w| if (w != got) break false;
            } else true;
            if (!same) continue;
            if (found != null) return null;
            found = at;
        }
        return .{ .at = text.start + (found orelse return null) + offset };
    }

    fn set(c: ExCheck, on: bool) error{ProtectFailed}!void {
        return os.memory.writeCode(c.at, &.{if (on) sig[offset].? else off});
    }
};

/// See `root.capture`.
pub fn capture(a: std.mem.Allocator, handles: anytype) root.CaptureError!root.Captured {
    const device: *D.IDirect3DDevice9 = @ptrFromInt(handles.device);
    const chain: *D.IDirect3DSwapChain9 = @ptrFromInt(handles.swapChain);
    if (!com.ok(device.TestCooperativeLevel())) return error.Failed;
    var back: *D.IDirect3DSurface9 = undefined;
    try check(chain.GetBackBuffer(0, .D3DBACKBUFFER_TYPE_MONO, &back));
    defer com.release(back);
    var desc: D.D3DSURFACE_DESC = .{};
    try check(back.GetDesc(&desc));
    // A multisampled one is resolved first, as only one that isn't can be read
    var resolved: ?*D.IDirect3DSurface9 = null;
    defer if (resolved) |r| com.release(r);
    if (desc.MultiSampleType != .D3DMULTISAMPLE_NONE) {
        var one: *D.IDirect3DSurface9 = undefined;
        try check(device.CreateRenderTarget(desc.Width, desc.Height, desc.Format, .D3DMULTISAMPLE_NONE, 0, sys.of(false), &one, null));
        resolved = one;
        try check(device.StretchRect(back, null, one, null, .D3DTEXF_NONE));
    }
    var copy: *D.IDirect3DSurface9 = undefined;
    try check(device.CreateOffscreenPlainSurface(desc.Width, desc.Height, desc.Format, .D3DPOOL_SYSTEMMEM, &copy, null));
    defer com.release(copy);
    try check(device.GetRenderTargetData(resolved orelse back, copy));
    var locked: D.D3DLOCKED_RECT = .{};
    try check(copy.LockRect(&locked, null, D.D3DLOCK_READONLY));
    defer _ = copy.UnlockRect();
    return read(a, @ptrCast(locked.pBits.?), @intCast(locked.Pitch), desc.Width, desc.Height, desc.Format);
}

/// See `root.read`. Managed and system memory textures lock as they are, and default pool ones go to system memory first, through a render target if they aren't one. Formats that can't be copied, like compressed ones, are drawn as BGRA.
pub fn readTexture(a: std.mem.Allocator, handles: anytype, texture: root.Texture2D, why: *root.Unsupported) root.CaptureError!root.Read {
    const device: *D.IDirect3DDevice9 = @ptrFromInt(handles.device);
    if (texture.handle == 0) return error.Failed;
    const source = com.query(D.IDirect3DTexture9, @ptrFromInt(std.math.cast(usize, texture.handle) orelse return root.unsupported(why, .not_2d))) orelse return root.unsupported(why, .not_2d);
    defer com.release(source);
    const count = source.GetLevelCount();
    var biggest: D.D3DSURFACE_DESC = .{};
    try check(source.GetLevelDesc(0, &biggest));
    const first = texture.first(biggest.Width, biggest.Height, count);
    var levels: ?root.Levels = null;
    errdefer if (levels) |*x| x.deinit(a);
    var format: D.D3DFORMAT = undefined;
    for (first..count) |l| {
        var level: *D.IDirect3DSurface9 = undefined;
        try check(source.GetSurfaceLevel(@intCast(l), &level));
        defer com.release(level);
        var desc: D.D3DSURFACE_DESC = .{};
        try check(level.GetDesc(&desc));
        if (l == first) format = desc.Format;
        var copy: ?Copy = null;
        defer if (copy) |c| c.deinit();
        if (desc.Pool == .D3DPOOL_DEFAULT) {
            const drawn = desc.Usage & @as(u32, @bitCast(D.D3DUSAGE_RENDERTARGET)) != 0;
            copy = Copy.of(device, desc, format, !drawn or format != desc.Format) catch |err| other: {
                if (l != first) return err;
                format = .D3DFMT_A8R8G8B8;
                break :other try Copy.of(device, desc, format, true);
            };
            if (copy.?.target) |t| if (format == desc.Format) try check(device.StretchRect(level, null, t, null, .D3DTEXF_NONE)) else try drawLevel(device, source, @intCast(l), t, desc);
            try check(device.GetRenderTargetData(copy.?.target orelse level, copy.?.system));
        }
        const what = formatOf(format) orelse return root.unsupported(why, .{ .d3d9 = format });
        if (levels == null) levels = try .init(a, why, what.format, biggest.Width, biggest.Height, count, first);
        const surface = if (copy) |c| c.system else level;
        var locked: D.D3DLOCKED_RECT = .{};
        try check(surface.LockRect(&locked, null, D.D3DLOCK_READONLY));
        defer _ = surface.UnlockRect();
        const x = &levels.?;
        const at = x.at;
        x.add(@ptrCast(locked.pBits.?), @intCast(locked.Pitch), @intCast(l));
        what.fill(x.read.pixels[at..x.at]);
    }
    return (levels orelse return root.unsupported(why, .{ .size = .{ .width = 0, .height = 0, .levels = 0 } })).read;
}

/// What a level on the GPU is read through.
const Copy = struct {
    system: *D.IDirect3DSurface9,

    /// Null for one that's a render target itself.
    target: ?*D.IDirect3DSurface9,

    fn of(device: *D.IDirect3DDevice9, desc: D.D3DSURFACE_DESC, format: D.D3DFORMAT, through: bool) Error!Copy {
        var system: *D.IDirect3DSurface9 = undefined;
        try check(device.CreateOffscreenPlainSurface(desc.Width, desc.Height, format, .D3DPOOL_SYSTEMMEM, &system, null));
        if (!through) return .{ .system = system, .target = null };
        errdefer com.release(system);
        var target: *D.IDirect3DSurface9 = undefined;
        try check(device.CreateRenderTarget(desc.Width, desc.Height, format, .D3DMULTISAMPLE_NONE, 0, sys.of(false), &target, null));
        return .{ .system = system, .target = target };
    }

    fn deinit(c: Copy) void {
        com.release(c.system);
        if (c.target) |x| com.release(x);
    }
};

/// Fills `target` with a level of the same size, whatever its format. The game's state is put back.
fn drawLevel(d: *D.IDirect3DDevice9, source: *D.IDirect3DTexture9, level: u32, target: *D.IDirect3DSurface9, desc: D.D3DSURFACE_DESC) Error!void {
    var state: *D.IDirect3DStateBlock9 = undefined;
    try check(d.CreateStateBlock(.D3DSBT_ALL, &state));
    defer com.release(state);
    const theirs: Targets = .save(d);
    defer {
        theirs.restore(d);
        _ = state.Apply();
    }
    try check(d.SetRenderTarget(0, target));
    for (1..4) |i| if (theirs.color[i] != null) {
        _ = d.SetRenderTarget(@intCast(i), null);
    };
    _ = d.SetDepthStencilSurface(null);
    var view: D.D3DVIEWPORT9 = .{ .Width = desc.Width, .Height = desc.Height, .MaxZ = 1 };
    try check(d.SetViewport(&view));
    setPipeline(d);
    _ = d.SetRenderState(.D3DRS_SCISSORTESTENABLE, 0);
    _ = d.SetRenderState(.D3DRS_ALPHABLENDENABLE, 0);
    for ([_]struct { D.D3DSAMPLERSTATETYPE, u32 }{
        .{ .D3DSAMP_MINFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
        .{ .D3DSAMP_MAGFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
        .{ .D3DSAMP_MIPFILTER, n(D.D3DTEXTUREFILTERTYPE.D3DTEXF_POINT) },
        .{ .D3DSAMP_MIPMAPLODBIAS, 0 },
        .{ .D3DSAMP_MAXMIPLEVEL, level },
    }) |s| _ = d.SetSamplerState(0, s[0], s[1]);
    try check(d.SetTexture(0, @ptrCast(source)));
    const right = @as(f32, @floatFromInt(desc.Width)) - 0.5;
    const bottom = @as(f32, @floatFromInt(desc.Height)) - 0.5;
    var corners = [_]Vertex{
        .{ .x = -0.5, .y = -0.5, .color = 0xFFFFFFFF, .u = 0, .v = 0 },
        .{ .x = right, .y = -0.5, .color = 0xFFFFFFFF, .u = 1, .v = 0 },
        .{ .x = -0.5, .y = bottom, .color = 0xFFFFFFFF, .u = 0, .v = 1 },
        .{ .x = right, .y = bottom, .color = 0xFFFFFFFF, .u = 1, .v = 1 },
    };
    const began = com.ok(d.BeginScene());
    defer if (began) {
        _ = d.EndScene();
    };
    try check(d.DrawPrimitiveUP(.D3DPT_TRIANGLESTRIP, 2, &corners, @sizeOf(Vertex)));
}

/// What a texture's format is, and where its alpha is left over, as `X8R8G8B8`'s is.
pub const TextureFormat = struct {
    format: root.Format,

    /// Its leftover bits, in each `[]u8` as long as this.
    unused: []const u8 = "",

    /// Makes `pixels` opaque if their alpha is left over.
    pub fn fill(f: TextureFormat, pixels: []u8) void {
        if (f.unused.len == 0) return;
        for (pixels, 0..) |*p, i| p.* |= f.unused[i % f.unused.len];
    }
};

/// Null for one that can't be read. D3D8 uses the same numbers.
pub fn formatOf(format: D.D3DFORMAT) ?TextureFormat {
    const fourcc = struct {
        fn of(comptime s: *const [4]u8) i32 {
            return @bitCast(std.mem.readInt(u32, s, .little));
        }
    }.of;
    return switch (@backingInt(format)) {
        20 => .{ .format = .b8g8r8_unorm },
        21 => .{ .format = .b8g8r8a8_unorm },
        22 => .{ .format = .b8g8r8a8_unorm, .unused = "\x00\x00\x00\xFF" },
        23 => .{ .format = .r5g6b5_unorm },
        24 => .{ .format = .a1r5g5b5_unorm, .unused = "\x00\x80" },
        25 => .{ .format = .a1r5g5b5_unorm },
        26 => .{ .format = .a4r4g4b4_unorm },
        28 => .{ .format = .a8_unorm },
        30 => .{ .format = .a4r4g4b4_unorm, .unused = "\x00\xF0" },
        31 => .{ .format = .a2b10g10r10_unorm },
        32 => .{ .format = .r8g8b8a8_unorm },
        33 => .{ .format = .r8g8b8a8_unorm, .unused = "\x00\x00\x00\xFF" },
        34 => .{ .format = .r16g16_unorm },
        35 => .{ .format = .a2r10g10b10_unorm },
        36 => .{ .format = .r16g16b16a16_unorm },
        // Luminance, as texzel has a DDS's
        50 => .{ .format = .r8_unorm },
        51 => .{ .format = .r8g8_unorm },
        81 => .{ .format = .r16_unorm },
        111 => .{ .format = .r16_sfloat },
        112 => .{ .format = .r16g16_sfloat },
        113 => .{ .format = .r16g16b16a16_sfloat },
        114 => .{ .format = .r32_sfloat },
        115 => .{ .format = .r32g32_sfloat },
        116 => .{ .format = .r32g32b32a32_sfloat },
        fourcc("DXT1") => .{ .format = .bc1_rgba_unorm },
        fourcc("DXT2"), fourcc("DXT3") => .{ .format = .bc2_unorm },
        fourcc("DXT4"), fourcc("DXT5") => .{ .format = .bc3_unorm },
        fourcc("ATI1"), fourcc("BC4U") => .{ .format = .bc4_unorm },
        fourcc("ATI2"), fourcc("BC5U") => .{ .format = .bc5_unorm },
        else => null,
    };
}

/// Rows `pitch` bytes apart of what D3D8 and 9 have frames in.
pub fn read(a: std.mem.Allocator, from: [*]const u8, pitch: usize, width: u32, height: u32, format: D.D3DFORMAT) root.CaptureError!root.Captured {
    switch (format) {
        .D3DFMT_A8R8G8B8, .D3DFMT_X8R8G8B8 => return .copy(a, from, pitch, width, height, .b8g8r8a8_unorm, false),
        .D3DFMT_A2B10G10R10 => return .copy(a, from, pitch, width, height, .a2b10g10r10_unorm, false),
        .D3DFMT_A2R10G10B10 => return .copy(a, from, pitch, width, height, .a2r10g10b10_unorm, false),
        .D3DFMT_A16B16G16R16F => return .copy(a, from, pitch, width, height, .r16g16b16a16_sfloat, false),
        .D3DFMT_A32B32G32R32F => return .copy(a, from, pitch, width, height, .r32g32b32a32_sfloat, false),
        .D3DFMT_R5G6B5, .D3DFMT_X1R5G5B5, .D3DFMT_A1R5G5B5 => {
            const out = try a.alloc(u8, @as(usize, width) * height * 4);
            for (0..height) |y| for (0..width) |x| {
                out[(y * width + x) * 4 ..][0..4].* = widened(std.mem.readInt(u16, from[y * pitch + x * 2 ..][0..2], .little), format == .D3DFMT_R5G6B5);
            };
            return .{ .width = width, .height = height, .format = .b8g8r8a8_unorm, .pixels = out };
        },
        else => return error.Unsupported,
    }
}

/// 16 bits as BGRA, opaque. 5 of each, or 6 of green.
fn widened(v: u16, six: bool) [4]u8 {
    const C = struct {
        fn of(x: u16, most: u16) u8 {
            return @intCast((@as(u32, x & most) * 255 + most / 2) / most);
        }
    };
    return .{ C.of(v, 31), C.of(v >> 5, if (six) 63 else 31), C.of(v >> @as(u4, if (six) 11 else 10), 31), 255 };
}

test "16 bits widened" {
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, widened(0xF800, true));
    try std.testing.expectEqual([4]u8{ 255, 255, 0, 255 }, widened(0x83FF, false));
}
