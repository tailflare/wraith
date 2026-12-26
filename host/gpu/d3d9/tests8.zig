//! What's recorded of D3D8 devices of our own, as if they were a game's.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const hook = @import("host_hook");
const devices = @import("lib_devices");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const left = @import("../left.zig").left;
const Observer = root.Observer;
const Replaced = root.Replaced;
const W = @import("wraith").Wraith;

const testing = std.testing;
const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D8;

const color: u32 = 0xFF102030;
const other: u32 = 0xFF405060;
const magenta: u32 = 0xFFFF00FF;
const cleared: u32 = 0xFF00FF00;
const vertex_format = D.D3DFVF_XYZRHW | D.D3DFVF_TEX1;

/// Past every pixel shader's.
const first_vertex_shader: u64 = 1 << 32;

/// ps_1_1: tex t0, mov r0, t0
const samples = [_]u32{ 0xFFFF0101, 0x00000042, 0xB00F0000, 0x00000001, 0x800F0000, 0xB0E40000, 0x0000FFFF };

/// A triangle over all of the frame, whose pixels are its texture's.
const Game = struct {
    d: devices.d3d8.Device,
    observer: *Observer,
    arena: std.heap.ArenaAllocator,
    texture: *D.IDirect3DTexture8,
    ps: u32 = 0,

    fn init() !Game {
        if (builtin.cpu.arch != .x86) return error.SkipZigTest;
        const d: devices.d3d8.Device = try .create(null);
        errdefer d.destroy();
        const observer: *Observer = try .create(testing.allocator);
        observer.d3d8.step(d.device);
        var g: Game = .{ .d = d, .observer = observer, .arena = .init(testing.allocator), .texture = undefined };
        g.texture = try g.made(0, .D3DPOOL_MANAGED);
        try g.fill(color);
        try check(d.device.CreatePixelShader(@constCast(&samples[0]), &g.ps));
        return g;
    }

    fn deinit(g: *Game) void {
        root.mark(null);
        root.counting.store(false, .monotonic);
        const d = g.d.device;
        _ = d.SetTexture(0, null);
        _ = d.SetPixelShader(0);
        com.release(g.texture);
        _ = d.DeletePixelShader(g.ps);
        if (!g.observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
        g.d.destroy();
        g.arena.deinit();
    }

    fn step(g: *Game) void {
        g.observer.d3d8.step(g.d.device);
    }

    fn made(g: *const Game, usage: u32, pool: D.D3DPOOL) !*D.IDirect3DTexture8 {
        var t: *D.IDirect3DTexture8 = undefined;
        try check(g.d.device.CreateTexture(1, 1, 1, usage, .D3DFMT_A8R8G8B8, pool, &t));
        return t;
    }

    fn fill(g: *const Game, pixel: u32) !void {
        var locked: D.D3DLOCKED_RECT = .{};
        try check(g.texture.LockRect(0, &locked, null, 0));
        @as(*align(1) u32, @ptrCast(locked.pBits.?)).* = pixel;
        try check(g.texture.UnlockRect(0));
    }

    fn seen(g: *Game, object: anytype) !W.SeenTexture {
        for (try g.observer.d3d8.seen.list(g.arena.allocator())) |t| if (t.handle == @intFromPtr(object)) return t;
        return error.NotSeen;
    }

    fn shader(g: *Game, handle: u64) !W.SeenShader {
        for (try g.observer.d3d8.listShaders(g.arena.allocator())) |s| if (s.handle == handle) return s;
        return error.NotSeen;
    }

    fn bind(g: *Game) !void {
        try check(g.d.device.SetPixelShader(g.ps));
        try check(g.d.device.SetTexture(0, @ptrCast(g.texture)));
    }

    fn draw(g: *Game) !void {
        const d = g.d.device;
        _ = d.SetVertexShader(vertex_format);
        _ = d.SetRenderState(.D3DRS_CULLMODE, 1);
        _ = d.SetRenderState(.D3DRS_ZENABLE, 0);
        const corners = [_][6]f32{ .{ 0, 0, 0, 1, 0, 0 }, .{ 128, 0, 0, 1, 1, 0 }, .{ 0, 128, 0, 1, 0, 1 } };
        try check(d.BeginScene());
        try check(d.DrawPrimitiveUP(.D3DPT_TRIANGLELIST, 1, @constCast(&corners), 24));
        try check(d.EndScene());
    }

    /// Into the frame, and gives a pixel of it.
    fn drawn(g: *Game) !u32 {
        try g.d.paint(.{ 0, 1, 0, 1 });
        try g.draw();
        const shot = try g.d.read(testing.allocator);
        defer testing.allocator.free(shot);
        const red, const green, const blue, _ = shot[4..8].*;
        return std.mem.readInt(u32, &.{ blue, green, red, 0xFF }, .little);
    }

    fn replace(g: *Game, one: *?*Replaced.One, on: bool) !void {
        if (on == (one.* != null)) return;
        const replaced = &g.observer.d3d8.seen.replaced;
        if (one.*) |x| replaced.remove(x);
        one.* = null;
        if (!on) return;
        const source: *Replaced.Source = try .create(testing.allocator, .{ .format = .b8g8r8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = try testing.allocator.dupe(u8, std.mem.asBytes(&other)) });
        defer source.release();
        one.* = try replaced.add(@intFromPtr(g.texture), source);
    }

    /// The texture that's set, and whether it's the game's.
    fn isTheirs(g: *Game) !bool {
        var now: ?*D.IDirect3DBaseTexture8 = null;
        try check(g.d.device.GetTexture(0, @ptrCast(&now)));
        defer com.release(now.?);
        try testing.expectEqual(@intFromPtr(g.texture), g.observer.d3d8.seen.replaced.theirs(@intFromPtr(now.?)));
        return @intFromPtr(now.?) == @intFromPtr(g.texture);
    }
};

fn check(hr: os.sys.Win32.Foundation.HRESULT) !void {
    if (!com.ok(hr)) return error.D3D8Failed;
}

test "D3D8's textures and shaders are listed until they're freed, with how often draws have them" {
    var g: Game = try .init();
    defer g.deinit();
    const d = &g.observer.d3d8;
    const brief = try g.made(@intCast(D.D3DUSAGE_RENDERTARGET), .D3DPOOL_DEFAULT);
    try testing.expect((try g.seen(brief)).target);
    const held = d.seen.hold(@intFromPtr(brief)).?;
    com.release(brief);
    _ = try g.seen(brief);
    held.drop();
    try testing.expectError(error.NotSeen, g.seen(brief));
    try testing.expectEqualStrings("A8R8G8B8", (try g.seen(g.texture)).format.slice());
    const code = d.findCode((try g.shader(g.ps)).hash).?;
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&samples), code.bytes);
    code.drop();

    root.counting.store(true, .monotonic);
    g.step();
    try g.bind();
    try g.fill(color);
    try testing.expectEqual(color, try g.drawn());
    g.step();
    try testing.expectEqual(1, d.uses.last_draws.load(.monotonic));
    const t = try g.seen(g.texture);
    try testing.expectEqual([3]u32{ 1, 1, 1 }, [3]u32{ t.writes, t.uses, t.draws.get().? });
    const s = try g.shader(g.ps);
    try testing.expectEqual([2]u32{ 1, 1 }, [2]u32{ s.uses, s.draws.get().? });

    // Nor are they counted once they needn't be
    root.counting.store(false, .monotonic);
    g.step();
    _ = try g.drawn();
    try testing.expectEqual(1, (try g.seen(g.texture)).uses);
}

test "a D3D8 vertex shader is told from a pixel shader and a layout, and is gone once it's deleted" {
    var g: Game = try .init();
    defer g.deinit();
    const d = g.d.device;
    // Stream 0 with a position, then vs_1_1: mov oPos, v0
    var layout = [_]u32{ 0x20000000, 0x40020000, 0xFFFFFFFF };
    var code = [_]u32{ 0xFFFE0101, 0x00000001, 0xC00F0000, 0x90E40000, 0x0000FFFF };
    var plain: u32 = 0;
    try check(d.CreateVertexShader(&layout[0], null, &plain, 0));
    defer _ = d.DeleteVertexShader(plain);
    try testing.expectError(error.NotSeen, g.shader(first_vertex_shader | plain));
    var vs: u32 = 0;
    try check(d.CreateVertexShader(&layout[0], &code[0], &vs, @intCast(D.D3DUSAGE_SOFTWAREPROCESSING)));
    const it = try g.shader(first_vertex_shader | vs);
    try testing.expectEqual(.vertex, it.stage.get().?);
    try testing.expectEqual(@sizeOf(@TypeOf(code)), it.length);
    try check(d.DeleteVertexShader(vs));
    g.step();
    try testing.expectError(error.NotSeen, g.shader(first_vertex_shader | vs));
}

test "D3D8 textures and shaders from before are listed once they're drawn with" {
    var g: Game = try .init();
    defer g.deinit();
    const d = g.d.device;
    Observer.setOn(false);
    var before: *D.IDirect3DCubeTexture8 = undefined;
    try check(d.CreateCubeTexture(16, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, &before));
    defer com.release(before);
    try testing.expectError(error.NotSeen, g.shader(g.ps));
    Observer.setOn(true);
    root.counting.store(true, .monotonic);
    g.step();
    try g.bind();
    try check(d.SetTexture(0, @ptrCast(before)));
    try g.draw();
    try testing.expectEqual(samples.len * 4, (try g.shader(g.ps)).length);
    const cube = try g.seen(before);
    try testing.expectEqual(.cube, cube.shape);
    try testing.expectEqual([2]u32{ 6, 1 }, [2]u32{ cube.layers, cube.uses });
}

test "a marked D3D8 texture or shader is drawn flat, or not at all, and a replaced one as ours, though it was set before" {
    var g: Game = try .init();
    defer g.deinit();
    // Never again after this
    try g.bind();
    var one: ?*Replaced.One = null;
    const texture: root.Marked = .{ .what = .texture, .handle = @intFromPtr(g.texture), .how = .highlight };
    const shader: root.Marked = .{ .handle = g.ps, .how = .highlight };
    for ([_]struct { ?root.Marked, u32, bool }{
        .{ null, color, false },
        .{ .{ .what = .texture, .handle = 16, .how = .hide }, color, false },
        .{ .{ .handle = first_vertex_shader | g.ps, .how = .hide }, color, false },
        .{ texture, magenta, false },
        .{ .{ .what = .texture, .handle = texture.handle, .how = .hide }, cleared, false },
        .{ shader, magenta, false },
        .{ .{ .handle = shader.handle, .how = .hide }, cleared, false },
        .{ null, other, true },
        .{ texture, magenta, true },
        .{ .{ .what = .texture, .handle = texture.handle, .how = .hide }, cleared, true },
        .{ null, color, false },
    }) |x| {
        errdefer std.debug.print("marked as {any}, replaced {}\n", .{ x[0], x[2] });
        root.mark(x[0]);
        try g.replace(&one, x[2]);
        g.step();
        try testing.expectEqual(x[1], try g.drawn());
        try testing.expectEqual(!x[2], try g.isTheirs());
        var now: u32 = 0;
        try check(g.d.device.GetPixelShader(&now));
        try testing.expectEqual(g.ps, now);
    }
}

test "a D3D8 device resets with what's ours on it" {
    var g: Game = try .init();
    defer g.deinit();
    var one: ?*Replaced.One = null;
    root.mark(.{ .handle = g.ps, .how = .highlight });
    try g.replace(&one, true);
    try g.bind();
    g.step();
    _ = try g.drawn();
    try testing.expect(g.d.reset(80, 64));
    root.mark(null);
    try g.bind();
    g.step();
    try testing.expectEqual(other, try g.drawn());
    try g.replace(&one, false);
}

test "D3D8 state blocks have the game's own textures, and ours are there once they're applied" {
    var g: Game = try .init();
    defer g.deinit();
    const d = g.d.device;
    try g.bind();
    var one: ?*Replaced.One = null;
    try g.replace(&one, true);
    g.step();
    try testing.expect(!try g.isTheirs());
    var blocks: [3]u32 = @splat(0);
    try check(d.CreateStateBlock(.D3DSBT_ALL, &blocks[0]));
    try check(d.CreateStateBlock(.D3DSBT_ALL, &blocks[1]));
    try check(d.CaptureStateBlock(blocks[1]));
    try check(d.BeginStateBlock());
    try check(d.SetTexture(0, @ptrCast(g.texture)));
    try check(d.EndStateBlock(&blocks[2]));
    defer for (blocks) |b| {
        _ = d.DeleteStateBlock(b);
    };
    try testing.expect(!try g.isTheirs());
    for (blocks) |b| {
        try check(d.SetTexture(0, null));
        try check(d.ApplyStateBlock(b));
        try testing.expect(!try g.isTheirs());
    }
    try g.replace(&one, false);
    g.step();
    for (blocks) |b| {
        try check(d.SetTexture(0, null));
        try check(d.ApplyStateBlock(b));
        try testing.expect(try g.isTheirs());
    }
}

test "a D3D8 device is known as it's made, though its DLL is loaded just before" {
    if (builtin.cpu.arch != .x86) return error.SkipZigTest;
    const loading: hook.Loading = try .start();
    const observer: *Observer = try .create(testing.allocator);
    defer if (!observer.destroy() or !loading.stop() or !hook.deinit()) @panic("a call never left a hook");
    const seen = &observer.d3d8.seen;
    const d: devices.d3d8.Device = try .create(null);
    defer d.destroy();
    try testing.expect(seen.saw_device.load(.monotonic));
    var t: *D.IDirect3DVolumeTexture8 = undefined;
    try check(d.device.CreateVolumeTexture(16, 8, 4, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_SYSTEMMEM, &t));
    const what, _ = seen.describe(@intFromPtr(t)).?;
    try testing.expectEqual([4]u32{ 16, 8, 4, 1 }, [4]u32{ what.size.width, what.size.height, what.depth, what.levels });
    com.release(t);
    try testing.expect(!seen.knows(@intFromPtr(t)));
}

test "a D3D8 frame's commands" {
    var g: Game = try .init();
    defer g.deinit();
    const uses = &g.observer.d3d8.uses;
    const c = g.d.device;
    var into: *D.IDirect3DSurface8 = undefined;
    try check(c.CreateRenderTarget(64, 64, g.d.format, .D3DMULTISAMPLE_NONE, os.sys.of(false), &into));
    defer com.release(into);
    var back: *D.IDirect3DSurface8 = undefined;
    try check(c.GetRenderTarget(&back));
    defer com.release(back);

    try testing.expect(try uses.take(null, null, .{}));
    try g.bind();
    try check(c.SetRenderTarget(into, null));
    try check(c.Clear(0, null, D.D3DCLEAR_TARGET, 0, 1, 0));
    _ = c.SetRenderState(.D3DRS_ALPHABLENDENABLE, 1);
    try g.draw();
    try check(c.CopyRects(into, null, 0, back, null));
    try check(c.SetRenderTarget(back, null));
    g.step();

    const f = uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    var kinds: [3]W.DrawnKind = undefined;
    try testing.expectEqual(kinds.len, f.given.len);
    for (&kinds, f.given) |*k, one| k.* = one.kind;
    try testing.expectEqualSlices(W.DrawnKind, &.{ .clear, .draw, .copy }, &kinds);
    try testing.expectEqual(null, f.passes[0].nanos.get());
    try testing.expectEqual(@intFromPtr(into), f.passes[0].targets.slice()[0].handle);
    const command = &f.commands.items[1];
    try testing.expectEqual(3, f.given[1].count);
    try testing.expectEqual(g.ps, f.given[1].pipeline);
    try testing.expectEqual(1, command.textures.count);
    try testing.expectEqual(@intFromPtr(g.texture), f.textures.items[command.textures.first].handle);
    try testing.expectEqual(W.DrawState{ .cull = .none, .writesDepth = false, .blends = true }, command.state.?);
    const copied = f.textures.items[f.commands.items[2].textures.first..][0..2];
    try testing.expectEqual([2]u64{ @intFromPtr(into), @intFromPtr(back) }, [2]u64{ copied[0].handle, copied[1].handle });
    try testing.expect(!copied[0].written and copied[1].written);
}

test "what a D3D8 texture has as each pass that draws into it ends" {
    var g: Game = try .init();
    defer g.deinit();
    const uses = &g.observer.d3d8.uses;
    const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .d3d8 = g.d.handles() }));
    defer made.release();
    const device = made.d3d8;
    const c = g.d.device;
    var into: *D.IDirect3DTexture8 = undefined;
    try check(c.CreateTexture(16, 16, 1, gpu.d3d9.n(D.D3DUSAGE_RENDERTARGET), .D3DFMT_A8R8G8B8, .D3DPOOL_DEFAULT, &into));
    defer com.release(into);
    var surface: *D.IDirect3DSurface8 = undefined;
    try check(into.GetSurfaceLevel(0, &surface));
    defer com.release(surface);
    var back: *D.IDirect3DSurface8 = undefined;
    try check(c.GetRenderTarget(&back));
    defer com.release(back);
    try testing.expect(try uses.take(null, device, .{}));
    while (uses.taking.isOn()) {
        for ([_]u32{ 0xFFFF0000, 0xFF00FF00, 0xFF0000FF }, [_]*D.IDirect3DSurface8{ surface, back, surface }) |with, to| {
            try check(c.SetRenderTarget(to, null));
            try check(c.Clear(0, null, D.D3DCLEAR_TARGET, with, 1, 0));
        }
        try check(c.SetRenderTarget(back, null));
        g.step();
    }
    const f = uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(3, f.passes.len);
    var copies = try uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]u32{ 0xFF0000, 0x0000FF }, [_]usize{ 0, 2 }) |x, pass| {
        try testing.expectEqual(x, try left(device, &copies, f, pass, @intFromPtr(into)) & 0xFFFFFF);
    }
}
