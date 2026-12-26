//! Adds which pixels each D3D11 draw writes to `Lists`, by drawing it again into a target of ours, or a copy of the depth if it writes no color.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const d3d11 = @import("root.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Failure = root.Failure;
const check = dxgi.check;
const Lists = root.Lists;
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;
const Spots = @This();

/// Where `csSpots` has what it's given, `before` right after `drawn`.
const At = root.shaders.dxbc.csSpotsDepthAt;

comptime {
    std.debug.assert(At.before == At.drawn + 1);
}

const most_targets = D.D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT;
const Uav = D.ID3D11UnorderedAccessView;
const Target = D.ID3D11RenderTargetView;
const Depth = D.ID3D11DepthStencilView;

a: std.mem.Allocator,
refs: os.atomic.RefCount(u32) = .init(1),
device: *D.ID3D11Device,

/// The game's own.
context: *D.ID3D11DeviceContext,

shares: *d3d11.Device,
lists: *Lists,

/// Their texture.
texture: *D.ID3D11Texture2D,

into: *Uav,

/// Which draw, for `packs`.
adding: *D.ID3D11Buffer,

/// For one sample a pixel and for more, of what's drawn, then the same of depths.
packs: [4]*D.ID3D11ComputeShader,

/// For what has no pixel shader.
flat: *D.ID3D11PixelShader,

/// Makes whatever's written 0, without the shader's alpha to coverage and with it.
blends: [2]*D.ID3D11BlendState,

/// For `canvases`, as a game can record on any thread.
lock: os.sync.Mutex = .{},

/// What's drawn into, one of each shape.
canvases: std.ArrayList(Canvas) = .empty,

pub const Shape = struct {
    width: u32,
    height: u32,
    samples: u32 = 1,
    quality: u32 = 0,
    layers: u32 = 1,

    fn desc(s: *const Shape, format: root.Dxgi, binds: D.D3D11_BIND_FLAG) D.D3D11_TEXTURE2D_DESC {
        return .{ .Width = s.width, .Height = s.height, .MipLevels = 1, .ArraySize = s.layers, .Format = format, .SampleDesc = .{ .Count = s.samples, .Quality = s.quality }, .Usage = .D3D11_USAGE_DEFAULT, .BindFlags = binds };
    }
};

pub const Canvas = struct {
    shape: Shape,
    target: *Target,
    view: *D.ID3D11ShaderResourceView,

    pub fn init(device: *D.ID3D11Device, shape: Shape, format: root.Dxgi) Failure!Canvas {
        var desc = shape.desc(format, .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true });
        var texture: *D.ID3D11Texture2D = undefined;
        try check(device.CreateTexture2D(&desc, null, &texture));
        defer com.release(texture);
        var c: Canvas = .{ .shape = shape, .target = undefined, .view = try firstLayer(device, texture, format) };
        errdefer com.release(c.view);
        var target: D.D3D11_RENDER_TARGET_VIEW_DESC = .{ .Format = format };
        if (shape.samples > 1) {
            target.ViewDimension = .D3D11_RTV_DIMENSION_TEXTURE2DMSARRAY;
            target.Anonymous = .{ .Texture2DMSArray = .{ .FirstArraySlice = 0, .ArraySize = shape.layers } };
        } else {
            target.ViewDimension = .D3D11_RTV_DIMENSION_TEXTURE2DARRAY;
            target.Anonymous = .{ .Texture2DArray = .{ .MipSlice = 0, .FirstArraySlice = 0, .ArraySize = shape.layers } };
        }
        try check(device.CreateRenderTargetView(@ptrCast(texture), &target, &c.target));
        return c;
    }

    pub fn drop(c: *const Canvas) void {
        com.release(c.target);
        com.release(c.view);
    }
};

/// Whether it can have the compute shaders.
fn isSupported(device: *D.ID3D11Device) bool {
    const level = device.GetFeatureLevel();
    return @backingInt(level) >= @backingInt(@as(@TypeOf(level), .D3D_FEATURE_LEVEL_11_0));
}

/// With its lists empty. Unsupported on an older card.
pub fn create(a: std.mem.Allocator, d: *d3d11.Device, room: Lists.Room) root.Error!*Spots {
    const device = d.device;
    if (!isSupported(device)) return error.Unsupported;
    const code = root.shaders.dxbc;
    const s = try a.create(Spots);
    errdefer a.destroy(s);
    s.* = .{ .a = a, .device = device, .context = d.context, .shares = d, .lists = undefined, .texture = undefined, .into = undefined, .adding = undefined, .packs = undefined, .flat = undefined, .blends = undefined };
    var made: usize = 0;
    errdefer for (s.packs[0..made]) |x| com.release(x);
    for ([_][]const u8{ code.csSpots, code.csSpotsSampled, code.csSpotsDepth, code.csSpotsDepthSampled }, &s.packs) |c, *to| {
        try check(device.CreateComputeShader(@constCast(c.ptr), c.len, null, to));
        made += 1;
    }
    try check(device.CreatePixelShader(@constCast(code.psFlat.ptr), code.psFlat.len, null, &s.flat));
    errdefer com.release(s.flat);
    s.blends[0] = try makeBlend(device, false, 0xF);
    errdefer com.release(s.blends[0]);
    s.blends[1] = try makeBlend(device, true, 0xF);
    errdefer com.release(s.blends[1]);
    var desc: D.D3D11_BUFFER_DESC = .{ .ByteWidth = @sizeOf(Shaders.Lists), .Usage = .D3D11_USAGE_DEFAULT, .BindFlags = .{ .D3D11_BIND_CONSTANT_BUFFER = true } };
    try check(device.CreateBuffer(&desc, null, &s.adding));
    errdefer com.release(s.adding);
    const size = try room.size();
    s.texture = try (d3d11.drawing.On{ .device = device, .context = d.context }).texture(size[0], size[1], 1, .DXGI_FORMAT_R32_UINT, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_UNORDERED_ACCESS = true }, .{});
    errdefer com.release(s.texture);
    try check(device.CreateUnorderedAccessView(@ptrCast(s.texture), null, &s.into));
    errdefer com.release(s.into);
    s.lists = try .create(a, room);
    com.addRef(device);
    try s.clear();
    return s;
}

pub fn hold(s: *Spots) *Spots {
    s.refs.retain();
    return s;
}

/// Lets go of a reference.
pub fn drop(s: *Spots) void {
    if (!s.refs.release()) return;
    s.lists.release();
    com.release(s.into);
    com.release(s.texture);
    com.release(s.adding);
    for (s.canvases.items) |*c| c.drop();
    s.canvases.deinit(s.a);
    for (s.blends) |x| com.release(x);
    com.release(s.flat);
    for (s.packs) |x| com.release(x);
    com.release(s.device);
    s.a.destroy(s);
}

/// Empties its lists, for another frame.
pub fn clear(s: *Spots) Failure!void {
    var zeros: [4]u32 = @splat(0);
    s.context.ClearUnorderedAccessViewUint(s.into, &zeros[0]);
    s.lists.clear();
}

/// Has a copy of what's been added in the lists.
pub fn finish(s: *Spots) root.Error!void {
    var why: root.Unsupported = undefined;
    s.lists.it = try s.shares.share(s.context, .{ .handle = @intFromPtr(s.texture), .states = .{ .all = .{ .access = 0 } } }, .{}, &why);
}

/// Makes what's written 0, only in the channels of `mask`.
pub fn makeBlend(device: *D.ID3D11Device, covers: bool, mask: u8) Failure!*D.ID3D11BlendState {
    var desc: D.D3D11_BLEND_DESC = .{ .AlphaToCoverageEnable = sys.of(covers) };
    desc.RenderTarget[0] = .{
        .BlendEnable = sys.of(true),
        .SrcBlend = .D3D11_BLEND_ZERO,
        .DestBlend = .D3D11_BLEND_ZERO,
        .BlendOp = .D3D11_BLEND_OP_ADD,
        .SrcBlendAlpha = .D3D11_BLEND_ZERO,
        .DestBlendAlpha = .D3D11_BLEND_ZERO,
        .BlendOpAlpha = .D3D11_BLEND_OP_ADD,
        .RenderTargetWriteMask = mask,
    };
    var out: *D.ID3D11BlendState = undefined;
    try check(device.CreateBlendState(&desc, &out));
    return out;
}

/// What the game has set where ours goes. With references.
const Theirs = struct {
    targets: [most_targets]?*Target = @splat(null),
    depth: ?*Depth = null,
    unordered: [most_targets]?*Uav = @splat(null),
    blend: ?*D.ID3D11BlendState = null,
    factor: [4]f32 = undefined,
    mask: u32 = undefined,
    tests: ?*D.ID3D11DepthStencilState = null,
    stencil: u32 = undefined,
    pixel: ?*D.ID3D11PixelShader = null,
    compute: ?*D.ID3D11ComputeShader = null,
    read: [2]?*D.ID3D11ShaderResourceView = @splat(null),
    written: ?*Uav = null,
    constants: ?*D.ID3D11Buffer = null,

    /// How many of `targets`, which `unordered` come after.
    fn count(t: *const Theirs) u32 {
        var n: u32 = 0;
        for (t.targets, 1..) |x, i| if (x != null) {
            n = @intCast(i);
        };
        return n;
    }

    fn of(cx: *D.ID3D11DeviceContext) Theirs {
        var t: Theirs = .{};
        cx.OMGetRenderTargets(most_targets, @ptrCast(&t.targets), @ptrCast(&t.depth));
        const first = t.count();
        if (first < most_targets) cx.OMGetRenderTargetsAndUnorderedAccessViews(0, null, null, first, most_targets - first, @ptrCast(&t.unordered));
        cx.OMGetBlendState(@ptrCast(&t.blend), &t.factor[0], &t.mask);
        cx.OMGetDepthStencilState(@ptrCast(&t.tests), &t.stencil);
        cx.PSGetShader(@ptrCast(&t.pixel), null, null);
        cx.CSGetShader(@ptrCast(&t.compute), null, null);
        cx.CSGetShaderResources(At.drawn, 2, @ptrCast(&t.read));
        cx.CSGetUnorderedAccessViews(At.into, 1, @ptrCast(&t.written));
        cx.CSGetConstantBuffers(At.lists, 1, @ptrCast(&t.constants));
        return t;
    }

    fn hasTarget(t: *const Theirs) bool {
        return for (t.targets) |x| {
            if (x != null) break true;
        } else false;
    }

    fn putBack(t: *Theirs, cx: *D.ID3D11DeviceContext) void {
        // Their counts go on from where they are
        const goes_on: [most_targets]u32 = @splat(std.math.maxInt(u32));
        cx.CSSetShader(t.compute, null, 0);
        cx.CSSetConstantBuffers(At.lists, 1, @ptrCast(&t.constants));
        cx.CSSetUnorderedAccessViews(At.into, 1, @ptrCast(&t.written), @constCast(&goes_on[0]));
        cx.CSSetShaderResources(At.drawn, 2, @ptrCast(&t.read));
        cx.PSSetShader(t.pixel, null, 0);
        cx.OMSetDepthStencilState(t.tests, t.stencil);
        cx.OMSetBlendState(t.blend, &t.factor[0], t.mask);
        const n = t.count();
        if (n < most_targets) cx.OMSetRenderTargetsAndUnorderedAccessViews(n, @ptrCast(&t.targets), t.depth, n, most_targets - n, @ptrCast(&t.unordered), @constCast(&goes_on[0])) else cx.OMSetRenderTargets(n, @ptrCast(&t.targets), t.depth);
        inline for (.{ t.targets, t.unordered, t.read }) |all| for (all) |one| if (one) |x| com.release(x);
        inline for (.{ t.depth, t.blend, t.tests, t.pixel, t.compute, t.constants, t.written }) |one| if (one) |x| com.release(x);
    }
};

/// Of what `view` shows. Null for what isn't a 2D texture.
pub fn shapeOf(view: anytype) ?Shape {
    const is_depth = @TypeOf(view) == *Depth;
    var it: *D.ID3D11Resource = undefined;
    view.GetResource(&it);
    defer com.release(it);
    const texture = com.query(D.ID3D11Texture2D, it) orelse return null;
    defer com.release(texture);
    const desc = d3d11.describe(texture);
    var as: if (is_depth) D.D3D11_DEPTH_STENCIL_VIEW_DESC else D.D3D11_RENDER_TARGET_VIEW_DESC = undefined;
    view.GetDesc(&as);
    const name = if (is_depth) "D3D11_DSV_DIMENSION_" else "D3D11_RTV_DIMENSION_";
    const is = struct {
        fn is(x: anytype, comptime what: []const u8) bool {
            return x == @field(@TypeOf(x), name ++ what);
        }
    }.is;
    const level: u5, const layers: u32 = if (is(as.ViewDimension, "TEXTURE2D"))
        .{ @intCast(as.Anonymous.Texture2D.MipSlice), 1 }
    else if (is(as.ViewDimension, "TEXTURE2DARRAY"))
        .{ @intCast(as.Anonymous.Texture2DArray.MipSlice), @min(as.Anonymous.Texture2DArray.ArraySize, desc.ArraySize - as.Anonymous.Texture2DArray.FirstArraySlice) }
    else if (is(as.ViewDimension, "TEXTURE2DMSARRAY"))
        .{ 0, @min(as.Anonymous.Texture2DMSArray.ArraySize, desc.ArraySize - as.Anonymous.Texture2DMSArray.FirstArraySlice) }
    else
        .{ 0, 1 };
    return .{ .width = @max(desc.Width >> level, 1), .height = @max(desc.Height >> level, 1), .samples = desc.SampleDesc.Count, .quality = desc.SampleDesc.Quality, .layers = layers };
}

fn canvasOf(s: *Spots, shape: Shape) Failure!Canvas {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.canvases.items) |c| if (std.meta.eql(c.shape, shape)) return c;
    try s.canvases.ensureUnusedCapacity(s.a, 1);
    const c: Canvas = try .init(s.device, shape, .DXGI_FORMAT_R8_UNORM);
    s.canvases.appendAssumeCapacity(c);
    return c;
}

/// As `theirs`, but nothing's written.
pub fn onlyTests(device: *D.ID3D11Device, theirs: ?*D.ID3D11DepthStencilState) Failure!*D.ID3D11DepthStencilState {
    // As D3D11 has it if it isn't set
    var desc: D.D3D11_DEPTH_STENCIL_DESC = .{ .DepthEnable = sys.of(true), .DepthFunc = .D3D11_COMPARISON_LESS };
    if (theirs) |x| x.GetDesc(&desc);
    desc.DepthWriteMask = .D3D11_DEPTH_WRITE_MASK_ZERO;
    desc.StencilWriteMask = 0;
    var out: *D.ID3D11DepthStencilState = undefined;
    try check(device.CreateDepthStencilState(&desc, &out));
    return out;
}

const Added = Lists.Added;

/// Adds what the draw that `again.run()` does would write. `outputs` are its pixel shader's, if known. Puts the game's state back.
pub fn add(s: *Spots, cx: *D.ID3D11DeviceContext, outputs: ?u8, again: anytype) root.Error!Added {
    var theirs: Theirs = .of(cx);
    defer theirs.putBack(cx);
    const shape = shape: {
        for (theirs.targets) |one| if (one) |x| break :shape shapeOf(x);
        break :shape shapeOf(theirs.depth orelse return error.Unsupported);
    } orelse return error.Unsupported;
    if (theirs.pixel != null and (outputs orelse @intFromBool(theirs.hasTarget())) == 0) {
        const x = theirs.depth orelse return s.lists.next(shape.width, shape.height);
        const depths = try s.drawDepth(cx, x, shape, again);
        defer for (depths) |one| com.release(one);
        return s.pack(cx, shape, &.{ depths[0], depths[1] });
    }
    const canvas = try s.canvasOf(shape);
    const tests = try onlyTests(s.device, theirs.tests);
    defer com.release(tests);
    const place: usize = if (theirs.pixel != null) @ctz(outputs orelse 1) else 0;
    var into: [most_targets]?*Target = @splat(null);
    into[place] = canvas.target;
    const covers = if (theirs.blend) |x| covers: {
        var desc: D.D3D11_BLEND_DESC = .{};
        x.GetDesc(&desc);
        break :covers sys.ok(desc.AlphaToCoverageEnable);
    } else false;
    var ones: [4]f32 = @splat(1);
    cx.ClearRenderTargetView(canvas.target, &ones[0]);
    cx.OMSetRenderTargets(@intCast(place + 1), @ptrCast(&into), theirs.depth);
    cx.OMSetDepthStencilState(tests, theirs.stencil);
    cx.OMSetBlendState(s.blends[@intFromBool(covers and theirs.pixel != null)], null, theirs.mask);
    if (theirs.pixel == null) cx.PSSetShader(s.flat, null, 0);
    again.run();
    cx.OMSetRenderTargets(0, null, null);
    return s.pack(cx, shape, &.{canvas.view});
}

/// What `again` leaves in a copy of the depth `view` shows, and what that had. The caller's.
fn drawDepth(s: *Spots, cx: *D.ID3D11DeviceContext, view: *Depth, shape: Shape, again: anytype) root.Error![2]*D.ID3D11ShaderResourceView {
    const from: DepthPart = try .of(view, shape);
    defer from.drop();
    var out: [2]*D.ID3D11ShaderResourceView = undefined;
    var made: usize = 0;
    errdefer for (out[0..made]) |x| com.release(x);
    var into: ?*Depth = null;
    defer if (into) |x| com.release(x);
    for (&out) |*to| {
        const texture = try from.make(s.device);
        defer com.release(texture);
        for (0..shape.layers) |l| cx.CopySubresourceRegion(@ptrCast(texture), @intCast(l), 0, 0, 0, from.texture, from.layer(l), null);
        to.* = try firstLayer(s.device, texture, from.as.view);
        made += 1;
        if (into == null) into = try from.target(s.device, texture);
    }
    cx.OMSetRenderTargets(0, null, into);
    again.run();
    cx.OMSetRenderTargets(0, null, null);
    return out;
}

/// What a depth's view shows.
pub const DepthPart = struct {
    /// With a reference.
    texture: *D.ID3D11Resource,

    as: dxgi.Seen,
    shape: Shape,

    /// The view's.
    format: root.Dxgi,

    level: u32,
    first: u32,
    levels: u32,

    pub fn of(view: *Depth, shape: Shape) root.Error!DepthPart {
        var from: *D.ID3D11Resource = undefined;
        view.GetResource(&from);
        errdefer com.release(from);
        const source = d3d11.describe(@ptrCast(from));
        var its: D.D3D11_DEPTH_STENCIL_VIEW_DESC = undefined;
        view.GetDesc(&its);
        const is = struct {
            fn is(x: D.D3D11_DSV_DIMENSION, comptime what: []const u8) bool {
                return x == @field(D.D3D11_DSV_DIMENSION, "D3D11_DSV_DIMENSION_" ++ what);
            }
        }.is;
        const level: u32, const first: u32 = if (is(its.ViewDimension, "TEXTURE2D"))
            .{ its.Anonymous.Texture2D.MipSlice, 0 }
        else if (is(its.ViewDimension, "TEXTURE2DARRAY"))
            .{ its.Anonymous.Texture2DArray.MipSlice, its.Anonymous.Texture2DArray.FirstArraySlice }
        else if (is(its.ViewDimension, "TEXTURE2DMSARRAY"))
            .{ 0, its.Anonymous.Texture2DMSArray.FirstArraySlice }
        else
            .{ 0, 0 };
        return .{ .texture = from, .as = dxgi.Seen.of(source.Format) orelse return error.Unsupported, .shape = shape, .format = its.Format, .level = level, .first = first, .levels = source.MipLevels };
    }

    pub fn drop(p: *const DepthPart) void {
        com.release(p.texture);
    }

    /// The subresource its layer `l` is.
    pub fn layer(p: *const DepthPart, l: usize) u32 {
        return p.level + (p.first + @as(u32, @intCast(l))) * p.levels;
    }

    /// One just like it.
    fn make(p: *const DepthPart, device: *D.ID3D11Device) Failure!*D.ID3D11Texture2D {
        var desc = p.shape.desc(p.as.copy, .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_DEPTH_STENCIL = true });
        var out: *D.ID3D11Texture2D = undefined;
        try check(device.CreateTexture2D(&desc, null, &out));
        return out;
    }

    /// To draw into what `make` gave.
    fn target(p: *const DepthPart, device: *D.ID3D11Device, texture: *D.ID3D11Texture2D) Failure!*Depth {
        var desc: D.D3D11_DEPTH_STENCIL_VIEW_DESC = .{ .Format = p.format };
        if (p.shape.samples > 1) {
            desc.ViewDimension = .D3D11_DSV_DIMENSION_TEXTURE2DMSARRAY;
            desc.Anonymous = .{ .Texture2DMSArray = .{ .FirstArraySlice = 0, .ArraySize = p.shape.layers } };
        } else {
            desc.ViewDimension = .D3D11_DSV_DIMENSION_TEXTURE2DARRAY;
            desc.Anonymous = .{ .Texture2DArray = .{ .MipSlice = 0, .FirstArraySlice = 0, .ArraySize = p.shape.layers } };
        }
        var out: *Depth = undefined;
        try check(device.CreateDepthStencilView(@ptrCast(texture), &desc, &out));
        return out;
    }
};

/// As `csSpots` reads it.
pub fn firstLayer(device: *D.ID3D11Device, texture: *D.ID3D11Texture2D, format: root.Dxgi) Failure!*D.ID3D11ShaderResourceView {
    var desc: D.D3D11_SHADER_RESOURCE_VIEW_DESC = .{ .Format = format };
    if (d3d11.describe(texture).SampleDesc.Count > 1) {
        desc.ViewDimension = .D3D_SRV_DIMENSION_TEXTURE2DMSARRAY;
        desc.Anonymous = .{ .Texture2DMSArray = .{ .FirstArraySlice = 0, .ArraySize = 1 } };
    } else {
        desc.ViewDimension = .D3D_SRV_DIMENSION_TEXTURE2DARRAY;
        desc.Anonymous = .{ .Texture2DArray = .{ .MostDetailedMip = 0, .MipLevels = 1, .FirstArraySlice = 0, .ArraySize = 1 } };
    }
    var out: *D.ID3D11ShaderResourceView = undefined;
    try check(device.CreateShaderResourceView(@ptrCast(texture), &desc, &out));
    return out;
}

/// Adds what `views` show: what was drawn, or a depth as it was drawn and before.
fn pack(s: *Spots, cx: *D.ID3D11DeviceContext, shape: Shape, views: []const *D.ID3D11ShaderResourceView) root.Error!Added {
    const it = try s.lists.add(shape.width, shape.height, shape.samples);
    s.run(cx, s.packFor(views.len, shape.samples), &it, views);
    return it.added;
}

pub fn packFor(s: *const Spots, views: usize, samples: u32) *D.ID3D11ComputeShader {
    return s.packs[(views - 1) * 2 + @intFromBool(samples > 1)];
}

/// Adds `it` with a `csSpots`. What the context had for one is gone.
pub fn run(s: *Spots, cx: *D.ID3D11DeviceContext, by: *D.ID3D11ComputeShader, it: *const Lists.Adding, views: []const *D.ID3D11ShaderResourceView) void {
    cx.UpdateSubresource(@ptrCast(s.adding), 0, null, @ptrCast(@constCast(&it.how)), 0, 0);
    cx.CSSetShader(by, null, 0);
    cx.CSSetConstantBuffers(At.lists, 1, @ptrCast(@constCast(&s.adding)));
    cx.CSSetUnorderedAccessViews(At.into, 1, @ptrCast(@constCast(&s.into)), null);
    cx.CSSetShaderResources(At.drawn, @intCast(views.len), @ptrCast(@constCast(views.ptr)));
    cx.Dispatch(it.groups[0], it.groups[1], 1);
    var no_views: [2]?*D.ID3D11ShaderResourceView = @splat(null);
    cx.CSSetShaderResources(At.drawn, 2, @ptrCast(&no_views));
}
