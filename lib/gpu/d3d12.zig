//! Draws with D3D12, using our own command lists on the game's queue before its present. Uploads use a copy queue, as a direct one could be mistaken for the game's. Textures stay in the common state, which drawing promotes and copying decays back to.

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
const D = sys.Win32.Graphics.Direct3D12;
const Dxgi = sys.Win32.Graphics.Dxgi;
const Format = Dxgi.Common.DXGI_FORMAT;
const Threading = sys.Win32.System.Threading;
const Error = root.Error;
const check = dxgi.check;

/// What `function` makes as a `T`, which it takes the id of and a pointer for last.
fn made(comptime T: type, function: anytype, args: anytype) Error!*T {
    var out: *anyopaque = undefined;
    try check(@call(.auto, function, args ++ .{ @constCast(&T.IID), &out }));
    return @ptrCast(@alignCast(out));
}

/// A queue, a fence on it, and how far it's been told to count.
const Queue = struct {
    queue: *D.ID3D12CommandQueue,
    fence: *D.ID3D12Fence,
    value: u64 = 0,
    event: sys.Win32.Foundation.HANDLE,

    /// Takes over `queue`, and frees it in `deinit`.
    fn init(device: *D.ID3D12Device, queue: *D.ID3D12CommandQueue) Error!Queue {
        const fence = try made(D.ID3D12Fence, D.ID3D12Device.CreateFence, .{ device, 0, D.D3D12_FENCE_FLAGS{} });
        errdefer com.release(fence);
        const event = sys.opt(Threading.CreateEventW(null, sys.of(false), sys.of(false), null)) orelse return error.Failed;
        return .{ .queue = queue, .fence = fence, .event = event };
    }

    fn deinit(q: *Queue) void {
        _ = sys.Win32.Foundation.CloseHandle(q.event);
        com.release(q.fence);
        com.release(q.queue);
    }

    /// Frees its things once the fence reaches this.
    fn submit(q: *Queue, list: *D.ID3D12GraphicsCommandList) Error!u64 {
        var one: *D.ID3D12CommandList = @ptrCast(list);
        q.queue.ExecuteCommandLists(1, &one);
        try check(q.queue.Signal(q.fence, q.value + 1));
        q.value += 1;
        return q.value;
    }

    fn wait(q: *Queue, value: u64) void {
        if (q.fence.GetCompletedValue() >= value) return;
        if (com.ok(q.fence.SetEventOnCompletion(value, q.event))) _ = Threading.WaitForSingleObject(q.event, Threading.INFINITE);
    }

    fn settle(q: *Queue) void {
        q.wait(q.value);
    }
};

/// What a frame's drawn from, reused once the GPU's past it.
const Slot = struct {
    allocator: *D.ID3D12CommandAllocator,
    vertices: ?*D.ID3D12Resource = null,
    indices: ?*D.ID3D12Resource = null,
    vertices_room: usize = 0,
    indices_room: usize = 0,
    done: u64 = 0,

    fn deinit(s: *Slot) void {
        if (s.vertices) |b| com.release(b);
        if (s.indices) |b| com.release(b);
        com.release(s.allocator);
    }
};

/// Where draws find this many textures.
const heap_size = 256;

/// See `root.Guest`.
pub const Guest = struct {
    const frames_in_flight = 3;

    a: std.mem.Allocator,
    device: *D.ID3D12Device,
    chain: *Dxgi.IDXGISwapChain3,

    /// The game's.
    queue: Queue,

    copy: Queue,
    copy_allocator: *D.ID3D12CommandAllocator,
    copy_list: *D.ID3D12GraphicsCommandList,
    signature: *D.ID3D12RootSignature,
    slots: [frames_in_flight]Slot,
    next: usize = 0,
    list: *D.ID3D12GraphicsCommandList,
    targets: *D.ID3D12DescriptorHeap,

    /// For a target of `format`.
    pipeline: ?*D.ID3D12PipelineState = null,
    format: Format = .DXGI_FORMAT_UNKNOWN,

    /// Indexed like `heaps`, one less than the `root.Texture`. Null is free.
    textures: std.ArrayList(?*D.ID3D12Resource) = .empty,
    heaps: std.ArrayList(*D.ID3D12DescriptorHeap) = .empty,
    increment: u32,

    pub fn init(a: std.mem.Allocator, handles: anytype) Error!Guest {
        const device: *D.ID3D12Device = @ptrFromInt(handles.device);
        const theirs: *D.ID3D12CommandQueue = @ptrFromInt(handles.queue);
        var queue: Queue = try .init(device, theirs);
        _ = theirs.AddRef();
        errdefer queue.deinit();
        var copy_desc: D.D3D12_COMMAND_QUEUE_DESC = .{ .Type = .D3D12_COMMAND_LIST_TYPE_COPY };
        const ours = try made(D.ID3D12CommandQueue, D.ID3D12Device.CreateCommandQueue, .{ device, &copy_desc });
        var copy = Queue.init(device, ours) catch |err| {
            com.release(ours);
            return err;
        };
        errdefer copy.deinit();
        const copy_allocator = try made(D.ID3D12CommandAllocator, D.ID3D12Device.CreateCommandAllocator, .{ device, .D3D12_COMMAND_LIST_TYPE_COPY });
        errdefer com.release(copy_allocator);
        const copy_list = try made(D.ID3D12GraphicsCommandList, D.ID3D12Device.CreateCommandList, .{ device, 0, .D3D12_COMMAND_LIST_TYPE_COPY, copy_allocator, null });
        errdefer com.release(copy_list);
        _ = copy_list.Close();
        const signature = try signatureOn(device);
        errdefer com.release(signature);
        var slots: [frames_in_flight]Slot = undefined;
        var count: usize = 0;
        errdefer for (slots[0..count]) |*s| s.deinit();
        while (count < slots.len) : (count += 1) slots[count] = .{ .allocator = try made(D.ID3D12CommandAllocator, D.ID3D12Device.CreateCommandAllocator, .{ device, .D3D12_COMMAND_LIST_TYPE_DIRECT }) };
        const list = try made(D.ID3D12GraphicsCommandList, D.ID3D12Device.CreateCommandList, .{ device, 0, .D3D12_COMMAND_LIST_TYPE_DIRECT, slots[0].allocator, null });
        errdefer com.release(list);
        _ = list.Close();
        var heap: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = 1 };
        const targets = try made(D.ID3D12DescriptorHeap, D.ID3D12Device.CreateDescriptorHeap, .{ device, &heap });
        _ = device.AddRef();
        return .{
            .a = a,
            .device = device,
            .chain = @ptrFromInt(handles.swapChain),
            .queue = queue,
            .copy = copy,
            .copy_allocator = copy_allocator,
            .copy_list = copy_list,
            .signature = signature,
            .slots = slots,
            .list = list,
            .targets = targets,
            .increment = device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV),
        };
    }

    /// The shaders' constants, a texture, and how it's sampled.
    fn signatureOn(device: *D.ID3D12Device) Error!*D.ID3D12RootSignature {
        const serialize = os.module.lazy("d3d12.dll", "D3D12SerializeRootSignature", D.D3D12SerializeRootSignature_fn) orelse return error.Failed;
        var range: D.D3D12_DESCRIPTOR_RANGE = .{ .RangeType = .D3D12_DESCRIPTOR_RANGE_TYPE_SRV, .NumDescriptors = 1 };
        var parameters = [_]D.D3D12_ROOT_PARAMETER{
            .{ .ParameterType = .D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS, .Anonymous = .{ .Constants = .{ .Num32BitValues = @sizeOf(Shaders.Frame) / 4 } }, .ShaderVisibility = .D3D12_SHADER_VISIBILITY_ALL },
            .{ .ParameterType = .D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE, .Anonymous = .{ .DescriptorTable = .{ .NumDescriptorRanges = 1, .pDescriptorRanges = &range } }, .ShaderVisibility = .D3D12_SHADER_VISIBILITY_PIXEL },
        };
        var sampler: D.D3D12_STATIC_SAMPLER_DESC = .{ .Filter = .D3D12_FILTER_MIN_MAG_MIP_LINEAR, .AddressU = .D3D12_TEXTURE_ADDRESS_MODE_CLAMP, .AddressV = .D3D12_TEXTURE_ADDRESS_MODE_CLAMP, .AddressW = .D3D12_TEXTURE_ADDRESS_MODE_CLAMP, .ComparisonFunc = .D3D12_COMPARISON_FUNC_ALWAYS, .MaxLOD = std.math.floatMax(f32), .ShaderVisibility = .D3D12_SHADER_VISIBILITY_PIXEL };
        var desc: D.D3D12_ROOT_SIGNATURE_DESC = .{ .NumParameters = parameters.len, .pParameters = &parameters[0], .NumStaticSamplers = 1, .pStaticSamplers = &sampler, .Flags = .{ .D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT = true } };
        var blob: *sys.Win32.Graphics.Direct3D.ID3DBlob = undefined;
        try check(serialize(&desc, .D3D_ROOT_SIGNATURE_VERSION_1, &blob, null));
        defer com.release(blob);
        return made(D.ID3D12RootSignature, D.ID3D12Device.CreateRootSignature, .{ device, 0, blob.GetBufferPointer().?, blob.GetBufferSize() });
    }

    pub fn deinit(g: *Guest) void {
        g.queue.settle();
        g.copy.settle();
        if (g.pipeline) |p| com.release(p);
        for (&g.slots) |*s| s.deinit();
        for (g.heaps.items) |h| com.release(h);
        g.heaps.deinit(g.a);
        g.textures.deinit(g.a);
        inline for (.{ "targets", "list", "signature", "copy_list", "copy_allocator" }) |name| com.release(@field(g, name));
        g.copy.deinit();
        g.queue.deinit();
        com.release(g.device);
    }

    /// Nothing of its buffers is held past a frame, once the GPU's done with it.
    pub fn letGo(g: *Guest) void {
        g.queue.settle();
    }

    fn resource(g: *Guest, heap: D.D3D12_HEAP_TYPE, desc: D.D3D12_RESOURCE_DESC, state: D.D3D12_RESOURCE_STATES) Error!*D.ID3D12Resource {
        var in: D.D3D12_HEAP_PROPERTIES = .{ .Type = heap };
        var what = desc;
        var out: *anyopaque = undefined;
        try check(g.device.CreateCommittedResource(&in, .{}, &what, state, null, @constCast(&D.ID3D12Resource.IID), &out));
        return @ptrCast(@alignCast(out));
    }

    /// For writing to from here.
    fn uploadBuffer(g: *Guest, size: usize) Error!*D.ID3D12Resource {
        return g.resource(.D3D12_HEAP_TYPE_UPLOAD, .{ .Dimension = .D3D12_RESOURCE_DIMENSION_BUFFER, .Width = size, .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc = .{ .Count = 1 }, .Layout = .D3D12_TEXTURE_LAYOUT_ROW_MAJOR }, .D3D12_RESOURCE_STATE_GENERIC_READ);
    }

    fn map(comptime T: type, buffer: *D.ID3D12Resource) Error![*]T {
        // Never read from
        var none: D.D3D12_RANGE = .{};
        var out: *anyopaque = undefined;
        try check(buffer.Map(0, &none, &out));
        return @ptrCast(@alignCast(out));
    }

    // Textures

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        const tex = try g.resource(.D3D12_HEAP_TYPE_DEFAULT, .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = levels[0].width, .Height = levels[0].height, .DepthOrArraySize = 1, .MipLevels = @intCast(levels.len), .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 } }, .D3D12_RESOURCE_STATE_COMMON);
        errdefer com.release(tex);
        for (levels, 0..) |l, i| try g.upload(tex, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);

        const at = for (g.textures.items, 0..) |t, i| {
            if (t == null) break i;
        } else g.textures.items.len;
        if (at / heap_size == g.heaps.items.len) {
            try g.heaps.ensureUnusedCapacity(g.a, 1);
            var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, .NumDescriptors = heap_size, .Flags = .{ .D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE = true } };
            g.heaps.appendAssumeCapacity(try made(D.ID3D12DescriptorHeap, D.ID3D12Device.CreateDescriptorHeap, .{ g.device, &desc }));
        }
        if (at == g.textures.items.len) try g.textures.append(g.a, tex) else g.textures.items[at] = tex;
        const start = g.heaps.items[at / heap_size].GetCPUDescriptorHandleForHeapStart();
        g.device.CreateShaderResourceView(tex, null, .{ .ptr = start.ptr + (at % heap_size) * g.increment });
        return at + 1;
    }

    pub fn update(g: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        // Frames in flight may be sampling it
        g.queue.settle();
        return g.upload(g.textures.items[@intCast(texture - 1)].?, 0, at, pixels, pitch);
    }

    /// Waits for it.
    fn upload(g: *Guest, tex: *D.ID3D12Resource, level: u32, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        const row = std.mem.alignForward(u32, at.width * 4, D.D3D12_TEXTURE_DATA_PITCH_ALIGNMENT);
        const buffer = try g.uploadBuffer(@as(usize, row) * at.height);
        defer com.release(buffer);
        {
            const out = try map(u8, buffer);
            defer buffer.Unmap(0, null);
            for (0..at.height) |y| @memcpy(out[y * row ..][0 .. at.width * 4], pixels[y * pitch ..][0 .. at.width * 4]);
        }
        try check(g.copy_allocator.Reset());
        try check(g.copy_list.Reset(g.copy_allocator, null));
        var to: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = tex, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = level } };
        var from: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer, .Type = .D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .Anonymous = .{ .PlacedFootprint = .{ .Footprint = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .Width = at.width, .Height = at.height, .Depth = 1, .RowPitch = row } } } };
        g.copy_list.CopyTextureRegion(&to, at.x, at.y, 0, &from, null);
        try check(g.copy_list.Close());
        g.copy.wait(try g.copy.submit(g.copy_list));
    }

    pub fn destroy(g: *Guest, texture: root.Texture) void {
        g.queue.settle();
        const held = &g.textures.items[@intCast(texture - 1)];
        com.release(held.*.?);
        held.* = null;
    }

    // Drawing

    pub fn draw(g: *Guest, _: anytype, f: root.Frame) Error!void {
        var out: *anyopaque = undefined;
        try check(g.chain.GetBuffer(g.chain.GetCurrentBackBufferIndex(), @constCast(&D.ID3D12Resource.IID), &out));
        const target: *D.ID3D12Resource = @ptrCast(@alignCast(out));
        defer com.release(target);
        const format = target.GetDesc().Format;
        const pipeline = try g.pipelineFor(format);

        const slot = &g.slots[g.next];
        g.next = (g.next + 1) % g.slots.len;
        g.queue.wait(slot.done);
        const n = f.count();
        try g.grow(&slot.vertices, &slot.vertices_room, n.vertices, @sizeOf(root.Vertex));
        try g.grow(&slot.indices, &slot.indices_room, n.indices, @sizeOf(root.Index));
        {
            const v = try map(root.Vertex, slot.vertices.?);
            defer slot.vertices.?.Unmap(0, null);
            const i = try map(root.Index, slot.indices.?);
            defer slot.indices.?.Unmap(0, null);
            f.gather(v, i);
        }

        try check(slot.allocator.Reset());
        const l = g.list;
        try check(l.Reset(slot.allocator, pipeline));
        var view = g.targets.GetCPUDescriptorHandleForHeapStart();
        g.device.CreateRenderTargetView(target, null, view);
        transition(l, target, .D3D12_RESOURCE_STATE_PRESENT, .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true });
        l.OMSetRenderTargets(1, &view, sys.of(false), null);
        var port: D.D3D12_VIEWPORT = .{ .Width = @floatFromInt(f.width), .Height = @floatFromInt(f.height), .MaxDepth = 1 };
        l.RSSetViewports(1, &port);
        l.SetGraphicsRootSignature(g.signature);
        var constants = f.constants(dxgi.encodes(format));
        l.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        var vertices: D.D3D12_VERTEX_BUFFER_VIEW = .{ .BufferLocation = slot.vertices.?.GetGPUVirtualAddress(), .SizeInBytes = @intCast(n.vertices * @sizeOf(root.Vertex)), .StrideInBytes = @sizeOf(root.Vertex) };
        l.IASetVertexBuffers(0, 1, &vertices);
        var indices: D.D3D12_INDEX_BUFFER_VIEW = .{ .BufferLocation = slot.indices.?.GetGPUVirtualAddress(), .SizeInBytes = @intCast(n.indices * @sizeOf(root.Index)), .Format = .DXGI_FORMAT_R32_UINT };
        l.IASetIndexBuffer(&indices);

        var draws = f.draws();
        var heap: ?*D.ID3D12DescriptorHeap = null;
        while (draws.next()) |one| {
            const at: usize = @intCast(one.texture - 1);
            var in = g.heaps.items[at / heap_size];
            if (heap != in) l.SetDescriptorHeaps(1, &in);
            heap = in;
            l.SetGraphicsRootDescriptorTable(1, .{ .ptr = in.GetGPUDescriptorHandleForHeapStart().ptr + (at % heap_size) * g.increment });
            var rect: sys.Win32.Foundation.RECT = .{ .left = one.cut[0], .top = one.cut[1], .right = one.cut[2], .bottom = one.cut[3] };
            l.RSSetScissorRects(1, &rect);
            constants.sharp = @intFromBool(one.sharp);
            l.SetGraphicsRoot32BitConstants(0, @sizeOf(Shaders.Frame) / 4, &constants, 0);
            l.DrawIndexedInstanced(one.count, 1, one.first, @intCast(one.vertex), 0);
        }
        transition(l, target, .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true }, .D3D12_RESOURCE_STATE_PRESENT);
        try check(l.Close());
        slot.done = try g.queue.submit(l);
    }

    fn transition(l: *D.ID3D12GraphicsCommandList, what: *D.ID3D12Resource, from: D.D3D12_RESOURCE_STATES, to: D.D3D12_RESOURCE_STATES) void {
        var barrier: D.D3D12_RESOURCE_BARRIER = .{ .Type = .D3D12_RESOURCE_BARRIER_TYPE_TRANSITION, .Anonymous = .{ .Transition = .{ .pResource = what, .Subresource = D.D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, .StateBefore = from, .StateAfter = to } } };
        l.ResourceBarrier(1, &barrier);
    }

    fn grow(g: *Guest, held: *?*D.ID3D12Resource, room: *usize, want: usize, size: usize) Error!void {
        if (want <= room.*) return;
        const bigger = root.roomFor(want);
        const buffer = try g.uploadBuffer(bigger * size);
        if (held.*) |old| com.release(old);
        held.* = buffer;
        room.* = bigger;
    }

    fn pipelineFor(g: *Guest, format: Format) Error!*D.ID3D12PipelineState {
        if (g.pipeline) |p| if (g.format == format) return p;
        const vs = compiled.dxil.vsList;
        const ps = compiled.dxil.psList;
        var elements = [_]D.D3D12_INPUT_ELEMENT_DESC{
            .{ .SemanticName = "POSITION", .Format = .DXGI_FORMAT_R32G32_FLOAT, .AlignedByteOffset = @offsetOf(root.Vertex, "x") },
            .{ .SemanticName = "TEXCOORD", .Format = .DXGI_FORMAT_R32G32_FLOAT, .AlignedByteOffset = @offsetOf(root.Vertex, "u") },
            .{ .SemanticName = "COLOR", .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .AlignedByteOffset = @offsetOf(root.Vertex, "color") },
        };
        const face: D.D3D12_DEPTH_STENCILOP_DESC = .{ .StencilFailOp = .D3D12_STENCIL_OP_KEEP, .StencilDepthFailOp = .D3D12_STENCIL_OP_KEEP, .StencilPassOp = .D3D12_STENCIL_OP_KEEP, .StencilFunc = .D3D12_COMPARISON_FUNC_ALWAYS };
        var desc: D.D3D12_GRAPHICS_PIPELINE_STATE_DESC = .{
            .pRootSignature = g.signature,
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
        const p = try made(D.ID3D12PipelineState, D.ID3D12Device.CreateGraphicsPipelineState, .{ g.device, &desc });
        g.queue.settle();
        if (g.pipeline) |old| com.release(old);
        g.pipeline = p;
        g.format = format;
        return p;
    }
};

/// See `root.capture`. Uses our own command list on its queue, before its present.
pub fn capture(a: std.mem.Allocator, handles: anytype) root.CaptureError!root.Captured {
    const device: *D.ID3D12Device = @ptrFromInt(handles.device);
    const theirs: *D.ID3D12CommandQueue = @ptrFromInt(handles.queue);
    const chain: *Dxgi.IDXGISwapChain3 = @ptrFromInt(handles.swapChain);
    const back = try made(D.ID3D12Resource, Dxgi.IDXGISwapChain3.GetBuffer, .{ chain, chain.GetCurrentBackBufferIndex() });
    defer com.release(back);
    const what = back.GetDesc();
    const width: u32 = @intCast(what.Width);
    const format = root.fromDxgi(what.Format) orelse return error.Unsupported;
    const pitch = std.mem.alignForward(u32, width * (root.Captured.bytesOf(format) orelse return error.Unsupported), D.D3D12_TEXTURE_DATA_PITCH_ALIGNMENT);
    var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_READBACK };
    var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_BUFFER, .Width = @as(u64, pitch) * what.Height, .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc = .{ .Count = 1 }, .Layout = .D3D12_TEXTURE_LAYOUT_ROW_MAJOR };
    var out: *anyopaque = undefined;
    try check(device.CreateCommittedResource(&heap, .{}, &desc, .{ .D3D12_RESOURCE_STATE_COPY_DEST = true }, null, @constCast(&D.ID3D12Resource.IID), &out));
    const buffer: *D.ID3D12Resource = @ptrCast(@alignCast(out));
    defer com.release(buffer);

    const allocator = try made(D.ID3D12CommandAllocator, D.ID3D12Device.CreateCommandAllocator, .{ device, .D3D12_COMMAND_LIST_TYPE_DIRECT });
    defer com.release(allocator);
    const list = try made(D.ID3D12GraphicsCommandList, D.ID3D12Device.CreateCommandList, .{ device, 0, .D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null });
    defer com.release(list);
    Guest.transition(list, back, .D3D12_RESOURCE_STATE_PRESENT, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true });
    var from: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = back, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = 0 } };
    var to: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer, .Type = .D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .Anonymous = .{ .PlacedFootprint = .{ .Footprint = .{ .Format = what.Format, .Width = width, .Height = what.Height, .Depth = 1, .RowPitch = pitch } } } };
    list.CopyTextureRegion(&to, 0, 0, 0, &from, null);
    Guest.transition(list, back, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true }, .D3D12_RESOURCE_STATE_PRESENT);
    try check(list.Close());
    var queue: Queue = try .init(device, theirs);
    _ = theirs.AddRef();
    defer queue.deinit();
    queue.wait(try queue.submit(list));

    try check(buffer.Map(0, null, &out));
    defer buffer.Unmap(0, null);
    return .copy(a, @ptrCast(out), pitch, width, what.Height, format, false);
}

/// See `root.read`. Every level of its first slice, by our list on the game's queue, in the state `texture` has between frames.
pub fn readTexture(a: std.mem.Allocator, handles: anytype, texture: root.Texture2D, why: *root.Unsupported) root.CaptureError!root.Read {
    const device: *D.ID3D12Device = @ptrFromInt(handles.device);
    const theirs: *D.ID3D12CommandQueue = @ptrFromInt(handles.queue);
    if (texture.handle == 0) return error.Failed;
    const source = com.query(D.ID3D12Resource, @ptrFromInt(std.math.cast(usize, texture.handle) orelse return root.unsupported(why, .not_2d))) orelse return root.unsupported(why, .not_2d);
    defer com.release(source);
    var what = source.GetDesc();
    if (what.Dimension != .D3D12_RESOURCE_DIMENSION_TEXTURE2D) return root.unsupported(why, .not_2d);
    if (what.SampleDesc.Count > 1) return root.unsupported(why, .{ .multisampled = what.SampleDesc.Count });
    const first = texture.first(@intCast(what.Width), what.Height, what.MipLevels);
    const count = what.MipLevels - first;
    var levels: root.Levels = try .init(a, why, root.fromDxgi(what.Format) orelse return root.unsupported(why, .{ .dxgi = what.Format }), @intCast(what.Width), what.Height, what.MipLevels, first);
    errdefer levels.deinit(a);
    const footprints = try a.alloc(D.D3D12_PLACED_SUBRESOURCE_FOOTPRINT, count);
    defer a.free(footprints);
    var total: u64 = 0;
    device.GetCopyableFootprints(&what, first, count, 0, &footprints[0], null, null, &total);

    var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_READBACK };
    var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_BUFFER, .Width = total, .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc = .{ .Count = 1 }, .Layout = .D3D12_TEXTURE_LAYOUT_ROW_MAJOR };
    var out: *anyopaque = undefined;
    try check(device.CreateCommittedResource(&heap, .{}, &desc, .{ .D3D12_RESOURCE_STATE_COPY_DEST = true }, null, @constCast(&D.ID3D12Resource.IID), &out));
    const buffer: *D.ID3D12Resource = @ptrCast(@alignCast(out));
    defer com.release(buffer);

    const allocator = try made(D.ID3D12CommandAllocator, D.ID3D12Device.CreateCommandAllocator, .{ device, .D3D12_COMMAND_LIST_TYPE_DIRECT });
    defer com.release(allocator);
    const list = try made(D.ID3D12GraphicsCommandList, D.ID3D12Device.CreateCommandList, .{ device, 0, .D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null });
    defer com.release(list);
    // Shader resource, as Unity leaves textures, unless it's said
    const between: D.D3D12_RESOURCE_STATES = @bitCast(if (texture.state == 0) @as(u32, 0xC0) else texture.state);
    Guest.transition(list, source, between, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true });
    for (footprints, first..) |f, l| {
        var from: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = source, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = @intCast(l) } };
        var to: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer, .Type = .D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .Anonymous = .{ .PlacedFootprint = f } };
        list.CopyTextureRegion(&to, 0, 0, 0, &from, null);
    }
    Guest.transition(list, source, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true }, between);
    try check(list.Close());
    var queue: Queue = try .init(device, theirs);
    com.addRef(theirs);
    defer queue.deinit();
    queue.wait(try queue.submit(list));

    try check(buffer.Map(0, null, &out));
    defer buffer.Unmap(0, null);
    const bytes: [*]const u8 = @ptrCast(out);
    for (footprints, first..) |f, l| levels.add(bytes + @as(usize, @intCast(f.Offset)), f.Footprint.RowPitch, @intCast(l));
    return levels.read;
}

/// The game's frames in textures our device can open, copied by our own list on the game's queue.
pub const Shared = struct {
    device: *D.ID3D12Device,
    desc: D.D3D12_RESOURCE_DESC,

    /// The game's queue, with our own fence.
    queue: Queue,

    list: *D.ID3D12GraphicsCommandList,
    awaited: Awaited(Texture),
    timer: ?Timer,

    /// The last finished one, until its time is read.
    timed: ?u8 = null,

    const Texture = struct {
        resource: *D.ID3D12Resource,
        handle: sys.Win32.Foundation.HANDLE,

        /// What its copy's recorded in, once the last is done.
        allocator: *D.ID3D12CommandAllocator,

        /// The queue's fence, and its value once the GPU has finished the last copy.
        fence: *D.ID3D12Fence,
        done: u64 = 0,

        pub fn deinit(t: Texture) void {
            com.release(t.allocator);
            _ = sys.Win32.Foundation.CloseHandle(t.handle);
            com.release(t.resource);
        }

        pub fn arrived(t: *const Texture) Error!bool {
            return t.fence.GetCompletedValue() >= t.done;
        }
    };

    /// The frame about to be shown.
    pub const Back = struct {
        device: *D.ID3D12Device,
        queue: *D.ID3D12CommandQueue,
        resource: *D.ID3D12Resource,
        desc: D.D3D12_RESOURCE_DESC,

        pub fn of(handles: anytype) Error!Back {
            const chain: *Dxgi.IDXGISwapChain3 = @ptrFromInt(handles.swapChain);
            const resource = try made(D.ID3D12Resource, Dxgi.IDXGISwapChain3.GetBuffer, .{ chain, chain.GetCurrentBackBufferIndex() });
            return .{ .device = @ptrFromInt(handles.device), .queue = @ptrFromInt(handles.queue), .resource = resource, .desc = resource.GetDesc() };
        }

        pub fn release(b: *const Back) void {
            com.release(b.resource);
        }
    };

    pub fn init(back: *const Back) Error!Shared {
        const device = back.device;
        var queue: Queue = try .init(device, back.queue);
        com.addRef(back.queue);
        errdefer queue.deinit();
        var awaited: Awaited(Texture) = try .init(Make{ .device = device, .desc = &back.desc, .fence = queue.fence });
        errdefer awaited.deinit();
        awaited.given.nt = true;
        const list = try made(D.ID3D12GraphicsCommandList, D.ID3D12Device.CreateCommandList, .{ device, 0, .D3D12_COMMAND_LIST_TYPE_DIRECT, awaited.textures[0].allocator, null });
        errdefer com.release(list);
        // Command lists start open
        try check(list.Close());
        com.addRef(device);
        return .{ .device = device, .desc = back.desc, .queue = queue, .list = list, .awaited = awaited, .timer = Timer.init(device, back.queue) catch null };
    }

    const Make = struct {
        device: *D.ID3D12Device,
        desc: *const D.D3D12_RESOURCE_DESC,
        fence: *D.ID3D12Fence,

        pub fn texture(m: Make, handle: *usize) Error!Texture {
            var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
            var desc: D.D3D12_RESOURCE_DESC = .{
                .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D,
                .Width = m.desc.Width,
                .Height = m.desc.Height,
                .DepthOrArraySize = 1,
                .MipLevels = 1,
                .Format = dxgi.plain(m.desc.Format),
                .SampleDesc = .{ .Count = 1 },
                // Another device reads it, which doesn't share states
                .Flags = .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true, .D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_ACCESS = true },
            };
            var out: *anyopaque = undefined;
            try check(m.device.CreateCommittedResource(&heap, .{ .D3D12_HEAP_FLAG_SHARED = true }, &desc, .D3D12_RESOURCE_STATE_COMMON, null, @constCast(&D.ID3D12Resource.IID), &out));
            const resource: *D.ID3D12Resource = @ptrCast(@alignCast(out));
            errdefer com.release(resource);
            var shared: sys.Win32.Foundation.HANDLE = undefined;
            const generic_all = 0x10000000;
            try check(m.device.CreateSharedHandle(@ptrCast(resource), null, generic_all, null, &shared));
            errdefer _ = sys.Win32.Foundation.CloseHandle(shared);
            handle.* = @bitCast(@backingInt(shared));
            return .{ .resource = resource, .handle = shared, .allocator = try made(D.ID3D12CommandAllocator, D.ID3D12Device.CreateCommandAllocator, .{ m.device, .D3D12_COMMAND_LIST_TYPE_DIRECT }), .fence = m.fence };
        }
    };

    pub fn deinit(s: *Shared) void {
        // The GPU holds none of it
        s.queue.settle();
        if (s.timer) |*t| t.deinit();
        com.release(s.list);
        s.awaited.deinit();
        s.queue.deinit();
        com.release(s.device);
        s.* = undefined;
    }

    /// It's for frames like `back`.
    pub fn fits(s: *const Shared, back: *const Back) bool {
        return s.device == back.device and s.queue.queue == back.queue and s.desc.Width == back.desc.Width and s.desc.Height == back.desc.Height and s.desc.Format == back.desc.Format;
    }

    /// False if there's no free texture to copy to.
    pub fn copy(s: *Shared, back: *const Back, sent: Live.Sent, reading: [Live.most]bool) Error!bool {
        const t = s.awaited.take(reading) orelse return false;
        const l = s.list;
        try check(t.allocator.Reset());
        try check(l.Reset(t.allocator, null));
        if (s.timer) |*x| x.begin(l, s.awaited.last);
        Guest.transition(l, back.resource, .D3D12_RESOURCE_STATE_PRESENT, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true });
        l.CopyResource(t.resource, back.resource);
        Guest.transition(l, back.resource, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true }, .D3D12_RESOURCE_STATE_PRESENT);
        if (s.timer) |*x| x.end(l, s.awaited.last);
        try check(l.Close());
        t.done = try s.queue.submit(l);
        s.awaited.sent(sent);
        return true;
    }

    pub fn arrived(s: *Shared) Error!?Live.Arrived {
        const a = try s.awaited.arrived() orelse return null;
        s.timed = a.place;
        return a;
    }

    pub fn given(s: *const Shared) Live.Given {
        return s.awaited.given;
    }

    /// What one took of the GPU, in nanoseconds, once each time it's known.
    pub fn took(s: *Shared) ?u64 {
        defer s.timed = null;
        return if (s.timer) |*t| t.read(s.timed orelse return null) else null;
    }
};

/// How long each place's copy takes the GPU.
const Timer = struct {
    heap: *D.ID3D12QueryHeap,
    buffer: *D.ID3D12Resource,

    /// From and to, by place, once it's arrived.
    times: *const [Live.most][2]u64,

    frequency: u64,

    fn init(device: *D.ID3D12Device, queue: *D.ID3D12CommandQueue) Error!Timer {
        var t: Timer = undefined;
        try check(queue.GetTimestampFrequency(&t.frequency));
        if (t.frequency == 0) return error.Failed;
        var what: D.D3D12_QUERY_HEAP_DESC = .{ .Type = .D3D12_QUERY_HEAP_TYPE_TIMESTAMP, .Count = Live.most * 2 };
        t.heap = try made(D.ID3D12QueryHeap, D.ID3D12Device.CreateQueryHeap, .{ device, &what });
        errdefer com.release(t.heap);
        var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_READBACK };
        var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_BUFFER, .Width = @sizeOf([Live.most][2]u64), .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc = .{ .Count = 1 }, .Layout = .D3D12_TEXTURE_LAYOUT_ROW_MAJOR };
        var out: *anyopaque = undefined;
        try check(device.CreateCommittedResource(&heap, .{}, &desc, .{ .D3D12_RESOURCE_STATE_COPY_DEST = true }, null, @constCast(&D.ID3D12Resource.IID), &out));
        t.buffer = @ptrCast(@alignCast(out));
        errdefer com.release(t.buffer);
        try check(t.buffer.Map(0, null, &out));
        t.times = @ptrCast(@alignCast(out));
        return t;
    }

    fn deinit(t: *Timer) void {
        t.buffer.Unmap(0, null);
        com.release(t.buffer);
        com.release(t.heap);
    }

    fn begin(t: *Timer, l: *D.ID3D12GraphicsCommandList, place: u8) void {
        l.EndQuery(t.heap, .D3D12_QUERY_TYPE_TIMESTAMP, @as(u32, place) * 2);
    }

    fn end(t: *Timer, l: *D.ID3D12GraphicsCommandList, place: u8) void {
        const first = @as(u32, place) * 2;
        l.EndQuery(t.heap, .D3D12_QUERY_TYPE_TIMESTAMP, first + 1);
        l.ResolveQueryData(t.heap, .D3D12_QUERY_TYPE_TIMESTAMP, first, 2, t.buffer, @as(u64, first) * @sizeOf(u64));
    }

    fn read(t: *const Timer, place: u8) ?u64 {
        const from, const to = t.times[place];
        return @intCast(@as(u128, to -| from) * std.time.ns_per_s / t.frequency);
    }
};
