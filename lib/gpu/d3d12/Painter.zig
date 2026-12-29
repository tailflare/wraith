//! Draws on D3D12 frames, by lists of ours on the game's queue right before it's shown.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const d3d12 = @import("root.zig");
const drawing = @import("../drawing.zig");
const inputs = @import("../inputs.zig");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D12;
const FORMAT = sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT;
const IList = D.ID3D12GraphicsCommandList;
const Device = d3d12.Device;
const Failure = root.Failure;
const check = dxgi.check;
const made = d3d12.made;
const move = d3d12.move;
const Painter = @This();

/// How many textures a heap has.
const heap_size = 256;

const copied_to: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_DEST = true };
const read: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE = true };
const drawn_on: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true };

device: *Device,
signature: *D.ID3D12RootSignature,
targets: *D.ID3D12DescriptorHeap,

/// For a target of `format`.
pipeline: ?*D.ID3D12PipelineState = null,

format: FORMAT = .DXGI_FORMAT_UNKNOWN,

/// By one less than their `drawing.Texture`, as in `heaps`.
textures: std.ArrayList(Place) = .empty,

heaps: std.ArrayList(*D.ID3D12DescriptorHeap) = .empty,
increment: u32,

/// Being recorded, with what it reads, until the next `send`.
commands: ?Device.Commands = null,

filled: std.ArrayList(Device.Buffer) = .empty,

const Place = struct {
    texture: ?*D.ID3D12Resource,

    /// What the fence comes to once it can be used again.
    free: u64 = 0,
};

/// `on` has the game's handles.
pub fn init(a: std.mem.Allocator, on: anytype) Failure!Painter {
    const d: *Device = try .create(a, @ptrFromInt(on.device), @ptrFromInt(on.queue));
    errdefer d.release();
    const signature = try signatureOn(d.device);
    errdefer com.release(signature);
    var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = 1 };
    return .{
        .device = d,
        .signature = signature,
        .targets = try made(D.ID3D12DescriptorHeap, D.ID3D12Device.CreateDescriptorHeap, .{ d.device, &desc }),
        .increment = d.device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV),
    };
}

/// The shaders' constants, a texture, and how it's sampled.
fn signatureOn(device: *D.ID3D12Device) Failure!*D.ID3D12RootSignature {
    const At = root.shaders.dxil.psListAt;
    var range: D.D3D12_DESCRIPTOR_RANGE = .{ .RangeType = .D3D12_DESCRIPTOR_RANGE_TYPE_SRV, .NumDescriptors = 1, .BaseShaderRegister = At.tex };
    var parameters = [_]D.D3D12_ROOT_PARAMETER{
        .{ .ParameterType = .D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS, .Anonymous = .{ .Constants = .{ .ShaderRegister = At.frame, .Num32BitValues = @sizeOf(Shaders.Frame) / 4 } }, .ShaderVisibility = .D3D12_SHADER_VISIBILITY_ALL },
        .{ .ParameterType = .D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE, .Anonymous = .{ .DescriptorTable = .{ .NumDescriptorRanges = 1, .pDescriptorRanges = &range } }, .ShaderVisibility = .D3D12_SHADER_VISIBILITY_PIXEL },
    };
    var sampler: D.D3D12_STATIC_SAMPLER_DESC = .{ .ShaderRegister = At.smp, .Filter = .D3D12_FILTER_MIN_MAG_MIP_LINEAR, .AddressU = .D3D12_TEXTURE_ADDRESS_MODE_CLAMP, .AddressV = .D3D12_TEXTURE_ADDRESS_MODE_CLAMP, .AddressW = .D3D12_TEXTURE_ADDRESS_MODE_CLAMP, .ComparisonFunc = .D3D12_COMPARISON_FUNC_ALWAYS, .MaxLOD = std.math.floatMax(f32), .ShaderVisibility = .D3D12_SHADER_VISIBILITY_PIXEL };
    var desc: D.D3D12_ROOT_SIGNATURE_DESC = .{ .NumParameters = parameters.len, .pParameters = &parameters[0], .NumStaticSamplers = 1, .pStaticSamplers = &sampler, .Flags = .{ .D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT = true } };
    return d3d12.signatureOf(device, &desc);
}

/// After its textures are destroyed.
pub fn deinit(p: *Painter) void {
    const d = p.device;
    p.discard();
    for (p.heaps.items) |h| d.retire(h);
    if (p.pipeline) |x| d.retire(x);
    d.retire(p.signature);
    com.release(p.targets);
    p.heaps.deinit(d.a);
    p.textures.deinit(d.a);
    p.filled.deinit(d.a);
    // Waits for the GPU
    d.release();
}

/// Waits till the GPU has none of the game's buffers, before they're resized.
pub fn letGo(p: *Painter) void {
    _ = p.device.settle();
}

// Recording

fn list(p: *Painter) Failure!*IList {
    if (p.commands == null) p.commands = try p.device.takeCommands();
    return p.commands.?.list;
}

/// Runs what's been recorded.
fn send(p: *Painter) Failure!void {
    const c = p.commands orelse return;
    p.commands = null;
    var done: u64 = 0;
    defer p.giveBack(done);
    {
        errdefer c.deinit();
        try check(c.list.Close());
    }
    // It may be running even if this fails, and then nothing's used again
    done = std.math.maxInt(u64);
    done = try p.device.submit(c);
}

fn discard(p: *Painter) void {
    if (p.commands) |c| c.deinit();
    p.commands = null;
    p.giveBack(0);
}

fn giveBack(p: *Painter, done: u64) void {
    for (p.filled.items) |b| {
        var it = b;
        it.done = done;
        p.device.giveBuffer(it);
    }
    p.filled.clearRetainingCapacity();
}

/// To be written now, and read by what's recorded.
fn fill(p: *Painter, size: u64) Failure!struct { resource: *D.ID3D12Resource, bytes: [*]u8 } {
    const d = p.device;
    try p.filled.ensureUnusedCapacity(d.a, 1);
    const b = try d.takeBuffer(.write, size);
    p.filled.appendAssumeCapacity(b);
    // Never read from
    var none: D.D3D12_RANGE = .{};
    var out: *anyopaque = undefined;
    try check(b.resource.Map(0, &none, &out));
    return .{ .resource = b.resource, .bytes = @ptrCast(out) };
}

// Textures

/// From full size on, each level half the last.
pub fn create(p: *Painter, levels: []const drawing.Pixels) Failure!drawing.Texture {
    const d = p.device;
    var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
    var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = levels[0].width, .Height = levels[0].height, .DepthOrArraySize = 1, .MipLevels = @intCast(levels.len), .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 } };
    const at = try p.place();
    const texture = try made(D.ID3D12Resource, D.ID3D12Device.CreateCommittedResource, .{ d.device, &heap, D.D3D12_HEAP_FLAGS{}, &desc, copied_to, null });
    errdefer p.forget(texture);
    for (levels, 0..) |l, i| try p.upload(texture, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);
    move(try p.list(), texture, D.D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, copied_to, read);
    d.device.CreateShaderResourceView(texture, null, .{ .ptr = p.heaps.items[at / heap_size].GetCPUDescriptorHandleForHeapStart().ptr + (at % heap_size) * p.increment });
    p.textures.items[at].texture = texture;
    return at + 1;
}

/// One that no frame still draws with.
fn place(p: *Painter) Failure!usize {
    for (p.textures.items, 0..) |t, i| if (t.texture == null and p.device.isDone(t.free)) return i;
    const d = p.device;
    const at = p.textures.items.len;
    try p.textures.ensureUnusedCapacity(d.a, 1);
    if (at / heap_size == p.heaps.items.len) {
        try p.heaps.ensureUnusedCapacity(d.a, 1);
        var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, .NumDescriptors = heap_size, .Flags = .{ .D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE = true } };
        p.heaps.appendAssumeCapacity(try made(D.ID3D12DescriptorHeap, D.ID3D12Device.CreateDescriptorHeap, .{ d.device, &desc }));
    }
    p.textures.appendAssumeCapacity(.{ .texture = null });
    return at;
}

/// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
pub fn update(p: *Painter, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    const it = p.textures.items[@intCast(texture - 1)].texture.?;
    const l = try p.list();
    move(l, it, 0, read, copied_to);
    defer move(l, it, 0, copied_to, read);
    try p.upload(it, 0, at, pixels, pitch);
}

fn upload(p: *Painter, texture: *D.ID3D12Resource, level: u32, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    const row = std.mem.alignForward(u32, at.width * 4, D.D3D12_TEXTURE_DATA_PITCH_ALIGNMENT);
    const buffer = try p.fill(@as(u64, row) * at.height);
    defer buffer.resource.Unmap(0, null);
    for (0..at.height) |y| @memcpy(buffer.bytes[y * row ..][0 .. at.width * 4], pixels[y * pitch ..][0 .. at.width * 4]);
    var to: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = texture, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = level } };
    var from: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer.resource, .Type = .D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .Anonymous = .{ .PlacedFootprint = .{ .Footprint = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .Width = at.width, .Height = at.height, .Depth = 1, .RowPitch = row } } } };
    (try p.list()).CopyTextureRegion(&to, at.x, at.y, 0, &from, null);
}

pub fn destroy(p: *Painter, texture: drawing.Texture) void {
    const at = &p.textures.items[@intCast(texture - 1)];
    p.forget(at.texture.?);
    at.* = .{ .texture = null, .free = p.device.sent };
}

/// Frees it once the GPU's done, with what's recorded sent first, as that can have it.
fn forget(p: *Painter, texture: *D.ID3D12Resource) void {
    p.send() catch {};
    p.device.retire(texture);
}

// Drawing

/// Over the frame about to be shown.
pub fn draw(p: *Painter, on: anytype, f: drawing.Frame) Failure!void {
    const d = p.device;
    const target = try d3d12.backOf(@ptrFromInt(on.swapChain));
    defer com.release(target);
    const format = target.GetDesc().Format;
    const pipeline = try p.pipelineFor(format);
    const l = try p.list();

    const n = f.count();
    const vertices_size = n.vertices * @sizeOf(drawing.Vertex);
    const indices_size = n.indices * @sizeOf(drawing.Index);
    const buffer = try p.fill(vertices_size + indices_size);
    f.gather(@ptrCast(@alignCast(buffer.bytes)), @ptrCast(@alignCast(buffer.bytes + vertices_size)));
    buffer.resource.Unmap(0, null);
    const start = buffer.resource.GetGPUVirtualAddress();

    var view = p.targets.GetCPUDescriptorHandleForHeapStart();
    d.device.CreateRenderTargetView(target, null, view);
    move(l, target, 0, .D3D12_RESOURCE_STATE_PRESENT, drawn_on);
    l.SetPipelineState(pipeline);
    l.OMSetRenderTargets(1, &view, sys.of(false), null);
    var port: D.D3D12_VIEWPORT = .{ .Width = @floatFromInt(f.width), .Height = @floatFromInt(f.height), .MaxDepth = 1 };
    l.RSSetViewports(1, &port);
    l.SetGraphicsRootSignature(p.signature);
    l.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    var vertices: D.D3D12_VERTEX_BUFFER_VIEW = .{ .BufferLocation = start, .SizeInBytes = @intCast(vertices_size), .StrideInBytes = @sizeOf(drawing.Vertex) };
    l.IASetVertexBuffers(0, 1, &vertices);
    var indices: D.D3D12_INDEX_BUFFER_VIEW = .{ .BufferLocation = start + vertices_size, .SizeInBytes = @intCast(indices_size), .Format = .DXGI_FORMAT_R32_UINT };
    l.IASetIndexBuffer(&indices);

    var constants = f.constants(dxgi.isSrgb(format));
    var draws = f.draws();
    var heap: ?*D.ID3D12DescriptorHeap = null;
    while (draws.next()) |one| {
        const at: usize = @intCast(one.texture - 1);
        var in = p.heaps.items[at / heap_size];
        if (heap != in) l.SetDescriptorHeaps(1, &in);
        heap = in;
        l.SetGraphicsRootDescriptorTable(1, .{ .ptr = in.GetGPUDescriptorHandleForHeapStart().ptr + (at % heap_size) * p.increment });
        var rect: sys.Win32.Foundation.RECT = .{ .left = one.cut[0], .top = one.cut[1], .right = one.cut[2], .bottom = one.cut[3] };
        l.RSSetScissorRects(1, &rect);
        constants.sharp = @intFromBool(one.sharp);
        l.SetGraphicsRoot32BitConstants(0, @sizeOf(Shaders.Frame) / 4, &constants, 0);
        l.DrawIndexedInstanced(one.count, 1, one.first, @intCast(one.vertex), 0);
    }
    move(l, target, 0, drawn_on, .D3D12_RESOURCE_STATE_PRESENT);
    try p.send();
}

fn pipelineFor(p: *Painter, format: FORMAT) Failure!*D.ID3D12PipelineState {
    if (p.pipeline) |x| if (p.format == format) return x;
    const vs = root.shaders.dxil.vsList;
    const ps = root.shaders.dxil.psList;
    var elements = inputs.d3d(D.D3D12_INPUT_ELEMENT_DESC, drawing.Vertex, &root.shaders.dxil.vsListInputs);
    const face: D.D3D12_DEPTH_STENCILOP_DESC = .{ .StencilFailOp = .D3D12_STENCIL_OP_KEEP, .StencilDepthFailOp = .D3D12_STENCIL_OP_KEEP, .StencilPassOp = .D3D12_STENCIL_OP_KEEP, .StencilFunc = .D3D12_COMPARISON_FUNC_ALWAYS };
    var desc: D.D3D12_GRAPHICS_PIPELINE_STATE_DESC = .{
        .pRootSignature = p.signature,
        .VS = .{ .pShaderBytecode = @constCast(vs.ptr), .BytecodeLength = vs.len },
        .PS = .{ .pShaderBytecode = @constCast(ps.ptr), .BytecodeLength = ps.len },
        .SampleMask = 0xFFFFFFFF,
        .RasterizerState = .{ .FillMode = .D3D12_FILL_MODE_SOLID, .CullMode = .D3D12_CULL_MODE_NONE, .DepthClipEnable = sys.of(true) },
        .DepthStencilState = .{ .DepthFunc = .D3D12_COMPARISON_FUNC_ALWAYS, .FrontFace = face, .BackFace = face },
        .InputLayout = .{ .pInputElementDescs = &elements[0], .NumElements = elements.len },
        .PrimitiveTopologyType = .D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE,
        .NumRenderTargets = 1,
        .SampleDesc = .{ .Count = 1 },
    };
    desc.RTVFormats[0] = format;
    desc.BlendState.RenderTarget[0] = .{
        .BlendEnable = sys.of(true),
        .SrcBlend = .D3D12_BLEND_SRC_ALPHA,
        .DestBlend = .D3D12_BLEND_INV_SRC_ALPHA,
        .BlendOp = .D3D12_BLEND_OP_ADD,
        .SrcBlendAlpha = .D3D12_BLEND_ONE,
        .DestBlendAlpha = .D3D12_BLEND_INV_SRC_ALPHA,
        .BlendOpAlpha = .D3D12_BLEND_OP_ADD,
        .LogicOp = .D3D12_LOGIC_OP_NOOP,
        .RenderTargetWriteMask = 0xF,
    };
    const x = try made(D.ID3D12PipelineState, D.ID3D12Device.CreateGraphicsPipelineState, .{ p.device.device, &desc });
    if (p.pipeline) |old| p.device.retire(old);
    p.pipeline = x;
    p.format = format;
    return x;
}
