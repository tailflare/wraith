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

fn check(hr: sys.Win32.Foundation.HRESULT) Error!void {
    if (!com.ok(hr)) return error.Failed;
}

fn n(v: anytype) u32 {
    return @intCast(if (@typeInfo(@TypeOf(v)) == .@"enum") @backingInt(v) else v);
}

/// See `root.Guest`.
pub const Guest = struct {
    device: *D.IDirect3DDevice9,
    chain: *D.IDirect3DSwapChain9,

    /// Its default pool survives a reset, and it has no managed one.
    ex: bool,

    /// The game's state while ours is set. It holds references, so free it before a reset.
    state: ?*D.IDirect3DStateBlock9 = null,

    // Remade bigger when needed
    vertices: ?*D.IDirect3DVertexBuffer9 = null,
    indices: ?*D.IDirect3DIndexBuffer9 = null,
    vertices_room: usize = 0,
    indices_room: usize = 0,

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
        if (g.vertices) |b| com.release(b);
        if (g.indices) |b| com.release(b);
        g.state = null;
        g.vertices = null;
        g.indices = null;
        g.vertices_room = 0;
        g.indices_room = 0;
    }

    // Textures

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        var tex: *D.IDirect3DTexture9 = undefined;
        try check(g.device.CreateTexture(levels[0].width, levels[0].height, @intCast(levels.len), if (g.ex) n(D.D3DUSAGE_DYNAMIC) else 0, .D3DFMT_A8R8G8B8, if (g.ex) .D3DPOOL_DEFAULT else .D3DPOOL_MANAGED, &tex, null));
        errdefer com.release(tex);
        for (levels, 0..) |l, i| try fill(tex, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);
        return @intFromPtr(tex);
    }

    pub fn update(_: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        return fill(textureOf(texture), 0, at, pixels, pitch);
    }

    fn fill(tex: *D.IDirect3DTexture9, level: u32, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        var rect: sys.Win32.Foundation.RECT = .{ .left = @intCast(at.x), .top = @intCast(at.y), .right = @intCast(at.x + at.width), .bottom = @intCast(at.y + at.height) };
        var locked: D.D3DLOCKED_RECT = .{};
        try check(tex.LockRect(level, &locked, &rect, 0));
        defer _ = tex.UnlockRect(level);
        copySwapped(@ptrCast(locked.pBits.?), @intCast(locked.Pitch), pixels, pitch, at.width, at.height);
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
        try g.upload(&f);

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
        g.setPipeline();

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

    /// Straight alpha over, textures by their vertices' colours, and nothing else.
    fn setPipeline(g: *Guest) void {
        const d = g.device;
        _ = d.SetPixelShader(null);
        _ = d.SetVertexShader(null);
        _ = d.SetFVF(fvf);
        _ = d.SetStreamSource(0, g.vertices, 0, @sizeOf(Vertex));
        _ = d.SetIndices(g.indices);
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
            .{ .D3DRS_SCISSORTESTENABLE, 1 },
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

    fn upload(g: *Guest, f: *const root.Frame) Error!void {
        const want = f.count();
        const usage = n(D.D3DUSAGE_DYNAMIC) | n(D.D3DUSAGE_WRITEONLY);
        if (want.vertices > g.vertices_room) {
            const room = root.roomFor(want.vertices);
            var made: *D.IDirect3DVertexBuffer9 = undefined;
            try check(g.device.CreateVertexBuffer(@intCast(room * @sizeOf(Vertex)), usage, fvf, .D3DPOOL_DEFAULT, &made, null));
            if (g.vertices) |old| com.release(old);
            g.vertices = made;
            g.vertices_room = room;
        }
        if (want.indices > g.indices_room) {
            const room = root.roomFor(want.indices);
            var made: *D.IDirect3DIndexBuffer9 = undefined;
            try check(g.device.CreateIndexBuffer(@intCast(room * @sizeOf(root.Index)), usage, .D3DFMT_INDEX32, .D3DPOOL_DEFAULT, &made, null));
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
                out[i] = .{ .x = (v.x - f.origin[0]) * f.scale - 0.5, .y = (v.y - f.origin[1]) * f.scale - 0.5, .color = swapped(v.color), .u = v.u, .v = v.v };
                i += 1;
            };
        }
        const out = try lock(root.Index, g.indices.?);
        defer _ = g.indices.?.Unlock();
        f.gatherIndices(out);
    }

    fn lock(comptime T: type, buffer: anytype) Error![*]T {
        var out: *anyopaque = undefined;
        try check(buffer.Lock(0, 0, &out, n(D.D3DLOCK_DISCARD)));
        return @ptrCast(@alignCast(out));
    }
};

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

/// A target other devices can open by `handle`. D3D9 only allows it on Ex devices, though any can do it, so the check is patched out during the call.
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

/// The check in `CreateTexture` that refuses shared handles on non-Ex devices. One byte of a branch, so it's safe to patch while running, and only calls with a handle reach it.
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

/// See `root.read`. Managed and system memory ones lock as they are, and default pool ones go to system memory first,
/// through a render target if they aren't one. Compressed ones in the default pool can't be.
pub fn readTexture(a: std.mem.Allocator, handles: anytype, texture: root.Texture2D) root.CaptureError!root.Read {
    const device: *D.IDirect3DDevice9 = @ptrFromInt(handles.device);
    if (texture.handle == 0) return error.Failed;
    const source = com.query(D.IDirect3DTexture9, @ptrFromInt(std.math.cast(usize, texture.handle) orelse return error.Unsupported)) orelse return error.Unsupported;
    defer com.release(source);
    const count = source.GetLevelCount();
    var levels: ?root.Levels = null;
    errdefer if (levels) |*x| x.deinit(a);
    for (0..count) |l| {
        var level: *D.IDirect3DSurface9 = undefined;
        try check(source.GetSurfaceLevel(@intCast(l), &level));
        defer com.release(level);
        var desc: D.D3DSURFACE_DESC = .{};
        try check(level.GetDesc(&desc));
        const format, const unused_alpha = formatOf(desc.Format) orelse return error.Unsupported;
        if (levels == null) levels = try .init(a, format, desc.Width, desc.Height, count);
        var system: ?*D.IDirect3DSurface9 = null;
        defer if (system) |s| com.release(s);
        if (desc.Pool == .D3DPOOL_DEFAULT) {
            var made: *D.IDirect3DSurface9 = undefined;
            try check(device.CreateOffscreenPlainSurface(desc.Width, desc.Height, desc.Format, .D3DPOOL_SYSTEMMEM, &made, null));
            system = made;
            var target: ?*D.IDirect3DSurface9 = null;
            defer if (target) |t| com.release(t);
            if (desc.Usage & @as(u32, @bitCast(D.D3DUSAGE_RENDERTARGET)) == 0) {
                var one: *D.IDirect3DSurface9 = undefined;
                try check(device.CreateRenderTarget(desc.Width, desc.Height, desc.Format, .D3DMULTISAMPLE_NONE, 0, sys.of(false), &one, null));
                target = one;
                try check(device.StretchRect(level, null, one, null, .D3DTEXF_NONE));
            }
            try check(device.GetRenderTargetData(target orelse level, made));
        }
        const surface = system orelse level;
        var locked: D.D3DLOCKED_RECT = .{};
        try check(surface.LockRect(&locked, null, D.D3DLOCK_READONLY));
        defer _ = surface.UnlockRect();
        const x = &levels.?;
        const at = x.at;
        x.add(@ptrCast(locked.pBits.?), @intCast(locked.Pitch), @intCast(l));
        if (unused_alpha) for (std.mem.bytesAsSlice([4]u8, x.read.pixels[at..x.at])) |*p| {
            p[3] = 0xFF;
        };
    }
    return (levels orelse return error.Unsupported).read;
}

/// What a texture's format is as DXGI has it, and whether its alpha is left over, as `X8R8G8B8`'s is.
fn formatOf(format: D.D3DFORMAT) ?struct { root.Format, bool } {
    const fourcc = struct {
        fn of(comptime s: *const [4]u8) i32 {
            return @bitCast(std.mem.readInt(u32, s, .little));
        }
    }.of;
    return switch (@backingInt(format)) {
        21 => .{ .DXGI_FORMAT_B8G8R8A8_UNORM, false },
        22 => .{ .DXGI_FORMAT_B8G8R8A8_UNORM, true },
        31 => .{ .DXGI_FORMAT_R10G10B10A2_UNORM, false },
        32 => .{ .DXGI_FORMAT_R8G8B8A8_UNORM, false },
        113 => .{ .DXGI_FORMAT_R16G16B16A16_FLOAT, false },
        116 => .{ .DXGI_FORMAT_R32G32B32A32_FLOAT, false },
        fourcc("DXT1") => .{ .DXGI_FORMAT_BC1_UNORM, false },
        fourcc("DXT2"), fourcc("DXT3") => .{ .DXGI_FORMAT_BC2_UNORM, false },
        fourcc("DXT4"), fourcc("DXT5") => .{ .DXGI_FORMAT_BC3_UNORM, false },
        fourcc("ATI1"), fourcc("BC4U") => .{ .DXGI_FORMAT_BC4_UNORM, false },
        fourcc("ATI2"), fourcc("BC5U") => .{ .DXGI_FORMAT_BC5_UNORM, false },
        else => null,
    };
}

/// Rows `pitch` bytes apart of what D3D8 and 9 have frames in.
pub fn read(a: std.mem.Allocator, from: [*]const u8, pitch: usize, width: u32, height: u32, format: D.D3DFORMAT) root.CaptureError!root.Captured {
    switch (format) {
        .D3DFMT_A8R8G8B8, .D3DFMT_X8R8G8B8 => return .copy(a, from, pitch, width, height, .DXGI_FORMAT_B8G8R8A8_UNORM, false),
        .D3DFMT_A2B10G10R10 => return .copy(a, from, pitch, width, height, .DXGI_FORMAT_R10G10B10A2_UNORM, false),
        .D3DFMT_A2R10G10B10 => {
            const c: root.Captured = try .copy(a, from, pitch, width, height, .DXGI_FORMAT_R10G10B10A2_UNORM, false);
            c.swapTens();
            return c;
        },
        .D3DFMT_A16B16G16R16F => return .copy(a, from, pitch, width, height, .DXGI_FORMAT_R16G16B16A16_FLOAT, false),
        .D3DFMT_A32B32G32R32F => return .copy(a, from, pitch, width, height, .DXGI_FORMAT_R32G32B32A32_FLOAT, false),
        .D3DFMT_R5G6B5, .D3DFMT_X1R5G5B5, .D3DFMT_A1R5G5B5 => {
            const out = try a.alloc(u8, @as(usize, width) * height * 4);
            for (0..height) |y| for (0..width) |x| {
                out[(y * width + x) * 4 ..][0..4].* = widened(std.mem.readInt(u16, from[y * pitch + x * 2 ..][0..2], .little), format == .D3DFMT_R5G6B5);
            };
            return .{ .width = width, .height = height, .format = .DXGI_FORMAT_B8G8R8A8_UNORM, .pixels = out };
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
