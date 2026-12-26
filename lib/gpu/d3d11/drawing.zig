//! Draws with D3D11, on a game's device or one of ours.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const shared = @import("../drawing.zig");
const inputs = @import("../inputs.zig");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

pub const Screen = @import("Screen.zig");
pub const Picture = @import("Picture.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Direct3D = sys.Win32.Graphics.Direct3D;
const Format = sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT;
const Failure = root.Failure;
const check = dxgi.check;

/// A device, with its immediate context.
pub const On = struct {
    device: *D.ID3D11Device,
    context: *D.ID3D11DeviceContext,

    /// On the GPU, or drawn by the CPU without one.
    pub fn create() error{NoDevice}!On {
        return createWith(.{});
    }

    /// Without the driver's threads, for small work.
    pub fn createQuiet() error{NoDevice}!On {
        return createWith(.{ .D3D11_CREATE_DEVICE_PREVENT_INTERNAL_THREADING_OPTIMIZATIONS = true });
    }

    fn createWith(flags: D.D3D11_CREATE_DEVICE_FLAG) error{NoDevice}!On {
        const make = os.module.lazy("d3d11.dll", "D3D11CreateDevice", D.D3D11CreateDevice_fn) orelse return error.NoDevice;
        for ([_]Direct3D.D3D_DRIVER_TYPE{ .D3D_DRIVER_TYPE_HARDWARE, .D3D_DRIVER_TYPE_WARP }) |driver| {
            var d: On = undefined;
            if (com.ok(make(null, driver, sys.none(sys.Win32.Foundation.HMODULE), flags, null, 0, D.D3D11_SDK_VERSION, &d.device, null, &d.context))) return d;
        }
        return error.NoDevice;
    }

    /// Locks it, so another thread can present with it while this one fills textures.
    pub fn share(d: On) error{NoDevice}!void {
        const lock = com.query(D.ID3D11Multithread, d.context) orelse return error.NoDevice;
        defer com.release(lock);
        _ = lock.SetMultithreadProtected(sys.of(true));
    }

    /// Waits until the GPU has done all it was given, or is lost.
    pub fn settle(d: On) void {
        var desc: D.D3D11_QUERY_DESC = .{ .Query = .D3D11_QUERY_EVENT };
        var done: *D.ID3D11Query = undefined;
        if (!com.ok(d.device.CreateQuery(&desc, &done))) return;
        defer com.release(done);
        d.context.End(@ptrCast(done));
        d.context.Flush();
        const not_yet = 1;
        while (@as(i32, @bitCast(d.context.GetData(@ptrCast(done), null, 0, 0))) == not_yet) os.thread.sleepMs(1);
    }

    /// Call once everything made on it is gone.
    pub fn release(d: On) void {
        com.release(d.context);
        com.release(d.device);
    }

    pub fn buffer(d: On, size: usize, bind: D.D3D11_BIND_FLAG) !*D.ID3D11Buffer {
        var desc: D.D3D11_BUFFER_DESC = .{ .ByteWidth = @intCast(size), .Usage = .D3D11_USAGE_DYNAMIC, .BindFlags = bind, .CPUAccessFlags = .{ .D3D11_CPU_ACCESS_WRITE = true } };
        var out: *D.ID3D11Buffer = undefined;
        try check(d.device.CreateBuffer(&desc, null, &out));
        return out;
    }

    pub fn texture(d: On, width: u32, height: u32, levels: u32, format: Format, usage: D.D3D11_USAGE, bind: D.D3D11_BIND_FLAG, access: D.D3D11_CPU_ACCESS_FLAG) !*D.ID3D11Texture2D {
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = width, .Height = height, .MipLevels = levels, .ArraySize = 1, .Format = format, .SampleDesc = .{ .Count = 1 }, .Usage = usage, .BindFlags = bind, .CPUAccessFlags = access };
        var out: *D.ID3D11Texture2D = undefined;
        try check(d.device.CreateTexture2D(&desc, null, &out));
        return out;
    }

    /// One that others open by `handle`, which is its caller's to close and holds it too.
    pub fn shareable(d: On, size: [2]u32, format: Format, bind: D.D3D11_BIND_FLAG) !struct { texture: *D.ID3D11Texture2D, handle: sys.Win32.Foundation.HANDLE } {
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = size[0], .Height = size[1], .MipLevels = 1, .ArraySize = 1, .Format = format, .SampleDesc = .{ .Count = 1 }, .BindFlags = bind, .MiscFlags = .{ .D3D11_RESOURCE_MISC_SHARED = true, .D3D11_RESOURCE_MISC_SHARED_NTHANDLE = true } };
        var out: *D.ID3D11Texture2D = undefined;
        try check(d.device.CreateTexture2D(&desc, null, &out));
        errdefer com.release(out);
        const resource = com.query(sys.Win32.Graphics.Dxgi.IDXGIResource1, out) orelse return error.Failed;
        defer com.release(resource);
        var handle: sys.Win32.Foundation.HANDLE = undefined;
        const read_and_write = 0x80000001;
        try check(resource.CreateSharedHandle(null, read_and_write, null, &handle));
        return .{ .texture = out, .handle = handle };
    }

    pub fn view(d: On, tex: *D.ID3D11Texture2D) !*Target {
        var out: *Target = undefined;
        try check(d.device.CreateRenderTargetView(@ptrCast(tex), null, &out));
        return out;
    }
};

pub const Target = D.ID3D11RenderTargetView;

/// Draws on targets of its device's. Its textures are its device's too. On the context's thread.
pub const Drawer = struct {
    on: On,
    vs: *D.ID3D11VertexShader,
    ps: *D.ID3D11PixelShader,

    layout: *D.ID3D11InputLayout,
    constants: *D.ID3D11Buffer,
    blend: *D.ID3D11BlendState,
    erasing: *D.ID3D11BlendState,
    raster: *D.ID3D11RasterizerState,
    depth: *D.ID3D11DepthStencilState,
    sampler: *D.ID3D11SamplerState,
    sharp: *D.ID3D11SamplerState,

    // Remade bigger when needed
    vertices: ?*D.ID3D11Buffer = null,
    indices: ?*D.ID3D11Buffer = null,
    vertices_room: usize = 0,
    indices_room: usize = 0,

    pub fn init(on: On) Failure!Drawer {
        const device = on.device;
        var d: Drawer = undefined;
        d.on = on;
        const vs = root.shaders.dxbc.vsList;
        const ps = root.shaders.dxbc.psList;
        try check(device.CreateVertexShader(@constCast(vs.ptr), vs.len, null, &d.vs));
        errdefer com.release(d.vs);
        try check(device.CreatePixelShader(@constCast(ps.ptr), ps.len, null, &d.ps));
        errdefer com.release(d.ps);
        var elements = inputs.d3d(D.D3D11_INPUT_ELEMENT_DESC, shared.Vertex, &root.shaders.dxbc.vsListInputs);
        try check(device.CreateInputLayout(&elements[0], elements.len, @constCast(vs.ptr), vs.len, &d.layout));
        errdefer com.release(d.layout);
        d.constants = try on.buffer(@sizeOf(Shaders.Frame), .{ .D3D11_BIND_CONSTANT_BUFFER = true });
        errdefer com.release(d.constants);
        var blend: D.D3D11_BLEND_DESC = .{};
        blend.RenderTarget[0] = .{
            .BlendEnable = sys.of(true),
            .SrcBlend = .D3D11_BLEND_SRC_ALPHA,
            .DestBlend = .D3D11_BLEND_INV_SRC_ALPHA,
            .BlendOp = .D3D11_BLEND_OP_ADD,
            .SrcBlendAlpha = .D3D11_BLEND_ONE,
            .DestBlendAlpha = .D3D11_BLEND_INV_SRC_ALPHA,
            .BlendOpAlpha = .D3D11_BLEND_OP_ADD,
            .RenderTargetWriteMask = 0xF,
        };
        try check(device.CreateBlendState(&blend, &d.blend));
        errdefer com.release(d.blend);
        for ([_]*D.D3D11_BLEND{ &blend.RenderTarget[0].SrcBlend, &blend.RenderTarget[0].SrcBlendAlpha }) |from| from.* = .D3D11_BLEND_ZERO;
        try check(device.CreateBlendState(&blend, &d.erasing));
        errdefer com.release(d.erasing);
        var raster: D.D3D11_RASTERIZER_DESC = .{ .FillMode = .D3D11_FILL_SOLID, .CullMode = .D3D11_CULL_NONE, .DepthClipEnable = sys.of(true), .ScissorEnable = sys.of(true) };
        try check(device.CreateRasterizerState(&raster, &d.raster));
        errdefer com.release(d.raster);
        const face: D.D3D11_DEPTH_STENCILOP_DESC = .{ .StencilFailOp = .D3D11_STENCIL_OP_KEEP, .StencilDepthFailOp = .D3D11_STENCIL_OP_KEEP, .StencilPassOp = .D3D11_STENCIL_OP_KEEP, .StencilFunc = .D3D11_COMPARISON_ALWAYS };
        var depth: D.D3D11_DEPTH_STENCIL_DESC = .{ .DepthFunc = .D3D11_COMPARISON_ALWAYS, .FrontFace = face, .BackFace = face };
        try check(device.CreateDepthStencilState(&depth, &d.depth));
        errdefer com.release(d.depth);
        var sampler: D.D3D11_SAMPLER_DESC = .{ .Filter = .D3D11_FILTER_MIN_MAG_MIP_LINEAR, .AddressU = .D3D11_TEXTURE_ADDRESS_CLAMP, .AddressV = .D3D11_TEXTURE_ADDRESS_CLAMP, .AddressW = .D3D11_TEXTURE_ADDRESS_CLAMP, .ComparisonFunc = .D3D11_COMPARISON_ALWAYS, .MaxLOD = std.math.floatMax(f32) };
        try check(device.CreateSamplerState(&sampler, &d.sampler));
        sampler.Filter = .D3D11_FILTER_MIN_MAG_MIP_POINT;
        sampler.MaxLOD = 0;
        try check(device.CreateSamplerState(&sampler, &d.sharp));
        d.vertices = null;
        d.indices = null;
        d.vertices_room = 0;
        d.indices_room = 0;
        return d;
    }

    /// After its textures are destroyed.
    pub fn deinit(d: *Drawer) void {
        inline for (.{ "vs", "ps", "layout", "constants", "blend", "erasing", "raster", "depth", "sampler", "sharp" }) |name| com.release(@field(d, name));
        if (d.vertices) |b| com.release(b);
        if (d.indices) |b| com.release(b);
        d.* = undefined;
    }

    // Textures

    /// Starts at full size, then halves it until it's close to the drawn size.
    pub fn create(d: *Drawer, levels: []const shared.Pixels) Failure!shared.Texture {
        const tex = try d.on.texture(levels[0].width, levels[0].height, @intCast(levels.len), .DXGI_FORMAT_R8G8B8A8_UNORM, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_SHADER_RESOURCE = true }, .{});
        // Its view holds it
        defer com.release(tex);
        for (levels, 0..) |l, i| d.on.context.UpdateSubresource(@ptrCast(tex), @intCast(i), null, @constCast(l.data), l.width * 4, 0);
        var view: *D.ID3D11ShaderResourceView = undefined;
        try check(d.on.device.CreateShaderResourceView(@ptrCast(tex), null, &view));
        return @intFromPtr(view);
    }

    /// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
    pub fn update(d: *Drawer, texture: shared.Texture, at: shared.Region, pixels: [*]const u8, pitch: u32) Failure!void {
        var resource: *D.ID3D11Resource = undefined;
        viewOf(texture).?.GetResource(&resource);
        defer com.release(resource);
        var box: D.D3D11_BOX = .{ .left = at.x, .top = at.y, .right = at.x + at.width, .bottom = at.y + at.height, .back = 1 };
        d.on.context.UpdateSubresource(resource, 0, &box, @constCast(pixels), pitch, 0);
    }

    pub fn destroy(_: *Drawer, texture: shared.Texture) void {
        if (viewOf(texture)) |v| com.release(v);
    }

    fn viewOf(texture: shared.Texture) ?*D.ID3D11ShaderResourceView {
        return @ptrFromInt(@as(usize, @intCast(texture)));
    }

    // Drawing

    pub fn clear(d: *Drawer, target: *Target, color: [4]f32) void {
        var rgba = color;
        d.on.context.ClearRenderTargetView(target, &rgba[0]);
    }

    /// Draws over `target`. Leaves its own state set, so save a game's around it.
    pub fn draw(d: *Drawer, target: *Target, f: shared.Frame) Failure!void {
        if (f.isEmpty()) return;
        const n = f.count();
        try d.grow(&d.vertices, &d.vertices_room, n.vertices, @sizeOf(shared.Vertex), .{ .D3D11_BIND_VERTEX_BUFFER = true });
        try d.grow(&d.indices, &d.indices_room, n.indices, @sizeOf(shared.Index), .{ .D3D11_BIND_INDEX_BUFFER = true });
        {
            const v = try d.map(shared.Vertex, d.vertices.?);
            defer d.unmap(d.vertices.?);
            const i = try d.map(shared.Index, d.indices.?);
            defer d.unmap(d.indices.?);
            f.gather(v, i);
        }
        {
            const k = try d.map(Shaders.Frame, d.constants);
            defer d.unmap(d.constants);
            k[0] = f.constants(dxgi.isSrgb(formatOf(target)));
        }
        const cx = d.on.context;
        var view: D.D3D11_VIEWPORT = .{ .Width = @floatFromInt(f.width), .Height = @floatFromInt(f.height), .MaxDepth = 1 };
        cx.RSSetViewports(1, &view);
        cx.RSSetState(d.raster);
        var on = target;
        cx.OMSetRenderTargets(1, &on, null);
        cx.OMSetBlendState(d.blend, null, 0xFFFFFFFF);
        cx.OMSetDepthStencilState(d.depth, 0);
        var stride: u32 = @sizeOf(shared.Vertex);
        var offset: u32 = 0;
        cx.IASetInputLayout(d.layout);
        cx.IASetVertexBuffers(0, 1, &d.vertices.?, &stride, &offset);
        cx.IASetIndexBuffer(d.indices, .DXGI_FORMAT_R32_UINT, 0);
        cx.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        cx.VSSetShader(d.vs, null, 0);
        cx.VSSetConstantBuffers(root.shaders.dxbc.vsListAt.frame, 1, &d.constants);
        cx.PSSetShader(d.ps, null, 0);
        const At = root.shaders.dxbc.psListAt;
        cx.PSSetConstantBuffers(At.frame, 1, &d.constants);

        var draws = f.draws();
        var bound: shared.Texture = 0;
        var erasing = false;
        while (draws.next()) |one| {
            if (one.erase != erasing) cx.OMSetBlendState(if (one.erase) d.erasing else d.blend, null, 0xFFFFFFFF);
            erasing = one.erase;
            var rect: sys.Win32.Foundation.RECT = .{ .left = one.cut[0], .top = one.cut[1], .right = one.cut[2], .bottom = one.cut[3] };
            cx.RSSetScissorRects(1, &rect);
            cx.PSSetSamplers(At.smp, 1, if (one.sharp) &d.sharp else &d.sampler);
            var tex = viewOf(one.texture).?;
            if (one.texture != bound) cx.PSSetShaderResources(At.tex, 1, &tex);
            bound = one.texture;
            cx.DrawIndexed(one.count, one.first, @intCast(one.vertex));
        }
    }

    fn formatOf(target: *Target) Format {
        var desc: D.D3D11_RENDER_TARGET_VIEW_DESC = undefined;
        target.GetDesc(&desc);
        return desc.Format;
    }

    fn grow(d: *Drawer, buffer: *?*D.ID3D11Buffer, room: *usize, want: usize, size: usize, bind: D.D3D11_BIND_FLAG) Failure!void {
        if (want <= room.*) return;
        const bigger = shared.roomFor(want);
        const made = try d.on.buffer(bigger * size, bind);
        if (buffer.*) |old| com.release(old);
        buffer.* = made;
        room.* = bigger;
    }

    fn map(d: *Drawer, comptime T: type, buffer: *D.ID3D11Buffer) Failure![*]T {
        var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
        try check(d.on.context.Map(@ptrCast(buffer), 0, .D3D11_MAP_WRITE_DISCARD, 0, &m));
        return @ptrCast(@alignCast(m.pData.?));
    }

    fn unmap(d: *Drawer, buffer: *D.ID3D11Buffer) void {
        d.on.context.Unmap(@ptrCast(buffer), 0);
    }
};
