//! What's recorded of devices of our own, as if they were a game's.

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
const D = sys.Win32.Graphics.Direct3D11;
const Fxc = sys.Win32.Graphics.Direct3D.Fxc;
const Blob = sys.Win32.Graphics.Direct3D.ID3DBlob;

const Game = struct {
    chain: devices.d3d11.SwapChain,
    observer: *Observer,
    arena: std.heap.ArenaAllocator,

    fn init() !Game {
        const chain: devices.d3d11.SwapChain = try .create();
        const observer: *Observer = try .create(testing.allocator);
        observer.d3d11.step(chain.device, chain.context);
        return .{ .chain = chain, .observer = observer, .arena = .init(testing.allocator) };
    }

    fn deinit(g: *Game) void {
        root.mark(null);
        root.counting.store(false, .monotonic);
        if (!g.observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
        g.chain.destroy();
        g.arena.deinit();
    }

    fn step(g: *Game) void {
        g.observer.d3d11.step(g.chain.device, g.chain.context);
    }

    fn texture(g: *Game, desc: D.D3D11_TEXTURE2D_DESC, first: ?*const anyopaque) !*D.ID3D11Texture2D {
        var d = desc;
        d.SampleDesc = .{ .Count = 1 };
        var data: D.D3D11_SUBRESOURCE_DATA = .{ .SysMemPitch = 4 * d.Width };
        if (first) |x| data.pSysMem = @constCast(x);
        var t: *D.ID3D11Texture2D = undefined;
        try check(g.chain.device.CreateTexture2D(&d, if (first != null) &data else null, &t));
        return t;
    }

    fn view(g: *Game, t: anytype) !*D.ID3D11ShaderResourceView {
        var v: *D.ID3D11ShaderResourceView = undefined;
        try check(g.chain.device.CreateShaderResourceView(@ptrCast(t), null, &v));
        return v;
    }

    fn target(g: *Game, t: anytype, level: u32) !*D.ID3D11RenderTargetView {
        var desc: D.D3D11_RENDER_TARGET_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D11_RTV_DIMENSION_TEXTURE2D, .Anonymous = .{ .Texture2D = .{ .MipSlice = level } } };
        var v: *D.ID3D11RenderTargetView = undefined;
        try check(g.chain.device.CreateRenderTargetView(@ptrCast(t), &desc, &v));
        return v;
    }

    fn vertexShader(g: *Game, code: []const u8) !*D.ID3D11VertexShader {
        const x = try compile(code, "vs_5_0");
        defer com.release(x);
        var s: *D.ID3D11VertexShader = undefined;
        try check(g.chain.device.CreateVertexShader(x.GetBufferPointer().?, x.GetBufferSize(), null, &s));
        return s;
    }

    fn pixelShader(g: *Game, code: []const u8) !*D.ID3D11PixelShader {
        const x = try compile(code, "ps_5_0");
        defer com.release(x);
        var s: *D.ID3D11PixelShader = undefined;
        try check(g.chain.device.CreatePixelShader(x.GetBufferPointer().?, x.GetBufferSize(), null, &s));
        return s;
    }

    fn computeShader(g: *Game, code: []const u8) !*D.ID3D11ComputeShader {
        const x = try compile(code, "cs_5_0");
        defer com.release(x);
        var s: *D.ID3D11ComputeShader = undefined;
        try check(g.chain.device.CreateComputeShader(x.GetBufferPointer().?, x.GetBufferSize(), null, &s));
        return s;
    }

    fn seen(g: *Game, object: anytype) !W.SeenTexture {
        for (try g.observer.d3d11.seen.list(g.arena.allocator())) |t| if (t.handle == @intFromPtr(object)) return t;
        return error.NotSeen;
    }

    fn shader(g: *Game, object: anytype) !W.SeenShader {
        for (try g.observer.d3d11.listShaders(g.arena.allocator())) |s| if (s.handle == @intFromPtr(object)) return s;
        return error.NotSeen;
    }

    /// Draws one triangle over all of the frame, and gives a pixel of it.
    fn drawn(g: *Game) !u32 {
        const c = &g.chain;
        try c.paint(.{ 0, 1, 0, 1 });
        const back = try gpu.d3d11.backOf(c.swap_chain);
        defer com.release(back);
        const into = try g.target(back, 0);
        defer com.release(into);
        var one: ?*D.ID3D11RenderTargetView = into;
        var port: D.D3D11_VIEWPORT = .{ .Width = 64, .Height = 64, .MaxDepth = 1 };
        c.context.OMSetRenderTargets(1, @ptrCast(&one), null);
        c.context.RSSetViewports(1, @ptrCast(&port));
        c.context.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        c.context.Draw(3, 0);
        const shot = try c.read(testing.allocator);
        defer testing.allocator.free(shot);
        return std.mem.readInt(u32, shot[4..8], .little);
    }
};

fn check(hr: sys.Win32.Foundation.HRESULT) !void {
    if (!com.ok(hr)) return error.D3D11Failed;
}

fn compile(code: []const u8, profile: [*:0]const u8) !*Blob {
    var out: *Blob = undefined;
    try check(Fxc.D3DCompile(@constCast(code.ptr), code.len, null, null, null, "main", profile, 0, 0, @ptrCast(&out), null));
    return out;
}

const whole = "float4 main(uint i : SV_VertexID) : SV_Position { return float4(i == 1 ? 3 : -1, i == 2 ? -3 : 1, 0, 1); }";
const plain: D.D3D11_TEXTURE2D_DESC = .{ .Width = 1, .Height = 1, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };

test "textures and shaders are listed until they're freed, with how often draws have them" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d11;
    const c = g.chain.context;
    const cube = try g.texture(.{ .Width = 16, .Height = 16, .MipLevels = 1, .ArraySize = 6, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true }, .MiscFlags = .{ .D3D11_RESOURCE_MISC_TEXTURECUBE = true } }, null);
    const made = try g.seen(cube);
    try testing.expectEqual(.cube, made.shape);
    try testing.expectEqual(6, made.layers);
    try testing.expectEqualStrings("R8G8B8A8_UNORM", made.format.slice());
    try testing.expect(made.target and made.writes == 0);
    // It's there for as long as it's held
    const held = d.seen.hold(@intFromPtr(cube)).?;
    com.release(cube);
    _ = try g.seen(cube);
    held.drop();
    try testing.expectError(error.NotSeen, g.seen(cube));
    try testing.expectEqual(null, d.seen.hold(@intFromPtr(cube)));

    const color: u32 = 0xFF302010;
    const read = try g.texture(plain, &color);
    defer com.release(read);
    const idle = try g.texture(plain, &color);
    defer com.release(idle);
    try testing.expectEqual(1, (try g.seen(read)).writes);
    // Only the second's register is in the shader
    var views = [_]?*D.ID3D11ShaderResourceView{ try g.view(idle), try g.view(read) };
    defer for (views) |v| com.release(v.?);
    const vs = try g.vertexShader(whole);
    defer com.release(vs);
    const ps = try g.pixelShader("Texture2D t : register(t1); float4 main() : SV_Target { return t.Load(0); }");
    try testing.expectEqual(.pixel, (try g.shader(ps)).stage.get());
    const code = d.findCode((try g.shader(ps)).hash).?;
    try testing.expectEqual((try g.shader(ps)).length, code.bytes.len);
    code.drop();

    root.counting.store(true, .monotonic);
    g.step();
    c.UpdateSubresource(@ptrCast(read), 0, null, @constCast(&color), 4, 0);
    // What's recorded on a deferred context counts too
    var deferred: *D.ID3D11DeviceContext = undefined;
    try check(g.chain.device.CreateDeferredContext(0, &deferred));
    for ([_]*D.ID3D11DeviceContext{ c, deferred }) |x| {
        x.VSSetShader(vs, null, 0);
        x.PSSetShader(ps, null, 0);
        x.PSSetShaderResources(0, 2, @ptrCast(&views));
        x.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        x.Draw(3, 0);
    }
    com.release(deferred);
    const cs = try g.computeShader("[numthreads(1, 1, 1)] void main() {}");
    defer com.release(cs);
    c.CSSetShader(cs, null, 0);
    c.Dispatch(1, 1, 1);
    g.step();
    try testing.expectEqual(2, d.uses.last_draws.load(.monotonic));
    try testing.expectEqual(1, d.uses.last_dispatches.load(.monotonic));
    const t = try g.seen(read);
    try testing.expectEqual([3]u32{ 2, 2, 2 }, [3]u32{ t.writes, t.uses, t.draws.get().? });
    try testing.expectEqual(0, t.idle.get());
    try testing.expectEqual(0, (try g.seen(idle)).uses);
    for ([_]W.SeenShader{ try g.shader(vs), try g.shader(ps) }) |s| try testing.expectEqual([2]u32{ 2, 2 }, [2]u32{ s.uses, s.draws.get().? });
    c.ClearState();
    try testing.expectEqual(0, ps.Release());
    // What was bound goes once that's been sent
    c.Flush();
    try testing.expectError(error.NotSeen, g.shader(ps));
}

test "D3D11 textures freed on another thread as notices come off are told once" {
    var g: Game = try .init();
    defer g.deinit();
    for (0..50) |_| {
        var all: [512]*D.ID3D11Texture2D = undefined;
        for (&all) |*t| t.* = try g.texture(plain, null);
        const thread = try std.Thread.spawn(.{}, struct {
            fn run(these: []const *D.ID3D11Texture2D) void {
                // From both ends, so some are reached together
                for (0..these.len / 2) |i| {
                    com.release(these[i]);
                    com.release(these[these.len - 1 - i]);
                }
            }
        }.run, .{&all});
        g.observer.d3d11.leave();
        thread.join();
        try testing.expectEqual(0, g.observer.d3d11.textures.watching.load(.acquire));
        g.observer.d3d11.enter();
    }
}

test "a D3D11 texture is known again after notices came off, and outlives them" {
    var g: Game = try .init();
    const t = try g.texture(plain, null);
    const d = &g.observer.d3d11;
    try testing.expect(d.seen.knows(@intFromPtr(t)));
    d.leave();
    try testing.expect(!d.seen.knows(@intFromPtr(t)));
    d.enter();
    try testing.expectEqual(@intFromPtr(t), d.seeResource(@ptrCast(t)));
    const brief = try g.texture(plain, null);
    d.leave();
    d.enter();
    _ = d.seeResource(@ptrCast(brief));
    com.release(brief);
    try testing.expect(!d.seen.knows(@intFromPtr(brief)));
    const device = g.chain.device;
    _ = device.AddRef();
    defer _ = device.Release();
    g.deinit();
    com.release(t);
}

test "a marked texture or shader is drawn flat, or not at all, and a replaced one as ours, though it was bound before" {
    var g: Game = try .init();
    defer g.deinit();
    const c = g.chain.context;
    const color: u32 = 0xFF302010;
    const t = try g.texture(plain, &color);
    defer com.release(t);
    var view: ?*D.ID3D11ShaderResourceView = try g.view(t);
    defer com.release(view.?);
    const vs = try g.vertexShader(whole);
    defer com.release(vs);
    const ps = try g.pixelShader("Texture2D t; float4 main() : SV_Target { return t.Load(0); }");
    defer com.release(ps);
    // Never again after this
    c.VSSetShader(vs, null, 0);
    c.PSSetShader(ps, null, 0);
    c.PSSetShaderResources(0, 1, @ptrCast(&view));

    const replaced = &g.observer.d3d11.seen.replaced;
    var one: ?*Replaced.One = null;
    const texture: root.Marked = .{ .what = .texture, .handle = @intFromPtr(t), .how = .highlight };
    const shader: root.Marked = .{ .handle = @intFromPtr(vs), .how = .highlight };
    const other: root.Marked = .{ .handle = 1, .how = .hide };
    const magenta = 0xFFFF00FF;
    const cleared = 0xFF00FF00;
    for ([_]struct { ?root.Marked, u32, bool }{
        .{ null, color, false },
        .{ texture, magenta, false },
        .{ .{ .what = .texture, .handle = texture.handle, .how = .hide }, cleared, false },
        .{ shader, magenta, false },
        .{ .{ .handle = shader.handle, .how = .hide }, cleared, false },
        .{ other, color, false },
        .{ null, 0xFF605040, true },
        .{ texture, magenta, true },
        .{ .{ .what = .texture, .handle = texture.handle, .how = .hide }, cleared, true },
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
                one = try replaced.add(@intFromPtr(t), source);
            }
        }
        g.step();
        try testing.expectEqual(x[1], try g.drawn());
        var now: ?*D.ID3D11PixelShader = null;
        c.PSGetShader(@ptrCast(&now), null, null);
        defer com.release(now.?);
        try testing.expectEqual(ps, now.?);
    }
    // As it's bound again
    const source: *Replaced.Source = try .create(testing.allocator, .{ .format = .r8g8b8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = try testing.allocator.dupe(u8, &.{ 0x40, 0x50, 0x60, 0xFF }) });
    defer source.release();
    one = try replaced.add(@intFromPtr(t), source);
    g.step();
    c.ClearState();
    c.VSSetShader(vs, null, 0);
    c.PSSetShader(ps, null, 0);
    c.PSSetShaderResources(0, 1, @ptrCast(&view));
    try testing.expectEqual(0xFF605040, try g.drawn());
    replaced.remove(one.?);
    c.ClearState();
}

test "a device is known as it's made, and nothing's recorded while it's off" {
    const make = os.module.lazy("d3d11.dll", "D3D11CreateDevice", D.D3D11CreateDevice_fn) orelse return error.SkipZigTest;
    const observer: *Observer = try .create(testing.allocator);
    defer if (!observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
    defer Observer.setOn(true);
    var device: *D.ID3D11Device = undefined;
    try check(make(null, .D3D_DRIVER_TYPE_WARP, sys.none(sys.Win32.Foundation.HMODULE), .{}, null, 0, D.D3D11_SDK_VERSION, @ptrCast(&device), null, null));
    defer com.release(device);
    const seen = &observer.d3d11.seen;
    try testing.expect(seen.saw_device.load(.monotonic));
    var desc: D.D3D11_TEXTURE1D_DESC = .{ .Width = 16, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8_UNORM, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
    var all: [3]*D.ID3D11Texture1D = undefined;
    for (&all, 0..) |*t, i| {
        Observer.setOn(i != 1);
        try check(device.CreateTexture1D(&desc, null, t));
        const what = seen.describe(@intFromPtr(t.*));
        try testing.expectEqual(i != 1, what != null);
        if (what) |x| try testing.expectEqual(.line, x[0].shape);
    }
    // Forgotten as it went off
    try testing.expect(!seen.knows(@intFromPtr(all[0])));
    com.release(all[0]);
    com.release(all[1]);
    // The last is let go of with the game still having it
    _ = all[2].AddRef();
    com.release(all[2]);
}

test "a frame's commands, with those of deferred contexts where they're run, and how long they took" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d11;
    const c = g.chain.context;
    const device: *gpu.d3d11.Device = try .create(testing.allocator, g.chain.device, c, .d3d11);
    defer device.release();
    const clock: *gpu.d3d11.Clock = try .create(device);
    defer {
        d.uses.dropClock();
        clock.destroy();
    }
    var layered = plain;
    layered.Width = 8;
    layered.Height = 8;
    layered.MipLevels = 2;
    layered.BindFlags = .{ .D3D11_BIND_RENDER_TARGET = true, .D3D11_BIND_SHADER_RESOURCE = true };
    const into = try g.texture(layered, null);
    defer com.release(into);
    const target = try g.target(into, 1);
    defer com.release(target);
    const color: u32 = 0xFF302010;
    const from = try g.texture(plain, &color);
    defer com.release(from);
    var views = [_]?*D.ID3D11ShaderResourceView{ null, try g.view(from) };
    defer com.release(views[1].?);
    const vs = try g.vertexShader(whole);
    defer com.release(vs);
    const ps = try g.pixelShader("Texture2D t : register(t1); float4 main() : SV_Target { return t.Load(0); }");
    defer com.release(ps);
    var blend: D.D3D11_BLEND_DESC = .{};
    blend.RenderTarget[0] = .{ .BlendEnable = sys.of(true), .SrcBlend = .D3D11_BLEND_ONE, .DestBlend = .D3D11_BLEND_ONE, .BlendOp = .D3D11_BLEND_OP_ADD, .SrcBlendAlpha = .D3D11_BLEND_ONE, .DestBlendAlpha = .D3D11_BLEND_ONE, .BlendOpAlpha = .D3D11_BLEND_OP_ADD, .RenderTargetWriteMask = 0xF };
    var blends: *D.ID3D11BlendState = undefined;
    try check(g.chain.device.CreateBlendState(&blend, &blends));
    defer com.release(blends);

    const Work = struct {
        fn draw(x: *D.ID3D11DeviceContext, t: *D.ID3D11RenderTargetView, v: *D.ID3D11VertexShader, p: *D.ID3D11PixelShader, all: *[2]?*D.ID3D11ShaderResourceView, instances: u32) void {
            var one: ?*D.ID3D11RenderTargetView = t;
            var port: D.D3D11_VIEWPORT = .{ .Width = 4, .Height = 4, .MaxDepth = 1 };
            x.OMSetRenderTargets(1, @ptrCast(&one), null);
            x.RSSetViewports(1, @ptrCast(&port));
            x.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            x.VSSetShader(v, null, 0);
            x.PSSetShader(p, null, 0);
            x.PSSetShaderResources(0, 2, @ptrCast(all));
            x.DrawInstanced(3, instances, 0, 0);
        }
    };

    var deferred: *D.ID3D11DeviceContext = undefined;
    try check(g.chain.device.CreateDeferredContext(0, &deferred));
    defer com.release(deferred);
    // Begun before it's asked for, so the first frame isn't whole
    Work.draw(deferred, target, vs, ps, &views, 1);
    try testing.expect(try d.uses.take(clock, null, .{}));
    try testing.expect(!try d.uses.take(clock, null, .{}));
    var early: *D.ID3D11CommandList = undefined;
    try check(deferred.FinishCommandList(sys.of(false), &early));
    c.ExecuteCommandList(early, sys.of(false));
    com.release(early);
    g.step();
    try testing.expectEqual(null, d.uses.taking.taken());

    Work.draw(deferred, target, vs, ps, &views, 5);
    var late: *D.ID3D11CommandList = undefined;
    try check(deferred.FinishCommandList(sys.of(false), &late));
    defer com.release(late);
    const named = com.query(D.ID3DUserDefinedAnnotation, c).?;
    defer com.release(named);
    _ = named.BeginEvent(std.unicode.utf8ToUtf16LeStringLiteral("Sky"));
    var black: [4]f32 = @splat(0);
    c.ClearRenderTargetView(target, &black[0]);
    c.OMSetBlendState(blends, null, 0xFFFF_FFFF);
    Work.draw(c, target, vs, ps, &views, 1);
    c.DrawInstanced(3, 2, 0, 0);
    _ = named.EndEvent();
    c.ExecuteCommandList(late, sys.of(false));
    c.CopySubresourceRegion(@ptrCast(into), 0, 0, 0, 0, @ptrCast(from), 0, null);
    g.step();

    const f = d.uses.taking.taken().?;
    defer f.destroy();
    try testing.expectEqual(0, f.missed);
    try testing.expectEqual(null, d.uses.taking.taken());
    const marks = try f.marks(testing.allocator);
    defer testing.allocator.free(marks);
    {
        const times = try clock.read(marks);
        defer times.drop();
        try testing.expect(times.wait(5000));
        const told = try times.get(testing.allocator);
        defer testing.allocator.free(told);
        try f.finish(told);
    }
    try device.step();
    var scissors: u32 = 0;
    c.RSGetScissorRects(&scissors, null);
    var raster: ?*D.ID3D11RasterizerState = null;
    c.RSGetState(@ptrCast(&raster));
    try testing.expectEqual(0, scissors);
    try testing.expectEqual(null, raster);
    var kinds: [5]W.DrawnKind = undefined;
    errdefer for (f.given) |*one| std.debug.print("{t} {s}\n", .{ one.kind, one.name.slice() });
    try testing.expectEqual(kinds.len, f.given.len);
    for (&kinds, f.given) |*k, one| k.* = one.kind;
    try testing.expectEqualSlices(W.DrawnKind, &.{ .clear, .draw, .draw, .draw, .copy }, &kinds);
    try testing.expectEqual(2, f.passes.len);
    const pass = f.passes[0];
    try testing.expectEqualStrings("Sky", pass.name.slice());
    try testing.expectEqual(4, pass.count);
    try testing.expect(pass.nanos.get() != null);
    const drawn = pass.targets.slice()[0];
    try testing.expectEqual(@intFromPtr(into), drawn.handle);
    try testing.expectEqual([3]u32{ 4, 4, 1 }, [3]u32{ drawn.size.width, drawn.size.height, drawn.level });
    try testing.expectEqualStrings("R8G8B8A8_UNORM", drawn.format.slice());
    for (f.given[1..4], [_]u32{ 1, 2, 5 }, f.commands.items[1..4]) |one, instances, *command| {
        try testing.expectEqualStrings("DrawInstanced", one.name.slice());
        try testing.expectEqual([2]u32{ 3, instances }, [2]u32{ one.count, one.instances });
        try testing.expectEqual(@intFromPtr(ps), one.pipeline);
        try testing.expectEqual(1, command.textures.count);
        const read = f.textures.items[command.textures.first];
        try testing.expectEqual(@intFromPtr(from), read.handle);
        try testing.expectEqual(1, read.register);
        try testing.expectEqual(.pixel, read.stage.get());
        try testing.expectEqual(2, f.programs.items[command.program].shaders.len);
        // The deferred context has its own state
        try testing.expectEqual(W.DrawState{ .cull = .back, .depth = .from(.less), .writesDepth = true, .blends = instances != 5 }, command.state.?);
    }
    // The second's told with the first
    try testing.expect(f.given[1].nanos.get() != null and f.given[2].nanos.get() == null and f.given[3].nanos.get() != null);
    const copied = f.textures.items[f.commands.items[4].textures.first..][0..2];
    try testing.expectEqual(@intFromPtr(from), copied[0].handle);
    try testing.expect(copied[1].written and copied[1].handle == @intFromPtr(into));
    c.ClearState();
}

test "what a D3D11 texture has as each pass that draws into it ends" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d11;
    const c = g.chain.context;
    const device: *gpu.d3d11.Device = try .create(testing.allocator, g.chain.device, c, .d3d11);
    defer device.release();
    var desc = plain;
    desc.Width = 8;
    desc.Height = 8;
    desc.MipLevels = 2;
    desc.ArraySize = 2;
    desc.BindFlags = .{ .D3D11_BIND_RENDER_TARGET = true };
    const into = try g.texture(desc, null);
    defer com.release(into);
    var targets: [2]*D.ID3D11RenderTargetView = undefined;
    for (&targets, 0..) |*t, i| {
        var view: D.D3D11_RENDER_TARGET_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D11_RTV_DIMENSION_TEXTURE2DARRAY, .Anonymous = .{ .Texture2DArray = .{ .MipSlice = 1, .FirstArraySlice = @intCast(i), .ArraySize = 1 } } };
        try check(g.chain.device.CreateRenderTargetView(@ptrCast(into), &view, t));
    }
    defer for (targets) |t| com.release(t);
    var deferred: *D.ID3D11DeviceContext = undefined;
    try check(g.chain.device.CreateDeferredContext(0, &deferred));
    defer com.release(deferred);
    const colors = [_][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } };
    const wanted = [_]u32{ 0xFF0000FF, 0xFF00FF00, 0xFFFF0000 };
    const clock: *gpu.d3d11.Clock = try .create(device);
    defer {
        d.uses.dropClock();
        clock.destroy();
    }
    for ([_]bool{ false, true }) |is_deferred| {
        const on = if (is_deferred) deferred else c;
        errdefer std.debug.print("deferred: {}\n", .{is_deferred});
        try testing.expect(try d.uses.take(clock, device, .{}));
        while (d.uses.taking.isOn()) {
            for (colors, [_]usize{ 0, 1, 0 }) |color, i| {
                var x = color;
                on.ClearRenderTargetView(targets[i], &x[0]);
            }
            if (is_deferred) {
                var list: *D.ID3D11CommandList = undefined;
                try check(deferred.FinishCommandList(sys.of(false), &list));
                c.ExecuteCommandList(list, sys.of(false));
                com.release(list);
            }
            g.step();
        }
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
        try testing.expectEqual(1, f.passes[1].targets.slice()[0].layer);
        for (wanted, 0..) |x, pass| try testing.expectEqual(x, try left.left(device, &copies, f, pass, @intFromPtr(into)));
    }
}

test "what a D3D11 texture has as each pass that writes it without drawing ends" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d11;
    const c = g.chain.context;
    const device: *gpu.d3d11.Device = try .create(testing.allocator, g.chain.device, c, .d3d11);
    defer device.release();
    defer d.uses.dropClock();
    var desc = plain;
    desc.Width = 8;
    desc.Height = 8;
    desc.BindFlags = .{ .D3D11_BIND_RENDER_TARGET = true };
    desc.SampleDesc.Count = 4;
    const from = try g.texture(desc, null);
    defer com.release(from);
    desc.SampleDesc.Count = 1;
    desc.BindFlags = .{ .D3D11_BIND_UNORDERED_ACCESS = true };
    const into = try g.texture(desc, null);
    defer com.release(into);
    var target: *D.ID3D11RenderTargetView = undefined;
    try check(g.chain.device.CreateRenderTargetView(@ptrCast(from), null, &target));
    defer com.release(target);
    var view: *D.ID3D11UnorderedAccessView = undefined;
    try check(g.chain.device.CreateUnorderedAccessView(@ptrCast(into), null, &view));
    defer com.release(view);
    try testing.expect(try d.uses.take(null, device, .{}));
    while (d.uses.taking.isOn()) {
        var red = [4]f32{ 1, 0, 0, 1 };
        c.ClearRenderTargetView(target, &red[0]);
        c.ResolveSubresource(@ptrCast(into), 0, @ptrCast(from), 0, .DXGI_FORMAT_R8G8B8A8_UNORM);
        var green = [4]f32{ 0, 1, 0, 1 };
        c.ClearUnorderedAccessViewFloat(view, &green[0]);
        g.step();
    }
    const f = d.uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(3, f.passes.len);
    var copies = try d.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 1, 2 }, [_]u32{ 0xFF0000FF, 0xFF00FF00 }) |pass, x| try testing.expectEqual(x, try left.left(device, &copies, f, pass, @intFromPtr(into)));
}

test "what a D3D11 frame reads is copied as each pass finds it, on a deferred context too" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d11;
    const c = g.chain.context;
    const device: *gpu.d3d11.Device = try .create(testing.allocator, g.chain.device, c, .d3d11);
    defer device.release();
    defer d.uses.dropClock();
    var desc = plain;
    desc.Width = 8;
    desc.Height = 8;
    desc.BindFlags = .{ .D3D11_BIND_RENDER_TARGET = true };
    const into = try g.texture(desc, null);
    defer com.release(into);
    desc.BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true };
    desc.Usage = .D3D11_USAGE_DYNAMIC;
    desc.CPUAccessFlags = .{ .D3D11_CPU_ACCESS_WRITE = true };
    const from = try g.texture(desc, null);
    defer com.release(from);
    var target: *D.ID3D11RenderTargetView = undefined;
    try check(g.chain.device.CreateRenderTargetView(@ptrCast(into), null, &target));
    defer com.release(target);
    var deferred: *D.ID3D11DeviceContext = undefined;
    try check(g.chain.device.CreateDeferredContext(0, &deferred));
    defer com.release(deferred);
    try testing.expect(try d.uses.take(null, device, .{}));
    while (d.uses.taking.isOn()) {
        // The game fills it again between them
        for ([_]u32{ 0xFF0000FF, 0xFF00FF00, 0xFFFF0000 }, [_]*D.ID3D11DeviceContext{ c, c, deferred }) |pixel, on| {
            var black = [4]f32{ 0, 0, 0, 1 };
            on.ClearRenderTargetView(target, &black[0]);
            var mapped: D.D3D11_MAPPED_SUBRESOURCE = .{};
            try check(on.Map(@ptrCast(from), 0, .D3D11_MAP_WRITE_DISCARD, 0, &mapped));
            for (0..8) |y| for (0..8) |x| {
                @as(*align(1) u32, @ptrCast(@as([*]u8, @ptrCast(mapped.pData.?)) + y * mapped.RowPitch + x * 4)).* = pixel;
            };
            on.Unmap(@ptrCast(from), 0);
            on.CopyResource(@ptrCast(into), @ptrCast(from));
        }
        var list: ?*D.ID3D11CommandList = null;
        try check(deferred.FinishCommandList(os.sys.of(false), @ptrCast(&list)));
        defer com.release(list.?);
        c.ExecuteCommandList(list.?, os.sys.of(false));
        g.step();
    }
    const f = d.uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(6, f.passes.len);
    var copies = try d.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 1, 3, 5 }, [_]u32{ 0xFF0000FF, 0xFF00FF00, 0xFFFF0000 }) |pass, x| try testing.expectEqual(x, try left.left(device, &copies, f, pass, @intFromPtr(from)));
}

test "which pixels each D3D11 draw writes" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d11;
    const c = g.chain.context;
    const made = g.chain.device;
    const device: *gpu.d3d11.Device = try .create(testing.allocator, made, c, .d3d11);
    defer device.release();
    defer d.uses.dropClock();
    const vs = try g.vertexShader(whole);
    defer com.release(vs);
    var shaders: [4]?*D.ID3D11PixelShader = @splat(null);
    defer for (shaders) |one| if (one) |x| com.release(x);
    for ([_][]const u8{
        "float4 main() : SV_Target { return 1; }",
        "float4 main(float4 p : SV_Position) : SV_Target1 { if (p.x > 40) discard; return 0; }",
        "void main(float4 p : SV_Position) { if (p.y > 2) discard; }",
    }, shaders[0..3]) |code, *to| to.* = try g.pixelShader(code);
    var tests: D.D3D11_DEPTH_STENCIL_DESC = .{ .DepthEnable = sys.of(true), .DepthWriteMask = .D3D11_DEPTH_WRITE_MASK_ALL, .DepthFunc = .D3D11_COMPARISON_LESS };
    var state: *D.ID3D11DepthStencilState = undefined;
    try check(made.CreateDepthStencilState(&tests, &state));
    defer com.release(state);
    var deferred: *D.ID3D11DeviceContext = undefined;
    try check(made.CreateDeferredContext(0, &deferred));
    defer com.release(deferred);

    // 70 across takes two tiles
    for ([_]struct { u32, bool }{ .{ 1, false }, .{ 1, true }, .{ 4, false } }) |how| {
        const samples, const is_deferred = how;
        errdefer std.debug.print("{d} samples, deferred: {}\n", .{ samples, is_deferred });
        const on = if (is_deferred) deferred else c;
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 70, .Height = 6, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = samples }, .Usage = .D3D11_USAGE_DEFAULT, .BindFlags = .{ .D3D11_BIND_RENDER_TARGET = true } };
        var targets: [2]?*D.ID3D11RenderTargetView = @splat(null);
        defer for (targets) |one| if (one) |x| com.release(x);
        for (&targets) |*to| {
            var texture: *D.ID3D11Texture2D = undefined;
            try check(made.CreateTexture2D(&desc, null, &texture));
            defer com.release(texture);
            try check(made.CreateRenderTargetView(@ptrCast(texture), null, @ptrCast(to)));
        }
        desc.Format = .DXGI_FORMAT_D24_UNORM_S8_UINT;
        desc.BindFlags = .{ .D3D11_BIND_DEPTH_STENCIL = true };
        var held: *D.ID3D11Texture2D = undefined;
        try check(made.CreateTexture2D(&desc, null, &held));
        defer com.release(held);
        var depth: *D.ID3D11DepthStencilView = undefined;
        try check(made.CreateDepthStencilView(@ptrCast(held), null, &depth));
        defer com.release(depth);

        try testing.expect(try d.uses.take(null, device, .{ .pictures = false, .spots = true }));
        while (d.uses.taking.isOn()) {
            var port: D.D3D11_VIEWPORT = .{ .Width = 70, .Height = 6, .MinDepth = 0.5, .MaxDepth = 0.5 };
            on.ClearDepthStencilView(depth, 1, 1, 0);
            on.RSSetViewports(1, @ptrCast(&port));
            on.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            on.VSSetShader(vs, null, 0);
            on.OMSetDepthStencilState(state, 0);
            // Only the depth, its top two rows
            on.OMSetRenderTargets(0, null, depth);
            on.PSSetShader(shaders[2], null, 0);
            on.Draw(3, 0);
            // Behind those
            on.OMSetRenderTargets(2, @ptrCast(&targets), depth);
            port.MinDepth = 0.75;
            port.MaxDepth = 0.75;
            on.RSSetViewports(1, @ptrCast(&port));
            on.PSSetShader(shaders[1], null, 0);
            on.Draw(3, 0);
            // With no pixel shader, in front of all
            port.MinDepth = 0.25;
            port.MaxDepth = 0.25;
            on.RSSetViewports(1, @ptrCast(&port));
            on.PSSetShader(null, null, 0);
            on.Draw(3, 0);
            // Which is as near
            on.PSSetShader(shaders[0], null, 0);
            on.Draw(3, 0);
            var now: ?*D.ID3D11PixelShader = null;
            on.PSGetShader(@ptrCast(&now), null, null);
            defer if (now) |x| com.release(x);
            try testing.expectEqual(shaders[0], now);
            var bound: [2]?*D.ID3D11RenderTargetView = @splat(null);
            on.OMGetRenderTargets(2, @ptrCast(&bound), null);
            defer for (bound) |one| if (one) |x| com.release(x);
            try testing.expectEqual(targets, bound);
            if (is_deferred) {
                var list: *D.ID3D11CommandList = undefined;
                try check(deferred.FinishCommandList(sys.of(false), &list));
                c.ExecuteCommandList(list, sys.of(false));
                com.release(list);
            }
            g.step();
        }
        const f = d.uses.taking.taken().?;
        defer f.destroy();
        try f.finish(&.{});
        const lists = d.uses.taking.takeLists().?;
        defer lists.release();
        // Blocks of the first two, and tiles of the third
        try left.expectSpots(device, lists, f, .{ 70, 6 }, &left.spots, &left.wrote, 9 + 10 + 2);
        c.ClearState();
        deferred.ClearState();
    }
}
