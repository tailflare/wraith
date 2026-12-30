//! A D3D12 device, queue and swap chain for tests. Submits an empty list before each present, like a game's frame.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const rows = @import("rows.zig");

const sys = os.sys;
const com = os.com;
const Dxgi = sys.Win32.Graphics.Dxgi;
const D = sys.Win32.Graphics.Direct3D12;
const Threading = sys.Win32.System.Threading;

pub const SwapChain = struct {
    pub const buffer_count = 3;

    window: window.Handle,
    device: *D.ID3D12Device,
    queue: *D.ID3D12CommandQueue,
    swap_chain: *Dxgi.IDXGISwapChain3,
    allocator: *D.ID3D12CommandAllocator,
    list: *D.ID3D12GraphicsCommandList,

    /// On the GPU, or WARP without one.
    pub fn create() !SwapChain {
        const makeFactory = os.module.lazy("dxgi.dll", "CreateDXGIFactory1", Dxgi.CreateDXGIFactory1_fn) orelse return error.NoDxgi;
        const makeDevice = os.module.lazy("d3d12.dll", "D3D12CreateDevice", D.D3D12CreateDevice_fn) orelse return error.NoD3D12;
        const w = try window.createHidden();
        errdefer window.destroy(w);
        const factory = try made(Dxgi.IDXGIFactory4, makeFactory, .{});
        defer _ = factory.Release();
        const device = made(D.ID3D12Device, makeDevice, .{ null, .D3D_FEATURE_LEVEL_11_0 }) catch blk: {
            const warp = try made(Dxgi.IDXGIAdapter, Dxgi.IDXGIFactory4.EnumWarpAdapter, .{factory});
            defer _ = warp.Release();
            break :blk try made(D.ID3D12Device, makeDevice, .{ com.unknown(warp), .D3D_FEATURE_LEVEL_11_0 });
        };
        errdefer _ = device.Release();

        var queue_desc: D.D3D12_COMMAND_QUEUE_DESC = .{};
        const queue = try made(D.ID3D12CommandQueue, D.ID3D12Device.CreateCommandQueue, .{ device, &queue_desc });
        errdefer _ = queue.Release();
        var desc: Dxgi.DXGI_SWAP_CHAIN_DESC1 = .{
            .Width = 64,
            .Height = 64,
            .Format = .DXGI_FORMAT_R8G8B8A8_UNORM,
            .SampleDesc = .{ .Count = 1 },
            .BufferUsage = .{ .DXGI_USAGE_RENDER_TARGET_OUTPUT = true },
            .BufferCount = buffer_count,
            .SwapEffect = .DXGI_SWAP_EFFECT_FLIP_DISCARD,
        };
        var first: *Dxgi.IDXGISwapChain1 = undefined;
        try check(factory.CreateSwapChainForHwnd(com.unknown(queue), w, &desc, null, null, &first));
        defer _ = first.Release();
        const swap_chain = com.query(Dxgi.IDXGISwapChain3, first) orelse return error.NoSwapChain3;
        errdefer _ = swap_chain.Release();

        const allocator = try made(D.ID3D12CommandAllocator, D.ID3D12Device.CreateCommandAllocator, .{ device, .D3D12_COMMAND_LIST_TYPE_DIRECT });
        errdefer _ = allocator.Release();
        const list = try made(D.ID3D12GraphicsCommandList, D.ID3D12Device.CreateCommandList, .{ device, 0, .D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null });
        _ = list.Close();
        return .{ .window = w, .device = device, .queue = queue, .swap_chain = swap_chain, .allocator = allocator, .list = list };
    }

    pub fn destroy(s: SwapChain) void {
        s.waitIdle();
        _ = s.list.Release();
        _ = s.allocator.Release();
        _ = s.swap_chain.Release();
        _ = s.queue.Release();
        _ = s.device.Release();
        window.destroy(s.window);
    }

    /// For `gpu.read` and `render.Painter`.
    pub fn handles(s: SwapChain) struct { device: usize, queue: usize, swapChain: usize } {
        return .{ .device = @intFromPtr(s.device), .queue = @intFromPtr(s.queue), .swapChain = @intFromPtr(s.swap_chain) };
    }

    fn back(s: SwapChain) !*D.ID3D12Resource {
        return made(D.ID3D12Resource, Dxgi.IDXGISwapChain3.GetBuffer, .{ s.swap_chain, s.swap_chain.GetCurrentBackBufferIndex() });
    }

    /// Every pixel of its next frame `color`. Waits for it.
    pub fn paint(s: SwapChain, color: [4]f32) !void {
        const target = try s.back();
        defer com.release(target);
        var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = 1 };
        const heap = try made(D.ID3D12DescriptorHeap, D.ID3D12Device.CreateDescriptorHeap, .{ s.device, &desc });
        defer com.release(heap);
        const view = heap.GetCPUDescriptorHandleForHeapStart();
        s.device.CreateRenderTargetView(target, null, view);
        const one: OneOff = try .begin(s);
        defer one.deinit();
        one.move(target, .D3D12_RESOURCE_STATE_PRESENT, .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true });
        var rgba = color;
        one.list.ClearRenderTargetView(view, &rgba[0], 0, null);
        one.move(target, .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true }, .D3D12_RESOURCE_STATE_PRESENT);
        one.run();
    }

    /// Three vertices with `state`, onto its next frame. Waits for it.
    pub fn draw(s: SwapChain, state: *D.ID3D12PipelineState, root: *D.ID3D12RootSignature) !void {
        return s.drawWith(state, root, null);
    }

    /// As `draw`, with the start of `views` as its first table.
    pub fn drawWith(s: SwapChain, state: *D.ID3D12PipelineState, root: *D.ID3D12RootSignature, views: ?*D.ID3D12DescriptorHeap) !void {
        return s.drawAcross(state, root, views, &.{1});
    }

    /// As `drawWith`, once for each of `parts`, over that much of its width from the left.
    pub fn drawAcross(s: SwapChain, state: *D.ID3D12PipelineState, root: *D.ID3D12RootSignature, views: ?*D.ID3D12DescriptorHeap, parts: []const f32) !void {
        const target = try s.back();
        defer com.release(target);
        var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = 1 };
        const heap = try made(D.ID3D12DescriptorHeap, D.ID3D12Device.CreateDescriptorHeap, .{ s.device, &desc });
        defer com.release(heap);
        var view = heap.GetCPUDescriptorHandleForHeapStart();
        s.device.CreateRenderTargetView(target, null, view);
        const what = target.GetDesc();
        const one: OneOff = try .begin(s);
        defer one.deinit();
        one.move(target, .D3D12_RESOURCE_STATE_PRESENT, .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true });
        var port: D.D3D12_VIEWPORT = .{ .Width = @floatFromInt(what.Width), .Height = @floatFromInt(what.Height), .MaxDepth = 1 };
        one.list.OMSetRenderTargets(1, &view, sys.of(false), null);
        one.list.RSSetViewports(1, &port);
        one.list.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        one.list.SetGraphicsRootSignature(root);
        if (views) |x| {
            var first = x;
            one.list.SetDescriptorHeaps(1, &first);
            one.list.SetGraphicsRootDescriptorTable(0, x.GetGPUDescriptorHandleForHeapStart());
        }
        one.list.SetPipelineState(state);
        for (parts) |part| {
            var rect: sys.Win32.Foundation.RECT = .{ .right = @trunc(port.Width * part), .bottom = @intCast(what.Height) };
            one.list.RSSetScissorRects(1, &rect);
            one.list.DrawInstanced(3, 1, 0, 0);
        }
        one.move(target, .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true }, .D3D12_RESOURCE_STATE_PRESENT);
        one.run();
    }

    /// The next frame so far, RGBA from the top left with no gaps.
    pub fn read(s: SwapChain, a: std.mem.Allocator) ![]u8 {
        const target = try s.back();
        defer com.release(target);
        const what = target.GetDesc();
        const width: u32 = @intCast(what.Width);
        const row = std.mem.alignForward(u32, width * 4, D.D3D12_TEXTURE_DATA_PITCH_ALIGNMENT);
        var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_READBACK };
        var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_BUFFER, .Width = @as(u64, row) * what.Height, .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc = .{ .Count = 1 }, .Layout = .D3D12_TEXTURE_LAYOUT_ROW_MAJOR };
        var out: *anyopaque = undefined;
        try check(s.device.CreateCommittedResource(&heap, .{}, &desc, .{ .D3D12_RESOURCE_STATE_COPY_DEST = true }, null, @constCast(&D.ID3D12Resource.IID), &out));
        const buffer: *D.ID3D12Resource = @ptrCast(@alignCast(out));
        defer com.release(buffer);
        const one: OneOff = try .begin(s);
        defer one.deinit();
        one.move(target, .D3D12_RESOURCE_STATE_PRESENT, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true });
        var from: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = target, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = 0 } };
        var to: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer, .Type = .D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .Anonymous = .{ .PlacedFootprint = .{ .Footprint = .{ .Format = what.Format, .Width = width, .Height = what.Height, .Depth = 1, .RowPitch = row } } } };
        one.list.CopyTextureRegion(&to, 0, 0, 0, &from, null);
        one.move(target, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true }, .D3D12_RESOURCE_STATE_PRESENT);
        one.run();
        try check(buffer.Map(0, null, &out));
        defer buffer.Unmap(0, null);
        return rows.copied(a, @ptrCast(out), row, width, what.Height, false);
    }

    /// A command list that we wait for.
    const OneOff = struct {
        s: SwapChain,
        allocator: *D.ID3D12CommandAllocator,
        list: *D.ID3D12GraphicsCommandList,

        fn begin(s: SwapChain) !OneOff {
            const allocator = try made(D.ID3D12CommandAllocator, D.ID3D12Device.CreateCommandAllocator, .{ s.device, .D3D12_COMMAND_LIST_TYPE_DIRECT });
            errdefer com.release(allocator);
            return .{ .s = s, .allocator = allocator, .list = try made(D.ID3D12GraphicsCommandList, D.ID3D12Device.CreateCommandList, .{ s.device, 0, .D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null }) };
        }

        fn deinit(o: OneOff) void {
            com.release(o.list);
            com.release(o.allocator);
        }

        fn move(o: OneOff, what: *D.ID3D12Resource, from: D.D3D12_RESOURCE_STATES, to: D.D3D12_RESOURCE_STATES) void {
            var barrier: D.D3D12_RESOURCE_BARRIER = .{ .Type = .D3D12_RESOURCE_BARRIER_TYPE_TRANSITION, .Anonymous = .{ .Transition = .{ .pResource = what, .StateBefore = from, .StateAfter = to } } };
            o.list.ResourceBarrier(1, &barrier);
        }

        fn run(o: OneOff) void {
            _ = o.list.Close();
            var list: *D.ID3D12CommandList = @ptrCast(o.list);
            o.s.queue.ExecuteCommandLists(1, &list);
            o.s.waitIdle();
        }
    };

    pub fn submit(s: SwapChain) void {
        var list: *D.ID3D12CommandList = @ptrCast(s.list);
        s.queue.ExecuteCommandLists(1, &list);
    }

    pub fn present(s: SwapChain) void {
        s.submit();
        _ = s.swap_chain.Present(0, .{});
    }

    /// False if something still holds its buffers.
    pub fn resize(s: SwapChain, width: u32, height: u32) bool {
        return s.reformat(width, height, .DXGI_FORMAT_UNKNOWN);
    }

    /// As `resize`, to another format. Like a game, once nothing's in flight on the old buffers.
    pub fn reformat(s: SwapChain, width: u32, height: u32, format: Dxgi.Common.DXGI_FORMAT) bool {
        s.waitIdle();
        return com.ok(s.swap_chain.ResizeBuffers(0, width, height, format, 0));
    }

    /// Waits until the GPU has finished everything submitted.
    pub fn waitIdle(s: SwapChain) void {
        const fence = made(D.ID3D12Fence, D.ID3D12Device.CreateFence, .{ s.device, 0, D.D3D12_FENCE_FLAGS{} }) catch return;
        defer _ = fence.Release();
        if (!com.ok(s.queue.Signal(fence, 1))) return;
        const event = sys.opt(Threading.CreateEventW(null, sys.of(false), sys.of(false), null)) orelse return;
        defer _ = sys.Win32.Foundation.CloseHandle(event);
        if (com.ok(fence.SetEventOnCompletion(1, event))) _ = Threading.WaitForSingleObject(event, Threading.INFINITE);
    }
};

/// What `function` makes as a `T`, which it takes the id of and a pointer for last.
fn made(comptime T: type, function: anytype, args: anytype) !*T {
    var out: *anyopaque = undefined;
    try check(@call(.auto, function, args ++ .{ @constCast(&T.IID), &out }));
    return @ptrCast(@alignCast(out));
}

fn check(hr: sys.Win32.Foundation.HRESULT) !void {
    if (!com.ok(hr)) return error.D3D12Failed;
}

const tests = struct {
    test "presents and resizes" {
        const s: SwapChain = try .create();
        defer s.destroy();
        s.present();
        try std.testing.expect(s.resize(128, 96));
        s.present();
    }
};

test {
    _ = tests;
}
