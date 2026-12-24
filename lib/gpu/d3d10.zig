//! Draws with D3D10. Like D3D11, but the device is its own context, and a state block saves the game's state.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const dxgi = @import("dxgi.zig");
const Live = @import("Live.zig");
const Awaited = @import("awaited.zig").Awaited;
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;
const compiled = @import("compiled_shaders");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D10;
const Dxgi = sys.Win32.Graphics.Dxgi;
const Error = root.Error;
const check = dxgi.check;

/// See `root.Guest`.
pub const Guest = struct {
    device: *D.ID3D10Device,
    chain: *Dxgi.IDXGISwapChain,

    /// Theirs, while ours is in.
    state: *D.ID3D10StateBlock,
    vs: *D.ID3D10VertexShader,
    ps: *D.ID3D10PixelShader,
    layout: *D.ID3D10InputLayout,
    constants: *D.ID3D10Buffer,
    blend: *D.ID3D10BlendState,
    raster: *D.ID3D10RasterizerState,
    depth: *D.ID3D10DepthStencilState,
    sampler: *D.ID3D10SamplerState,
    sharp: *D.ID3D10SamplerState,
    back: ?*D.ID3D10RenderTargetView = null,
    encodes: bool = false,

    // Remade bigger when needed
    vertices: ?*D.ID3D10Buffer = null,
    indices: ?*D.ID3D10Buffer = null,
    vertices_room: usize = 0,
    indices_room: usize = 0,

    const flag = struct {
        fn of(v: anytype) u32 {
            return @intCast(@backingInt(v));
        }
    }.of;

    pub fn init(_: std.mem.Allocator, handles: anytype) Error!Guest {
        const device: *D.ID3D10Device = @ptrFromInt(handles.device);
        var g: Guest = .{ .device = device, .chain = @ptrFromInt(handles.swapChain), .state = undefined, .vs = undefined, .ps = undefined, .layout = undefined, .constants = undefined, .blend = undefined, .raster = undefined, .depth = undefined, .sampler = undefined, .sharp = undefined };
        const maskAll = os.module.lazy("d3d10.dll", "D3D10StateBlockMaskEnableAll", D.D3D10StateBlockMaskEnableAll_fn) orelse return error.Failed;
        const makeState = os.module.lazy("d3d10.dll", "D3D10CreateStateBlock", D.D3D10CreateStateBlock_fn) orelse return error.Failed;
        var mask: D.D3D10_STATE_BLOCK_MASK = .{};
        try check(maskAll(&mask));
        try check(makeState(device, &mask, &g.state));
        errdefer com.release(g.state);
        const vs = compiled.dxbc.vsList;
        const ps = compiled.dxbc.psList;
        try check(device.CreateVertexShader(@constCast(vs.ptr), vs.len, &g.vs));
        errdefer com.release(g.vs);
        try check(device.CreatePixelShader(@constCast(ps.ptr), ps.len, &g.ps));
        errdefer com.release(g.ps);
        var elements = [_]D.D3D10_INPUT_ELEMENT_DESC{
            .{ .SemanticName = "POSITION", .Format = .DXGI_FORMAT_R32G32_FLOAT, .AlignedByteOffset = @offsetOf(root.Vertex, "x") },
            .{ .SemanticName = "TEXCOORD", .Format = .DXGI_FORMAT_R32G32_FLOAT, .AlignedByteOffset = @offsetOf(root.Vertex, "u") },
            .{ .SemanticName = "COLOR", .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .AlignedByteOffset = @offsetOf(root.Vertex, "color") },
        };
        try check(device.CreateInputLayout(&elements[0], elements.len, @constCast(vs.ptr), vs.len, &g.layout));
        errdefer com.release(g.layout);
        g.constants = try g.buffer(@sizeOf(Shaders.Frame), .D3D10_BIND_CONSTANT_BUFFER);
        errdefer com.release(g.constants);
        var blend: D.D3D10_BLEND_DESC = .{
            .SrcBlend = .D3D10_BLEND_SRC_ALPHA,
            .DestBlend = .D3D10_BLEND_INV_SRC_ALPHA,
            .BlendOp = .D3D10_BLEND_OP_ADD,
            .SrcBlendAlpha = .D3D10_BLEND_ONE,
            .DestBlendAlpha = .D3D10_BLEND_INV_SRC_ALPHA,
            .BlendOpAlpha = .D3D10_BLEND_OP_ADD,
            .RenderTargetWriteMask = @splat(0xF),
        };
        blend.BlendEnable[0] = sys.of(true);
        try check(device.CreateBlendState(&blend, &g.blend));
        errdefer com.release(g.blend);
        var raster: D.D3D10_RASTERIZER_DESC = .{ .FillMode = .D3D10_FILL_SOLID, .CullMode = .D3D10_CULL_NONE, .DepthClipEnable = sys.of(true), .ScissorEnable = sys.of(true) };
        try check(device.CreateRasterizerState(&raster, &g.raster));
        errdefer com.release(g.raster);
        const face: D.D3D10_DEPTH_STENCILOP_DESC = .{ .StencilFailOp = .D3D10_STENCIL_OP_KEEP, .StencilDepthFailOp = .D3D10_STENCIL_OP_KEEP, .StencilPassOp = .D3D10_STENCIL_OP_KEEP, .StencilFunc = .D3D10_COMPARISON_ALWAYS };
        var depth: D.D3D10_DEPTH_STENCIL_DESC = .{ .DepthFunc = .D3D10_COMPARISON_ALWAYS, .FrontFace = face, .BackFace = face };
        try check(device.CreateDepthStencilState(&depth, &g.depth));
        errdefer com.release(g.depth);
        var sampler: D.D3D10_SAMPLER_DESC = .{ .Filter = .D3D10_FILTER_MIN_MAG_MIP_LINEAR, .AddressU = .D3D10_TEXTURE_ADDRESS_CLAMP, .AddressV = .D3D10_TEXTURE_ADDRESS_CLAMP, .AddressW = .D3D10_TEXTURE_ADDRESS_CLAMP, .ComparisonFunc = .D3D10_COMPARISON_ALWAYS, .MaxLOD = std.math.floatMax(f32) };
        try check(device.CreateSamplerState(&sampler, &g.sampler));
        sampler.Filter = .D3D10_FILTER_MIN_MAG_MIP_POINT;
        sampler.MaxLOD = 0;
        try check(device.CreateSamplerState(&sampler, &g.sharp));
        return g;
    }

    pub fn deinit(g: *Guest) void {
        g.letGo();
        inline for (.{ "state", "vs", "ps", "layout", "constants", "blend", "raster", "depth", "sampler", "sharp" }) |name| com.release(@field(g, name));
        if (g.vertices) |b| com.release(b);
        if (g.indices) |b| com.release(b);
    }

    pub fn letGo(g: *Guest) void {
        if (g.back) |b| com.release(b);
        g.back = null;
    }

    fn buffer(g: *Guest, size: usize, bind: D.D3D10_BIND_FLAG) Error!*D.ID3D10Buffer {
        var desc: D.D3D10_BUFFER_DESC = .{ .ByteWidth = @intCast(size), .Usage = .D3D10_USAGE_DYNAMIC, .BindFlags = flag(bind), .CPUAccessFlags = flag(D.D3D10_CPU_ACCESS_FLAG.D3D10_CPU_ACCESS_WRITE) };
        var out: *D.ID3D10Buffer = undefined;
        try check(g.device.CreateBuffer(&desc, null, &out));
        return out;
    }

    // Textures

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        var desc: D.D3D10_TEXTURE2D_DESC = .{ .Width = levels[0].width, .Height = levels[0].height, .MipLevels = @intCast(levels.len), .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .Usage = .D3D10_USAGE_DEFAULT, .BindFlags = flag(D.D3D10_BIND_FLAG.D3D10_BIND_SHADER_RESOURCE) };
        var tex: *D.ID3D10Texture2D = undefined;
        try check(g.device.CreateTexture2D(&desc, null, &tex));
        // Its view holds it
        defer com.release(tex);
        for (levels, 0..) |l, i| g.device.UpdateSubresource(@ptrCast(tex), @intCast(i), null, @constCast(l.data), l.width * 4, 0);
        var view: *D.ID3D10ShaderResourceView = undefined;
        try check(g.device.CreateShaderResourceView(@ptrCast(tex), null, &view));
        return @intFromPtr(view);
    }

    pub fn update(g: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        var resource: *D.ID3D10Resource = undefined;
        viewOf(texture).GetResource(&resource);
        defer com.release(resource);
        var box: D.D3D10_BOX = .{ .left = at.x, .top = at.y, .right = at.x + at.width, .bottom = at.y + at.height, .back = 1 };
        g.device.UpdateSubresource(resource, 0, &box, @constCast(pixels), pitch, 0);
    }

    pub fn destroy(_: *Guest, texture: root.Texture) void {
        com.release(viewOf(texture));
    }

    fn viewOf(texture: root.Texture) *D.ID3D10ShaderResourceView {
        return @ptrFromInt(@as(usize, @intCast(texture)));
    }

    // Drawing

    pub fn draw(g: *Guest, _: anytype, f: root.Frame) Error!void {
        const d = g.device;
        if (g.back == null) {
            var out: *anyopaque = undefined;
            try check(g.chain.GetBuffer(0, @constCast(&D.ID3D10Texture2D.IID), &out));
            defer com.release(out);
            const texture: *D.ID3D10Texture2D = @ptrCast(@alignCast(out));
            var desc: D.D3D10_TEXTURE2D_DESC = .{};
            texture.GetDesc(&desc);
            g.encodes = dxgi.encodes(desc.Format);
            var view: *D.ID3D10RenderTargetView = undefined;
            try check(d.CreateRenderTargetView(@ptrCast(texture), null, &view));
            g.back = view;
        }
        const n = f.count();
        try g.grow(&g.vertices, &g.vertices_room, n.vertices, @sizeOf(root.Vertex), .D3D10_BIND_VERTEX_BUFFER);
        try g.grow(&g.indices, &g.indices_room, n.indices, @sizeOf(root.Index), .D3D10_BIND_INDEX_BUFFER);
        {
            const v = try map(root.Vertex, g.vertices.?);
            defer g.vertices.?.Unmap();
            const i = try map(root.Index, g.indices.?);
            defer g.indices.?.Unmap();
            f.gather(v, i);
        }
        {
            const k = try map(Shaders.Frame, g.constants);
            defer g.constants.Unmap();
            k[0] = f.constants(g.encodes);
        }

        try check(g.state.Capture());
        d.ClearState();
        defer {
            d.ClearState();
            _ = g.state.Apply();
            // It mustn't hold their views, or their resize fails
            _ = g.state.ReleaseAllDeviceObjects();
        }
        var view: D.D3D10_VIEWPORT = .{ .Width = f.width, .Height = f.height, .MaxDepth = 1 };
        d.RSSetViewports(1, &view);
        d.RSSetState(g.raster);
        d.OMSetRenderTargets(1, &g.back.?, null);
        var factor: [4]f32 = @splat(1);
        d.OMSetBlendState(g.blend, &factor[0], 0xFFFFFFFF);
        d.OMSetDepthStencilState(g.depth, 0);
        var stride: u32 = @sizeOf(root.Vertex);
        var offset: u32 = 0;
        d.IASetInputLayout(g.layout);
        d.IASetVertexBuffers(0, 1, &g.vertices.?, &stride, &offset);
        d.IASetIndexBuffer(g.indices, .DXGI_FORMAT_R32_UINT, 0);
        d.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        d.VSSetShader(g.vs);
        d.VSSetConstantBuffers(0, 1, &g.constants);
        d.PSSetShader(g.ps);
        d.PSSetConstantBuffers(0, 1, &g.constants);

        var draws = f.draws();
        while (draws.next()) |one| {
            var rect: sys.Win32.Foundation.RECT = .{ .left = one.cut[0], .top = one.cut[1], .right = one.cut[2], .bottom = one.cut[3] };
            d.RSSetScissorRects(1, &rect);
            d.PSSetSamplers(0, 1, if (one.sharp) &g.sharp else &g.sampler);
            var tex = viewOf(one.texture);
            d.PSSetShaderResources(0, 1, &tex);
            d.DrawIndexed(one.count, one.first, @intCast(one.vertex));
        }
    }

    fn grow(g: *Guest, held: *?*D.ID3D10Buffer, room: *usize, want: usize, size: usize, bind: D.D3D10_BIND_FLAG) Error!void {
        if (want <= room.*) return;
        const bigger = root.roomFor(want);
        const made = try g.buffer(bigger * size, bind);
        if (held.*) |old| com.release(old);
        held.* = made;
        room.* = bigger;
    }

    fn map(comptime T: type, from: *D.ID3D10Buffer) Error![*]T {
        var out: *anyopaque = undefined;
        try check(from.Map(.D3D10_MAP_WRITE_DISCARD, 0, &out));
        return @ptrCast(@alignCast(out));
    }
};

/// See `root.capture`.
pub fn capture(a: std.mem.Allocator, handles: anytype) root.CaptureError!root.Captured {
    const device: *D.ID3D10Device = @ptrFromInt(handles.device);
    const chain: *Dxgi.IDXGISwapChain = @ptrFromInt(handles.swapChain);
    var out: *anyopaque = undefined;
    try check(chain.GetBuffer(0, @constCast(&D.ID3D10Texture2D.IID), &out));
    const back: *D.ID3D10Texture2D = @ptrCast(@alignCast(out));
    defer com.release(back);
    var desc: D.D3D10_TEXTURE2D_DESC = .{};
    back.GetDesc(&desc);
    // A multisampled one is resolved first, as only one that isn't can be read
    var resolved: ?*D.ID3D10Texture2D = null;
    defer if (resolved) |r| com.release(r);
    if (desc.SampleDesc.Count > 1) {
        desc.SampleDesc = .{ .Count = 1 };
        desc.Usage = .D3D10_USAGE_DEFAULT;
        desc.BindFlags = 0;
        desc.CPUAccessFlags = 0;
        desc.MiscFlags = 0;
        var one: *D.ID3D10Texture2D = undefined;
        try check(device.CreateTexture2D(&desc, null, &one));
        resolved = one;
        device.ResolveSubresource(@ptrCast(one), 0, @ptrCast(back), 0, desc.Format);
    }
    const staging = try stagingOf(device, &desc);
    defer com.release(staging);
    device.CopyResource(@ptrCast(staging), @ptrCast(resolved orelse back));
    var m: D.D3D10_MAPPED_TEXTURE2D = .{};
    try check(staging.Map(0, .D3D10_MAP_READ, 0, &m));
    defer staging.Unmap(0);
    return .copy(a, @ptrCast(m.pData.?), m.RowPitch, desc.Width, desc.Height, root.fromDxgi(desc.Format) orelse return error.Unsupported, false);
}

/// A texture like `desc` that the CPU can read, which `desc` becomes.
fn stagingOf(device: *D.ID3D10Device, desc: *D.D3D10_TEXTURE2D_DESC) Error!*D.ID3D10Texture2D {
    desc.Usage = .D3D10_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = @intCast(@backingInt(D.D3D10_CPU_ACCESS_FLAG.D3D10_CPU_ACCESS_READ));
    desc.MiscFlags = 0;
    var staging: *D.ID3D10Texture2D = undefined;
    try check(device.CreateTexture2D(desc, null, &staging));
    return staging;
}

/// See `root.read`. Its first slice, if it's an array, through one staging copy.
pub fn readTexture(a: std.mem.Allocator, handles: anytype, texture: root.Texture2D, why: *root.Unsupported) root.CaptureError!root.Read {
    const device: *D.ID3D10Device = @ptrFromInt(handles.device);
    if (texture.handle == 0) return error.Failed;
    const source = com.query(D.ID3D10Texture2D, @ptrFromInt(std.math.cast(usize, texture.handle) orelse return root.unsupported(why, .not_2d))) orelse return root.unsupported(why, .not_2d);
    defer com.release(source);
    var desc: D.D3D10_TEXTURE2D_DESC = .{};
    source.GetDesc(&desc);
    if (desc.SampleDesc.Count > 1) return root.unsupported(why, .{ .multisampled = desc.SampleDesc.Count });
    const count = desc.MipLevels;
    const first = texture.first(desc.Width, desc.Height, count);
    var levels: root.Levels = try .init(a, why, root.fromDxgi(desc.Format) orelse return root.unsupported(why, .{ .dxgi = desc.Format }), desc.Width, desc.Height, count, first);
    errdefer levels.deinit(a);
    desc.Width = levels.read.width;
    desc.Height = levels.read.height;
    desc.MipLevels = levels.read.levels;
    desc.ArraySize = 1;
    const staging = try stagingOf(device, &desc);
    defer com.release(staging);
    for (first..count) |l| device.CopySubresourceRegion(@ptrCast(staging), @intCast(l - first), 0, 0, 0, @ptrCast(source), @intCast(l), null);
    for (first..count) |l| {
        var m: D.D3D10_MAPPED_TEXTURE2D = .{};
        try check(staging.Map(@intCast(l - first), .D3D10_MAP_READ, 0, &m));
        defer staging.Unmap(@intCast(l - first));
        levels.add(@ptrCast(m.pData.?), m.RowPitch, @intCast(l));
    }
    return levels.read;
}

/// The game's frames in textures our device can open. D3D10's only have a lock if the game uses a newer DXGI than most do.
pub const Shared = struct {
    device: *D.ID3D10Device,
    desc: D.D3D10_TEXTURE2D_DESC,
    awaited: Awaited(Texture),

    /// What a multisampled frame's resolved into first.
    resolved: ?*D.ID3D10Texture2D,

    timer: ?Timer,

    const Timer = dxgi.Timer(Queries);

    const Texture = struct {
        texture: *D.ID3D10Texture2D,

        /// Whether the GPU's done with the last copy.
        done: *D.ID3D10Query,

        pub fn deinit(t: Texture) void {
            com.release(t.done);
            com.release(t.texture);
        }

        pub fn arrived(t: *const Texture) Error!bool {
            // Sent off if it's still here
            const hr = t.done.GetData(null, 0, 0);
            try check(hr);
            return @backingInt(hr) == 0;
        }
    };

    /// The frame about to be shown.
    pub const Back = struct {
        device: *D.ID3D10Device,
        texture: *D.ID3D10Texture2D,
        desc: D.D3D10_TEXTURE2D_DESC,

        pub fn of(handles: anytype) Error!Back {
            const chain: *Dxgi.IDXGISwapChain = @ptrFromInt(handles.swapChain);
            var out: *anyopaque = undefined;
            try check(chain.GetBuffer(0, @constCast(&D.ID3D10Texture2D.IID), &out));
            var b: Back = .{ .device = @ptrFromInt(handles.device), .texture = @ptrCast(@alignCast(out)), .desc = .{} };
            b.texture.GetDesc(&b.desc);
            return b;
        }

        pub fn release(b: *const Back) void {
            com.release(b.texture);
        }
    };

    pub fn init(back: *const Back) Error!Shared {
        var make: Make = .{ .device = back.device, .desc = .{
            .Width = back.desc.Width,
            .Height = back.desc.Height,
            .MipLevels = 1,
            .ArraySize = 1,
            .Format = dxgi.plain(back.desc.Format),
            .SampleDesc = .{ .Count = 1 },
            .Usage = .D3D10_USAGE_DEFAULT,
            .BindFlags = @intCast(@backingInt(D.D3D10_BIND_FLAG.D3D10_BIND_SHADER_RESOURCE) | @backingInt(D.D3D10_BIND_FLAG.D3D10_BIND_RENDER_TARGET)),
            .MiscFlags = @intCast(@backingInt(D.D3D10_RESOURCE_MISC_FLAG.D3D10_RESOURCE_MISC_SHARED)),
        } };
        var s: Shared = .{ .device = back.device, .desc = back.desc, .awaited = try .init(&make), .resolved = null, .timer = null };
        errdefer s.awaited.deinit();
        if (back.desc.SampleDesc.Count > 1) {
            make.desc.Format = back.desc.Format;
            make.desc.BindFlags = 0;
            make.desc.MiscFlags = 0;
            s.resolved = try make.plain();
        }
        s.timer = Timer.init(.{ .device = back.device }) catch null;
        com.addRef(back.device);
        return s;
    }

    const Make = struct {
        device: *D.ID3D10Device,
        desc: D.D3D10_TEXTURE2D_DESC,

        pub fn texture(m: *Make, handle: *usize) Error!Texture {
            const made = try m.plain();
            errdefer com.release(made);
            const resource = com.query(Dxgi.IDXGIResource, made) orelse return error.Failed;
            defer com.release(resource);
            var out: sys.Win32.Foundation.HANDLE = undefined;
            try check(resource.GetSharedHandle(&out));
            handle.* = @bitCast(@backingInt(out));
            var desc: D.D3D10_QUERY_DESC = .{ .Query = .D3D10_QUERY_EVENT };
            var done: *D.ID3D10Query = undefined;
            try check(m.device.CreateQuery(&desc, &done));
            return .{ .texture = made, .done = done };
        }

        fn plain(m: *Make) Error!*D.ID3D10Texture2D {
            var out: *D.ID3D10Texture2D = undefined;
            try check(m.device.CreateTexture2D(&m.desc, null, &out));
            return out;
        }
    };

    pub fn deinit(s: *Shared) void {
        if (s.timer) |*t| t.deinit();
        if (s.resolved) |r| com.release(r);
        s.awaited.deinit();
        com.release(s.device);
        s.* = undefined;
    }

    /// It's for frames like `back`.
    pub fn fits(s: *const Shared, back: *const Back) bool {
        const a = &s.desc;
        const b = &back.desc;
        return s.device == back.device and a.Width == b.Width and a.Height == b.Height and a.Format == b.Format and a.SampleDesc.Count == b.SampleDesc.Count;
    }

    /// False if there's no free texture to copy to.
    pub fn copy(s: *Shared, back: *const Back, sent: Live.Sent, reading: [Live.most]bool) Error!bool {
        const t = s.awaited.take(reading) orelse return false;
        const timed = if (s.timer) |*x| x.begin(.{ .device = s.device }) else false;
        if (s.resolved) |r| s.device.ResolveSubresource(@ptrCast(r), 0, @ptrCast(back.texture), 0, s.desc.Format);
        s.device.CopyResource(@ptrCast(t.texture), @ptrCast(s.resolved orelse back.texture));
        if (timed) s.timer.?.end(.{ .device = s.device });
        t.done.End();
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
        return if (s.timer) |*t| t.read(.{ .device = s.device }) else null;
    }
};

/// See `dxgi.Timer`.
const Queries = struct {
    device: *D.ID3D10Device,

    pub const Query = D.ID3D10Query;
    pub const Apart = D.D3D10_QUERY_DATA_TIMESTAMP_DISJOINT;

    pub fn make(q: Queries, apart: bool, out: **Query) sys.Win32.Foundation.HRESULT {
        var desc: D.D3D10_QUERY_DESC = .{ .Query = if (apart) .D3D10_QUERY_TIMESTAMP_DISJOINT else .D3D10_QUERY_TIMESTAMP };
        return q.device.CreateQuery(&desc, out);
    }

    pub fn begin(_: Queries, query: *Query) void {
        query.Begin();
    }

    pub fn end(_: Queries, query: *Query) void {
        query.End();
    }

    pub fn get(_: Queries, query: *Query, out: *anyopaque, len: u32, flags: u32) sys.Win32.Foundation.HRESULT {
        return query.GetData(out, len, flags);
    }
};
