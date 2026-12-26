//! What's recorded of D3D10 devices of our own, as if they were a game's.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const devices = @import("lib_devices");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const left = @import("../left.zig");
const Observer = root.Observer;
const Replaced = root.Replaced;
const W = @import("wraith").Wraith;

const testing = std.testing;
const com = os.com;
const sys = os.sys;
const D = sys.Win32.Graphics.Direct3D10;
const Fxc = sys.Win32.Graphics.Direct3D.Fxc;
const Blob = sys.Win32.Graphics.Direct3D.ID3DBlob;

const color: u32 = 0xFF302010;
const magenta: u32 = 0xFFFF00FF;
const cleared: u32 = 0xFF00FF00;

/// A triangle over all of the frame, whose pixels are its texture's.
const Game = struct {
    chain: devices.d3d10.SwapChain,
    observer: *Observer,
    arena: std.heap.ArenaAllocator,
    texture: *D.ID3D10Texture2D,
    view: *D.ID3D10ShaderResourceView,
    vs: *D.ID3D10VertexShader,
    ps: *D.ID3D10PixelShader,

    fn init() !Game {
        const chain: devices.d3d10.SwapChain = try .create();
        const observer: *Observer = try .create(testing.allocator);
        return of(chain, observer);
    }

    /// With Wraith there before its device, which makes that a 10.1 one.
    fn initEarly() !Game {
        // Loads D3D10
        const first: devices.d3d10.SwapChain = try .create();
        defer first.destroy();
        const observer: *Observer = try .create(testing.allocator);
        return of(try .create(), observer);
    }

    fn of(chain: devices.d3d10.SwapChain, observer: *Observer) !Game {
        observer.d3d10.step(chain.device, chain.device);
        var g: Game = .{ .chain = chain, .observer = observer, .arena = .init(testing.allocator), .texture = undefined, .view = undefined, .vs = undefined, .ps = undefined };
        g.texture = try g.made(0x8, &color);
        try check(chain.device.CreateShaderResourceView(@ptrCast(g.texture), null, @ptrCast(&g.view)));
        const vertex = try compile("float4 main(uint i : SV_VertexID) : SV_Position { return float4(i == 1 ? 3 : -1, i == 2 ? -3 : 1, 0, 1); }", "vs_4_0");
        defer com.release(vertex);
        try check(chain.device.CreateVertexShader(vertex.GetBufferPointer().?, vertex.GetBufferSize(), @ptrCast(&g.vs)));
        const pixel = try compile("Texture2D t : register(t1); float4 main() : SV_Target { return t.Load(0); }", "ps_4_0");
        defer com.release(pixel);
        try check(chain.device.CreatePixelShader(pixel.GetBufferPointer().?, pixel.GetBufferSize(), @ptrCast(&g.ps)));
        return g;
    }

    fn deinit(g: *Game) void {
        root.mark(null);
        root.counting.store(false, .monotonic);
        g.chain.device.ClearState();
        for ([_]*D.ID3D10DeviceChild{ @ptrCast(g.view), @ptrCast(g.texture), @ptrCast(g.vs), @ptrCast(g.ps) }) |x| com.release(x);
        if (!g.observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
        g.chain.destroy();
        g.arena.deinit();
    }

    fn step(g: *Game) void {
        g.observer.d3d10.step(g.chain.device, g.chain.device);
    }

    fn made(g: *const Game, binds: u32, first: ?*const u32) !*D.ID3D10Texture2D {
        var desc: D.D3D10_TEXTURE2D_DESC = .{ .Width = 1, .Height = 1, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = binds };
        var data: D.D3D10_SUBRESOURCE_DATA = .{ .SysMemPitch = 4 };
        if (first) |x| data.pSysMem = @constCast(x);
        var t: *D.ID3D10Texture2D = undefined;
        try check(g.chain.device.CreateTexture2D(&desc, if (first != null) &data else null, &t));
        return t;
    }

    fn seen(g: *Game, object: anytype) !W.SeenTexture {
        for (try g.observer.d3d10.seen.list(g.arena.allocator())) |t| if (t.handle == @intFromPtr(object)) return t;
        return error.NotSeen;
    }

    fn shader(g: *Game, object: anytype) !W.SeenShader {
        for (try g.observer.d3d10.listShaders(g.arena.allocator())) |s| if (s.handle == @intFromPtr(object)) return s;
        return error.NotSeen;
    }

    fn bind(g: *Game) void {
        const d = g.chain.device;
        var view: ?*D.ID3D10ShaderResourceView = g.view;
        d.VSSetShader(g.vs);
        d.PSSetShader(g.ps);
        d.PSSetShaderResources(1, 1, @ptrCast(&view));
        d.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    }

    /// Into the frame, and gives a pixel of it.
    fn drawn(g: *Game) !u32 {
        const c = &g.chain;
        try c.paint(.{ 0, 1, 0, 1 });
        var out: *anyopaque = undefined;
        try check(c.swap_chain.GetBuffer(0, @constCast(&D.ID3D10Texture2D.IID), &out));
        const back: *D.ID3D10Resource = @ptrCast(@alignCast(out));
        defer com.release(back);
        var target: ?*D.ID3D10RenderTargetView = null;
        try check(c.device.CreateRenderTargetView(back, null, @ptrCast(&target)));
        defer com.release(target.?);
        var port: D.D3D10_VIEWPORT = .{ .Width = 64, .Height = 64, .MaxDepth = 1 };
        c.device.OMSetRenderTargets(1, @ptrCast(&target), null);
        c.device.RSSetViewports(1, @ptrCast(&port));
        c.device.Draw(3, 0);
        const shot = try c.read(testing.allocator);
        defer testing.allocator.free(shot);
        return std.mem.readInt(u32, shot[4..8], .little);
    }
};

fn check(hr: sys.Win32.Foundation.HRESULT) !void {
    if (!com.ok(hr)) return error.D3D10Failed;
}

fn compile(code: []const u8, profile: [*:0]const u8) !*Blob {
    var out: *Blob = undefined;
    try check(Fxc.D3DCompile(@constCast(code.ptr), code.len, null, null, null, "main", profile, 0, 0, @ptrCast(&out), null));
    return out;
}

test "D3D10's textures and shaders are listed until they're freed, with how often draws have them" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d10;
    const brief = try g.made(0x28, null);
    try testing.expect((try g.seen(brief)).target);
    com.release(brief);
    try testing.expectError(error.NotSeen, g.seen(brief));
    try testing.expectEqualStrings("R8G8B8A8_UNORM", (try g.seen(g.texture)).format.slice());
    const code = d.findCode((try g.shader(g.ps)).hash).?;
    try testing.expectEqual((try g.shader(g.ps)).length, code.bytes.len);
    code.drop();

    root.counting.store(true, .monotonic);
    g.bind();
    // D3D10 has other functions once it's drawn, which are found at the next frame
    _ = try g.drawn();
    g.step();
    g.chain.device.UpdateSubresource(@ptrCast(g.texture), 0, null, @constCast(&color), 4, 0);
    try testing.expectEqual(color, try g.drawn());
    g.step();
    try testing.expectEqual(1, d.uses.last_draws.load(.monotonic));
    const t = try g.seen(g.texture);
    try testing.expectEqual([3]u32{ 2, 1, 1 }, [3]u32{ t.writes, t.uses, t.draws.get().? });
    for ([_]W.SeenShader{ try g.shader(g.vs), try g.shader(g.ps) }) |s| try testing.expectEqual([2]u32{ 1, 1 }, [2]u32{ s.uses, s.draws.get().? });
}

test "a marked D3D10 texture or shader is drawn flat, or not at all, and a replaced one as ours, though it was bound before" {
    var g: Game = try .init();
    defer g.deinit();
    // Never again after this
    g.bind();
    const replaced = &g.observer.d3d10.seen.replaced;
    var one: ?*Replaced.One = null;
    const texture: root.Marked = .{ .what = .texture, .handle = @intFromPtr(g.texture), .how = .highlight };
    const shader: root.Marked = .{ .handle = @intFromPtr(g.vs), .how = .highlight };
    for ([_]struct { ?root.Marked, u32, bool }{
        .{ null, color, false },
        .{ texture, magenta, false },
        .{ .{ .what = .texture, .handle = texture.handle, .how = .hide }, cleared, false },
        .{ shader, magenta, false },
        .{ .{ .handle = shader.handle, .how = .hide }, cleared, false },
        .{ null, 0xFF605040, true },
        .{ texture, magenta, true },
        .{ null, color, false },
    }) |x| {
        errdefer std.debug.print("marked as {any}, replaced {}\n", .{ x[0], x[2] });
        root.mark(x[0]);
        if (x[2] != (one != null)) {
            if (one) |was| replaced.remove(was);
            one = null;
            if (x[2]) {
                const source: *Replaced.Source = try .create(testing.allocator, .{ .format = .r8g8b8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = try testing.allocator.dupe(u8, &.{ 0x40, 0x50, 0x60, 0xFF }) });
                defer source.release();
                one = try replaced.add(@intFromPtr(g.texture), source);
            }
        }
        g.step();
        try testing.expectEqual(x[1], try g.drawn());
        var now: ?*D.ID3D10PixelShader = null;
        g.chain.device.PSGetShader(@ptrCast(&now));
        defer com.release(now.?);
        try testing.expectEqual(g.ps, now.?);
    }
    // Ours is let go of once the game binds its own again
    const again = &g.observer.d3d10.swaps.again;
    try testing.expectEqual(1, again.items.len);
    g.bind();
    g.step();
    try testing.expectEqual(0, again.items.len);
}

test "a D3D10 device is known as it's made" {
    const make = os.module.lazy("d3d10.dll", "D3D10CreateDevice", D.D3D10CreateDevice_fn) orelse return error.SkipZigTest;
    const observer: *Observer = try .create(testing.allocator);
    defer if (!observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
    var device: *D.ID3D10Device = undefined;
    try check(make(null, .D3D10_DRIVER_TYPE_WARP, sys.none(sys.Win32.Foundation.HMODULE), 0, D.D3D10_SDK_VERSION, @ptrCast(&device)));
    defer com.release(device);
    const seen = &observer.d3d10.seen;
    try testing.expect(seen.saw_device.load(.monotonic));
    const as_10_1 = os.com.query(D.ID3D10Device1, device) orelse return error.NoDevice1;
    defer com.release(as_10_1);
    try testing.expectEqual(.D3D10_FEATURE_LEVEL_10_1, as_10_1.GetFeatureLevel());
    const make1 = os.module.lazy("d3d10_1.dll", "D3D10CreateDevice1", D.D3D10CreateDevice1_fn) orelse return error.SkipZigTest;
    observer.d3d10.find(os.module.findBase("d3d10_1.dll").?);
    var asked: *D.ID3D10Device1 = undefined;
    try check(make1(null, .D3D10_DRIVER_TYPE_WARP, sys.none(sys.Win32.Foundation.HMODULE), 0, .D3D10_FEATURE_LEVEL_10_0, 0x20, @ptrCast(&asked)));
    defer com.release(asked);
    try testing.expectEqual(.D3D10_FEATURE_LEVEL_10_1, asked.GetFeatureLevel());
    var desc: D.D3D10_TEXTURE1D_DESC = .{ .Width = 16, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8_UNORM, .BindFlags = 0x8 };
    var t: *D.ID3D10Texture1D = undefined;
    try check(device.CreateTexture1D(&desc, null, &t));
    try testing.expectEqual(.line, seen.describe(@intFromPtr(t)).?[0].shape);
    com.release(t);
    try testing.expect(!seen.knows(@intFromPtr(t)));
}

test "a D3D10 frame's commands, and how long they took" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d10;
    const device = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .d3d10 = g.chain.handles() }));
    defer device.release();
    const clock = try gpu.Clock.create(device);
    defer {
        d.uses.dropClock();
        clock.destroy();
    }
    const into = try g.made(0x28, null);
    defer com.release(into);
    var target: ?*D.ID3D10RenderTargetView = null;
    try check(g.chain.device.CreateRenderTargetView(@ptrCast(into), null, @ptrCast(&target)));
    defer com.release(target.?);
    var blend: D.D3D10_BLEND_DESC = .{ .SrcBlend = .D3D10_BLEND_ONE, .DestBlend = .D3D10_BLEND_ONE, .BlendOp = .D3D10_BLEND_OP_ADD, .SrcBlendAlpha = .D3D10_BLEND_ONE, .DestBlendAlpha = .D3D10_BLEND_ONE, .BlendOpAlpha = .D3D10_BLEND_OP_ADD, .RenderTargetWriteMask = @splat(0xF) };
    blend.BlendEnable[0] = sys.of(true);
    var blends: *D.ID3D10BlendState = undefined;
    try check(g.chain.device.CreateBlendState(&blend, &blends));
    defer com.release(blends);

    try testing.expect(try d.uses.take(clock.d3d11, null, .{}));
    const c = g.chain.device;
    g.bind();
    var black: [4]f32 = @splat(0);
    c.ClearRenderTargetView(target.?, &black[0]);
    var port: D.D3D10_VIEWPORT = .{ .Width = 1, .Height = 1, .MaxDepth = 1 };
    c.OMSetRenderTargets(1, @ptrCast(&target), null);
    c.RSSetViewports(1, @ptrCast(&port));
    c.OMSetBlendState(blends, &black[0], 0xFFFF_FFFF);
    c.DrawInstanced(3, 2, 0, 0);
    c.CopyResource(@ptrCast(into), @ptrCast(g.texture));
    g.step();

    const f = d.uses.taking.taken().?;
    defer f.destroy();
    const marks = try f.marks(testing.allocator);
    defer testing.allocator.free(marks);
    const times = try clock.read(marks);
    defer times.drop();
    try testing.expect(times.wait(5000));
    const told = try times.get(testing.allocator);
    defer testing.allocator.free(told);
    try f.finish(told);
    try device.step();
    var kinds: [3]W.DrawnKind = undefined;
    try testing.expectEqual(kinds.len, f.given.len);
    for (&kinds, f.given) |*k, one| k.* = one.kind;
    try testing.expectEqualSlices(W.DrawnKind, &.{ .clear, .draw, .copy }, &kinds);
    const pass = f.passes[0];
    try testing.expect(pass.nanos.get() != null);
    try testing.expectEqual(@intFromPtr(into), pass.targets.slice()[0].handle);
    const command = &f.commands.items[1];
    try testing.expectEqual([2]u32{ 3, 2 }, [2]u32{ f.given[1].count, f.given[1].instances });
    try testing.expectEqual(@intFromPtr(g.ps), f.given[1].pipeline);
    try testing.expectEqual(1, command.textures.count);
    const read = f.textures.items[command.textures.first];
    try testing.expectEqual(@intFromPtr(g.texture), read.handle);
    try testing.expectEqual(1, read.register);
    try testing.expectEqual(W.DrawState{ .cull = .back, .depth = .from(.less), .writesDepth = true, .blends = true }, command.state.?);
}

test "what a D3D10 texture has as each pass that draws into it ends" {
    var g: Game = try .init();
    defer g.deinit();
    const uses = &g.observer.d3d10.uses;
    const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .d3d10 = g.chain.handles() }));
    defer made.release();
    const device = made.d3d11;
    const into = try g.made(0x20, null);
    defer com.release(into);
    const other = try g.made(0x20, null);
    defer com.release(other);
    var targets: [2]?*D.ID3D10RenderTargetView = @splat(null);
    for (&targets, [_]*D.ID3D10Texture2D{ into, other }) |*to, t| try check(g.chain.device.CreateRenderTargetView(@ptrCast(t), null, @ptrCast(to)));
    defer for (targets) |t| com.release(t.?);
    // It has other functions once it's drawn
    g.bind();
    _ = try g.drawn();
    g.step();
    try testing.expect(try uses.take(null, device, .{}));
    while (uses.taking.isOn()) {
        for ([_][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } }, [_]usize{ 0, 1, 0 }) |given, i| {
            var with = given;
            g.chain.device.ClearRenderTargetView(targets[i].?, &with[0]);
        }
        g.step();
    }
    const f = uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(3, f.passes.len);
    var copies = try uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]u32{ 0xFF0000FF, 0xFF00FF00, 0xFFFF0000 }, [_]*D.ID3D10Texture2D{ into, other, into }, 0..) |x, t, pass| {
        try testing.expectEqual(x, try left.left(device, &copies, f, pass, @intFromPtr(t)));
    }
}

test "what a D3D10 texture has as each pass that copies into it ends" {
    var g: Game = try .init();
    defer g.deinit();
    const uses = &g.observer.d3d10.uses;
    const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .d3d10 = g.chain.handles() }));
    defer made.release();
    const device = made.d3d11;
    const from = try g.made(0x20, null);
    defer com.release(from);
    const into = try g.made(0x8, null);
    defer com.release(into);
    var target: *D.ID3D10RenderTargetView = undefined;
    try check(g.chain.device.CreateRenderTargetView(@ptrCast(from), null, @ptrCast(&target)));
    defer com.release(target);
    g.bind();
    _ = try g.drawn();
    g.step();
    try testing.expect(try uses.take(null, device, .{}));
    while (uses.taking.isOn()) {
        for ([_][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 } }) |given| {
            var with = given;
            g.chain.device.ClearRenderTargetView(target, &with[0]);
            g.chain.device.CopyResource(@ptrCast(into), @ptrCast(from));
        }
        g.step();
    }
    const f = uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(4, f.passes.len);
    var copies = try uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 1, 3 }, [_]u32{ 0xFF0000FF, 0xFF00FF00 }) |pass, x| try testing.expectEqual(x, try left.left(device, &copies, f, pass, @intFromPtr(into)));
}

test "which pixels each D3D10.0 draw writes" {
    var g: Game = try .init();
    defer g.deinit();
    try expectWrites(&g, false);
}

test "which pixels each draw writes on a device that's made a D3D10.1 one" {
    var g: Game = try .initEarly();
    defer g.deinit();
    try expectWrites(&g, true);
}

fn expectWrites(g: *Game, is_10_1: bool) !void {
    const uses = &g.observer.d3d10.uses;
    const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .d3d10 = g.chain.handles() }));
    defer made.release();
    const device = made.d3d11;
    const c = g.chain.device;
    var shaders: [4]?*D.ID3D10PixelShader = @splat(null);
    defer for (shaders) |one| if (one) |x| com.release(x);
    for ([_][]const u8{
        "float4 main() : SV_Target { return 1; }",
        "float4 main(float4 p : SV_Position) : SV_Target1 { if (p.x > 40) discard; return 0; }",
        "void main(float4 p : SV_Position) { if (p.y > 2) discard; }",
    }, shaders[0..3]) |code, *to| {
        const x = try compile(code, "ps_4_0");
        defer com.release(x);
        try check(c.CreatePixelShader(x.GetBufferPointer().?, x.GetBufferSize(), @ptrCast(to)));
    }
    var tests: D.D3D10_DEPTH_STENCIL_DESC = .{ .DepthEnable = sys.of(true), .DepthWriteMask = .D3D10_DEPTH_WRITE_MASK_ALL, .DepthFunc = .D3D10_COMPARISON_LESS };
    var state: *D.ID3D10DepthStencilState = undefined;
    try check(c.CreateDepthStencilState(&tests, &state));
    defer com.release(state);
    // It has other functions once it's drawn
    g.bind();
    _ = try g.drawn();
    g.step();

    // 70 across takes two tiles
    for ([_]u32{ 1, 4 }) |samples| {
        errdefer std.debug.print("{d} samples\n", .{samples});
        var desc: D.D3D10_TEXTURE2D_DESC = .{ .Width = 70, .Height = 6, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = samples }, .BindFlags = 0x20 };
        var targets: [2]?*D.ID3D10RenderTargetView = @splat(null);
        defer for (targets) |one| if (one) |x| com.release(x);
        for (&targets) |*to| {
            var texture: *D.ID3D10Texture2D = undefined;
            try check(c.CreateTexture2D(&desc, null, &texture));
            defer com.release(texture);
            try check(c.CreateRenderTargetView(@ptrCast(texture), null, @ptrCast(to)));
        }
        desc.Format = .DXGI_FORMAT_D24_UNORM_S8_UINT;
        desc.BindFlags = 0x40;
        var held: *D.ID3D10Texture2D = undefined;
        try check(c.CreateTexture2D(&desc, null, &held));
        defer com.release(held);
        var depth: *D.ID3D10DepthStencilView = undefined;
        try check(c.CreateDepthStencilView(@ptrCast(held), null, @ptrCast(&depth)));
        defer com.release(depth);
        try testing.expect(try uses.take(null, device, .{ .pictures = false, .spots = true }));
        while (uses.taking.isOn()) {
            c.ClearDepthStencilView(depth, 1, 1, 0);
            c.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            c.VSSetShader(g.vs);
            c.OMSetDepthStencilState(state, 0);
            // Only the depth, then behind that, then in front with no pixel shader, then as near
            for ([_]struct { f32, usize, u32 }{ .{ 0.5, 2, 0 }, .{ 0.75, 1, 2 }, .{ 0.25, 3, 2 }, .{ 0.25, 0, 2 } }) |x| {
                const at, const shader, const count = x;
                var port: D.D3D10_VIEWPORT = .{ .Width = 70, .Height = 6, .MinDepth = at, .MaxDepth = at };
                c.RSSetViewports(1, @ptrCast(&port));
                c.OMSetRenderTargets(count, if (count == 0) null else @ptrCast(&targets), depth);
                c.PSSetShader(shaders[shader]);
                c.Draw(3, 0);
                var now: ?*D.ID3D10PixelShader = null;
                c.PSGetShader(@ptrCast(&now));
                defer if (now) |one| com.release(one);
                try testing.expectEqual(shaders[shader], now);
            }
            var bound: [2]?*D.ID3D10RenderTargetView = @splat(null);
            c.OMGetRenderTargets(2, @ptrCast(&bound), null);
            defer for (bound) |one| if (one) |x| com.release(x);
            try testing.expectEqual(targets, bound);
            g.step();
        }
        const f = uses.taking.taken().?;
        defer f.destroy();
        try f.finish(&.{});
        const lists = uses.taking.takeLists() orelse return error.NoLists;
        defer lists.release();
        // D3D10.0 can't copy a multisampled depth, so its first can't be told
        const is_told = samples == 1 or is_10_1;
        const wanted = [_][]const bool{if (is_told) left.wrote[0] else &.{}} ++ left.wrote[1..].*;
        try left.expectSpots(device, lists, f, .{ 70, 6 }, &left.spots, &wanted, if (is_told) 9 + 10 + 2 else 10 + 2);
        c.ClearState();
    }
}
