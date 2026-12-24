//! What's recorded of devices of our own, as if they were a game's.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const hook = @import("host_hook");
const devices = @import("lib_devices");
const gfx = @import("../root.zig");
const gpu = @import("lib_gpu");
const Resources = @import("Resources.zig");
const W = @import("wraith").Wraith;

const testing = std.testing;
const com = os.com;
const Win32 = os.sys.Win32;
const D3D9 = Win32.Graphics.Direct3D9;
const D3D10 = Win32.Graphics.Direct3D10;
const D3D11 = Win32.Graphics.Direct3D11;
const D3D12 = Win32.Graphics.Direct3D12;
const Fxc = Win32.Graphics.Direct3D.Fxc;

/// A path of `Path`'s that records.
fn Harness(comptime Path: type) type {
    return struct {
        const Self = @This();

        recorder: gfx.Recorder,
        seen: Resources,
        path: *Path,
        arena: std.heap.ArenaAllocator,

        fn init(h: *Self) !void {
            h.recorder = .{};
            h.seen = .{ .a = testing.allocator, .names = .init(testing.allocator) };
            h.arena = .init(testing.allocator);
            var listener: gfx.Listener = .of(gfx.Recorder, &h.recorder);
            listener.resources = &h.seen;
            h.path = try .create(testing.allocator, listener);
            h.path.enable();
        }

        fn deinit(h: *Self) void {
            if (!h.path.destroy() or !hook.deinit()) @panic("a call never left a hook");
            Resources.counting.store(false, .monotonic);
            h.seen.deinit();
            h.arena.deinit();
        }

        fn count(_: *Self, on: bool) void {
            Resources.counting.store(on, .monotonic);
        }

        fn texture(h: *Self, object: anytype) !W.SeenTexture {
            for (try h.seen.listTextures(h.arena.allocator())) |t| if (t.handle == handleOf(object)) return t;
            return error.NotSeen;
        }

        fn shader(h: *Self, object: anytype) !W.SeenShader {
            for (try h.seen.listShaders(h.arena.allocator())) |s| if (s.handle == handleOf(object)) return s;
            return error.NotSeen;
        }

        fn handleOf(object: anytype) u64 {
            return switch (@typeInfo(@TypeOf(object))) {
                .pointer => @intFromPtr(object),
                else => object,
            };
        }

        /// Frees `object`, which isn't known after that.
        fn expectFreed(h: *Self, object: anytype) !void {
            const held = h.seen.holdTexture(handleOf(object)).?;
            _ = object.Release();
            _ = try h.texture(object);
            held.drop();
            try testing.expectError(error.NotSeen, h.texture(object));
            try testing.expectEqual(null, h.seen.holdTexture(handleOf(object)));
        }

        /// Uses are counted, and only while they are.
        fn expectCounted(h: *Self, t: anytype, s: anytype) !void {
            const now = try h.texture(t);
            try testing.expectEqual(1, now.uses);
            try testing.expectEqual(0, now.idle.get());
            const at = try h.shader(s);
            try testing.expectEqual(1, at.uses);
            try testing.expectEqual(0, at.idle.get());
        }
    };
}

/// Compiled by Windows' own compiler. Free with `Release`.
fn compile(code: []const u8, profile: [*:0]const u8) !*Win32.Graphics.Direct3D.ID3DBlob {
    var out: *Win32.Graphics.Direct3D.ID3DBlob = undefined;
    if (!com.ok(Fxc.D3DCompile(@constCast(code.ptr), code.len, null, null, null, "main", profile, 0, 0, @ptrCast(&out), null))) return error.CompileFailed;
    return out;
}

const pixel_code = "float4 main() : SV_Target { return 1; }";

test "D3D9" {
    const d: devices.d3d9.Device = try .create(.{});
    defer d.destroy();
    var h: Harness(gfx.d3d9.Path) = undefined;
    try h.init();
    defer h.deinit();
    var t: *D3D9.IDirect3DTexture9 = undefined;
    try testing.expect(com.ok(d.device.CreateTexture(64, 32, 0, 0, .D3DFMT_DXT1, .D3DPOOL_MANAGED, @ptrCast(&t), null)));
    defer _ = t.Release();
    var made = try h.texture(t);
    try testing.expectEqual(.flat, made.shape);
    try testing.expectEqual(64, made.size.width);
    try testing.expectEqual(32, made.size.height);
    try testing.expectEqual(7, made.levels);
    try testing.expectEqualStrings("DXT1", made.format.slice());
    try testing.expect(!made.target);
    var brief: *D3D9.IDirect3DTexture9 = undefined;
    try testing.expect(com.ok(d.device.CreateTexture(8, 8, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, @ptrCast(&brief), null)));
    try h.expectFreed(brief);

    // ps_2_0, mov oC0, c0
    var tokens = [_]u32{ 0xFFFF0200, 0x02000001, 0x800F0800, 0xA0E40000, 0x0000FFFF };
    var s: *D3D9.IDirect3DPixelShader9 = undefined;
    try testing.expect(com.ok(d.device.CreatePixelShader(&tokens[0], @ptrCast(&s))));
    defer _ = s.Release();
    const pixel = try h.shader(s);
    try testing.expectEqual(.pixel, pixel.stage.get());
    try testing.expectEqual(Resources.Hashed.of(std.mem.asBytes(&tokens)).hash, pixel.hash);

    // Before it's counting, nothing is
    try testing.expect(d.present());
    try testing.expect(com.ok(d.device.SetTexture(0, @ptrCast(t))));
    try testing.expectEqual(0, (try h.texture(t)).uses);

    h.count(true);
    try testing.expect(d.present());
    try testing.expect(com.ok(d.device.SetTexture(0, @ptrCast(t))));
    try testing.expect(com.ok(d.device.SetPixelShader(s)));
    var locked: D3D9.D3DLOCKED_RECT = .{};
    try testing.expect(com.ok(t.LockRect(0, &locked, null, 0)));
    try testing.expect(com.ok(t.UnlockRect(0)));
    try testing.expect(com.ok(d.device.BeginScene()));
    try testing.expect(com.ok(d.device.SetFVF(0x4)));
    const corners: [12]f32 = @splat(0);
    try testing.expect(com.ok(d.device.DrawPrimitiveUP(.D3DPT_TRIANGLELIST, 1, @constCast(&corners), 16)));
    try testing.expect(com.ok(d.device.EndScene()));
    try testing.expect(d.present());
    try h.expectCounted(t, s);
    made = try h.texture(t);
    try testing.expectEqual(1, made.writes);
    try testing.expectEqual(1, h.seen.last_draws.load(.monotonic));

    h.count(false);
    try testing.expect(d.present());
    try testing.expect(com.ok(d.device.SetTexture(0, @ptrCast(t))));
    try testing.expectEqual(1, (try h.texture(t)).uses);
}

fn passOn(_: *anyopaque, _: u64) ?[]const u64 {
    return null;
}

/// The middle pixel of `d`'s next frame, as BGRA.
fn middleOf(d: *const devices.d3d9.Device) !u32 {
    var none: u8 = 0;
    const handles = d.handles();
    const device: W.Device = .of(.{ .d3d9 = .{ .device = handles.device, .swapChain = handles.swapChain, .isEx = false } });
    const shot = try gpu.capture(testing.allocator, device.get().?, .{ 64, 64 }, .{ .ctx = &none, .pass = passOn });
    defer testing.allocator.free(shot.pixels);
    return std.mem.readInt(u32, shot.pixels[(32 * 64 + 32) * 4 ..][0..4], .little);
}

test "a marked D3D9 texture or shader is drawn flat, or not at all" {
    const d: devices.d3d9.Device = try .create(.{});
    defer d.destroy();
    // The runner's may have no GPU
    var params: D3D9.D3DDEVICE_CREATION_PARAMETERS = .{};
    _ = d.device.GetCreationParameters(&params);
    if (params.DeviceType != .D3DDEVTYPE_HAL) return error.SkipZigTest;
    var h: Harness(gfx.d3d9.Path) = undefined;
    try h.init();
    defer h.deinit();
    defer Resources.mark(null);
    Resources.saving.store(true, .monotonic);
    defer Resources.saving.store(false, .monotonic);
    var t: *D3D9.IDirect3DTexture9 = undefined;
    try testing.expect(com.ok(d.device.CreateTexture(1, 1, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, &t, null)));
    defer _ = t.Release();
    var locked: D3D9.D3DLOCKED_RECT = .{};
    try testing.expect(com.ok(t.LockRect(0, &locked, null, 0)));
    @as(*align(1) u32, @ptrCast(locked.pBits.?)).* = 0xFF102030;
    _ = t.UnlockRect(0);
    // ps_2_0, dcl t0.xy, dcl_2d s0, texld r0, t0, s0, mov oC0, r0
    var tokens = [_]u32{ 0xFFFF0200, 0x0200001F, 0x80000000, 0xB0030000, 0x0200001F, 0x90000000, 0xA00F0800, 0x03000042, 0x800F0000, 0xB0E40000, 0xA0E40800, 0x02000001, 0x800F0800, 0x80E40000, 0x0000FFFF };
    var s: *D3D9.IDirect3DPixelShader9 = undefined;
    try testing.expect(com.ok(d.device.CreatePixelShader(&tokens[0], &s)));
    defer _ = s.Release();
    const seen = try h.shader(s);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&tokens), h.seen.codeOf(seen.hash).?);

    const texture: Resources.Marked = .{ .what = .{ .texture = @intFromPtr(t) }, .how = .highlight };
    const shader: Resources.Marked = .{ .what = .{ .shader = .{ .handle = @intFromPtr(s), .stage = .pixel } }, .how = .highlight };
    const other: Resources.Marked = .{ .what = .{ .texture = 16 }, .how = .hide };
    for ([_]struct { ?Resources.Marked, u32 }{
        .{ null, 0xFF102030 },
        .{ other, 0xFF102030 },
        .{ texture, 0xFFFF00FF },
        .{ .{ .what = texture.what, .how = .hide }, 0xFF00FF00 },
        .{ shader, 0xFFFF00FF },
        .{ .{ .what = shader.what, .how = .hide }, 0xFF00FF00 },
        .{ null, 0xFF102030 },
    }) |x| {
        errdefer std.debug.print("marked as {any}\n", .{x[0]});
        Resources.mark(x[0]);
        h.count(true);
        try testing.expect(d.present());
        try d.paint(.{ 0, 1, 0, 1 });
        try testing.expect(com.ok(d.device.BeginScene()));
        _ = d.device.SetTexture(0, @ptrCast(t));
        _ = d.device.SetPixelShader(s);
        _ = d.device.SetFVF(D3D9.D3DFVF_XYZRHW | D3D9.D3DFVF_TEX1);
        _ = d.device.SetRenderState(.D3DRS_CULLMODE, 1);
        _ = d.device.SetRenderState(.D3DRS_ZENABLE, 0);
        const corners = [_][6]f32{ .{ 0, 0, 0, 1, 0, 0 }, .{ 128, 0, 0, 1, 1, 0 }, .{ 0, 128, 0, 1, 0, 1 } };
        try testing.expect(com.ok(d.device.DrawPrimitiveUP(.D3DPT_TRIANGLELIST, 1, @constCast(&corners), 24)));
        try testing.expect(com.ok(d.device.EndScene()));
        try testing.expectEqual(x[1], try middleOf(&d) | 0xFF000000);
        // Theirs are back
        var now: ?*D3D9.IDirect3DBaseTexture9 = null;
        _ = d.device.GetTexture(0, @ptrCast(&now));
        defer _ = now.?.Release();
        try testing.expectEqual(@intFromPtr(t), @intFromPtr(now.?));
        try testing.expect(d.present());
        try testing.expectEqual(1, (try h.texture(t)).draws.get());
        try testing.expectEqual(1, (try h.shader(s)).draws.get());
    }
}

test "a D3D9 texture made before is known once it's used" {
    const d: devices.d3d9.Device = try .create(.{});
    defer d.destroy();
    var t: *D3D9.IDirect3DCubeTexture9 = undefined;
    try testing.expect(com.ok(d.device.CreateCubeTexture(16, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, @ptrCast(&t), null)));
    defer _ = t.Release();
    var h: Harness(gfx.d3d9.Path) = undefined;
    try h.init();
    defer h.deinit();
    h.count(true);
    try testing.expect(d.present());
    try testing.expectError(error.NotSeen, h.texture(t));
    try testing.expect(com.ok(d.device.SetTexture(0, @ptrCast(t))));
    const made = try h.texture(t);
    try testing.expectEqual(.cube, made.shape);
    try testing.expectEqual(6, made.layers);
    try testing.expectEqual(1, made.uses);
}

test "D3D8" {
    if (builtin.cpu.arch != .x86) return error.SkipZigTest;
    const D = Win32.Graphics.Direct3D8;
    const d: devices.d3d8.Device = try .create(null);
    defer d.destroy();
    var h: Harness(gfx.d3d8.Path) = undefined;
    try h.init();
    defer h.deinit();
    h.count(true);
    var t: *D.IDirect3DTexture8 = undefined;
    try testing.expect(com.ok(d.device.CreateTexture(32, 32, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, @ptrCast(&t))));
    defer _ = t.Release();
    try testing.expectEqualStrings("A8R8G8B8", (try h.texture(t)).format.slice());
    var brief: *D.IDirect3DTexture8 = undefined;
    try testing.expect(com.ok(d.device.CreateTexture(8, 8, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, @ptrCast(&brief))));
    try h.expectFreed(brief);
    // ps_1_1, mov r0, c0
    var tokens = [_]u32{ 0xFFFF0101, 0x00000001, 0x800F0000, 0xA0E40000, 0x0000FFFF };
    var s: u32 = 0;
    try testing.expect(com.ok(d.device.CreatePixelShader(&tokens[0], &s)));
    try testing.expectEqual(@sizeOf(@TypeOf(tokens)), (try h.shader(s)).length);
    try testing.expect(d.present());
    try testing.expect(com.ok(d.device.SetTexture(0, @ptrCast(t))));
    try testing.expect(com.ok(d.device.SetPixelShader(s)));
    var locked: D.D3DLOCKED_RECT = .{};
    try testing.expect(com.ok(t.LockRect(0, &locked, null, 0)));
    try testing.expect(com.ok(t.UnlockRect(0)));
    try testing.expect(d.present());
    try h.expectCounted(t, s);
    try testing.expectEqual(1, (try h.texture(t)).writes);
    try testing.expect(com.ok(d.device.SetPixelShader(0)));
    try testing.expect(com.ok(d.device.DeletePixelShader(s)));
    try testing.expectError(error.NotSeen, h.shader(s));
}

test "D3D10" {
    const d: devices.d3d10.SwapChain = try .create();
    defer d.destroy();
    var h: Harness(gfx.dxgi.Path) = undefined;
    try h.init();
    defer h.deinit();
    const device: *D3D10.ID3D10Device = @ptrFromInt(d.handles().device);
    // Its device is only known once it's shown
    h.count(true);
    d.present();
    var desc: D3D10.D3D10_TEXTURE2D_DESC = .{ .Width = 64, .Height = 32, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_BC1_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = 8 };
    var t: *D3D10.ID3D10Texture2D = undefined;
    try testing.expect(com.ok(device.CreateTexture2D(&desc, null, &t)));
    defer _ = t.Release();
    try testing.expectEqualStrings("BC1_UNORM", (try h.texture(t)).format.slice());
    var brief: *D3D10.ID3D10Texture2D = undefined;
    try testing.expect(com.ok(device.CreateTexture2D(&desc, null, &brief)));
    try h.expectFreed(brief);
    const code = try compile(pixel_code, "ps_4_0");
    defer _ = code.Release();
    var s: *D3D10.ID3D10PixelShader = undefined;
    try testing.expect(com.ok(device.CreatePixelShader(code.GetBufferPointer().?, code.GetBufferSize(), @ptrCast(&s))));
    defer _ = s.Release();
    var view: ?*D3D10.ID3D10ShaderResourceView = null;
    try testing.expect(com.ok(device.CreateShaderResourceView(@ptrCast(t), null, @ptrCast(&view))));
    defer _ = view.?.Release();
    // Making its first changed its functions, found at the next frame
    d.present();
    device.PSSetShaderResources(0, 1, @ptrCast(&view));
    device.PSSetShader(s);
    const blocks: [8 * 16 * 8]u8 = @splat(0);
    device.UpdateSubresource(@ptrCast(t), 0, null, @constCast(&blocks), 16 * 8, 0);
    device.Draw(3, 0);
    d.present();
    try h.expectCounted(t, s);
    try testing.expectEqual(1, (try h.texture(t)).writes);
    try testing.expectEqual(1, h.seen.last_draws.load(.monotonic));
}

test "D3D11, on its immediate and deferred contexts" {
    const d: devices.d3d11.SwapChain = try .create();
    defer d.destroy();
    // Freed once nothing's recorded
    var later: ?*D3D11.ID3D11Texture2D = null;
    defer if (later) |x| {
        _ = x.Release();
    };
    var h: Harness(gfx.dxgi.Path) = undefined;
    try h.init();
    defer h.deinit();
    const device: *D3D11.ID3D11Device = @ptrFromInt(d.handles().device);
    const context: *D3D11.ID3D11DeviceContext = @ptrFromInt(d.handles().context);
    var desc: D3D11.D3D11_TEXTURE2D_DESC = .{ .Width = 16, .Height = 16, .MipLevels = 1, .ArraySize = 6, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true }, .MiscFlags = .{ .D3D11_RESOURCE_MISC_TEXTURECUBE = true } };
    var t: *D3D11.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(device.CreateTexture2D(&desc, null, @ptrCast(&t))));
    defer _ = t.Release();
    const made = try h.texture(t);
    try testing.expectEqual(.cube, made.shape);
    try testing.expectEqual(6, made.layers);
    try testing.expect(made.target);
    var brief: *D3D11.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(device.CreateTexture2D(&desc, null, @ptrCast(&brief))));
    try h.expectFreed(brief);
    try testing.expect(com.ok(device.CreateTexture2D(&desc, null, @ptrCast(&later))));
    const code = try compile(pixel_code, "ps_4_0");
    defer _ = code.Release();
    var s: *D3D11.ID3D11PixelShader = undefined;
    try testing.expect(com.ok(device.CreatePixelShader(code.GetBufferPointer().?, code.GetBufferSize(), null, @ptrCast(&s))));
    defer _ = s.Release();
    try testing.expectEqual(code.GetBufferSize(), (try h.shader(s)).length);
    var view: ?*D3D11.ID3D11ShaderResourceView = null;
    try testing.expect(com.ok(device.CreateShaderResourceView(@ptrCast(t), null, @ptrCast(&view))));
    defer _ = view.?.Release();

    h.count(true);
    d.present();
    context.PSSetShaderResources(0, 1, @ptrCast(&view));
    var deferred: *D3D11.ID3D11DeviceContext = undefined;
    try testing.expect(com.ok(device.CreateDeferredContext(0, @ptrCast(&deferred))));
    defer _ = deferred.Release();
    deferred.PSSetShader(s, null, 0);
    deferred.Draw(3, 0);
    context.Dispatch(1, 1, 1);
    d.present();
    try h.expectCounted(t, s);
    try testing.expectEqual(1, h.seen.last_draws.load(.monotonic));
    try testing.expectEqual(1, h.seen.last_dispatches.load(.monotonic));
}

test "a marked D3D11 texture or shader is drawn flat, or not at all" {
    const d: devices.d3d11.SwapChain = try .create();
    defer d.destroy();
    var h: Harness(gfx.dxgi.Path) = undefined;
    try h.init();
    defer h.deinit();
    defer Resources.mark(null);
    var desc: D3D11.D3D11_TEXTURE2D_DESC = .{ .Width = 1, .Height = 1, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
    const color: u32 = 0xFF302010;
    var data: D3D11.D3D11_SUBRESOURCE_DATA = .{ .pSysMem = @constCast(&color), .SysMemPitch = 4 };
    var t: *D3D11.ID3D11Texture2D = undefined;
    try testing.expect(com.ok(d.device.CreateTexture2D(&desc, &data, &t)));
    defer _ = t.Release();
    var view: ?*D3D11.ID3D11ShaderResourceView = null;
    try testing.expect(com.ok(d.device.CreateShaderResourceView(@ptrCast(t), null, @ptrCast(&view))));
    defer _ = view.?.Release();
    const whole = try compile("float4 main(uint i : SV_VertexID) : SV_Position { return float4(i == 1 ? 3 : -1, i == 2 ? -3 : 1, 0, 1); }", "vs_4_0");
    defer _ = whole.Release();
    var vs: *D3D11.ID3D11VertexShader = undefined;
    try testing.expect(com.ok(d.device.CreateVertexShader(whole.GetBufferPointer().?, whole.GetBufferSize(), null, &vs)));
    defer _ = vs.Release();
    const code = try compile("Texture2D t; float4 main() : SV_Target { return t.Load(0); }", "ps_4_0");
    defer _ = code.Release();
    var ps: *D3D11.ID3D11PixelShader = undefined;
    try testing.expect(com.ok(d.device.CreatePixelShader(code.GetBufferPointer().?, code.GetBufferSize(), null, &ps)));
    defer _ = ps.Release();

    const texture: Resources.Marked = .{ .what = .{ .texture = @intFromPtr(t) }, .how = .highlight };
    const shader: Resources.Marked = .{ .what = .{ .shader = .{ .handle = @intFromPtr(vs), .stage = .vertex } }, .how = .highlight };
    for ([_]struct { ?Resources.Marked, u32 }{
        .{ null, color },
        .{ texture, 0xFFFF00FF },
        .{ .{ .what = texture.what, .how = .hide }, 0xFF00FF00 },
        .{ shader, 0xFFFF00FF },
        .{ .{ .what = shader.what, .how = .hide }, 0xFF00FF00 },
        .{ null, color },
    }) |x| {
        errdefer std.debug.print("marked as {any}\n", .{x[0]});
        Resources.mark(x[0]);
        h.count(true);
        d.present();
        try d.paint(.{ 0, 1, 0, 1 });
        var out: *anyopaque = undefined;
        try testing.expect(com.ok(d.swap_chain.GetBuffer(0, @constCast(&D3D11.ID3D11Texture2D.IID), &out)));
        const back: *D3D11.ID3D11Resource = @ptrCast(@alignCast(out));
        defer _ = back.Release();
        var target: ?*D3D11.ID3D11RenderTargetView = null;
        try testing.expect(com.ok(d.device.CreateRenderTargetView(back, null, @ptrCast(&target))));
        defer _ = target.?.Release();
        var port: D3D11.D3D11_VIEWPORT = .{ .Width = 64, .Height = 64, .MaxDepth = 1 };
        d.context.OMSetRenderTargets(1, @ptrCast(&target), null);
        d.context.RSSetViewports(1, @ptrCast(&port));
        d.context.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        d.context.VSSetShader(vs, null, 0);
        d.context.PSSetShader(ps, null, 0);
        d.context.PSSetShaderResources(0, 1, @ptrCast(&view));
        d.context.Draw(3, 0);
        const shot = try d.read(testing.allocator);
        defer testing.allocator.free(shot);
        try testing.expectEqual(x[1], std.mem.readInt(u32, shot[4..8], .little));
        var now: ?*D3D11.ID3D11PixelShader = null;
        d.context.PSGetShader(@ptrCast(&now), null, null);
        defer _ = now.?.Release();
        try testing.expectEqual(@intFromPtr(ps), @intFromPtr(now.?));
        d.present();
        for ([_]?u32{ (try h.texture(t)).draws.get(), (try h.shader(vs)).draws.get(), (try h.shader(ps)).draws.get() }) |n| try testing.expectEqual(1, n);
    }
}

test "a D3D11 device is known as it's made, before it shows anything" {
    var h: Harness(gfx.dxgi.Path) = undefined;
    try h.init();
    defer h.deinit();
    const make = os.module.lazy("d3d11.dll", "D3D11CreateDevice", D3D11.D3D11CreateDevice_fn) orelse return error.SkipZigTest;
    h.path.findDevices();
    var device: *D3D11.ID3D11Device = undefined;
    try testing.expect(com.ok(make(null, .D3D_DRIVER_TYPE_WARP, os.sys.none(Win32.Foundation.HMODULE), .{}, null, 0, D3D11.D3D11_SDK_VERSION, @ptrCast(&device), null, null)));
    defer _ = device.Release();
    var desc: D3D11.D3D11_TEXTURE1D_DESC = .{ .Width = 16, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8_UNORM, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
    var t: *D3D11.ID3D11Texture1D = undefined;
    try testing.expect(com.ok(device.CreateTexture1D(&desc, null, @ptrCast(&t))));
    defer _ = t.Release();
    try testing.expectEqual(.line, (try h.texture(t)).shape);
}

test "D3D12" {
    const d: devices.d3d12.SwapChain = try .create();
    defer d.destroy();
    // Freed once nothing's recorded
    var later: ?*D3D12.ID3D12Resource = null;
    defer if (later) |x| {
        _ = x.Release();
    };
    var h: Harness(gfx.dxgi.Path) = undefined;
    try h.init();
    defer h.deinit();
    h.count(true);
    // Its queue is found at the second
    for (0..3) |_| {
        d.submit();
        d.present();
    }
    try testing.expect(h.recorder.frames != 0);
    const heap: D3D12.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
    const desc: D3D12.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = 64, .Height = 32, .DepthOrArraySize = 1, .MipLevels = 3, .Format = .DXGI_FORMAT_BC7_UNORM, .SampleDesc = .{ .Count = 1 } };
    var out: *anyopaque = undefined;
    try testing.expect(com.ok(d.device.CreateCommittedResource(@constCast(&heap), .{}, @constCast(&desc), .{ .D3D12_RESOURCE_STATE_COPY_DEST = true }, null, @constCast(&D3D12.ID3D12Resource.IID), @ptrCast(&out))));
    defer com.release(out);
    const made = try h.texture(out);
    try testing.expectEqual(3, made.levels);
    try testing.expectEqualStrings("BC7_UNORM", made.format.slice());
    var brief: *D3D12.ID3D12Resource = undefined;
    for ([_]*?*D3D12.ID3D12Resource{ @ptrCast(&brief), &later }) |to| try testing.expect(com.ok(d.device.CreateCommittedResource(@constCast(&heap), .{}, @constCast(&desc), .{ .D3D12_RESOURCE_STATE_COPY_DEST = true }, null, @constCast(&D3D12.ID3D12Resource.IID), @ptrCast(to))));
    try h.expectFreed(brief);

    const code = try compile("[RootSignature(\"\")] [numthreads(1, 1, 1)] void main() {}", "cs_5_0");
    defer _ = code.Release();
    var pipeline: D3D12.D3D12_COMPUTE_PIPELINE_STATE_DESC = .{ .CS = .{ .pShaderBytecode = code.GetBufferPointer(), .BytecodeLength = code.GetBufferSize() } };
    var state: *anyopaque = undefined;
    try testing.expect(com.ok(d.device.CreateComputePipelineState(&pipeline, @constCast(&D3D12.ID3D12PipelineState.IID), &state)));
    defer com.release(state);
    try testing.expectEqual(.compute, (try h.shader(state)).stage.get());

    d.waitIdle();
    _ = d.allocator.Reset();
    try testing.expect(com.ok(d.list.Reset(d.allocator, null)));
    d.list.SetPipelineState(@ptrCast(@alignCast(state)));
    d.list.Dispatch(0, 0, 0);
    _ = d.list.Close();
    d.present();
    try testing.expectEqual(1, (try h.shader(state)).uses);
    try testing.expectEqual(1, h.seen.last_dispatches.load(.monotonic));
}

test "Vulkan" {
    const V = devices.vulkan;
    var h: Harness(gfx.vulkan.Path) = undefined;
    var game = try V.gameOrSkip(V.Game.srgb);
    defer game.destroy();
    try h.init();
    defer h.deinit();
    const Vk = @import("vulkan").Vulkan;
    const device = game.device;
    h.count(true);
    // It makes its swapchain again, as it's older
    for (0..4) |_| _ = try game.present();
    try testing.expect(h.recorder.frames != 0);

    const make: @FieldType(Vk.Device, "vkCreateImage") = @ptrCast(Vk.vkGetDeviceProcAddr(device, "vkCreateImage").?);
    const free: @FieldType(Vk.Device, "vkDestroyImage") = @ptrCast(Vk.vkGetDeviceProcAddr(device, "vkDestroyImage").?);
    var info: Vk.VkImageCreateInfo = .{
        .imageType = .VK_IMAGE_TYPE_2D,
        .format = .VK_FORMAT_R8G8B8A8_UNORM,
        .extent = .{ .width = 64, .height = 32, .depth = 1 },
        .mipLevels = 2,
        .arrayLayers = 1,
        .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
        .usage = .{ .VK_IMAGE_USAGE_SAMPLED_BIT = true },
    };
    var image: Vk.VkImage = undefined;
    try V.check(make(device, &info, null, &image));
    const handle: u64 = @intCast(@backingInt(image));
    const made = try h.texture(handle);
    try testing.expectEqual(2, made.levels);
    try testing.expectEqual(64, made.size.width);
    try testing.expectEqualStrings("R8G8B8A8_UNORM", made.format.slice());
    free(device, image, null);
    try testing.expectError(error.NotSeen, h.texture(handle));

    // main() {}, as a compute shader
    var words = [_]u32{
        0x07230203, 0x00010000, 0,          5,          0,
        0x00020011, 1,          0x0003000E, 0,          1,
        0x0005000F, 5,          3,          0x6E69616D, 0,
        0x00060010, 3,          17,         1,          1,
        1,          0x00020013, 1,          0x00030021, 2,
        1,          0x00050036, 1,          3,          0,
        2,          0x000200F8, 4,          0x000100FD, 0x00010038,
    };
    const T = Vk.Device;
    const of = struct {
        fn of(d: Vk.VkDevice, comptime name: [:0]const u8) @FieldType(T, name) {
            return @ptrCast(Vk.vkGetDeviceProcAddr(d, name).?);
        }
    }.of;
    var module: Vk.VkShaderModule = undefined;
    var module_info: Vk.VkShaderModuleCreateInfo = .{ .codeSize = @sizeOf(@TypeOf(words)), .pCode = &words[0] };
    try V.check(of(device, "vkCreateShaderModule")(device, &module_info, null, &module));
    var layout: Vk.VkPipelineLayout = undefined;
    var layout_info: Vk.VkPipelineLayoutCreateInfo = .{};
    try V.check(of(device, "vkCreatePipelineLayout")(device, &layout_info, null, &layout));
    defer of(device, "vkDestroyPipelineLayout")(device, layout, null);
    var pipeline_info: Vk.VkComputePipelineCreateInfo = .{ .stage = .{ .stage = .{ .VK_SHADER_STAGE_COMPUTE_BIT = true }, .module = module, .pName = "main" }, .layout = layout };
    var pipeline: Vk.VkPipeline = undefined;
    try V.check(of(device, "vkCreateComputePipelines")(device, @fromBackingInt(0), 1, &pipeline_info, null, &pipeline));
    of(device, "vkDestroyShaderModule")(device, module, null);
    const at: u64 = @intCast(@backingInt(pipeline));
    const shader = try h.shader(at);
    try testing.expectEqual(.compute, shader.stage.get());
    try testing.expectEqual(Resources.Hashed.of(std.mem.asBytes(&words)).hash, shader.hash);
    of(device, "vkDestroyPipeline")(device, pipeline, null);
    try testing.expectError(error.NotSeen, h.shader(at));
}

test "OpenGL" {
    const O = @import("opengl").OpenGL;
    const c: devices.opengl.Context = try .create();
    defer c.destroy();
    var h: Harness(gfx.opengl.Path) = undefined;
    try h.init();
    defer h.deinit();
    var t: u32 = 0;
    O.glGenTextures(1, &t);
    O.glBindTexture(O.GL_TEXTURE_2D, t);
    const pixels: [16 * 8 * 4]u8 = @splat(255);
    O.glTexImage2D(O.GL_TEXTURE_2D, 0, O.GL_RGBA8, 16, 8, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixels));
    O.glTexImage2D(O.GL_TEXTURE_2D, 1, O.GL_RGBA8, 8, 4, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixels));
    const made = try h.texture(@as(u64, t));
    try testing.expectEqual(16, made.size.width);
    try testing.expectEqual(8, made.size.height);
    try testing.expectEqual(2, made.levels);
    try testing.expectEqual(2, made.writes);
    try testing.expectEqualStrings("RGBA8", made.format.slice());

    h.count(true);
    try testing.expect(c.swap());
    O.glBindTexture(O.GL_TEXTURE_2D, t);
    O.glTexSubImage2D(O.GL_TEXTURE_2D, 0, 0, 0, 1, 1, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixels));
    O.glBegin(O.GL_TRIANGLES);
    O.glEnd();
    try testing.expect(c.swap());
    const used = try h.texture(@as(u64, t));
    try testing.expectEqual(1, used.uses);
    try testing.expectEqual(3, used.writes);
    try testing.expectEqual(1, h.seen.last_draws.load(.monotonic));
    O.glDeleteTextures(1, &t);
    try testing.expectError(error.NotSeen, h.texture(@as(u64, t)));

    // Windows' own OpenGL has no shaders
    if (!c.hasDriver()) return;
    const gl = struct {
        fn of(comptime name: [:0]const u8) @FieldType(O.Context, name) {
            return @ptrCast(devices.opengl.wgl("wglGetProcAddress").?(name).?);
        }
    };
    const source: [*:0]const u8 = "void main() { gl_Position = vec4(0.0); }";
    const shader = gl.of("glCreateShader")(O.GL_VERTEX_SHADER);
    var text: ?*const u8 = @ptrCast(source);
    gl.of("glShaderSource")(shader, 1, @ptrCast(&text), null);
    gl.of("glCompileShader")(shader);
    const program = gl.of("glCreateProgram")();
    gl.of("glAttachShader")(program, shader);
    gl.of("glLinkProgram")(program);
    try testing.expectEqual(.vertex, (try h.shader(@as(u64, program))).stage.get());
    gl.of("glUseProgram")(program);
    try testing.expect(c.swap());
    try testing.expectEqual(1, (try h.shader(@as(u64, program))).uses);
    gl.of("glUseProgram")(0);
    gl.of("glDeleteProgram")(program);
}

test {
    _ = Resources;
    _ = @import("d3d12.zig");
}
