//! Drawing with D3D11.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const dxgi = @import("dxgi.zig");
const Live = @import("Live.zig");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;
const compiled = @import("compiled_shaders");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Dxgi = sys.Win32.Graphics.Dxgi;
const Composition = sys.Win32.Graphics.DirectComposition;
const Direct3D = sys.Win32.Graphics.Direct3D;
const Format = Dxgi.Common.DXGI_FORMAT;
const HWND = sys.Win32.Foundation.HWND;
const HANDLE = sys.Win32.Foundation.HANDLE;
const Error = root.Error;
const check = dxgi.check;

/// A device, with its immediate context.
pub const Device = struct {
    device: *D.ID3D11Device,
    context: *D.ID3D11DeviceContext,

    /// On the GPU, or drawn by the CPU without one.
    pub fn create() error{NoDevice}!Device {
        return createWith(.{});
    }

    /// Without the driver's threads, for small work.
    pub fn createQuiet() error{NoDevice}!Device {
        return createWith(.{ .D3D11_CREATE_DEVICE_PREVENT_INTERNAL_THREADING_OPTIMIZATIONS = true });
    }

    fn createWith(flags: D.D3D11_CREATE_DEVICE_FLAG) error{NoDevice}!Device {
        const make = os.module.lazy("d3d11.dll", "D3D11CreateDevice", D.D3D11CreateDevice_fn) orelse return error.NoDevice;
        for ([_]Direct3D.D3D_DRIVER_TYPE{ .D3D_DRIVER_TYPE_HARDWARE, .D3D_DRIVER_TYPE_WARP }) |driver| {
            var d: Device = undefined;
            if (com.ok(make(null, driver, sys.none(sys.Win32.Foundation.HMODULE), flags, null, 0, D.D3D11_SDK_VERSION, &d.device, null, &d.context))) return d;
        }
        return error.NoDevice;
    }

    /// Locks it, so another thread can present with it while this one fills textures.
    pub fn share(d: Device) error{NoDevice}!void {
        const lock = com.query(D.ID3D11Multithread, d.context) orelse return error.NoDevice;
        defer com.release(lock);
        _ = lock.SetMultithreadProtected(sys.of(true));
    }

    /// Call once everything made on it is gone.
    pub fn release(d: Device) void {
        com.release(d.context);
        com.release(d.device);
    }

    fn buffer(d: Device, size: usize, bind: D.D3D11_BIND_FLAG) !*D.ID3D11Buffer {
        var desc: D.D3D11_BUFFER_DESC = .{ .ByteWidth = @intCast(size), .Usage = .D3D11_USAGE_DYNAMIC, .BindFlags = bind, .CPUAccessFlags = .{ .D3D11_CPU_ACCESS_WRITE = true } };
        var out: *D.ID3D11Buffer = undefined;
        try check(d.device.CreateBuffer(&desc, null, &out));
        return out;
    }

    pub fn texture(d: Device, width: u32, height: u32, levels: u32, format: Format, usage: D.D3D11_USAGE, bind: D.D3D11_BIND_FLAG, access: D.D3D11_CPU_ACCESS_FLAG) !*D.ID3D11Texture2D {
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = width, .Height = height, .MipLevels = levels, .ArraySize = 1, .Format = format, .SampleDesc = .{ .Count = 1 }, .Usage = usage, .BindFlags = bind, .CPUAccessFlags = access };
        var out: *D.ID3D11Texture2D = undefined;
        try check(d.device.CreateTexture2D(&desc, null, &out));
        return out;
    }

    fn view(d: Device, tex: *D.ID3D11Texture2D) !*Target {
        var out: *Target = undefined;
        try check(d.device.CreateRenderTargetView(@ptrCast(tex), null, &out));
        return out;
    }
};

pub const Target = D.ID3D11RenderTargetView;

/// Draws on targets of its device's. Its textures are its device's too. On the context's thread.
pub const Drawer = struct {
    on: Device,
    vs: *D.ID3D11VertexShader,
    ps: *D.ID3D11PixelShader,

    /// All of a target, with a game's frame.
    whole: *D.ID3D11VertexShader,

    live: *D.ID3D11PixelShader,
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

    pub fn init(on: Device) Error!Drawer {
        const device = on.device;
        var d: Drawer = undefined;
        d.on = on;
        const vs = compiled.dxbc.vsList;
        const ps = compiled.dxbc.psList;
        try check(device.CreateVertexShader(@constCast(vs.ptr), vs.len, null, &d.vs));
        errdefer com.release(d.vs);
        try check(device.CreatePixelShader(@constCast(ps.ptr), ps.len, null, &d.ps));
        errdefer com.release(d.ps);
        const whole = compiled.dxbc.vsWhole;
        const live = compiled.dxbc.psLive;
        try check(device.CreateVertexShader(@constCast(whole.ptr), whole.len, null, &d.whole));
        errdefer com.release(d.whole);
        try check(device.CreatePixelShader(@constCast(live.ptr), live.len, null, &d.live));
        errdefer com.release(d.live);
        var elements = [_]D.D3D11_INPUT_ELEMENT_DESC{
            .{ .SemanticName = "POSITION", .Format = .DXGI_FORMAT_R32G32_FLOAT, .AlignedByteOffset = @offsetOf(root.Vertex, "x") },
            .{ .SemanticName = "TEXCOORD", .Format = .DXGI_FORMAT_R32G32_FLOAT, .AlignedByteOffset = @offsetOf(root.Vertex, "u") },
            .{ .SemanticName = "COLOR", .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .AlignedByteOffset = @offsetOf(root.Vertex, "color") },
        };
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
        inline for (.{ "vs", "ps", "whole", "live", "layout", "constants", "blend", "erasing", "raster", "depth", "sampler", "sharp" }) |name| com.release(@field(d, name));
        if (d.vertices) |b| com.release(b);
        if (d.indices) |b| com.release(b);
        d.* = undefined;
    }

    // Textures

    /// Starts at full size, then halves it until it's close to the drawn size.
    pub fn create(d: *Drawer, levels: []const root.Pixels) Error!root.Texture {
        const tex = try d.on.texture(levels[0].width, levels[0].height, @intCast(levels.len), .DXGI_FORMAT_R8G8B8A8_UNORM, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_SHADER_RESOURCE = true }, .{});
        // Its view holds it
        defer com.release(tex);
        for (levels, 0..) |l, i| d.on.context.UpdateSubresource(@ptrCast(tex), @intCast(i), null, @constCast(l.data), l.width * 4, 0);
        var view: *D.ID3D11ShaderResourceView = undefined;
        try check(d.on.device.CreateShaderResourceView(@ptrCast(tex), null, &view));
        return @intFromPtr(view);
    }

    /// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
    pub fn update(d: *Drawer, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        var resource: *D.ID3D11Resource = undefined;
        viewOf(texture).?.GetResource(&resource);
        defer com.release(resource);
        var box: D.D3D11_BOX = .{ .left = at.x, .top = at.y, .right = at.x + at.width, .bottom = at.y + at.height, .back = 1 };
        d.on.context.UpdateSubresource(resource, 0, &box, @constCast(pixels), pitch, 0);
    }

    pub fn destroy(_: *Drawer, texture: root.Texture) void {
        if (viewOf(texture)) |v| com.release(v);
    }

    /// `l`'s `taken`, in `f`, until the next call or `f` is freed. The previous one if it's null or isn't ready, or 0 without one.
    pub fn follow(d: *Drawer, f: *Follower, l: *Live, taken: ?Live.Newest) root.Texture {
        if (taken) |n| {
            d.take(f, &n) catch |err| {
                f.close();
                // It can have gone since, with the game's device or size
                const still = if (l.current()) |now| now.given.turn == n.given.turn else false;
                if (err != error.DeviceLost and still) l.failed(.other_gpu);
            };
        } else f.close();
        return if (f.copy) |c| @intFromPtr(c.view) else 0;
    }

    fn take(d: *Drawer, f: *Follower, n: *const Live.Newest) Error!void {
        if (f.turn == n.given.turn and f.number == n.sent.number) return;
        if (f.turn != n.given.turn) f.close();
        f.turn = n.given.turn;
        const slot = &f.opened[n.place];
        if (slot.* == null) slot.* = try .init(d.on, &n.given, n.place);
        const from = slot.*.?;
        if (f.copy) |c| if (c.width != n.width or c.height != n.height) {
            c.deinit();
            f.copy = null;
        };
        if (f.copy == null) f.copy = try .init(d.on, n.width, n.height);
        const to = f.copy.?;
        {
            const k = try d.map(Shaders.Frame, d.constants);
            defer d.unmap(d.constants);
            k[0] = .{ .scale = .{ 1, 1 }, .offset = .{ 0, 0 }, .output = n.sent.look.output, .white = n.sent.look.white, .sharp = 0 };
        }
        // Another of our windows is using it
        if (from.mutex) |m| if (!try dxgi.takeNow(m)) return;
        defer if (from.mutex) |m| {
            _ = m.ReleaseSync(0);
        };
        const cx = d.on.context;
        var view: D.D3D11_VIEWPORT = .{ .Width = @floatFromInt(n.width), .Height = @floatFromInt(n.height), .MaxDepth = 1 };
        cx.RSSetViewports(1, &view);
        var all: sys.Win32.Foundation.RECT = .{ .left = 0, .top = 0, .right = @intCast(n.width), .bottom = @intCast(n.height) };
        cx.RSSetScissorRects(1, &all);
        cx.RSSetState(d.raster);
        var target = to.target;
        cx.OMSetRenderTargets(1, &target, null);
        cx.OMSetBlendState(null, null, 0xFFFFFFFF);
        cx.OMSetDepthStencilState(d.depth, 0);
        cx.IASetInputLayout(null);
        cx.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        cx.VSSetShader(d.whole, null, 0);
        cx.PSSetShader(d.live, null, 0);
        cx.PSSetConstantBuffers(0, 1, &d.constants);
        cx.PSSetSamplers(0, 1, &d.sharp);
        var shown = from.view;
        cx.PSSetShaderResources(0, 1, &shown);
        cx.Draw(3, 0);
        // So neither is still bound when it's used for something else
        cx.ClearState();
        cx.GenerateMips(to.levels);
        f.number = n.sent.number;
    }

    fn viewOf(texture: root.Texture) ?*D.ID3D11ShaderResourceView {
        return @ptrFromInt(@as(usize, @intCast(texture)));
    }

    // Drawing

    pub fn clear(d: *Drawer, target: *Target, color: [4]f32) void {
        var rgba = color;
        d.on.context.ClearRenderTargetView(target, &rgba[0]);
    }

    /// Draws over `target`. Leaves its own state set, so save a game's around it.
    pub fn draw(d: *Drawer, target: *Target, f: root.Frame) Error!void {
        if (f.isEmpty()) return;
        const n = f.count();
        try d.grow(&d.vertices, &d.vertices_room, n.vertices, @sizeOf(root.Vertex), .{ .D3D11_BIND_VERTEX_BUFFER = true });
        try d.grow(&d.indices, &d.indices_room, n.indices, @sizeOf(root.Index), .{ .D3D11_BIND_INDEX_BUFFER = true });
        {
            const v = try d.map(root.Vertex, d.vertices.?);
            defer d.unmap(d.vertices.?);
            const i = try d.map(root.Index, d.indices.?);
            defer d.unmap(d.indices.?);
            f.gather(v, i);
        }
        {
            const k = try d.map(Shaders.Frame, d.constants);
            defer d.unmap(d.constants);
            k[0] = f.constants(dxgi.encodes(formatOf(target)));
        }
        const cx = d.on.context;
        var view: D.D3D11_VIEWPORT = .{ .Width = @floatFromInt(f.width), .Height = @floatFromInt(f.height), .MaxDepth = 1 };
        cx.RSSetViewports(1, &view);
        cx.RSSetState(d.raster);
        var on = target;
        cx.OMSetRenderTargets(1, &on, null);
        cx.OMSetBlendState(d.blend, null, 0xFFFFFFFF);
        cx.OMSetDepthStencilState(d.depth, 0);
        var stride: u32 = @sizeOf(root.Vertex);
        var offset: u32 = 0;
        cx.IASetInputLayout(d.layout);
        cx.IASetVertexBuffers(0, 1, &d.vertices.?, &stride, &offset);
        cx.IASetIndexBuffer(d.indices, .DXGI_FORMAT_R32_UINT, 0);
        cx.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        cx.VSSetShader(d.vs, null, 0);
        cx.VSSetConstantBuffers(0, 1, &d.constants);
        cx.PSSetShader(d.ps, null, 0);
        cx.PSSetConstantBuffers(0, 1, &d.constants);

        var draws = f.draws();
        var bound: root.Texture = 0;
        var erasing = false;
        while (draws.next()) |one| {
            if (one.erase != erasing) cx.OMSetBlendState(if (one.erase) d.erasing else d.blend, null, 0xFFFFFFFF);
            erasing = one.erase;
            var rect: sys.Win32.Foundation.RECT = .{ .left = one.cut[0], .top = one.cut[1], .right = one.cut[2], .bottom = one.cut[3] };
            cx.RSSetScissorRects(1, &rect);
            cx.PSSetSamplers(0, 1, if (one.sharp) &d.sharp else &d.sampler);
            var tex = viewOf(one.texture).?;
            if (one.texture != bound) cx.PSSetShaderResources(0, 1, &tex);
            bound = one.texture;
            cx.DrawIndexed(one.count, one.first, @intCast(one.vertex));
        }
    }

    fn formatOf(target: *Target) Format {
        var desc: D.D3D11_RENDER_TARGET_VIEW_DESC = undefined;
        target.GetDesc(&desc);
        return desc.Format;
    }

    fn grow(d: *Drawer, buffer: *?*D.ID3D11Buffer, room: *usize, want: usize, size: usize, bind: D.D3D11_BIND_FLAG) Error!void {
        if (want <= room.*) return;
        const bigger = root.roomFor(want);
        const made = try d.on.buffer(bigger * size, bind);
        if (buffer.*) |old| com.release(old);
        buffer.* = made;
        room.* = bigger;
    }

    fn map(d: *Drawer, comptime T: type, buffer: *D.ID3D11Buffer) Error![*]T {
        var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
        try check(d.on.context.Map(@ptrCast(buffer), 0, .D3D11_MAP_WRITE_DISCARD, 0, &m));
        return @ptrCast(@alignCast(m.pData.?));
    }

    fn unmap(d: *Drawer, buffer: *D.ID3D11Buffer) void {
        d.on.context.Unmap(@ptrCast(buffer), 0);
    }
};

/// A window's client area, with its own swap chain.
pub const Screen = struct {
    on: Device,
    chain: *Dxgi.IDXGISwapChain1,

    /// Shows `chain` in a transparent window.
    composed: ?Composed = null,

    /// Signalled as each frame may be presented.
    turn: HANDLE,

    /// `turn` came for the next frame.
    is_ready: bool = false,

    back: ?*Target = null,
    width: u32,
    height: u32,

    const Composed = struct {
        device: *Composition.IDCompositionDevice,
        target: *Composition.IDCompositionTarget,
        visual: *Composition.IDCompositionVisual,

        fn init(with: *Dxgi.IDXGIDevice, window: HWND, chain: *Dxgi.IDXGISwapChain1) Error!Composed {
            const make = os.module.lazy("dcomp.dll", "DCompositionCreateDevice", Composition.DCompositionCreateDevice_fn) orelse return error.Failed;
            var out: *anyopaque = undefined;
            try check(make(with, @constCast(&Composition.IDCompositionDevice.IID), &out));
            const device: *Composition.IDCompositionDevice = @ptrCast(@alignCast(out));
            errdefer com.release(device);
            var to: *Composition.IDCompositionTarget = undefined;
            try check(device.CreateTargetForHwnd(window, sys.of(true), &to));
            errdefer com.release(to);
            var visual: *Composition.IDCompositionVisual = undefined;
            try check(device.CreateVisual(&visual));
            errdefer com.release(visual);
            try check(visual.SetContent(com.unknown(chain)));
            try check(to.SetRoot(visual));
            try check(device.Commit());
            return .{ .device = device, .target = to, .visual = visual };
        }

        fn deinit(c: Composed) void {
            com.release(c.visual);
            com.release(c.target);
            com.release(c.device);
        }
    };

    pub const Options = struct {
        width: u32,
        height: u32,

        /// Its window is see-through where the drawing is clear. Needs `WS_EX_NOREDIRECTIONBITMAP`.
        clear: bool = false,
    };

    pub fn init(on: Device, window: HWND, options: Options) Error!Screen {
        const device = com.query(Dxgi.IDXGIDevice, on.device) orelse return error.Failed;
        defer com.release(device);
        var adapter: *Dxgi.IDXGIAdapter = undefined;
        try check(device.GetAdapter(&adapter));
        defer com.release(adapter);
        var out: *anyopaque = undefined;
        try check(adapter.GetParent(@constCast(&Dxgi.IDXGIFactory2.IID), &out));
        const factory: *Dxgi.IDXGIFactory2 = @ptrCast(@alignCast(out));
        defer com.release(factory);
        var desc: Dxgi.DXGI_SWAP_CHAIN_DESC1 = .{
            .Width = @max(options.width, 1),
            .Height = @max(options.height, 1),
            .Format = .DXGI_FORMAT_B8G8R8A8_UNORM,
            .SampleDesc = .{ .Count = 1 },
            .BufferUsage = .{ .DXGI_USAGE_RENDER_TARGET_OUTPUT = true },
            .BufferCount = 2,
            // Keeps its size instead of stretching while the window is resized. DirectComposition does that too, but only accepts stretch mode
            .Scaling = if (options.clear) .DXGI_SCALING_STRETCH else .DXGI_SCALING_NONE,
            .SwapEffect = .DXGI_SWAP_EFFECT_FLIP_DISCARD,
            .AlphaMode = if (options.clear) .DXGI_ALPHA_MODE_PREMULTIPLIED else .DXGI_ALPHA_MODE_UNSPECIFIED,
            .Flags = flags,
        };
        var chain: *Dxgi.IDXGISwapChain1 = undefined;
        if (options.clear) {
            try check(factory.CreateSwapChainForComposition(com.unknown(on.device), &desc, null, &chain));
            errdefer com.release(chain);
            const turn = try turnOf(chain);
            errdefer _ = sys.Win32.Foundation.CloseHandle(turn);
            return .{ .on = on, .chain = chain, .turn = turn, .composed = try .init(device, window, chain), .width = desc.Width, .height = desc.Height };
        }
        try check(factory.CreateSwapChainForHwnd(com.unknown(on.device), window, &desc, null, null, &chain));
        errdefer com.release(chain);
        // Alt+Enter isn't ours to take
        _ = factory.MakeWindowAssociation(window, .{ .DXGI_MWA_NO_WINDOW_CHANGES = true, .DXGI_MWA_NO_ALT_ENTER = true });
        return .{ .on = on, .chain = chain, .turn = try turnOf(chain), .width = desc.Width, .height = desc.Height };
    }

    const flags: Dxgi.DXGI_SWAP_CHAIN_FLAG = .{ .DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT = true };

    fn turnOf(chain: *Dxgi.IDXGISwapChain1) Error!HANDLE {
        const newer = com.query(Dxgi.IDXGISwapChain2, chain) orelse return error.Failed;
        defer com.release(newer);
        return sys.opt(newer.GetFrameLatencyWaitableObject()) orelse error.Failed;
    }

    pub fn deinit(s: *Screen) void {
        s.letGo();
        _ = sys.Win32.Foundation.CloseHandle(s.turn);
        if (s.composed) |d| d.deinit();
        com.release(s.chain);
        s.* = undefined;
    }

    fn letGo(s: *Screen) void {
        if (s.back) |b| com.release(b);
        s.back = null;
        // Only gone once nothing's bound either
        s.on.context.ClearState();
        s.on.context.Flush();
    }

    /// Nothing if it's that size already.
    pub fn resize(s: *Screen, width: u32, height: u32) Error!void {
        const w, const h = .{ @max(width, 1), @max(height, 1) };
        if (w == s.width and h == s.height) return;
        s.letGo();
        try check(s.chain.ResizeBuffers(0, w, h, .DXGI_FORMAT_UNKNOWN, @bitCast(flags)));
        s.width = w;
        s.height = h;
    }

    /// What the next `present` will show. Valid until then, or until `resize`.
    pub fn target(s: *Screen) Error!*Target {
        if (s.back) |b| return b;
        var out: *anyopaque = undefined;
        try check(s.chain.GetBuffer(0, @constCast(&D.ID3D11Texture2D.IID), &out));
        defer com.release(out);
        s.back = try s.on.view(@ptrCast(@alignCast(out)));
        return s.back.?;
    }

    /// Waits up to `ms` until a frame can be presented. NVIDIA's driver spins if it's `present` that waits.
    pub fn ready(s: *Screen, ms: u32) bool {
        if (!s.is_ready) s.is_ready = sys.Win32.System.Threading.WaitForSingleObject(s.turn, ms) == .WAIT_OBJECT_0;
        return s.is_ready;
    }

    /// Waits for the display if `wait`, else skips it while the last is still going out.
    pub fn present(s: *Screen, wait: bool) Error!bool {
        const hr = s.chain.Present(@intFromBool(wait), .{ .DXGI_PRESENT_DO_NOT_WAIT = !wait });
        if (hr == Dxgi.DXGI_ERROR_WAS_STILL_DRAWING) return false;
        try check(hr);
        // Nothing went out, so its turn isn't used
        if (hr == sys.Win32.Foundation.DXGI_STATUS_OCCLUDED) return false;
        s.is_ready = false;
        return true;
    }
};

/// See `root.Guest`. Saves and restores the game's state.
pub const Guest = struct {
    drawer: Drawer,
    chain: *Dxgi.IDXGISwapChain,
    context: *D.ID3D11DeviceContext1,

    /// Ours, which theirs is swapped for.
    state: *D.ID3DDeviceContextState,

    back: ?*Target = null,

    pub fn init(_: std.mem.Allocator, handles: anytype) Error!Guest {
        const on: Device = .{ .device = @ptrFromInt(handles.device), .context = @ptrFromInt(handles.context) };
        // Windows 7's, without what keeps its state
        const device = com.query(D.ID3D11Device1, on.device) orelse return error.Failed;
        defer com.release(device);
        const context = com.query(D.ID3D11DeviceContext1, on.context) orelse return error.Failed;
        errdefer com.release(context);
        var level = on.device.GetFeatureLevel();
        const single: u32 = @intCast(@backingInt(D.D3D11_1_CREATE_DEVICE_CONTEXT_STATE_FLAG.D3D11_1_CREATE_DEVICE_CONTEXT_STATE_SINGLETHREADED));
        const made_single = on.device.GetCreationFlags() & @as(u32, @bitCast(D.D3D11_CREATE_DEVICE_FLAG{ .D3D11_CREATE_DEVICE_SINGLETHREADED = true })) != 0;
        var state: *D.ID3DDeviceContextState = undefined;
        try check(device.CreateDeviceContextState(if (made_single) single else 0, &level, 1, D.D3D11_SDK_VERSION, @constCast(&D.ID3D11Device.IID), null, &state));
        errdefer com.release(state);
        return .{ .drawer = try .init(on), .chain = @ptrFromInt(handles.swapChain), .context = context, .state = state };
    }

    pub fn deinit(g: *Guest) void {
        g.letGo();
        g.drawer.deinit();
        com.release(g.state);
        com.release(g.context);
    }

    pub fn letGo(g: *Guest) void {
        if (g.back) |b| com.release(b);
        g.back = null;
    }

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        return g.drawer.create(levels);
    }

    pub fn update(g: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        return g.drawer.update(texture, at, pixels, pitch);
    }

    pub fn destroy(g: *Guest, texture: root.Texture) void {
        g.drawer.destroy(texture);
    }

    pub fn draw(g: *Guest, _: anytype, f: root.Frame) Error!void {
        const target = g.back orelse blk: {
            var out: *anyopaque = undefined;
            try check(g.chain.GetBuffer(0, @constCast(&D.ID3D11Texture2D.IID), &out));
            defer com.release(out);
            g.back = try g.drawer.on.view(@ptrCast(@alignCast(out)));
            break :blk g.back.?;
        };
        var theirs: *D.ID3DDeviceContextState = undefined;
        g.context.SwapDeviceContextState(g.state, &theirs);
        defer {
            // Ours would hold its buffers
            g.context.ClearState();
            g.context.SwapDeviceContextState(theirs, null);
            com.release(theirs);
        }
        return g.drawer.draw(target, f);
    }
};

/// See `root.capture`.
pub fn capture(a: std.mem.Allocator, handles: anytype) root.CaptureError!root.Captured {
    const device: *D.ID3D11Device = @ptrFromInt(handles.device);
    const context: *D.ID3D11DeviceContext = @ptrFromInt(handles.context);
    const chain: *Dxgi.IDXGISwapChain = @ptrFromInt(handles.swapChain);
    var out: *anyopaque = undefined;
    try check(chain.GetBuffer(0, @constCast(&D.ID3D11Texture2D.IID), &out));
    const back: *D.ID3D11Texture2D = @ptrCast(@alignCast(out));
    defer com.release(back);
    var desc: D.D3D11_TEXTURE2D_DESC = .{};
    back.GetDesc(&desc);
    // A multisampled one is resolved first, as only one that isn't can be read
    var resolved: ?*D.ID3D11Texture2D = null;
    defer if (resolved) |r| com.release(r);
    if (desc.SampleDesc.Count > 1) {
        desc.SampleDesc = .{ .Count = 1 };
        desc.Usage = .D3D11_USAGE_DEFAULT;
        desc.BindFlags = .{};
        desc.CPUAccessFlags = .{};
        desc.MiscFlags = .{};
        var one: *D.ID3D11Texture2D = undefined;
        try check(device.CreateTexture2D(&desc, null, &one));
        resolved = one;
        context.ResolveSubresource(@ptrCast(one), 0, @ptrCast(back), 0, desc.Format);
    }
    const staging = try stagingOf(device, &desc);
    defer com.release(staging);
    context.CopyResource(@ptrCast(staging), @ptrCast(resolved orelse back));
    var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
    try check(context.Map(@ptrCast(staging), 0, .D3D11_MAP_READ, 0, &m));
    defer context.Unmap(@ptrCast(staging), 0);
    return .copy(a, @ptrCast(m.pData.?), m.RowPitch, desc.Width, desc.Height, root.fromDxgi(desc.Format) orelse return error.Unsupported, false);
}

/// A texture like `desc` that the CPU can read, which `desc` becomes.
fn stagingOf(device: *D.ID3D11Device, desc: *D.D3D11_TEXTURE2D_DESC) Error!*D.ID3D11Texture2D {
    desc.Usage = .D3D11_USAGE_STAGING;
    desc.BindFlags = .{};
    desc.CPUAccessFlags = .{ .D3D11_CPU_ACCESS_READ = true };
    desc.MiscFlags = .{};
    var staging: *D.ID3D11Texture2D = undefined;
    try check(device.CreateTexture2D(desc, null, &staging));
    return staging;
}

/// See `root.read`. Its first slice, if it's an array, through one staging copy.
pub fn readTexture(a: std.mem.Allocator, handles: anytype, texture: root.Texture2D, why: *root.Unsupported) root.CaptureError!root.Read {
    const device: *D.ID3D11Device = @ptrFromInt(handles.device);
    const context: *D.ID3D11DeviceContext = @ptrFromInt(handles.context);
    if (texture.handle == 0) return error.Failed;
    // Unity gives an `ID3D11Resource`
    const source = com.query(D.ID3D11Texture2D, @ptrFromInt(std.math.cast(usize, texture.handle) orelse return root.unsupported(why, .not_2d))) orelse return root.unsupported(why, .not_2d);
    defer com.release(source);
    var desc: D.D3D11_TEXTURE2D_DESC = .{};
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
    for (first..count) |l| context.CopySubresourceRegion(@ptrCast(staging), @intCast(l - first), 0, 0, 0, @ptrCast(source), @intCast(l), null);
    for (first..count) |l| {
        var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
        try check(context.Map(@ptrCast(staging), @intCast(l - first), .D3D11_MAP_READ, 0, &m));
        defer context.Unmap(@ptrCast(staging), @intCast(l - first));
        levels.add(@ptrCast(m.pData.?), m.RowPitch, @intCast(l));
    }
    return levels.read;
}

/// Shares the game's frames with `Live`, on the game's device. Runs on its render thread before present.
pub const Shared = struct {
    on: Device,
    desc: D.D3D11_TEXTURE2D_DESC,
    locked: Locked,

    /// What a multisampled frame's resolved into first.
    resolved: ?*D.ID3D11Texture2D,

    timer: ?Timer,

    const Locked = dxgi.Locked(D.ID3D11Texture2D);
    const Timer = dxgi.Timer(Queries);

    /// The frame about to be shown.
    pub const Back = struct {
        on: Device,
        texture: *D.ID3D11Texture2D,
        desc: D.D3D11_TEXTURE2D_DESC,

        pub fn of(handles: anytype) Error!Back {
            const chain: *Dxgi.IDXGISwapChain = @ptrFromInt(handles.swapChain);
            var out: *anyopaque = undefined;
            try check(chain.GetBuffer(0, @constCast(&D.ID3D11Texture2D.IID), &out));
            var b: Back = .{ .on = .{ .device = @ptrFromInt(handles.device), .context = @ptrFromInt(handles.context) }, .texture = @ptrCast(@alignCast(out)), .desc = .{} };
            b.texture.GetDesc(&b.desc);
            return b;
        }

        pub fn release(b: *const Back) void {
            com.release(b.texture);
        }
    };

    pub fn init(back: *const Back) Error!Shared {
        const on = back.on;
        var desc: D.D3D11_TEXTURE2D_DESC = .{
            .Width = back.desc.Width,
            .Height = back.desc.Height,
            .MipLevels = 1,
            .ArraySize = 1,
            .Format = dxgi.plain(back.desc.Format),
            .SampleDesc = .{ .Count = 1 },
            .Usage = .D3D11_USAGE_DEFAULT,
            .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true },
            .MiscFlags = .{ .D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX = true },
        };
        var s: Shared = .{ .on = on, .desc = back.desc, .locked = try .init(Make{ .on = on, .desc = &desc }), .resolved = null, .timer = null };
        errdefer s.locked.deinit();
        if (back.desc.SampleDesc.Count > 1) {
            desc.Format = back.desc.Format;
            desc.BindFlags = .{};
            desc.MiscFlags = .{};
            var texture: *D.ID3D11Texture2D = undefined;
            try check(on.device.CreateTexture2D(&desc, null, &texture));
            s.resolved = texture;
        }
        s.timer = Timer.init(.{ .on = on }) catch null;
        com.addRef(on.device);
        com.addRef(on.context);
        return s;
    }

    const Make = struct {
        on: Device,
        desc: *D.D3D11_TEXTURE2D_DESC,

        pub fn texture(m: Make) Error!*D.ID3D11Texture2D {
            var out: *D.ID3D11Texture2D = undefined;
            try check(m.on.device.CreateTexture2D(m.desc, null, &out));
            return out;
        }
    };

    pub fn deinit(s: *Shared) void {
        if (s.timer) |*t| t.deinit();
        if (s.resolved) |r| com.release(r);
        s.locked.deinit();
        s.on.release();
        s.* = undefined;
    }

    /// It's for frames like `back`.
    pub fn fits(s: *const Shared, back: *const Back) bool {
        const a = &s.desc;
        const b = &back.desc;
        return s.on.device == back.on.device and a.Width == b.Width and a.Height == b.Height and a.Format == b.Format and a.SampleDesc.Count == b.SampleDesc.Count;
    }

    /// False if every place but the newest's is being read.
    pub fn copy(s: *Shared, back: *const Back, sent: Live.Sent, reading: [Live.most]bool) Error!bool {
        const to = try s.locked.take(reading) orelse return false;
        defer s.locked.done(sent);
        const cx = s.on.context;
        const timed = if (s.timer) |*x| x.begin(.{ .on = s.on }) else false;
        if (s.resolved) |r| cx.ResolveSubresource(@ptrCast(r), 0, @ptrCast(back.texture), 0, s.desc.Format);
        cx.CopyResource(@ptrCast(to), @ptrCast(s.resolved orelse back.texture));
        if (timed) s.timer.?.end(.{ .on = s.on });
        return true;
    }

    /// The newest that can be read, once.
    pub fn arrived(s: *Shared) Error!?Live.Arrived {
        return s.locked.arrived();
    }

    pub fn given(s: *const Shared) Live.Given {
        return s.locked.given;
    }

    /// What one took of the GPU, in nanoseconds, once each time it's known.
    pub fn took(s: *Shared) ?u64 {
        return if (s.timer) |*t| t.read(.{ .on = s.on }) else null;
    }
};

/// See `dxgi.Timer`.
const Queries = struct {
    on: Device,

    pub const Query = D.ID3D11Query;
    pub const Apart = D.D3D11_QUERY_DATA_TIMESTAMP_DISJOINT;

    pub fn make(q: Queries, apart: bool, out: **Query) sys.Win32.Foundation.HRESULT {
        var desc: D.D3D11_QUERY_DESC = .{ .Query = if (apart) .D3D11_QUERY_TIMESTAMP_DISJOINT else .D3D11_QUERY_TIMESTAMP };
        return q.on.device.CreateQuery(&desc, out);
    }

    pub fn begin(q: Queries, query: *Query) void {
        q.on.context.Begin(@ptrCast(query));
    }

    pub fn end(q: Queries, query: *Query) void {
        q.on.context.End(@ptrCast(query));
    }

    pub fn get(q: Queries, query: *Query, out: *anyopaque, len: u32, flags: u32) sys.Win32.Foundation.HRESULT {
        return q.on.context.GetData(@ptrCast(query), out, len, flags);
    }
};

/// A `Live`'s newest frame copied to our device, with mipmaps. Stays valid whatever the game does. Updated by `Drawer.follow`.
pub const Follower = struct {
    /// The shared textures that have been opened, by index.
    opened: [Live.most]?Opened = @splat(null),

    turn: u32 = 0,

    /// Which frame it has, 0 for none.
    number: u64 = 0,

    copy: ?Copy = null,

    const Opened = struct {
        /// Null if the game's API has none. Then the result is finished already.
        mutex: ?*Dxgi.IDXGIKeyedMutex,

        view: *D.ID3D11ShaderResourceView,

        fn init(on: Device, given: *const Live.Given, place: u8) Error!Opened {
            const handle: sys.Win32.Foundation.HANDLE = @fromBackingInt(@bitCast(given.handles[place]));
            var out: *anyopaque = undefined;
            if (given.nt) {
                const newer = com.query(D.ID3D11Device1, on.device) orelse return error.Failed;
                defer com.release(newer);
                try check(newer.OpenSharedResource1(handle, @constCast(&D.ID3D11Texture2D.IID), &out));
            } else try check(on.device.OpenSharedResource(handle, @constCast(&D.ID3D11Texture2D.IID), &out));
            defer com.release(out);
            const mutex = com.query(Dxgi.IDXGIKeyedMutex, out);
            errdefer if (mutex) |m| com.release(m);
            var view: *D.ID3D11ShaderResourceView = undefined;
            try check(on.device.CreateShaderResourceView(@ptrCast(@alignCast(out)), null, &view));
            return .{ .mutex = mutex, .view = view };
        }

        fn deinit(o: Opened) void {
            com.release(o.view);
            if (o.mutex) |m| com.release(m);
        }
    };

    const Copy = struct {
        width: u32,
        height: u32,
        target: *Target,

        /// The view it's drawn with, and the linear one its levels are made through.
        view: *D.ID3D11ShaderResourceView,

        levels: *D.ID3D11ShaderResourceView,

        fn init(on: Device, width: u32, height: u32) Error!Copy {
            var desc: D.D3D11_TEXTURE2D_DESC = .{
                .Width = width,
                .Height = height,
                .MipLevels = 0,
                .ArraySize = 1,
                .Format = .DXGI_FORMAT_R8G8B8A8_TYPELESS,
                .SampleDesc = .{ .Count = 1 },
                .Usage = .D3D11_USAGE_DEFAULT,
                .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true },
                .MiscFlags = .{ .D3D11_RESOURCE_MISC_GENERATE_MIPS = true },
            };
            var texture: *D.ID3D11Texture2D = undefined;
            try check(on.device.CreateTexture2D(&desc, null, &texture));
            // Its views hold it
            defer com.release(texture);
            var to: D.D3D11_RENDER_TARGET_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D11_RTV_DIMENSION_TEXTURE2D };
            var target: *Target = undefined;
            try check(on.device.CreateRenderTargetView(@ptrCast(texture), &to, &target));
            errdefer com.release(target);
            const view = try seen(on, texture, .DXGI_FORMAT_R8G8B8A8_UNORM);
            errdefer com.release(view);
            return .{ .width = width, .height = height, .target = target, .view = view, .levels = try seen(on, texture, .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB) };
        }

        fn seen(on: Device, texture: *D.ID3D11Texture2D, format: Format) Error!*D.ID3D11ShaderResourceView {
            var desc: D.D3D11_SHADER_RESOURCE_VIEW_DESC = .{ .Format = format, .ViewDimension = .D3D_SRV_DIMENSION_TEXTURE2D };
            desc.Anonymous = .{ .Texture2D = .{ .MostDetailedMip = 0, .MipLevels = std.math.maxInt(u32) } };
            var out: *D.ID3D11ShaderResourceView = undefined;
            try check(on.device.CreateShaderResourceView(@ptrCast(texture), &desc, &out));
            return out;
        }

        fn deinit(c: Copy) void {
            com.release(c.levels);
            com.release(c.view);
            com.release(c.target);
        }
    };

    fn close(f: *Follower) void {
        for (&f.opened) |*o| {
            if (o.*) |x| x.deinit();
            o.* = null;
        }
    }

    pub fn deinit(f: *Follower) void {
        f.close();
        if (f.copy) |c| c.deinit();
        f.* = .{};
    }
};

/// Drawn to and read back, for tests and screenshots.
pub const Picture = struct {
    on: Device,
    texture: *D.ID3D11Texture2D,
    target: *Target,
    width: u32,
    height: u32,

    pub fn init(on: Device, width: u32, height: u32) Error!Picture {
        const texture = try on.texture(width, height, 1, .DXGI_FORMAT_B8G8R8A8_UNORM, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_RENDER_TARGET = true }, .{});
        errdefer com.release(texture);
        return .{ .on = on, .texture = texture, .target = try on.view(texture), .width = width, .height = height };
    }

    pub fn deinit(p: *Picture) void {
        com.release(p.target);
        com.release(p.texture);
        p.* = undefined;
    }

    /// Its pixels, BGRA from the top left with no gaps.
    pub fn read(p: *const Picture, a: std.mem.Allocator) (Error || error{OutOfMemory})![]u8 {
        const out = try a.alloc(u8, @as(usize, p.width) * p.height * 4);
        errdefer a.free(out);
        const copy = try p.on.texture(p.width, p.height, 1, .DXGI_FORMAT_B8G8R8A8_UNORM, .D3D11_USAGE_STAGING, .{}, .{ .D3D11_CPU_ACCESS_READ = true });
        defer com.release(copy);
        p.on.context.CopyResource(@ptrCast(copy), @ptrCast(p.texture));
        var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
        try check(p.on.context.Map(@ptrCast(copy), 0, .D3D11_MAP_READ, 0, &m));
        defer p.on.context.Unmap(@ptrCast(copy), 0);
        const from: [*]const u8 = @ptrCast(m.pData.?);
        const row = @as(usize, p.width) * 4;
        for (0..p.height) |y| @memcpy(out[y * row ..][0..row], from[y * m.RowPitch ..][0..row]);
        return out;
    }
};

// Tests

const testing = std.testing;

test "a texture drawn over part of a picture, cut to its clip, at a scale" {
    const device: Device = try .create();
    defer device.release();
    var d: Drawer = try .init(device);
    defer d.deinit();
    var picture: Picture = try .init(device, 8, 8);
    defer picture.deinit();

    // Made black, then all but its first pixel white
    const pixels: [4]u32 = @splat(0xFF000000);
    const white: [4]u32 = @splat(0xFFFFFFFF);
    const tex = try d.create(&.{.{ .width = 2, .height = 2, .data = std.mem.asBytes(&pixels) }});
    defer d.destroy(tex);
    try d.update(tex, .{ .x = 0, .y = 0, .width = 2, .height = 2 }, std.mem.asBytes(&white), 8);

    // A 4 by 4 square in halves of pixels, so 8 by 8, red at half alpha, its right half clipped off
    const red = 0x800000FF;
    const square = [_]root.Vertex{ .{ .x = 10, .y = 0, .u = 0, .v = 0, .color = red }, .{ .x = 14, .y = 0, .u = 1, .v = 0, .color = red }, .{ .x = 14, .y = 4, .u = 1, .v = 1, .color = red }, .{ .x = 10, .y = 4, .u = 0, .v = 1, .color = red } };
    const list: root.List = .{ .vertices = &square, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &.{.{ .clip = .{ 0, 0, 12, 100 }, .texture = tex, .first = 0, .count = 6, .vertex = 0 }} };
    d.clear(picture.target, .{ 0, 0, 1, 1 });
    // The first list is empty but still offsets the second
    const before: root.List = .{ .vertices = square[0..3], .indices = &.{ 0, 1, 2 }, .commands = &.{} };
    try d.draw(picture.target, .{ .lists = &.{ before, list }, .origin = .{ 10, 0 }, .scale = 2, .width = 8, .height = 8 });

    const got = try picture.read(testing.allocator);
    defer testing.allocator.free(got);
    const at = struct {
        fn f(p: []const u8, x: usize, y: usize) [4]u8 {
            return p[(y * 8 + x) * 4 ..][0..4].*;
        }
    }.f;
    // BGRA: half red over blue, then the blue it's cleared to
    for ([_][2]usize{ .{ 0, 0 }, .{ 3, 7 } }) |p| try testing.expectEqual([4]u8{ 127, 0, 128, 255 }, at(got, p[0], p[1]));
    for ([_][2]usize{ .{ 4, 0 }, .{ 7, 7 } }) |p| try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, at(got, p[0], p[1]));
}

test "what's erased is clear, half of it where it's half covered" {
    const device: Device = try .create();
    defer device.release();
    var d: Drawer = try .init(device);
    defer d.deinit();
    var picture: Picture = try .init(device, 4, 4);
    defer picture.deinit();
    const white: u32 = 0xFFFFFFFF;
    const tex = try d.create(&.{.{ .width = 1, .height = 1, .data = std.mem.asBytes(&white) }});
    defer d.destroy(tex);
    for ([_]u32{ 0xFFFFFFFF, 0x80FFFFFF }, [_]u8{ 0, 127 }) |color, want| {
        const square = [_]root.Vertex{ .{ .x = 0, .y = 0, .u = 0, .v = 0, .color = color }, .{ .x = 2, .y = 0, .u = 1, .v = 0, .color = color }, .{ .x = 2, .y = 4, .u = 1, .v = 1, .color = color }, .{ .x = 0, .y = 4, .u = 0, .v = 1, .color = color } };
        const list: root.List = .{ .vertices = &square, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &.{.{ .clip = .{ 0, 0, 4, 4 }, .texture = tex, .first = 0, .count = 6, .vertex = 0, .erase = true }} };
        d.clear(picture.target, .{ 1, 1, 1, 1 });
        try d.draw(picture.target, .{ .lists = &.{list}, .width = 4, .height = 4 });
        const got = try picture.read(testing.allocator);
        defer testing.allocator.free(got);
        for (got[0..4]) |v| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), @as(f32, @floatFromInt(v)), 1);
        try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, got[8..12]);
    }
}

test "as much shows through something dark blended in linear light" {
    const device: Device = try .create();
    defer device.release();
    var d: Drawer = try .init(device);
    defer d.deinit();
    var picture: Picture = try .init(device, 4, 4);
    defer picture.deinit();
    const white: u32 = 0xFFFFFFFF;
    const tex = try d.create(&.{.{ .width = 1, .height = 1, .data = std.mem.asBytes(&white) }});
    defer d.destroy(tex);
    const black = 0xE6000000;
    const square = [_]root.Vertex{ .{ .x = 0, .y = 0, .u = 0, .v = 0, .color = black }, .{ .x = 4, .y = 0, .u = 1, .v = 0, .color = black }, .{ .x = 4, .y = 4, .u = 1, .v = 1, .color = black }, .{ .x = 0, .y = 4, .u = 0, .v = 1, .color = black } };
    const list: root.List = .{ .vertices = &square, .indices = &.{ 0, 1, 2, 0, 2, 3 }, .commands = &.{.{ .clip = .{ 0, 0, 4, 4 }, .texture = tex, .first = 0, .count = 6, .vertex = 0 }} };
    // A tenth of white, which in linear light is a hundredth
    for ([_]root.Output{ .srgb, .linearRgb }, [_]u8{ 25, 3 }) |output, want| {
        d.clear(picture.target, .{ 1, 1, 1, 1 });
        try d.draw(picture.target, .{ .lists = &.{list}, .width = 4, .height = 4, .output = output });
        const got = try picture.read(testing.allocator);
        defer testing.allocator.free(got);
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), @as(f32, @floatFromInt(got[0])), 1);
    }
}

test "a window's shown, and drawn on again at another size, whether or not it's clear" {
    const window = @import("lib_window");
    const device: Device = try .create();
    defer device.release();
    for ([_]bool{ false, true }) |clear| {
        const w = try window.createHidden();
        defer window.destroy(w);
        var s: Screen = try .init(device, w, .{ .width = 64, .height = 64, .clear = clear });
        defer s.deinit();
        for ([_]u32{ 64, 64, 96, 0 }) |size| {
            try s.resize(size, size);
            var d: Drawer = try .init(device);
            defer d.deinit();
            try testing.expect(s.ready(1000));
            d.clear(try s.target(), .{ 0.5, 0, 0, 0.5 });
            _ = try s.present(false);
        }
        try testing.expectEqual(1, s.width);
    }
}
