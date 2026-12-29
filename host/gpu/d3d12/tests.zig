//! What's recorded of our own devices, as if they were a game's.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const devices = @import("lib_devices");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const left = @import("../left.zig").left;
const expectSpots = @import("../left.zig").expectSpots;
const Observer = root.Observer;
const Replaced = root.Replaced;
const Views = @import("Views.zig");

const testing = std.testing;
const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const Fxc = os.sys.Win32.Graphics.Direct3D.Fxc;
const W = @import("wraith").Wraith;
const FORMAT = os.sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT;

const Game = struct {
    chain: devices.d3d12.SwapChain,
    observer: *Observer,
    device: *gpu.d3d12.Device,

    /// What it draws on, if that isn't the queue it shows frames on.
    other: ?*D.ID3D12CommandQueue = null,

    fn drawElsewhere(g: *Game) !void {
        var desc: D.D3D12_COMMAND_QUEUE_DESC = .{ .Type = .D3D12_COMMAND_LIST_TYPE_DIRECT };
        var out: *anyopaque = undefined;
        try check(g.chain.device.CreateCommandQueue(&desc, @constCast(&D.ID3D12CommandQueue.IID), &out));
        g.other = @ptrCast(@alignCast(out));
    }

    fn submit(g: *Game, list: *D.ID3D12GraphicsCommandList) void {
        var one: *D.ID3D12CommandList = @ptrCast(list);
        (g.other orelse g.chain.queue).ExecuteCommandLists(1, &one);
    }

    fn waitIdle(g: *Game) void {
        g.chain.waitIdle();
        var c = g.chain;
        c.queue = g.other orelse return;
        c.waitIdle();
    }

    fn init() !Game {
        return on(try .create());
    }

    /// One that's running before it's recorded.
    fn on(chain: devices.d3d12.SwapChain) !Game {
        const observer: *Observer = try .create(testing.allocator);
        observer.d3d12.step(chain.device, chain.queue);
        return .{ .chain = chain, .observer = observer, .device = try .create(testing.allocator, chain.device, chain.queue) };
    }

    fn deinit(g: *Game) void {
        g.waitIdle();
        defer if (g.other) |x| com.release(x);
        g.device.release();
        if (!g.observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
        g.chain.destroy();
    }

    fn texture(g: *Game, format: FORMAT, levels: u16, flags: D.D3D12_RESOURCE_FLAGS, first: D.D3D12_RESOURCE_STATES) !*D.ID3D12Resource {
        var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
        var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = 8, .Height = 8, .DepthOrArraySize = 1, .MipLevels = levels, .Format = format, .SampleDesc = .{ .Count = 1 }, .Flags = flags };
        var out: *anyopaque = undefined;
        try check(g.chain.device.CreateCommittedResource(&heap, .{}, &desc, first, null, @constCast(&D.ID3D12Resource.IID), &out));
        return @ptrCast(@alignCast(out));
    }

    fn heapOf(g: *Game, kind: D.D3D12_DESCRIPTOR_HEAP_TYPE, count: u32, is_visible: bool) !*D.ID3D12DescriptorHeap {
        return heapOn(g.chain, kind, count, is_visible);
    }

    fn heapOn(chain: devices.d3d12.SwapChain, kind: D.D3D12_DESCRIPTOR_HEAP_TYPE, count: u32, is_visible: bool) !*D.ID3D12DescriptorHeap {
        var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = kind, .NumDescriptors = count, .Flags = .{ .D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE = is_visible } };
        var out: *anyopaque = undefined;
        try check(chain.device.CreateDescriptorHeap(&desc, @constCast(&D.ID3D12DescriptorHeap.IID), &out));
        return @ptrCast(@alignCast(out));
    }

    fn state(g: *Game, t: *D.ID3D12Resource, index: u32) !?gpu.State {
        const b = try g.observer.d3d12.borrow(testing.allocator, @intFromPtr(t)) orelse return null;
        defer b.drop();
        return b.texture.states.of(index);
    }

    fn read(g: *Game, t: *D.ID3D12Resource, which: gpu.Reading.Which) !gpu.Read {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const b = (try g.observer.d3d12.borrow(testing.allocator, @intFromPtr(t))).?;
        defer b.drop();
        var why: gpu.Unsupported = .not_2d;
        g.observer.d3d12.hold();
        defer g.observer.d3d12.carryOn();
        return gpu.Reading.now(testing.allocator, .{ .d3d12 = g.device }, b.texture, which, &why);
    }
};

/// A list of the game's, recorded in when it likes and run when it likes.
const Work = struct {
    allocator: *D.ID3D12CommandAllocator,
    list: *D.ID3D12GraphicsCommandList,

    fn init(g: *Game) !Work {
        var out: *anyopaque = undefined;
        try check(g.chain.device.CreateCommandAllocator(.D3D12_COMMAND_LIST_TYPE_DIRECT, @constCast(&D.ID3D12CommandAllocator.IID), &out));
        const allocator: *D.ID3D12CommandAllocator = @ptrCast(@alignCast(out));
        try check(g.chain.device.CreateCommandList(0, .D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null, @constCast(&D.ID3D12GraphicsCommandList.IID), &out));
        return .{ .allocator = allocator, .list = @ptrCast(@alignCast(out)) };
    }

    fn deinit(w: Work) void {
        com.release(w.list);
        com.release(w.allocator);
    }

    fn move(w: Work, t: *D.ID3D12Resource, index: u32, from: D.D3D12_RESOURCE_STATES, to: D.D3D12_RESOURCE_STATES) void {
        var b: D.D3D12_RESOURCE_BARRIER = .{ .Type = .D3D12_RESOURCE_BARRIER_TYPE_TRANSITION, .Anonymous = .{ .Transition = .{ .pResource = t, .Subresource = index, .StateBefore = from, .StateAfter = to } } };
        w.list.ResourceBarrier(1, &b);
    }

    fn run(w: Work, g: *Game) !void {
        try check(w.list.Close());
        g.submit(w.list);
        g.waitIdle();
    }
};

fn check(hr: os.sys.Win32.Foundation.HRESULT) !void {
    if (!com.ok(hr)) return error.D3D12Failed;
}

const target: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true };
const pixel: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE = true };
const depth_write: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_DEPTH_WRITE = true };

fn access(s: D.D3D12_RESOURCE_STATES) ?gpu.State {
    return .{ .access = @bitCast(s) };
}

test "a texture's state is what the last list run left it in, whichever was recorded last" {
    var g: Game = try .init();
    defer g.deinit();
    const t = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 2, .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true }, target);
    try testing.expectEqual(access(target), try g.state(t, 0));
    const first: Work = try .init(&g);
    defer first.deinit();
    const second: Work = try .init(&g);
    defer second.deinit();
    // Recorded the other way round
    second.move(t, 1, pixel, target);
    first.move(t, 0xFFFF_FFFF, target, pixel);
    try testing.expectEqual(access(target), try g.state(t, 1));
    try first.run(&g);
    try testing.expectEqual(access(pixel), try g.state(t, 0));
    try testing.expectEqual(access(pixel), try g.state(t, 1));
    try second.run(&g);
    try testing.expectEqual(access(pixel), try g.state(t, 0));
    try testing.expectEqual(access(target), try g.state(t, 1));

    // It has nothing in it once it's reset
    try check(second.allocator.Reset());
    try check(second.list.Reset(second.allocator, null));
    second.move(t, 1, target, pixel);
    try second.run(&g);
    try testing.expectEqual(access(pixel), try g.state(t, 1));
    com.release(t);
    try testing.expectEqual(null, try g.state(t, 0));
}

test "a texture's read in whatever state each level's in, and is as it was after" {
    var g: Game = try .init();
    defer g.deinit();
    const t = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 2, .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true }, target);
    defer com.release(t);
    const heap = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 2, false);
    defer com.release(heap);
    const start = heap.GetCPUDescriptorHandleForHeapStart();
    const step = g.chain.device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
    const w: Work = try .init(&g);
    defer w.deinit();
    for (0..2) |i| {
        const at: D.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = start.ptr + i * step };
        var desc: D.D3D12_RENDER_TARGET_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D12_RTV_DIMENSION_TEXTURE2D, .Anonymous = .{ .Texture2D = .{ .MipSlice = @intCast(i) } } };
        g.chain.device.CreateRenderTargetView(t, &desc, at);
        var color = [4]f32{ if (i == 0) 1 else 0, 0, if (i == 0) 0 else 1, 1 };
        w.list.ClearRenderTargetView(at, &color[0], 0, null);
    }
    w.move(t, 1, target, pixel);
    try w.run(&g);
    // Twice, as the second uses the first's memory again
    for (0..2) |_| {
        const x = try g.read(t, .{});
        defer testing.allocator.free(x.pixels);
        try testing.expectEqual([3]u32{ 8, 8, 2 }, [3]u32{ x.width, x.height, x.levels });
        try testing.expectEqual((64 + 16) * 4, x.pixels.len);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, x.pixels[0..4]);
        try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, x.pixels[64 * 4 ..][0..4]);
    }
    const small = try g.read(t, .{ .largest = 4 });
    defer testing.allocator.free(small.pixels);
    try testing.expectEqual([3]u32{ 4, 4, 1 }, [3]u32{ small.width, small.height, small.levels });
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, small.pixels[0..4]);
    try testing.expectEqual(access(target), try g.state(t, 0));
    try testing.expectEqual(access(pixel), try g.state(t, 1));
}

test "a depth texture is read as its depth" {
    var g: Game = try .init();
    defer g.deinit();
    for ([_][2]FORMAT{
        .{ .DXGI_FORMAT_R32G8X24_TYPELESS, .DXGI_FORMAT_D32_FLOAT_S8X24_UINT },
        .{ .DXGI_FORMAT_R24G8_TYPELESS, .DXGI_FORMAT_D24_UNORM_S8_UINT },
        .{ .DXGI_FORMAT_R32_TYPELESS, .DXGI_FORMAT_D32_FLOAT },
        .{ .DXGI_FORMAT_D16_UNORM, .DXGI_FORMAT_D16_UNORM },
    }) |f| {
        const t = try g.texture(f[0], 1, .{ .D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = true }, depth_write);
        defer com.release(t);
        const heap = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_DSV, 1, false);
        defer com.release(heap);
        const at = heap.GetCPUDescriptorHandleForHeapStart();
        var desc: D.D3D12_DEPTH_STENCIL_VIEW_DESC = .{ .Format = f[1], .ViewDimension = .D3D12_DSV_DIMENSION_TEXTURE2D };
        g.chain.device.CreateDepthStencilView(t, &desc, at);
        const w: Work = try .init(&g);
        defer w.deinit();
        w.list.ClearDepthStencilView(at, .{ .D3D12_CLEAR_FLAG_DEPTH = true }, 0.25, 0, 0, null);
        try w.run(&g);
        const x = try g.read(t, .{});
        defer testing.allocator.free(x.pixels);
        if (x.format == .r16_unorm) {
            try testing.expectApproxEqAbs(0.25, @as(f32, @floatFromInt(std.mem.readInt(u16, x.pixels[0..2], .little))) / 0xFFFF, 0.0001);
        } else {
            try testing.expectEqual(.r32_sfloat, x.format);
            try testing.expectApproxEqAbs(0.25, @as(f32, @bitCast(std.mem.readInt(u32, x.pixels[0..4], .little))), 0.0001);
        }
    }
}

test "a descriptor's view is known, and goes with it as it's copied" {
    var g: Game = try .init();
    defer g.deinit();
    const t = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
    defer com.release(t);
    const kind: D.D3D12_DESCRIPTOR_HEAP_TYPE = .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
    const from = try g.heapOf(kind, 4, false);
    defer com.release(from);
    const to = try g.heapOf(kind, 4, false);
    const step = g.chain.device.GetDescriptorHandleIncrementSize(kind);
    const a = from.GetCPUDescriptorHandleForHeapStart();
    const b = to.GetCPUDescriptorHandleForHeapStart();
    for (0..4) |i| g.chain.device.CreateShaderResourceView(t, null, .{ .ptr = a.ptr + i * step });
    const v = &g.observer.d3d12.views;
    const want: Views.View = .of(.shader, @intFromPtr(t));
    try testing.expectEqual(want, v.at(a.ptr + 3 * step));
    try testing.expectEqual(Views.View{}, v.at(b.ptr));
    g.chain.device.CopyDescriptorsSimple(1, .{ .ptr = b.ptr + step }, a, kind);
    try testing.expectEqual(want, v.at(b.ptr + step));
    // Two of one, into one of each
    var starts = [_]D.D3D12_CPU_DESCRIPTOR_HANDLE{ .{ .ptr = b.ptr }, .{ .ptr = b.ptr + 3 * step } };
    var source = a;
    var size: u32 = 2;
    g.chain.device.CopyDescriptors(2, &starts[0], null, 1, &source, &size, kind);
    try testing.expectEqual(want, v.at(b.ptr));
    try testing.expectEqual(Views.View{}, v.at(b.ptr + 2 * step));
    try testing.expectEqual(want, v.at(b.ptr + 3 * step));
    com.release(to);
    try testing.expectEqual(null, v.at(b.ptr));
}

test "a texture's listed until it's freed, with how often it's been copied into" {
    var g: Game = try .init();
    defer g.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const seen = &g.observer.d3d12.seen;
    const from = try g.texture(.DXGI_FORMAT_BC7_UNORM, 3, .{}, .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true });
    defer com.release(from);
    const to = try g.texture(.DXGI_FORMAT_BC7_UNORM, 3, .{}, .{ .D3D12_RESOURCE_STATE_COPY_DEST = true });
    const handle = @intFromPtr(to);
    try testing.expectEqual(2, (try seen.list(arena.allocator())).len);
    const what, const before = seen.describe(handle).?;
    try testing.expectEqual(3, what.levels);
    try testing.expectEqualStrings("BC7_UNORM", what.format.slice());
    const w: Work = try .init(&g);
    defer w.deinit();
    w.list.CopyResource(to, from);
    // It isn't until it's run
    try testing.expectEqual(0, before.writes);
    try testing.expectEqual(0, seen.describe(handle).?[1].writes);
    try w.run(&g);
    try testing.expectEqual(1, seen.describe(handle).?[1].writes);
    const held = seen.hold(handle).?;
    com.release(to);
    try testing.expect(seen.knows(handle));
    held.drop();
    try testing.expect(!seen.knows(handle));
    try testing.expectEqual(null, seen.hold(handle));
}

test "a texture's replaced where it's shown already, and wherever its view goes" {
    var g: Game = try .init();
    defer g.deinit();
    const d = g.chain;
    const views = &g.observer.d3d12.views;
    const seen = &g.observer.d3d12.seen;
    var x: Drawing = try .init(&g, "DescriptorTable(SRV(t0)), StaticSampler(s0)", "Texture2D t : register(t0); SamplerState s : register(s0); float4 main(float4 at : SV_Position) : SV_Target { return float4(t.Sample(s, at.xy / 64).rgb, 1); }");
    defer x.deinit();
    defer com.release(x.root);
    const state = try x.pipeline(&g);
    defer com.release(state);

    // The first is only for copying from
    const kind: D.D3D12_DESCRIPTOR_HEAP_TYPE = .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
    const from_heap = try g.heapOf(kind, 4, false);
    defer com.release(from_heap);
    const to_heap = try g.heapOf(kind, 4, true);
    defer com.release(to_heap);
    const from: D.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = from_heap.GetCPUDescriptorHandleForHeapStart().ptr + d.device.GetDescriptorHandleIncrementSize(kind) };
    var to = to_heap.GetCPUDescriptorHandleForHeapStart();

    // Black, as it's never written
    const t = try g.texture(.DXGI_FORMAT_R8G8B8A8_TYPELESS, 1, .{}, pixel);
    const handle = @intFromPtr(t);
    var desc: D.D3D12_SHADER_RESOURCE_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D12_SRV_DIMENSION_TEXTURE2D, .Shader4ComponentMapping = 0x1688, .Anonymous = .{ .Texture2D = .{ .MipLevels = 1 } } };
    d.device.CreateShaderResourceView(t, &desc, from);

    const Turn = struct { is_replaced: bool = false, copies: enum { no, simply, ranges } = .no, wants: u32 };
    const theirs = 0xFF000000;
    const ours = 0xFF605040;
    var one: ?*Replaced.One = null;
    defer if (one) |y| seen.replaced.remove(y);
    for ([_]Turn{
        .{ .copies = .simply, .wants = theirs },
        .{ .is_replaced = true, .wants = ours },
        .{ .is_replaced = true, .copies = .simply, .wants = ours },
        .{ .wants = theirs },
        .{ .copies = .ranges, .wants = theirs },
        .{ .is_replaced = true, .copies = .ranges, .wants = ours },
        .{ .copies = .simply, .wants = theirs },
    }, 0..) |turn, i| {
        errdefer std.debug.print("turn {d}: {any}\n", .{ i, turn });
        try replace(seen, &one, turn.is_replaced, handle);
        g.observer.d3d12.step(d.device, d.queue);
        d.waitIdle();
        var source = from;
        var count: u32 = 1;
        switch (turn.copies) {
            .no => {},
            .simply => d.device.CopyDescriptorsSimple(1, to, from, kind),
            .ranges => d.device.CopyDescriptors(1, &to, &count, 1, &source, null, kind),
        }
        try d.drawWith(state, x.root, to_heap);
        const shot = try d.read(testing.allocator);
        defer testing.allocator.free(shot);
        try testing.expectEqual(turn.wants, std.mem.readInt(u32, shot[4..8], .little));
        // It's still the game's to who asks
        try testing.expectEqual(handle, views.at(to.ptr).?.resource());
    }

    // A view that's made of it shows ours, and one of something else isn't written over
    try replace(seen, &one, true, handle);
    g.observer.d3d12.step(d.device, d.queue);
    d.device.CreateShaderResourceView(t, &desc, to);
    const heap = for (views.heaps.items) |h| {
        if (h.start == to.ptr) break h;
    } else return error.NotKnown;
    try testing.expect(heap.madeWith().?[0].look.is_ours);
    d.device.CreateConstantBufferView(null, to);
    try testing.expectEqual(0, heap.madeWith().?[0].number);
    d.device.CreateShaderResourceView(t, &desc, to);
    try testing.expect(heap.madeWith().?[0].look.is_ours);

    // Theirs are back as recording stops
    Observer.setOn(false);
    try d.drawWith(state, x.root, to_heap);
    const shot = try d.read(testing.allocator);
    defer testing.allocator.free(shot);
    try testing.expectEqual(theirs, std.mem.readInt(u32, shot[4..8], .little));
    Observer.setOn(true);
    d.waitIdle();
    com.release(t);
    try testing.expect(!seen.knows(handle));
}

test "a texture's marked and replaced through heaps made before they're recorded" {
    const chain: devices.d3d12.SwapChain = try .create();
    const kind: D.D3D12_DESCRIPTOR_HEAP_TYPE = .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
    // Over more than one page
    const count = 300;
    const from_heap = try Game.heapOn(chain, kind, count, false);
    defer com.release(from_heap);
    const to_heap = try Game.heapOn(chain, kind, count, true);
    defer com.release(to_heap);
    var g: Game = try .on(chain);
    defer g.deinit();
    const d = g.chain;
    const views = &g.observer.d3d12.views;
    const seen = &g.observer.d3d12.seen;
    defer root.mark(null);
    var x: Drawing = try .init(&g, "DescriptorTable(SRV(t0, offset = 299))", "Texture2D t : register(t0); float4 main() : SV_Target { return float4(t.Load(0).rgb, 1); }");
    defer x.deinit();
    defer com.release(x.root);
    const state = try x.pipeline(&g);
    defer {
        d.waitIdle();
        com.release(state);
    }
    const step = d.device.GetDescriptorHandleIncrementSize(kind);
    const from = from_heap.GetCPUDescriptorHandleForHeapStart();
    const to = to_heap.GetCPUDescriptorHandleForHeapStart();
    const t = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
    defer com.release(t);
    const handle = @intFromPtr(t);
    for (0..count) |i| d.device.CreateShaderResourceView(t, null, .{ .ptr = from.ptr + i * step });
    const last = from.ptr + (count - 1) * step;
    const want: Views.View = .of(.shader, handle);
    try testing.expectEqual(want, views.at(last));

    const Turn = struct { copies: bool = true, is_replaced: bool = false, how: ?W.Mark = null, wants: u32 };
    const theirs = 0xFF000000;
    var one: ?*Replaced.One = null;
    defer if (one) |y| seen.replaced.remove(y);
    for ([_]Turn{
        // What's copied before the heap's first used is there once it is
        .{ .is_replaced = true, .wants = theirs },
        .{ .is_replaced = true, .copies = false, .wants = 0xFF605040 },
        .{ .copies = false, .wants = theirs },
        .{ .copies = false, .how = .highlight, .wants = 0xFFFF00FF },
        .{ .how = .hide, .wants = 0xFF00FF00 },
        .{ .is_replaced = true, .wants = 0xFF605040 },
        .{ .wants = theirs },
    }, 0..) |turn, i| {
        errdefer std.debug.print("turn {d}: {any}\n", .{ i, turn });
        root.mark(if (turn.how) |how| .{ .what = .texture, .handle = handle, .how = how } else null);
        if (i != 0) try replace(seen, &one, turn.is_replaced, handle);
        g.observer.d3d12.step(d.device, d.queue);
        d.waitIdle();
        if (turn.copies) d.device.CopyDescriptorsSimple(count, to, from, kind);
        if (i == 0) try replace(seen, &one, true, handle);
        try d.paint(.{ 0, 1, 0, 1 });
        try d.drawWith(state, x.root, to_heap);
        const shot = try d.read(testing.allocator);
        defer testing.allocator.free(shot);
        try testing.expectEqual(turn.wants, std.mem.readInt(u32, shot[4..8], .little));
        try testing.expectEqual(want, views.at(to.ptr + (count - 1) * step));
        // What can be freed without a word is never written to
        for (views.heaps.items) |h| if (h.isGuess()) if (h.madeWith()) |all| for (all) |m| try testing.expect(!m.look.is_ours);
    }

    // Ours isn't left in one, where it couldn't be taken out
    try replace(seen, &one, true, handle);
    g.observer.d3d12.step(d.device, d.queue);
    d.waitIdle();
    d.device.CopyDescriptorsSimple(count, to, from, kind);
    const middle = try g.heapOf(kind, 1, false);
    defer com.release(middle);
    const known = middle.GetCPUDescriptorHandleForHeapStart();
    d.device.CreateShaderResourceView(t, null, known);
    d.device.CopyDescriptorsSimple(1, from, known, kind);
    for (views.heaps.items) |h| if (h.isGuess()) if (h.madeWith()) |all| for (all) |m| try testing.expect(!m.look.is_ours);
    try testing.expectEqual(want, views.at(from.ptr));
}

/// Has one pixel in place of the texture while `on`.
fn replace(seen: *root.Textures, one: *?*Replaced.One, on: bool, handle: u64) !void {
    if (on == (one.* != null)) return;
    if (one.*) |x| seen.replaced.remove(x);
    one.* = null;
    if (!on) return;
    const source: *Replaced.Source = try .create(testing.allocator, .{ .format = .r8g8b8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = try testing.allocator.dupe(u8, &.{ 0x40, 0x50, 0x60, 0xFF }) });
    defer source.release();
    one.* = try seen.replaced.add(handle, source);
}

test "nothing's recorded while it's off" {
    var g: Game = try .init();
    defer g.deinit();
    const before = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
    defer com.release(before);
    Observer.setOn(false);
    try testing.expectEqual(null, try g.state(before, 0));
    const during = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
    defer com.release(during);
    Observer.setOn(true);
    try testing.expectEqual(null, try g.state(during, 0));
    const after = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
    defer com.release(after);
    try testing.expectEqual(access(pixel), try g.state(after, 0));
}

fn compile(code: []const u8, profile: [*:0]const u8) !*os.sys.Win32.Graphics.Direct3D.ID3DBlob {
    var out: *os.sys.Win32.Graphics.Direct3D.ID3DBlob = undefined;
    if (!com.ok(Fxc.D3DCompile(@constCast(code.ptr), code.len, null, null, null, "main", profile, 0, 0, @ptrCast(&out), null))) return error.CompileFailed;
    return out;
}

/// Three vertices over all of what's drawn into, in blue.
const Drawing = struct {
    vs: *os.sys.Win32.Graphics.Direct3D.ID3DBlob,
    ps: *os.sys.Win32.Graphics.Direct3D.ID3DBlob,
    root: *D.ID3D12RootSignature,
    desc: D.D3D12_GRAPHICS_PIPELINE_STATE_DESC,

    fn init(g: *Game, signature: []const u8, pixel_code: []const u8) !Drawing {
        const a = testing.allocator;
        const code = try std.fmt.allocPrint(a, "[RootSignature(\"{s}\")] float4 main(uint i : SV_VertexID) : SV_Position {{ return float4(i == 1 ? 3 : -1, i == 2 ? -3 : 1, 0, 1); }}", .{signature});
        defer a.free(code);
        const vs = try compile(code, "vs_5_0");
        const ps = try compile(pixel_code, "ps_5_0");
        var out: *anyopaque = undefined;
        try check(g.chain.device.CreateRootSignature(0, vs.GetBufferPointer().?, vs.GetBufferSize(), @constCast(&D.ID3D12RootSignature.IID), &out));
        var desc: D.D3D12_GRAPHICS_PIPELINE_STATE_DESC = .{
            .pRootSignature = @ptrCast(@alignCast(out)),
            .VS = .{ .pShaderBytecode = vs.GetBufferPointer(), .BytecodeLength = vs.GetBufferSize() },
            .PS = .{ .pShaderBytecode = ps.GetBufferPointer(), .BytecodeLength = ps.GetBufferSize() },
            .SampleMask = 0xFFFFFFFF,
            .RasterizerState = .{ .FillMode = .D3D12_FILL_MODE_SOLID, .CullMode = .D3D12_CULL_MODE_NONE },
            .PrimitiveTopologyType = .D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE,
            .NumRenderTargets = 1,
            .SampleDesc = .{ .Count = 1 },
        };
        desc.RTVFormats[0] = .DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.BlendState.RenderTarget[0].RenderTargetWriteMask = 15;
        return .{ .vs = vs, .ps = ps, .root = @ptrCast(@alignCast(out)), .desc = desc };
    }

    fn deinit(x: *Drawing) void {
        com.release(x.vs);
        com.release(x.ps);
    }

    fn pipeline(x: *Drawing, g: *Game) !*D.ID3D12PipelineState {
        var out: *anyopaque = undefined;
        try check(g.chain.device.CreateGraphicsPipelineState(&x.desc, @constCast(&D.ID3D12PipelineState.IID), &out));
        return @ptrCast(@alignCast(out));
    }
};

test "draws that read a marked texture are flat, or not done, and are counted for it" {
    var g: Game = try .init();
    defer g.deinit();
    const d = g.chain;
    const seen = &g.observer.d3d12.seen;
    defer root.mark(null);
    root.counting.store(true, .monotonic);
    defer root.counting.store(false, .monotonic);
    var x: Drawing = try .init(&g, "DescriptorTable(SRV(t0, numDescriptors = 2))", "Texture2D t : register(t1); float4 main() : SV_Target { return float4(t.Load(0).rgb, 1); }");
    defer x.deinit();
    defer com.release(x.root);
    const state = try x.pipeline(&g);
    const kind: D.D3D12_DESCRIPTOR_HEAP_TYPE = .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
    const heap = try g.heapOf(kind, 2, true);
    defer com.release(heap);
    // Freed once nothing's drawn with it
    defer {
        d.waitIdle();
        com.release(state);
    }
    // In the table, but only the second's read
    const other = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
    defer com.release(other);
    const t = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
    defer com.release(t);
    const start = heap.GetCPUDescriptorHandleForHeapStart();
    d.device.CreateShaderResourceView(other, null, start);
    d.device.CreateShaderResourceView(t, null, .{ .ptr = start.ptr + d.device.GetDescriptorHandleIncrementSize(kind) });

    const Turn = struct { mark: ?root.Marked, wants: u32 };
    const black = 0xFF000000;
    for ([_]Turn{
        .{ .mark = null, .wants = black },
        .{ .mark = .{ .what = .texture, .handle = @intFromPtr(t), .how = .highlight }, .wants = 0xFFFF00FF },
        .{ .mark = .{ .what = .texture, .handle = @intFromPtr(other), .how = .highlight }, .wants = black },
        .{ .mark = .{ .what = .texture, .handle = @intFromPtr(t), .how = .hide }, .wants = 0xFF00FF00 },
        .{ .mark = null, .wants = black },
    }) |turn| {
        errdefer std.debug.print("marked: {any}\n", .{turn});
        root.mark(turn.mark);
        g.observer.d3d12.step(d.device, d.queue);
        try d.paint(.{ 0, 1, 0, 1 });
        try d.drawWith(state, x.root, heap);
        const shot = try d.read(testing.allocator);
        defer testing.allocator.free(shot);
        try testing.expectEqual(turn.wants, std.mem.readInt(u32, shot[4..8], .little));
        g.observer.d3d12.step(d.device, d.queue);
        const all = try seen.list(testing.allocator);
        defer testing.allocator.free(all);
        for (all) |one| {
            const is_read = one.handle == @intFromPtr(t);
            if (!is_read and one.handle != @intFromPtr(other)) continue;
            try testing.expectEqual(@as(u32, @intFromBool(is_read)), one.draws.get());
            try testing.expectEqual(@as(?u32, if (is_read) 0 else null), one.idle.get());
        }
    }
}

const blue = "float4 main() : SV_Target { return float4(0, 0, 1, 1); }";

test "a marked pipeline is drawn flat, or not at all, and its draws are counted" {
    var g: Game = try .init();
    defer g.deinit();
    var states: [3]?*D.ID3D12PipelineState = @splat(null);
    // Freed once nothing's drawn with them
    defer for (states) |s| if (s) |x| {
        g.chain.waitIdle();
        com.release(x);
    };
    defer root.mark(null);
    root.counting.store(true, .monotonic);
    defer root.counting.store(false, .monotonic);
    const d = &g.observer.d3d12;

    var x: Drawing = try .init(&g, "", blue);
    defer x.deinit();
    states[0] = try x.pipeline(&g);

    // The same as a stream
    const T = D.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE;
    const Piece = struct {
        fn Of(comptime X: type) type {
            return extern struct { kind: T align(@alignOf(*anyopaque)), it: X };
        }
    };
    const Stream = extern struct { root: Piece.Of(?*D.ID3D12RootSignature), vs: Piece.Of(D.D3D12_SHADER_BYTECODE), ps: Piece.Of(D.D3D12_SHADER_BYTECODE), raster: Piece.Of(D.D3D12_RASTERIZER_DESC), targets: Piece.Of(D.D3D12_RT_FORMAT_ARRAY), topology: Piece.Of(D.D3D12_PRIMITIVE_TOPOLOGY_TYPE) };
    var stream: Stream = .{
        .root = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE, .it = x.desc.pRootSignature },
        .vs = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS, .it = x.desc.VS },
        .ps = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS, .it = x.desc.PS },
        .raster = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER, .it = x.desc.RasterizerState },
        .targets = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS, .it = .{ .RTFormats = x.desc.RTVFormats, .NumRenderTargets = 1 } },
        .topology = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PRIMITIVE_TOPOLOGY, .it = x.desc.PrimitiveTopologyType },
    };
    if (com.query(D.ID3D12Device2, g.chain.device)) |newer| {
        defer _ = newer.Release();
        var of: D.D3D12_PIPELINE_STATE_STREAM_DESC = .{ .SizeInBytes = @sizeOf(Stream), .pPipelineStateSubobjectStream = &stream };
        var out: *anyopaque = undefined;
        try check(newer.CreatePipelineState(&of, @constCast(&D.ID3D12PipelineState.IID), &out));
        states[1] = @ptrCast(@alignCast(out));
    }

    // DXIL's, which draws nothing by itself
    const whole = gpu.shaders.dxil.vsWhole;
    x.desc.VS = .{ .pShaderBytecode = @constCast(whole.ptr), .BytecodeLength = whole.len };
    x.desc.PS = .{};
    states[2] = try x.pipeline(&g);
    // What it's made again from is still there
    _ = x.root.Release();

    for (states, 0..) |state, i| {
        const s = state orelse continue;
        const theirs: u32 = if (i == 2) 0xFF00FF00 else 0xFFFF0000;
        const handle: u64 = @intFromPtr(s);
        for ([_]struct { ?root.Marked, u32 }{
            .{ null, theirs },
            .{ .{ .handle = handle, .how = .highlight }, 0xFFFF00FF },
            .{ .{ .handle = handle, .how = .hide }, 0xFF00FF00 },
            .{ null, theirs },
        }) |want| {
            errdefer std.debug.print("pipeline {} marked as {any}\n", .{ i, want[0] });
            root.mark(want[0]);
            d.step(g.chain.device, g.chain.queue);
            try g.chain.paint(.{ 0, 1, 0, 1 });
            try g.chain.draw(s, x.root);
            const shot = try g.chain.read(testing.allocator);
            defer testing.allocator.free(shot);
            try testing.expectEqual(want[1], std.mem.readInt(u32, shot[4..8], .little));
            d.step(g.chain.device, g.chain.queue);
            const all = try d.pipelines.list(testing.allocator);
            defer testing.allocator.free(all);
            for (all) |one| if (one.handle == handle) try testing.expectEqual(1, one.draws.get());
        }
    }
}

test "all that's watched is let go of, with what the game has no reference to but D3D12 still uses" {
    var state: ?*D.ID3D12PipelineState = null;
    defer if (state) |s| com.release(s);
    var g: Game = try .init();
    // Fails if anything still has a notice
    defer g.deinit();
    const d = &g.observer.d3d12;
    var x: Drawing = try .init(&g, "", blue);
    defer x.deinit();
    const code = try compile("[numthreads(1, 1, 1)] void main() {}", "cs_5_0");
    defer com.release(code);
    var desc: D.D3D12_COMPUTE_PIPELINE_STATE_DESC = .{ .pRootSignature = x.root, .CS = .{ .pShaderBytecode = code.GetBufferPointer(), .BytecodeLength = code.GetBufferSize() } };
    var out: *anyopaque = undefined;
    try check(g.chain.device.CreateComputePipelineState(&desc, @constCast(&D.ID3D12PipelineState.IID), &out));
    state = @ptrCast(@alignCast(out));
    try testing.expectEqual(0, x.root.Release());
    const signature = d.pipelines.findRoot(@intFromPtr(x.root)) orelse return error.NotKnown;
    signature.drop();
}

test "what's freed on another thread as notices come off is told once" {
    var g: Game = try .init();
    defer g.deinit();
    for (0..20) |_| {
        var all: [64]*D.ID3D12Resource = undefined;
        for (&all) |*t| t.* = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
        const thread = try std.Thread.spawn(.{}, struct {
            fn run(these: []const *D.ID3D12Resource) void {
                for (these) |t| com.release(t);
            }
        }.run, .{&all});
        g.observer.d3d12.leave();
        thread.join();
        try testing.expectEqual(0, g.observer.d3d12.watching.load(.acquire));
        g.observer.d3d12.enter();
    }
}

test "a pipeline's shaders and state are known until it's freed" {
    var g: Game = try .init();
    defer g.deinit();
    const p = &g.observer.d3d12.pipelines;
    var x: Drawing = try .init(&g, "", blue);
    defer x.deinit();
    defer _ = x.root.Release();
    x.desc.RasterizerState.CullMode = .D3D12_CULL_MODE_FRONT;
    x.desc.DepthStencilState = .{ .DepthEnable = os.sys.of(true), .DepthFunc = .D3D12_COMPARISON_FUNC_GREATER_EQUAL };
    x.desc.DSVFormat = .DXGI_FORMAT_D32_FLOAT;
    x.desc.BlendState.RenderTarget[0].BlendEnable = os.sys.of(true);
    x.desc.BlendState.RenderTarget[0].SrcBlend = .D3D12_BLEND_ONE;
    x.desc.BlendState.RenderTarget[0].DestBlend = .D3D12_BLEND_ONE;
    x.desc.BlendState.RenderTarget[0].BlendOp = .D3D12_BLEND_OP_ADD;
    x.desc.BlendState.RenderTarget[0].SrcBlendAlpha = .D3D12_BLEND_ONE;
    x.desc.BlendState.RenderTarget[0].DestBlendAlpha = .D3D12_BLEND_ONE;
    x.desc.BlendState.RenderTarget[0].BlendOpAlpha = .D3D12_BLEND_OP_ADD;
    const s = try x.pipeline(&g);
    const handle = @intFromPtr(s);
    var hash: u64 = 0;
    {
        const it = p.find(handle).?;
        defer it.drop();
        try testing.expectEqual(2, it.it.stages.len);
        try testing.expectEqual(W.DrawState{ .cull = .front, .depth = .from(.greaterEqual), .blends = true }, it.it.state.?);
        hash = it.it.stages[1].code.?.hash;
        const code = p.shaders.find(hash).?;
        defer code.drop();
        try testing.expectEqual(x.ps.GetBufferSize(), code.bytes.len);
    }
    com.release(s);
    try testing.expectEqual(null, p.find(handle));
    try testing.expectEqual(null, p.shaders.find(hash));
}

test "a frame's commands, with what each draw reads and draws into, and how long they took" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d12;
    const c = &g.chain;
    const target_flags: D.D3D12_RESOURCE_FLAGS = .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true };
    const into = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 2, target_flags, target);
    defer com.release(into);
    const from = try g.texture(.DXGI_FORMAT_BC7_UNORM, 1, .{}, pixel);
    defer com.release(from);
    const other = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, pixel);
    defer com.release(other);

    // Slot 1's in the table but not read, and its register's 5
    var x: Drawing = try .init(&g, "DescriptorTable(SRV(t0), SRV(t5))", "Texture2D t : register(t5); float4 main() : SV_Target { return t.Load(0); }");
    defer x.deinit();
    defer _ = x.root.Release();
    const state = try x.pipeline(&g);
    defer com.release(state);

    const views = blk: {
        var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, .NumDescriptors = 3, .Flags = .{ .D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE = true } };
        var out: *anyopaque = undefined;
        try check(c.device.CreateDescriptorHeap(&desc, @constCast(&D.ID3D12DescriptorHeap.IID), &out));
        break :blk @as(*D.ID3D12DescriptorHeap, @ptrCast(@alignCast(out)));
    };
    defer com.release(views);
    const size = c.device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
    const targets = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1, false);
    defer com.release(targets);
    var at = targets.GetCPUDescriptorHandleForHeapStart();
    var view: D.D3D12_RENDER_TARGET_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D12_RTV_DIMENSION_TEXTURE2D, .Anonymous = .{ .Texture2D = .{ .MipSlice = 1 } } };
    c.device.CreateRenderTargetView(into, &view, at);

    _ = root.ours.enter();
    const clock: *gpu.d3d12.Clock = try .create(g.device);
    _ = root.ours.leave();
    defer clock.destroy();
    // Begun before it's asked for, so the first frame isn't whole
    const early: Work = try .init(&g);
    defer early.deinit();
    try testing.expect(try d.uses.take(clock, null, .{}));
    try testing.expect(!try d.uses.take(clock, null, .{}));
    try early.run(&g);
    d.step(c.device, c.queue);
    try testing.expectEqual(null, d.uses.taking.taken());

    const w: Work = try .init(&g);
    defer w.deinit();
    var color: [4]f32 = @splat(0);
    w.list.BeginEvent(1, @constCast("Sky"), 4);
    w.list.ClearRenderTargetView(at, &color[0], 0, null);
    var port: D.D3D12_VIEWPORT = .{ .Width = 4, .Height = 4, .MaxDepth = 1 };
    var all: os.sys.Win32.Foundation.RECT = .{ .right = 4, .bottom = 4 };
    w.list.OMSetRenderTargets(1, &at, os.sys.of(true), null);
    w.list.RSSetViewports(1, &port);
    w.list.RSSetScissorRects(1, &all);
    w.list.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    var heap = views;
    w.list.SetDescriptorHeaps(1, &heap);
    w.list.SetGraphicsRootSignature(x.root);
    w.list.SetGraphicsRootDescriptorTable(0, .{ .ptr = views.GetGPUDescriptorHandleForHeapStart().ptr + size });
    w.list.SetPipelineState(state);
    w.list.DrawInstanced(3, 1, 0, 0);
    w.list.DrawInstanced(3, 2, 0, 0);
    w.list.EndEvent();
    // Filled after the draw's recorded
    const start = views.GetCPUDescriptorHandleForHeapStart();
    c.device.CreateShaderResourceView(other, null, .{ .ptr = start.ptr + size });
    c.device.CreateShaderResourceView(from, null, .{ .ptr = start.ptr + 2 * size });
    try w.run(&g);
    d.step(c.device, c.queue);

    const f = d.uses.taking.taken().?;
    defer f.destroy();
    try testing.expectEqual(0, f.missed);
    try testing.expectEqual(null, d.uses.taking.taken());
    const marks = try f.marks(testing.allocator);
    defer testing.allocator.free(marks);
    try testing.expectEqual(3, marks.len);
    {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const times = try clock.read(marks);
        defer times.drop();
        try testing.expect(times.wait(5000));
        const told = try times.get(testing.allocator);
        defer testing.allocator.free(told);
        try f.finish(told);
    }
    try testing.expectEqual(1, f.passes.len);
    const pass = f.passes[0];
    try testing.expectEqualStrings("Sky", pass.name.slice());
    try testing.expectEqual(3, pass.count);
    try testing.expect(pass.nanos.get() != null);
    const drawn = pass.targets.slice()[0];
    try testing.expectEqual(@intFromPtr(into), drawn.handle);
    try testing.expectEqual(4, drawn.size.width);
    try testing.expectEqualStrings("R8G8B8A8_UNORM", drawn.format.slice());
    try testing.expectEqual(.clear, f.given[0].kind);
    const second = f.given[2];
    try testing.expectEqualStrings("DrawInstanced", second.name.slice());
    try testing.expectEqual([2]u32{ 3, 2 }, [2]u32{ second.count, second.instances });
    try testing.expectEqual(@intFromPtr(state), second.pipeline);
    try testing.expect(!second.picks and second.nanos.get() == null and f.given[1].nanos.get() != null);
    const reads = f.commands.items[2].textures;
    try testing.expectEqual(1, reads.count);
    const texture = f.textures.items[reads.first];
    try testing.expectEqual(@intFromPtr(from), texture.handle);
    try testing.expectEqual(5, texture.register);
    try testing.expectEqual(.pixel, texture.stage.get());
    try testing.expectEqual(2, f.programs.items[f.commands.items[2].program].shaders.len);
}

test "what a D3D12 texture has as each pass that draws into it ends" {
    for ([_]bool{ false, true }) |on_other| {
        errdefer std.debug.print("on another queue: {}\n", .{on_other});
        try tryDrawn(on_other);
    }
}

fn tryDrawn(on_other: bool) !void {
    var g: Game = try .init();
    if (on_other) try g.drawElsewhere();
    defer g.deinit();
    const d = &g.observer.d3d12;
    const c = &g.chain;
    var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
    var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = 8, .Height = 8, .DepthOrArraySize = 2, .MipLevels = 2, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .Flags = .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true } };
    var out: *anyopaque = undefined;
    try check(c.device.CreateCommittedResource(&heap, .{}, &desc, pixel, null, @constCast(&D.ID3D12Resource.IID), &out));
    const into: *D.ID3D12Resource = @ptrCast(@alignCast(out));
    defer com.release(into);
    const targets = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 2, false);
    defer com.release(targets);
    const start = targets.GetCPUDescriptorHandleForHeapStart().ptr;
    const step = c.device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
    for (0..2) |i| {
        var view: D.D3D12_RENDER_TARGET_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D12_RTV_DIMENSION_TEXTURE2DARRAY, .Anonymous = .{ .Texture2DArray = .{ .MipSlice = 1, .FirstArraySlice = @intCast(i), .ArraySize = 1 } } };
        c.device.CreateRenderTargetView(into, &view, .{ .ptr = start + i * step });
    }
    const Draws = struct {
        /// The second's cleared in its own pass, between the first's.
        fn record(w: Work, t: *D.ID3D12Resource, first: usize, apart: usize) void {
            w.move(t, 1, pixel, target);
            w.move(t, 3, pixel, target);
            for ([_]struct { usize, [4]f32 }{ .{ 0, .{ 1, 0, 0, 1 } }, .{ 1, .{ 0, 1, 0, 1 } }, .{ 0, .{ 0, 0, 1, 1 } } }) |x| {
                var color = x[1];
                w.list.ClearRenderTargetView(.{ .ptr = first + x[0] * apart }, &color[0], 0, null);
            }
            w.move(t, 1, target, pixel);
            w.move(t, 3, target, pixel);
        }
    };
    _ = root.ours.enter();
    const clock: *gpu.d3d12.Clock = try .create(g.device);
    _ = root.ours.leave();
    defer clock.destroy();
    const w: Work = try .init(&g);
    defer w.deinit();
    try check(w.list.Close());
    try testing.expect(try d.uses.take(clock, g.device, .{}));
    try check(w.allocator.Reset());
    try check(w.list.Reset(w.allocator, null));
    try testing.expectEqual(0, d.lent.watching.load(.monotonic));
    Draws.record(w, into, start, step);
    try check(w.list.Close());
    // It may not be done as the frame ends
    g.submit(w.list);
    try testing.expectEqual(1, d.lent.watching.load(.monotonic));
    d.step(c.device, c.queue);
    const f = d.uses.taking.taken().?;
    defer f.destroy();
    // Each pass's start and end, so copying isn't in its time
    const marks = try f.marks(testing.allocator);
    defer testing.allocator.free(marks);
    try testing.expectEqual(6, marks.len);
    try f.finish(&@as([6]u64, @splat(0)));
    try testing.expectEqual(3, f.passes.len);
    var copies = try d.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    const second = f.passes[1].targets.slice()[0];
    try testing.expectEqual([2]u32{ 1, 1 }, [2]u32{ second.level, second.layer });
    for ([_]u32{ 0xFF0000FF, 0xFF00FF00, 0xFFFF0000 }, 0..) |x, pass| {
        try testing.expectEqual(x, try left(g.device, &copies, f, pass, @intFromPtr(into)));
    }

    // It can still be run
    g.submit(w.list);
    // Till it's reset and done, no other copy goes over what it copies into
    try checkCopies(&g, 2);
    try check(w.allocator.Reset());
    try check(w.list.Reset(w.allocator, null));
    try checkCopies(&g, 1);
}

test "what a D3D12 texture has as each pass that writes it without drawing ends" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d12;
    const c = &g.chain;
    const copied: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_DEST = true };
    const read: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true };
    const unordered: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_UNORDERED_ACCESS = true };
    const from = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true }, target);
    defer com.release(from);
    const into = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 2, .{ .D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS = true }, copied);
    defer com.release(into);
    const targets = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1, false);
    defer com.release(targets);
    const at = targets.GetCPUDescriptorHandleForHeapStart();
    c.device.CreateRenderTargetView(from, null, at);
    const shown = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 1, true);
    defer com.release(shown);
    c.device.CreateUnorderedAccessView(into, null, null, shown.GetCPUDescriptorHandleForHeapStart());
    const computes = try compile("RWTexture2D<float4> o : register(u0); [RootSignature(\"DescriptorTable(UAV(u0))\")] [numthreads(8, 8, 1)] void main(uint3 at : SV_DispatchThreadID) { o[at.xy] = float4(0, 1, 0, 1); }", "cs_5_0");
    defer com.release(computes);
    var out: *anyopaque = undefined;
    try check(c.device.CreateRootSignature(0, computes.GetBufferPointer().?, computes.GetBufferSize(), @constCast(&D.ID3D12RootSignature.IID), &out));
    const root_signature: *D.ID3D12RootSignature = @ptrCast(@alignCast(out));
    defer com.release(root_signature);
    var how: D.D3D12_COMPUTE_PIPELINE_STATE_DESC = .{ .pRootSignature = root_signature, .CS = .{ .pShaderBytecode = computes.GetBufferPointer(), .BytecodeLength = computes.GetBufferSize() } };
    try check(c.device.CreateComputePipelineState(&how, @constCast(&D.ID3D12PipelineState.IID), &out));
    const computing: *D.ID3D12PipelineState = @ptrCast(@alignCast(out));
    defer com.release(computing);
    const w: Work = try .init(&g);
    defer w.deinit();
    try check(w.list.Close());
    try testing.expect(try d.uses.take(null, g.device, .{}));
    try check(w.allocator.Reset());
    try check(w.list.Reset(w.allocator, null));
    var red = [4]f32{ 1, 0, 0, 1 };
    w.list.ClearRenderTargetView(at, &red[0], 0, null);
    w.move(from, 0, target, read);
    var to: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = into, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = 0 } };
    var source: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = from, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = 0 } };
    w.list.CopyTextureRegion(&to, 0, 0, 0, &source, null);
    w.move(into, 0, copied, unordered);
    var heaps: ?*D.ID3D12DescriptorHeap = shown;
    w.list.SetDescriptorHeaps(1, @ptrCast(&heaps));
    w.list.SetComputeRootSignature(root_signature);
    w.list.SetPipelineState(computing);
    w.list.SetComputeRootDescriptorTable(0, shown.GetGPUDescriptorHandleForHeapStart());
    w.list.Dispatch(1, 1, 1);
    try w.run(&g);
    d.step(c.device, c.queue);
    const f = d.uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(3, f.passes.len);
    var copies = try d.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 1, 2 }, [_]u32{ 0xFF0000FF, 0xFF00FF00 }) |pass, x| try testing.expectEqual(x, try left(g.device, &copies, f, pass, @intFromPtr(into)));
}

test "what a D3D12 frame reads is copied as each list finds it" {
    for ([_]bool{ false, true }) |on_other| {
        errdefer std.debug.print("on another queue: {}\n", .{on_other});
        try tryRead(on_other);
    }
}

fn tryRead(on_other: bool) !void {
    var g: Game = try .init();
    if (on_other) try g.drawElsewhere();
    defer g.deinit();
    const d = &g.observer.d3d12;
    const c = &g.chain;
    const copied: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_DEST = true };
    const read: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true };
    const from = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true }, target);
    defer com.release(from);
    const into = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{}, copied);
    defer com.release(into);
    const targets = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1, false);
    defer com.release(targets);
    const at = targets.GetCPUDescriptorHandleForHeapStart();
    c.device.CreateRenderTargetView(from, null, at);
    const w: Work = try .init(&g);
    defer w.deinit();

    // Filled before the frame, read by two lists, then changed
    var red = [4]f32{ 1, 0, 0, 1 };
    w.list.ClearRenderTargetView(at, &red[0], 0, null);
    w.move(from, 0, target, read);
    try w.run(&g);
    try testing.expect(try d.uses.take(null, g.device, .{}));
    for (0..3) |i| {
        try check(w.allocator.Reset());
        try check(w.list.Reset(w.allocator, null));
        if (i == 2) {
            var green = [4]f32{ 0, 1, 0, 1 };
            w.move(from, 0, read, target);
            w.list.ClearRenderTargetView(at, &green[0], 0, null);
            w.move(from, 0, target, read);
        }
        w.list.CopyResource(into, from);
        try w.run(&g);
    }
    d.step(c.device, c.queue);
    const f = d.uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(3, f.passes.len);
    for ([_]usize{ 1, 0, 0, 0 }, f.commands.items) |count, *x| try testing.expectEqual(count, x.before.len);
    var copies = try d.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 0, 2 }, [_]u32{ 0xFF0000FF, 0xFF00FF00 }) |pass, x| try testing.expectEqual(x, try left(g.device, &copies, f, pass, @intFromPtr(from)));
}

test "a depth that's only tested against is shown as it was, also from before the frame" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d12;
    const c = &g.chain;
    var x: Drawing = try .init(&g, "", "float4 main() : SV_Target { return 1; }");
    defer x.deinit();
    defer com.release(x.root);
    x.desc.DSVFormat = .DXGI_FORMAT_D32_FLOAT;
    x.desc.DepthStencilState = .{ .DepthEnable = os.sys.of(true), .DepthFunc = .D3D12_COMPARISON_FUNC_LESS };
    const state = try x.pipeline(&g);
    defer com.release(state);
    const into = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true }, target);
    defer com.release(into);
    const depth = try g.texture(.DXGI_FORMAT_D32_FLOAT, 1, .{ .D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = true }, depth_write);
    defer com.release(depth);
    const other = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true }, target);
    defer com.release(other);
    const targets = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 2, false);
    defer com.release(targets);
    var color = targets.GetCPUDescriptorHandleForHeapStart();
    c.device.CreateRenderTargetView(into, null, color);
    const apart: D.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = color.ptr + c.device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV) };
    c.device.CreateRenderTargetView(other, null, apart);
    const depths = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_DSV, 2, false);
    defer com.release(depths);
    const written = depths.GetCPUDescriptorHandleForHeapStart();
    c.device.CreateDepthStencilView(depth, null, written);
    var tested: D.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = written.ptr + c.device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_DSV) };
    var view: D.D3D12_DEPTH_STENCIL_VIEW_DESC = .{ .Format = .DXGI_FORMAT_D32_FLOAT, .ViewDimension = .D3D12_DSV_DIMENSION_TEXTURE2D, .Flags = .{ .D3D12_DSV_FLAG_READ_ONLY_DEPTH = true } };
    c.device.CreateDepthStencilView(depth, &view, tested);
    const reading: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_DEPTH_READ = true };
    const Turn = struct {
        fn clear(w: Work, t: *D.ID3D12Resource, at: D.D3D12_CPU_DESCRIPTOR_HANDLE, to: f32) void {
            w.list.ClearDepthStencilView(at, .{ .D3D12_CLEAR_FLAG_DEPTH = true }, to, 0, 0, null);
            w.move(t, 0, depth_write, reading);
        }
    };
    const w: Work = try .init(&g);
    defer w.deinit();
    Turn.clear(w, depth, written, 0.5);
    try w.run(&g);
    try testing.expect(try d.uses.take(null, g.device, .{}));
    for (0..3) |i| {
        try check(w.allocator.Reset());
        try check(w.list.Reset(w.allocator, null));
        if (i == 1) {
            // Its own pass, before the one of the second depth
            var black = [4]f32{ 0, 0, 0, 1 };
            w.list.ClearRenderTargetView(apart, &black[0], 0, null);
            w.move(depth, 0, reading, depth_write);
            Turn.clear(w, depth, written, 0.25);
        } else {
            var port: D.D3D12_VIEWPORT = .{ .Width = 8, .Height = 8, .MaxDepth = 1 };
            w.list.RSSetViewports(1, &port);
            var all: os.sys.Win32.Foundation.RECT = .{ .right = 8, .bottom = 8 };
            w.list.RSSetScissorRects(1, &all);
            w.list.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            w.list.SetGraphicsRootSignature(x.root);
            w.list.SetPipelineState(state);
            w.list.OMSetRenderTargets(1, &color, os.sys.of(false), &tested);
            w.list.DrawInstanced(3, 1, 0, 0);
        }
        try w.run(&g);
    }
    d.step(c.device, c.queue);
    const f = d.uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(3, f.passes.len);
    try testing.expectEqual(f.copyAfter(0, @intFromPtr(depth)), f.copyAfter(1, @intFromPtr(depth)));
    var copies = try d.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 0, 2 }, [_]f32{ 0.5, 0.25 }) |pass, wanted| try testing.expectEqual(@as(u32, @bitCast(wanted)), try left(g.device, &copies, f, pass, @intFromPtr(depth)));
}

/// That each of a frame's three copies has so many holders, once the GPU's done.
fn checkCopies(g: *Game, holders: u32) !void {
    g.waitIdle();
    g.observer.d3d12.uses.taking.endFrame();
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    try g.device.step();
    try testing.expectEqual(3, g.device.shares.all.items.len);
    for (g.device.shares.all.items) |o| try testing.expectEqual(holders, o.it.refs.holders());
}

test "a D3D12 frame's draws are known for every pixel they wrote, and are drawn as they'd be" {
    for ([_]bool{ false, true }) |on_other| {
        errdefer std.debug.print("on another queue: {}\n", .{on_other});
        try trySpots(on_other);
    }
}

/// Holds back the queue that shows frames for a while.
const Late = struct {
    fence: *D.ID3D12Fence,
    thread: os.thread.Thread,

    fn start(l: *Late, g: *Game) !void {
        var out: *anyopaque = undefined;
        try check(g.chain.device.CreateFence(0, .{}, @constCast(&D.ID3D12Fence.IID), &out));
        l.fence = @ptrCast(@alignCast(out));
        errdefer com.release(l.fence);
        l.thread = try os.thread.spawn("test", l, run);
        errdefer l.thread.join();
        try check(g.chain.queue.Wait(l.fence, 1));
    }

    fn run(l: *Late) void {
        os.thread.sleepMs(100);
        _ = l.fence.Signal(1);
    }

    fn end(l: *Late) void {
        l.thread.join();
        com.release(l.fence);
    }
};

fn trySpots(on_other: bool) !void {
    const sys = os.sys;
    var g: Game = try .init();
    if (on_other) try g.drawElsewhere();
    defer g.deinit();
    const d = &g.observer.d3d12;
    const c = &g.chain;
    var x: Drawing = try .init(&g, "RootConstants(num32BitConstants = 2, b0), DescriptorTable(SRV(t0))", "float4 main() : SV_Target { return 1; }");
    defer x.deinit();
    defer com.release(x.root);
    const second = try compile("cbuffer c : register(b0) { float a; float b; } Texture2D t : register(t0); float4 main(float4 p : SV_Position) : SV_Target1 { if (p.x > 40) discard; return float4(a, b, t.Load(0).r, 1); }", "ps_5_0");
    defer com.release(second);
    const only_depth = try compile("void main(float4 p : SV_Position) { if (p.y > 2) discard; }", "ps_5_0");
    defer com.release(only_depth);
    // It has a root of its own, which the game sets before it draws and uses after
    const computes = try compile("cbuffer c : register(b0) { float a; float b; } RWTexture2D<float4> o : register(u0); [RootSignature(\"RootConstants(num32BitConstants = 2, b0), DescriptorTable(UAV(u0))\")] [numthreads(8, 8, 1)] void main(uint3 at : SV_DispatchThreadID) { o[at.xy] = float4(b, a, 0, 1); }", "cs_5_0");
    defer com.release(computes);
    var out: *anyopaque = undefined;
    try check(c.device.CreateRootSignature(0, computes.GetBufferPointer().?, computes.GetBufferSize(), @constCast(&D.ID3D12RootSignature.IID), &out));
    const compute_root: *D.ID3D12RootSignature = @ptrCast(@alignCast(out));
    defer com.release(compute_root);
    var compute_desc: D.D3D12_COMPUTE_PIPELINE_STATE_DESC = .{ .pRootSignature = compute_root, .CS = .{ .pShaderBytecode = computes.GetBufferPointer(), .BytecodeLength = computes.GetBufferSize() } };
    try check(c.device.CreateComputePipelineState(&compute_desc, @constCast(&D.ID3D12PipelineState.IID), &out));
    const computing: *D.ID3D12PipelineState = @ptrCast(@alignCast(out));
    defer com.release(computing);

    const unordered: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_UNORDERED_ACCESS = true };
    const red = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true }, target);
    defer com.release(red);
    const computed = try g.texture(.DXGI_FORMAT_R8G8B8A8_UNORM, 1, .{ .D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS = true }, unordered);
    defer com.release(computed);
    const heap = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 2, true);
    defer com.release(heap);
    const step = c.device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
    const shown = heap.GetCPUDescriptorHandleForHeapStart();
    c.device.CreateShaderResourceView(red, null, shown);
    c.device.CreateUnorderedAccessView(computed, null, null, .{ .ptr = shown.ptr + step });
    const targets = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 3, false);
    defer com.release(targets);
    const first = targets.GetCPUDescriptorHandleForHeapStart();
    const apart = c.device.GetDescriptorHandleIncrementSize(.D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
    const red_view: D.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = first.ptr + 2 * apart };
    c.device.CreateRenderTargetView(red, null, red_view);
    const depths = try g.heapOf(.D3D12_DESCRIPTOR_HEAP_TYPE_DSV, 1, false);
    defer com.release(depths);

    // 70 across takes two tiles
    for ([_]struct { u32, bool }{ .{ 1, false }, .{ 1, true }, .{ 4, false }, .{ 4, true } }) |how| {
        const samples, const in_pass = how;
        errdefer std.debug.print("{d} samples, in a render pass: {}\n", .{ samples, in_pass });
        var on: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
        var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = 70, .Height = 6, .DepthOrArraySize = 1, .MipLevels = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = samples }, .Flags = .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true } };
        var textures: [2]*D.ID3D12Resource = undefined;
        for (&textures, 0..) |*to, i| {
            try check(c.device.CreateCommittedResource(&on, .{}, &desc, target, null, @constCast(&D.ID3D12Resource.IID), &out));
            to.* = @ptrCast(@alignCast(out));
            c.device.CreateRenderTargetView(to.*, null, .{ .ptr = first.ptr + i * apart });
        }
        defer for (textures) |t| com.release(t);
        desc.SampleDesc.Count = 1;
        const resolved: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_RESOLVE_DEST = true };
        try check(c.device.CreateCommittedResource(&on, .{}, &desc, resolved, null, @constCast(&D.ID3D12Resource.IID), &out));
        const whole: *D.ID3D12Resource = @ptrCast(@alignCast(out));
        defer com.release(whole);
        desc.SampleDesc.Count = samples;
        desc.Format = .DXGI_FORMAT_D24_UNORM_S8_UINT;
        desc.Flags = .{ .D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = true };
        try check(c.device.CreateCommittedResource(&on, .{}, &desc, depth_write, null, @constCast(&D.ID3D12Resource.IID), &out));
        const held: *D.ID3D12Resource = @ptrCast(@alignCast(out));
        defer com.release(held);
        var depth = depths.GetCPUDescriptorHandleForHeapStart();
        c.device.CreateDepthStencilView(held, null, depth);

        var states: [4]*D.ID3D12PipelineState = undefined;
        var count: usize = 0;
        defer for (states[0..count]) |one| com.release(one);
        const face: D.D3D12_DEPTH_STENCILOP_DESC = .{ .StencilFailOp = .D3D12_STENCIL_OP_KEEP, .StencilDepthFailOp = .D3D12_STENCIL_OP_KEEP, .StencilPassOp = .D3D12_STENCIL_OP_KEEP, .StencilFunc = .D3D12_COMPARISON_FUNC_EQUAL };
        for ([_]?*os.sys.Win32.Graphics.Direct3D.ID3DBlob{ only_depth, second, null }) |ps| {
            var its = x.desc;
            its.PS = if (ps) |p| .{ .pShaderBytecode = p.GetBufferPointer(), .BytecodeLength = p.GetBufferSize() } else .{};
            its.SampleDesc.Count = samples;
            its.DSVFormat = .DXGI_FORMAT_D24_UNORM_S8_UINT;
            its.DepthStencilState = .{ .DepthEnable = sys.of(true), .DepthWriteMask = .D3D12_DEPTH_WRITE_MASK_ALL, .DepthFunc = .D3D12_COMPARISON_FUNC_LESS, .StencilEnable = sys.of(true), .StencilReadMask = 0xFF, .StencilWriteMask = 0xFF, .FrontFace = face, .BackFace = face };
            its.NumRenderTargets = if (ps == only_depth and !in_pass) 0 else 2;
            its.RTVFormats = @splat(.DXGI_FORMAT_UNKNOWN);
            for (its.RTVFormats[0..its.NumRenderTargets]) |*f| f.* = .DXGI_FORMAT_R8G8B8A8_UNORM;
            for (its.BlendState.RenderTarget[0..2]) |*b| b.RenderTargetWriteMask = 15;
            its.BlendState.IndependentBlendEnable = sys.of(true);
            try check(c.device.CreateGraphicsPipelineState(&its, @constCast(&D.ID3D12PipelineState.IID), &out));
            states[count] = @ptrCast(@alignCast(out));
            count += 1;
        }
        // From a stream that leaves out how it blends and tests
        {
            const T = D.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE;
            const Piece = struct {
                fn Of(comptime V: type) type {
                    return extern struct { kind: T align(@alignOf(*anyopaque)), it: V };
                }
            }.Of;
            const Stream = extern struct {
                root: Piece(?*D.ID3D12RootSignature),
                vs: Piece(D.D3D12_SHADER_BYTECODE),
                ps: Piece(D.D3D12_SHADER_BYTECODE),
                formats: Piece(D.D3D12_RT_FORMAT_ARRAY),
                depth: Piece(FORMAT),
                samples: Piece(os.sys.Win32.Graphics.Dxgi.Common.DXGI_SAMPLE_DESC),
            };
            var formats: D.D3D12_RT_FORMAT_ARRAY = .{ .NumRenderTargets = 2 };
            for (formats.RTFormats[0..2]) |*f| f.* = .DXGI_FORMAT_R8G8B8A8_UNORM;
            var stream: Stream = .{
                .root = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE, .it = x.root },
                .vs = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS, .it = x.desc.VS },
                .ps = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS, .it = x.desc.PS },
                .formats = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS, .it = formats },
                .depth = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL_FORMAT, .it = .DXGI_FORMAT_D24_UNORM_S8_UINT },
                .samples = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_DESC, .it = .{ .Count = samples } },
            };
            var made: D.D3D12_PIPELINE_STATE_STREAM_DESC = .{ .SizeInBytes = @sizeOf(Stream), .pPipelineStateSubobjectStream = &stream };
            const newer = com.query(D.ID3D12Device2, c.device).?;
            defer com.release(newer);
            try check(newer.CreatePipelineState(&made, @constCast(&D.ID3D12PipelineState.IID), &out));
            states[count] = @ptrCast(@alignCast(out));
            count += 1;
        }

        // What empties the lists runs late
        var late: Late = undefined;
        if (on_other) try late.start(&g);
        defer if (on_other) late.end();
        try testing.expect(try d.uses.take(null, g.device, .{ .pictures = false, .spots = true }));
        while (d.uses.taking.isOn()) {
            const w: Work = try .init(&g);
            defer w.deinit();
            const l = w.list;
            var color: [4]f32 = .{ 1, 0, 0, 1 };
            l.ClearRenderTargetView(red_view, &color[0], 0, null);
            w.move(red, 0, target, pixel);
            color = .{ 0, 0, 0, 1 };
            for (0..2) |i| l.ClearRenderTargetView(.{ .ptr = first.ptr + i * apart }, &color[0], 0, null);
            var its_heap = heap;
            l.SetDescriptorHeaps(1, &its_heap);
            const shaders = heap.GetGPUDescriptorHandleForHeapStart();
            l.SetComputeRootSignature(compute_root);
            var numbers = [_]f32{ 0.2, 0.4 };
            l.SetComputeRoot32BitConstants(0, 2, &numbers, 0);
            l.SetComputeRootDescriptorTable(1, .{ .ptr = shaders.ptr + step });
            l.SetGraphicsRootSignature(x.root);
            numbers = .{ 0.6, 0.8 };
            l.SetGraphicsRoot32BitConstants(0, 1, &numbers, 0);
            l.SetGraphicsRoot32BitConstant(0, @bitCast(numbers[1]), 1);
            l.SetGraphicsRootDescriptorTable(1, shaders);
            l.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            var all: sys.Win32.Foundation.RECT = .{ .right = 70, .bottom = 6 };
            l.RSSetScissorRects(1, &all);
            l.OMSetStencilRef(7);
            const passes = com.query(D.ID3D12GraphicsCommandList4, l).?;
            defer com.release(passes);
            if (in_pass) {
                var part: D.D3D12_RENDER_PASS_ENDING_ACCESS_RESOLVE_SUBRESOURCE_PARAMETERS = .{ .SrcRect = all };
                var into: [2]D.D3D12_RENDER_PASS_RENDER_TARGET_DESC = undefined;
                for (&into, 0..) |*t, i| t.* = .{ .cpuDescriptor = .{ .ptr = first.ptr + i * apart }, .BeginningAccess = .{ .Type = .D3D12_RENDER_PASS_BEGINNING_ACCESS_TYPE_PRESERVE }, .EndingAccess = .{ .Type = .D3D12_RENDER_PASS_ENDING_ACCESS_TYPE_PRESERVE } };
                if (samples > 1) into[1].EndingAccess = .{ .Type = .D3D12_RENDER_PASS_ENDING_ACCESS_TYPE_RESOLVE, .Anonymous = .{ .Resolve = .{ .pSrcResource = textures[1], .pDstResource = whole, .SubresourceCount = 1, .pSubresourceParameters = &part, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ResolveMode = .D3D12_RESOLVE_MODE_AVERAGE, .PreserveResolveSource = sys.of(true) } } };
                const clear: D.D3D12_RENDER_PASS_BEGINNING_ACCESS = .{ .Type = .D3D12_RENDER_PASS_BEGINNING_ACCESS_TYPE_CLEAR, .Anonymous = .{ .Clear = .{ .ClearValue = .{ .Format = .DXGI_FORMAT_D24_UNORM_S8_UINT, .Anonymous = .{ .DepthStencil = .{ .Depth = 1, .Stencil = 7 } } } } } };
                const stays: D.D3D12_RENDER_PASS_ENDING_ACCESS = .{ .Type = .D3D12_RENDER_PASS_ENDING_ACCESS_TYPE_PRESERVE };
                var tested: D.D3D12_RENDER_PASS_DEPTH_STENCIL_DESC = .{ .cpuDescriptor = depth, .DepthBeginningAccess = clear, .StencilBeginningAccess = clear, .DepthEndingAccess = stays, .StencilEndingAccess = stays };
                passes.BeginRenderPass(2, &into[0], &tested, .{});
                try testing.expectEqual(1, d.uses.passes.load(.monotonic));
            } else {
                l.ClearDepthStencilView(depth, .{ .D3D12_CLEAR_FLAG_DEPTH = true, .D3D12_CLEAR_FLAG_STENCIL = true }, 1, 7, 0, null);
                l.OMSetRenderTargets(0, null, sys.of(false), &depth);
            }
            // Only the depth of the top two rows. Then behind those, in front with no pixel shader, and as near.
            for (states, [_]f32{ 0.5, 0.75, 0.25, 0.25 }, 0..) |state, near, i| {
                var port: D.D3D12_VIEWPORT = .{ .Width = 70, .Height = 6, .MinDepth = near, .MaxDepth = near };
                l.RSSetViewports(1, &port);
                if (i == 1 and !in_pass) {
                    var into = first;
                    l.OMSetRenderTargets(2, &into, sys.of(true), &depth);
                    // The game can have another there from here
                    c.device.CreateRenderTargetView(red, null, first);
                }
                l.SetPipelineState(state);
                l.DrawInstanced(3, 1, 0, 0);
            }
            if (in_pass) passes.EndRenderPass();
            try testing.expectEqual(0, d.uses.passes.load(.monotonic));
            l.SetPipelineState(computing);
            l.Dispatch(1, 1, 1);
            w.move(red, 0, pixel, target);
            try w.run(&g);
            c.device.CreateRenderTargetView(textures[0], null, first);
            d.step(c.device, c.queue);
        }
        const f = d.uses.taking.taken().?;
        defer f.destroy();
        try f.finish(&.{});
        const lists = d.uses.taking.takeLists().?;
        defer lists.release();

        // The game's own came out as they would have
        const got = try g.read(computed, .{});
        defer testing.allocator.free(got.pixels);
        try testing.expectEqual([4]u8{ 102, 51, 0, 255 }, got.pixels[0..4].*);
        if (samples == 1 or in_pass) {
            const pixels = try g.read(if (samples == 1) textures[1] else whole, .{});
            defer testing.allocator.free(pixels.pixels);
            for ([_]struct { usize, [4]u8 }{ .{ 39, .{ 0, 0, 0, 255 } }, .{ 2 * 70 + 39, .{ 153, 204, 255, 255 } }, .{ 2 * 70 + 41, .{ 0, 0, 0, 255 } } }) |at| try testing.expectEqual(at[1], pixels.pixels[at[0] * 4 ..][0..4].*);
        }

        // Blocks of the first two, and tiles of the third
        try expectSpots(g.device, lists, f, .{ 70, 6 }, &.{ .{ 0, 0 }, .{ 39, 1 }, .{ 39, 2 }, .{ 40, 5 }, .{ 69, 5 }, .{ 70, 0 }, .{ 0, 6 } }, &.{
            &.{ true, true, false, false, false, false, false },
            &.{ false, false, true, false, false, false, false },
            &.{ true, true, true, true, true, false, false },
            &.{ false, false, false, false, false, false, false },
        }, 9 + 10 + 2);
    }
}
