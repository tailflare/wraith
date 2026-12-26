//! Tells which pixels each D3D10 draw writes, by drawing it again into a channel of a canvas of ours. Without color, the depth's compared before and after.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const d3d11 = @import("../d3d11/root.zig");
const canvas = @import("../Canvases.zig");
const Shared = @import("../Shared.zig");
const its = @import("../d3d11/Spots.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D10;
const D11 = sys.Win32.Graphics.Direct3D11;
const log = std.log.scoped(.graphics);
const check = dxgi.check;
const Lists = root.Lists;
const Failure = root.Failure;
const Spots = @This();

const format: root.Dxgi = .DXGI_FORMAT_B8G8R8A8_UNORM;
const most_targets = D.D3D10_SIMULTANEOUS_RENDER_TARGET_COUNT;

canvases: canvas.Canvases(d3d11.Device, Target),
lists: *Lists,

/// The game's own.
device: *D.ID3D10Device,

/// For what has no pixel shader.
flat: *D.ID3D10PixelShader,

/// For each channel, without the shader's alpha to coverage and then with it.
blends: [canvas.channels][2]*D.ID3D10BlendState,

const Target = struct {
    device: *D.ID3D10Device,
    texture: *D.ID3D10Resource,
    target: *D.ID3D10RenderTargetView,
    is_sampled: bool,
    size: [2]u32,

    pub fn init(d: *d3d11.Device, shape: *const canvas.Shape) root.Error!Target {
        const c: its.Canvas = try .init(d.device, shape.*, format);
        defer c.drop();
        const device = try as(D.ID3D10Device, d.device);
        errdefer com.release(device);
        const target = try as(D.ID3D10RenderTargetView, c.target);
        var texture: *D.ID3D10Resource = undefined;
        target.GetResource(&texture);
        return .{ .device = device, .texture = texture, .target = target, .is_sampled = shape.samples > 1, .size = .{ shape.width, shape.height } };
    }

    pub fn deinit(t: *const Target) void {
        com.release(t.target);
        com.release(t.texture);
        com.release(t.device);
    }

    pub fn share(t: *const Target, d: *d3d11.Device) root.Error!*Shared {
        const of = Shared.Of.init(format, t.size, 1, 0) catch unreachable;
        const to = try d.shares.take(d, of.shape(format, 1), of);
        errdefer to.it.release();
        const into = try as(D.ID3D10Resource, to.held);
        defer com.release(into);
        if (t.is_sampled) t.device.ResolveSubresource(into, 0, t.texture, 0, format) else t.device.CopySubresourceRegion(into, 0, 0, 0, 0, t.texture, 0, null);
        return to.it;
    }
};

/// D3D11's `x` as D3D10 has it, or the other way. The caller's.
fn as(comptime T: type, x: anytype) Failure!*T {
    return com.query(T, x) orelse error.Failed;
}

pub fn create(a: std.mem.Allocator, d: *d3d11.Device, room: Lists.Room) root.Error!*Spots {
    const s = try a.create(Spots);
    errdefer a.destroy(s);
    s.canvases = try .create(d, room);
    errdefer s.canvases.deinit();
    s.lists = s.canvases.lists();
    s.device = try as(D.ID3D10Device, d.device);
    errdefer com.release(s.device);
    const code = root.shaders.dxbc.psFlat;
    try check(s.device.CreatePixelShader(@constCast(code.ptr), code.len, &s.flat));
    errdefer com.release(s.flat);
    const all: *[canvas.channels * 2]*D.ID3D10BlendState = @ptrCast(&s.blends);
    var made: usize = 0;
    errdefer for (all[0..made]) |x| com.release(x);
    for (all) |*to| {
        const x = try its.makeBlend(d.device, made % 2 != 0, @as(u8, 1) << @intCast(made / 2));
        defer com.release(x);
        to.* = try as(D.ID3D10BlendState, x);
        made += 1;
    }
    return s;
}

pub fn drop(s: *Spots) void {
    const a = s.canvases.device.a;
    for (s.blends) |both| for (both) |x| com.release(x);
    com.release(s.flat);
    com.release(s.device);
    s.canvases.deinit();
    a.destroy(s);
}

/// Empties its lists, for another frame.
pub fn clear(s: *Spots) Failure!void {
    try s.canvases.clear();
}

pub fn finish(s: *Spots) root.Error!void {
    try s.canvases.finish();
}

/// What the game has set where ours goes. With references.
const Theirs = struct {
    targets: [most_targets]?*D.ID3D10RenderTargetView = @splat(null),
    depth: ?*D.ID3D10DepthStencilView = null,
    blend: ?*D.ID3D10BlendState = null,
    factor: [4]f32 = undefined,
    mask: u32 = undefined,
    tests: ?*D.ID3D10DepthStencilState = null,
    stencil: u32 = undefined,
    pixel: ?*D.ID3D10PixelShader = null,

    fn of(cx: *D.ID3D10Device) Theirs {
        var t: Theirs = .{};
        cx.OMGetRenderTargets(most_targets, @ptrCast(&t.targets), @ptrCast(&t.depth));
        cx.OMGetBlendState(@ptrCast(&t.blend), &t.factor[0], &t.mask);
        cx.OMGetDepthStencilState(@ptrCast(&t.tests), &t.stencil);
        cx.PSGetShader(@ptrCast(&t.pixel));
        return t;
    }

    fn hasTarget(t: *const Theirs) bool {
        return for (t.targets) |x| {
            if (x != null) break true;
        } else false;
    }

    fn putBack(t: *Theirs, cx: *D.ID3D10Device) void {
        cx.PSSetShader(t.pixel);
        cx.OMSetDepthStencilState(t.tests, t.stencil);
        cx.OMSetBlendState(t.blend, &t.factor[0], t.mask);
        cx.OMSetRenderTargets(most_targets, @ptrCast(&t.targets), t.depth);
        for (t.targets) |one| if (one) |x| com.release(x);
        inline for (.{ t.depth, t.blend, t.tests, t.pixel }) |one| if (one) |x| com.release(x);
    }
};

/// Adds what the draw that `again.run()` does would write, or `again.instead()` as the game's own. `outputs` are its pixel shader's, if known. Puts the game's state back.
pub fn add(s: *Spots, cx: *D.ID3D10Device, outputs: ?u8, again: anytype) root.Error!Lists.Added {
    var theirs: Theirs = .of(cx);
    defer theirs.putBack(cx);
    const depth: ?*D11.ID3D11DepthStencilView = if (theirs.depth) |x| try as(D11.ID3D11DepthStencilView, x) else null;
    defer if (depth) |x| com.release(x);
    const shape = shape: {
        for (theirs.targets) |one| if (one) |x| {
            const view = try as(D11.ID3D11RenderTargetView, x);
            defer com.release(view);
            break :shape its.shapeOf(view);
        };
        break :shape its.shapeOf(depth orelse return error.Unsupported);
    } orelse return error.Unsupported;
    if (theirs.pixel != null and (outputs orelse @intFromBool(theirs.hasTarget())) == 0) return s.addDepth(cx, depth orelse return s.lists.next(shape.width, shape.height), shape, again);
    const tests = tests: {
        const old = if (theirs.tests) |x| try as(D11.ID3D11DepthStencilState, x) else null;
        defer if (old) |x| com.release(x);
        const new = try its.onlyTests(s.canvases.device.device, old);
        defer com.release(new);
        break :tests try as(D.ID3D10DepthStencilState, new);
    };
    defer com.release(tests);
    const covers = if (theirs.blend) |x| covers: {
        var desc: D.D3D10_BLEND_DESC = .{};
        x.GetDesc(&desc);
        break :covers sys.ok(desc.AlphaToCoverageEnable);
    } else false;
    const c = try s.canvases.next(shape);
    const place: usize = if (theirs.pixel != null) @ctz(outputs orelse 1) else 0;
    var into: [most_targets]?*D.ID3D10RenderTargetView = @splat(null);
    into[place] = c.target.target;
    var ones: [4]f32 = @splat(1);
    if (c.count == 0) cx.ClearRenderTargetView(c.target.target, &ones[0]);
    cx.OMSetRenderTargets(@intCast(place + 1), @ptrCast(&into), theirs.depth);
    cx.OMSetDepthStencilState(tests, theirs.stencil);
    cx.OMSetBlendState(s.blends[c.count][@intFromBool(covers and theirs.pixel != null)], &theirs.factor[0], theirs.mask);
    if (theirs.pixel == null) cx.PSSetShader(s.flat);
    again.run();
    // So it can be copied
    cx.OMSetRenderTargets(0, null, null);
    return s.canvases.drew(c);
}

/// What the game's own draw changes, as D3D10.0 can't copy into a depth.
fn addDepth(s: *Spots, cx: *D.ID3D10Device, view: *D11.ID3D11DepthStencilView, shape: canvas.Shape, again: anytype) root.Error!Lists.Added {
    const level = s.canvases.device.device.GetFeatureLevel();
    if (shape.samples > 1 and @backingInt(level) < @backingInt(@as(@TypeOf(level), .D3D_FEATURE_LEVEL_10_1))) {
        log.debug("can't tell where a draw writes: D3D10.0 can't copy a multisampled depth", .{});
        return error.Unsupported;
    }
    const from: its.DepthPart = try .of(view, shape);
    defer from.drop();
    const before = try s.shareDepth(cx, &from);
    again.instead();
    const after = s.shareDepth(cx, &from) catch |err| {
        before.release();
        return err;
    };
    return s.canvases.compare(shape, after, before);
}

/// Its first layer.
fn shareDepth(s: *Spots, cx: *D.ID3D10Device, from: *const its.DepthPart) root.Error!*Shared {
    const d = s.canvases.device;
    const of: Shared.Of = try .init(from.as.copy, .{ from.shape.width, from.shape.height }, 1, 0);
    var shape = of.shape(from.as.copy, from.shape.samples);
    shape.quality = from.shape.quality;
    const one = try d.shares.take(d, shape, of);
    errdefer one.it.release();
    const to = try as(D.ID3D10Resource, one.held);
    defer com.release(to);
    const source = try as(D.ID3D10Resource, from.texture);
    defer com.release(source);
    cx.CopySubresourceRegion(to, 0, 0, 0, 0, source, from.layer(0), null);
    return one.it;
}
