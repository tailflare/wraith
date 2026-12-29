//! What's recorded of D3D9 devices of our own, as if they were a game's.

const std = @import("std");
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
const D = os.sys.Win32.Graphics.Direct3D9;

const color: u32 = 0xFF102030;
const other: u32 = 0xFF405060;
const magenta: u32 = 0xFFFF00FF;
const cleared: u32 = 0xFF00FF00;

/// ps_2_0: dcl t0.xy, dcl_2d s1, texld r0, t0, s1, mov oC0, r0
const samples = [_]u32{ 0xFFFF0200, 0x0200001F, 0x80000000, 0xB0030000, 0x0200001F, 0x90000000, 0xA00F0801, 0x03000042, 0x800F0000, 0xB0E40000, 0xA0E40801, 0x02000001, 0x800F0800, 0x80E40000, 0x0000FFFF };

/// A triangle over all of the frame, whose pixels are its texture's.
const Game = struct {
    d: devices.d3d9.Device,
    observer: *Observer,
    arena: std.heap.ArenaAllocator,
    texture: *D.IDirect3DTexture9,
    ps: *D.IDirect3DPixelShader9,

    fn init(ex: bool) !Game {
        const d: devices.d3d9.Device = try .create(.{ .ex = ex });
        errdefer d.destroy();
        var params: D.D3DDEVICE_CREATION_PARAMETERS = .{};
        _ = d.device.GetCreationParameters(&params);
        // The runner's may have no GPU
        if (params.DeviceType != .D3DDEVTYPE_HAL) return error.SkipZigTest;
        const observer: *Observer = try .create(testing.allocator);
        observer.d3d9.step(d.device);
        var g: Game = .{ .d = d, .observer = observer, .arena = .init(testing.allocator), .texture = undefined, .ps = undefined };
        g.texture = try g.made(if (ex) gpu.d3d9.n(D.D3DUSAGE_DYNAMIC) else 0, if (ex) .D3DPOOL_DEFAULT else .D3DPOOL_MANAGED);
        try g.fill(color);
        try check(d.device.CreatePixelShader(@constCast(&samples[0]), &g.ps));
        return g;
    }

    fn deinit(g: *Game) void {
        root.mark(null);
        root.counting.store(false, .monotonic);
        const d = g.d.device;
        _ = d.SetTexture(1, null);
        _ = d.SetPixelShader(null);
        com.release(g.texture);
        com.release(g.ps);
        if (!g.observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
        g.d.destroy();
        g.arena.deinit();
    }

    fn step(g: *Game) void {
        g.observer.d3d9.step(g.d.device);
    }

    fn made(g: *const Game, usage: u32, pool: D.D3DPOOL) !*D.IDirect3DTexture9 {
        var t: *D.IDirect3DTexture9 = undefined;
        try check(g.d.device.CreateTexture(1, 1, 1, usage, .D3DFMT_A8R8G8B8, pool, &t, null));
        return t;
    }

    fn fill(g: *const Game, pixel: u32) !void {
        var locked: D.D3DLOCKED_RECT = .{};
        try check(g.texture.LockRect(0, &locked, null, 0));
        @as(*align(1) u32, @ptrCast(locked.pBits.?)).* = pixel;
        try check(g.texture.UnlockRect(0));
    }

    fn target(g: *const Game) !*D.IDirect3DTexture9 {
        return g.made(gpu.d3d9.n(D.D3DUSAGE_RENDERTARGET), .D3DPOOL_DEFAULT);
    }

    fn seen(g: *Game, object: anytype) !W.SeenTexture {
        for (try g.observer.d3d9.seen.list(g.arena.allocator())) |t| if (t.handle == @intFromPtr(object)) return t;
        return error.NotSeen;
    }

    fn shader(g: *Game, object: anytype) !W.SeenShader {
        for (try g.observer.d3d9.listShaders(g.arena.allocator())) |s| if (s.handle == @intFromPtr(object)) return s;
        return error.NotSeen;
    }

    fn bind(g: *Game) !void {
        try check(g.d.device.SetPixelShader(g.ps));
        try check(g.d.device.SetTexture(1, @ptrCast(g.texture)));
    }

    fn draw(g: *Game) !void {
        const d = g.d.device;
        _ = d.SetFVF(D.D3DFVF_XYZRHW | D.D3DFVF_TEX1);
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
        const red, const green, const blue, _ = shot[(32 * 64 + 32) * 4 ..][0..4].*;
        return std.mem.readInt(u32, &.{ blue, green, red, 0xFF }, .little);
    }

    fn replace(g: *Game, one: *?*Replaced.One, on: bool) !void {
        if (on == (one.* != null)) return;
        const replaced = &g.observer.d3d9.seen.replaced;
        if (one.*) |x| replaced.remove(x);
        one.* = null;
        if (!on) return;
        const source: *Replaced.Source = try .create(testing.allocator, .{ .format = .b8g8r8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = try testing.allocator.dupe(u8, std.mem.asBytes(&other)) });
        defer source.release();
        one.* = try replaced.add(@intFromPtr(g.texture), source);
    }

    /// The texture that's set, and whether it's the game's.
    fn isTheirs(g: *Game) !bool {
        var now: ?*D.IDirect3DBaseTexture9 = null;
        try check(g.d.device.GetTexture(1, @ptrCast(&now)));
        defer com.release(now.?);
        try testing.expectEqual(@intFromPtr(g.texture), g.observer.d3d9.seen.replaced.theirs(@intFromPtr(now.?)));
        return @intFromPtr(now.?) == @intFromPtr(g.texture);
    }
};

fn check(hr: os.sys.Win32.Foundation.HRESULT) !void {
    if (!com.ok(hr)) return error.D3D9Failed;
}

test "D3D9's textures and shaders are listed until they're freed, with how often draws have them" {
    var g: Game = try .init(false);
    defer g.deinit();
    const d = &g.observer.d3d9;
    const brief = try g.target();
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

test "a D3D9 texture is known again after notices came off, and outlives them" {
    var g: Game = try .init(false);
    const d = &g.observer.d3d9;
    const t = try g.target();
    const brief = try g.target();
    d.leave();
    try testing.expectError(error.NotSeen, g.seen(t));
    d.enter();
    const again = try g.target();
    d.leave();
    com.release(brief);
    com.release(again);
    d.enter();
    const device = g.d.device;
    _ = device.AddRef();
    defer _ = device.Release();
    g.deinit();
    com.release(t);
}

test "a D3D9 shader the game's let go of is listed while it's set, and so is one from before" {
    var g: Game = try .init(false);
    defer g.deinit();
    const d = g.d.device;
    var brief: *D.IDirect3DPixelShader9 = undefined;
    try check(d.CreatePixelShader(@constCast(&samples[0]), &brief));
    com.release(brief);
    g.step();
    try testing.expectError(error.NotSeen, g.shader(brief));
    try check(d.CreatePixelShader(@constCast(&samples[0]), &brief));
    try check(d.SetPixelShader(brief));
    com.release(brief);
    g.step();
    _ = try g.shader(brief);
    try check(d.SetPixelShader(null));
    g.step();
    try testing.expectError(error.NotSeen, g.shader(brief));

    Observer.setOn(false);
    var before: *D.IDirect3DCubeTexture9 = undefined;
    try check(d.CreateCubeTexture(16, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_MANAGED, &before, null));
    defer com.release(before);
    try testing.expectError(error.NotSeen, g.shader(g.ps));
    Observer.setOn(true);
    root.counting.store(true, .monotonic);
    g.step();
    try g.bind();
    try check(d.SetTexture(1, @ptrCast(before)));
    try g.draw();
    try testing.expectEqual(samples.len * 4, (try g.shader(g.ps)).length);
    const cube = try g.seen(before);
    try testing.expectEqual(.cube, cube.shape);
    try testing.expectEqual([2]u32{ 6, 1 }, [2]u32{ cube.layers, cube.uses });
}

test "a marked D3D9 texture or shader is drawn flat, or not at all, and a replaced one as ours, though it was set before" {
    for ([_]bool{ false, true }) |ex| {
        var g: Game = try .init(ex);
        defer g.deinit();
        // Never again after this
        try g.bind();
        var one: ?*Replaced.One = null;
        const texture: root.Marked = .{ .what = .texture, .handle = @intFromPtr(g.texture), .how = .highlight };
        const shader: root.Marked = .{ .handle = @intFromPtr(g.ps), .how = .highlight };
        for ([_]struct { ?root.Marked, u32, bool }{
            .{ null, color, false },
            .{ .{ .what = .texture, .handle = 16, .how = .hide }, color, false },
            .{ texture, magenta, false },
            .{ .{ .what = .texture, .handle = texture.handle, .how = .hide }, cleared, false },
            .{ shader, magenta, false },
            .{ .{ .handle = shader.handle, .how = .hide }, cleared, false },
            .{ null, other, true },
            .{ texture, magenta, true },
            .{ .{ .what = .texture, .handle = texture.handle, .how = .hide }, cleared, true },
            .{ null, color, false },
        }) |x| {
            errdefer std.debug.print("marked as {any}, replaced {}, ex {}\n", .{ x[0], x[2], ex });
            root.mark(x[0]);
            try g.replace(&one, x[2]);
            g.step();
            try testing.expectEqual(x[1], try g.drawn());
            try testing.expectEqual(!x[2], try g.isTheirs());
            var now: ?*D.IDirect3DPixelShader9 = null;
            try check(g.d.device.GetPixelShader(@ptrCast(&now)));
            defer com.release(now.?);
            try testing.expectEqual(g.ps, now.?);
        }
    }
}

test "a D3D9 device resets with what's ours on it" {
    var g: Game = try .init(false);
    defer g.deinit();
    var one: ?*Replaced.One = null;
    root.mark(.{ .handle = @intFromPtr(g.ps), .how = .highlight });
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

test "D3D9 state blocks have the game's own textures, and ours are there once they're applied" {
    var g: Game = try .init(false);
    defer g.deinit();
    const d = g.d.device;
    try g.bind();
    var one: ?*Replaced.One = null;
    try g.replace(&one, true);
    g.step();
    try testing.expect(!try g.isTheirs());
    var blocks: [3]*D.IDirect3DStateBlock9 = undefined;
    try check(d.CreateStateBlock(.D3DSBT_ALL, &blocks[0]));
    try check(d.CreateStateBlock(.D3DSBT_ALL, &blocks[1]));
    try check(blocks[1].Capture());
    try check(d.BeginStateBlock());
    try check(d.SetTexture(1, @ptrCast(g.texture)));
    try check(d.EndStateBlock(&blocks[2]));
    defer for (blocks) |b| com.release(b);
    try testing.expect(!try g.isTheirs());
    for (blocks) |b| {
        try check(d.SetTexture(1, null));
        try check(b.Apply());
        try testing.expect(!try g.isTheirs());
    }
    try g.replace(&one, false);
    g.step();
    for (blocks) |b| {
        try check(d.SetTexture(1, null));
        try check(b.Apply());
        try testing.expect(try g.isTheirs());
    }
}

test "a D3D9 device is known as it's made, though its DLL is loaded just before" {
    const loading: hook.Loading = try .start();
    const observer: *Observer = try .create(testing.allocator);
    defer if (!observer.destroy() or !loading.stop() or !hook.deinit()) @panic("a call never left a hook");
    const seen = &observer.d3d9.seen;
    for ([_]bool{ false, true }) |ex| {
        seen.saw_device.store(false, .monotonic);
        const d: devices.d3d9.Device = try .create(.{ .ex = ex });
        defer d.destroy();
        try testing.expect(seen.saw_device.load(.monotonic));
        var t: *D.IDirect3DVolumeTexture9 = undefined;
        try check(d.device.CreateVolumeTexture(16, 8, 4, 1, 0, .D3DFMT_A8R8G8B8, .D3DPOOL_SYSTEMMEM, &t, null));
        const what, _ = seen.describe(@intFromPtr(t)).?;
        try testing.expectEqual([4]u32{ 16, 8, 4, 1 }, [4]u32{ what.size.width, what.size.height, what.depth, what.levels });
        com.release(t);
        try testing.expect(!seen.knows(@intFromPtr(t)));
    }
}

test "a D3D9 frame's commands, and how long they took" {
    var g: Game = try .init(false);
    defer g.deinit();
    const d = &g.observer.d3d9;
    const device = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .d3d9 = g.d.handles() }));
    defer device.release();
    const clock = try gpu.Clock.create(device);
    defer {
        d.uses.dropClock();
        clock.destroy();
    }
    const into = try g.target();
    defer com.release(into);
    var level: *D.IDirect3DSurface9 = undefined;
    try check(into.GetSurfaceLevel(0, &level));
    defer com.release(level);
    var back: *D.IDirect3DSurface9 = undefined;
    try check(g.d.device.GetRenderTarget(0, &back));
    defer com.release(back);

    try testing.expect(try d.uses.take(clock.d3d9, null, .{}));
    const c = g.d.device;
    try g.bind();
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    _ = D.D3DPERF_BeginEvent(0, wide("scene"));
    try check(c.SetRenderTarget(0, level));
    try check(c.Clear(0, null, D.D3DCLEAR_TARGET, 0, 1, 0));
    _ = c.SetRenderState(.D3DRS_ALPHABLENDENABLE, 1);
    try g.draw();
    _ = D.D3DPERF_EndEvent();
    try check(c.StretchRect(level, null, back, null, .D3DTEXF_NONE));
    try check(c.SetRenderTarget(0, back));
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
    var kinds: [3]W.DrawnKind = undefined;
    try testing.expectEqual(kinds.len, f.given.len);
    for (&kinds, f.given) |*k, one| k.* = one.kind;
    try testing.expectEqualSlices(W.DrawnKind, &.{ .clear, .draw, .copy }, &kinds);
    const pass = f.passes[0];
    try testing.expect(pass.nanos.get() != null);
    try testing.expectEqualStrings("scene", pass.name.slice());
    try testing.expectEqual(@intFromPtr(into), pass.targets.slice()[0].handle);
    const command = &f.commands.items[1];
    try testing.expectEqual([2]u32{ 3, 1 }, [2]u32{ f.given[1].count, f.given[1].instances });
    try testing.expectEqual(@intFromPtr(g.ps), f.given[1].pipeline);
    try testing.expectEqual(1, command.textures.count);
    const read = f.textures.items[command.textures.first];
    try testing.expectEqual(@intFromPtr(g.texture), read.handle);
    try testing.expectEqual(1, read.register);
    try testing.expectEqual(W.DrawState{ .cull = .none, .writesDepth = false, .blends = true }, command.state.?);
    const copied = f.textures.items[f.commands.items[2].textures.first..][0..2];
    try testing.expectEqual([2]u64{ @intFromPtr(into), @intFromPtr(back) }, [2]u64{ copied[0].handle, copied[1].handle });
    try testing.expect(!copied[0].written and copied[1].written);
}

test "what a D3D9 texture has as each pass that draws into it ends" {
    var g: Game = try .init(false);
    defer g.deinit();
    const uses = &g.observer.d3d9.uses;
    const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .d3d9 = g.d.handles() }));
    defer made.release();
    const device = made.d3d9;
    const c = g.d.device;
    const into = try g.target();
    defer com.release(into);
    var surface: *D.IDirect3DSurface9 = undefined;
    try check(into.GetSurfaceLevel(0, &surface));
    defer com.release(surface);
    var back: *D.IDirect3DSurface9 = undefined;
    try check(c.GetRenderTarget(0, &back));
    defer com.release(back);
    try testing.expect(try uses.take(null, device, .{}));
    while (uses.taking.isOn()) {
        for ([_]u32{ 0xFFFF0000, 0xFF00FF00, 0xFF0000FF }, [_]*D.IDirect3DSurface9{ surface, back, surface }) |with, to| {
            try check(c.SetRenderTarget(0, to));
            try check(c.Clear(0, null, D.D3DCLEAR_TARGET, with, 1, 0));
        }
        try check(c.SetRenderTarget(0, back));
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

test "what a D3D9 frame reads is copied as each draw finds it" {
    for ([_]bool{ false, true }) |ex| {
        var g: Game = try .init(ex);
        defer g.deinit();
        const uses = &g.observer.d3d9.uses;
        const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .d3d9 = g.d.handles() }));
        defer made.release();
        const into = try g.target();
        defer com.release(into);
        var surface: *D.IDirect3DSurface9 = undefined;
        try check(into.GetSurfaceLevel(0, &surface));
        defer com.release(surface);
        var back: *D.IDirect3DSurface9 = undefined;
        try check(g.d.device.GetRenderTarget(0, &back));
        defer com.release(back);
        try g.bind();
        try testing.expect(try uses.take(null, made.d3d9, .{}));
        while (uses.taking.isOn()) {
            for ([_]u32{ 0xFFFF0000, 0xFF0000FF }, [_]*D.IDirect3DSurface9{ surface, back }) |pixel, to| {
                try g.fill(pixel);
                try check(g.d.device.SetRenderTarget(0, to));
                // The second finds it as it was
                for (0..2) |_| try g.draw();
            }
            g.step();
        }
        const f = uses.taking.taken().?;
        defer f.destroy();
        try f.finish(&.{});
        try testing.expectEqual(2, f.passes.len);
        for ([_]usize{ 1, 0, 1, 0 }, f.commands.items) |count, *c| try testing.expectEqual(count, c.before.len);
        var copies = try uses.taking.copies(f);
        defer copies.deinit(testing.allocator);
        for ([_]u32{ 0xFF0000, 0x0000FF }, 0..) |x, pass| try testing.expectEqual(x, try left(made.d3d9, &copies, f, pass, @intFromPtr(g.texture)) & 0xFFFFFF);
    }
}
