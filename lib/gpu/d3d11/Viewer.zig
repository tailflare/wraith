//! Shows `Shared` textures on a device of ours, and reads what's in them. On its context's thread.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const shared = @import("../drawing.zig");
const d3d11 = @import("root.zig");
const On = @import("drawing.zig").On;
const Shared = @import("../Shared.zig");
const Views = @import("../Views.zig");
const Cube = @import("../Cube.zig");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Failure = root.Failure;
const Texture = D.ID3D11Texture2D;
const View = D.ID3D11ShaderResourceView;
const Target = D.ID3D11RenderTargetView;
const Look = Views.Look;
const code = root.shaders.dxbc;
const check = dxgi.check;
const log = std.log.scoped(.graphics);
const Viewer = @This();

/// How many `tidy`s one that isn't shown stays open for.
const lasts_for = 120;

on: On,
vs: *D.ID3D11VertexShader,

/// By `dxgi.Seen.Kind`'s texels, plain and then sampled.
plains: [6]*D.ID3D11PixelShader,

ps: *D.ID3D11PixelShader,
join: *D.ID3D11PixelShader,
smaller: *D.ID3D11PixelShader,
around: *D.ID3D11PixelShader,
cs: *D.ID3D11ComputeShader,
plain: *D.ID3D11Buffer,
look: *D.ID3D11Buffer,
about: *D.ID3D11Buffer,
raster: *D.ID3D11RasterizerState,

/// How cubes are sampled, smooth and then with sharp pixels.
samplers: [2]*D.ID3D11SamplerState,

/// A `Shaders.Range` for each channel of what was last measured.
ranges: *D.ID3D11Buffer,

ranges_in: *D.ID3D11UnorderedAccessView,
ranges_of: *View,

/// Counts what this device is given.
fence: d3d11.Fence,

/// What the GPU may still read, till the fence's at `done`. Null before `tidy`.
reading: std.ArrayList(struct { it: *Shared, done: ?u64 = null }) = .empty,

/// By its turn.
opened: std.array_hash_map.Auto(u32, Opened) = .empty,

pub const Opened = struct {
    texture: *Texture,

    /// The copy it has, for one that's in memory.
    number: u32 = 0,

    view: ?*View = null,
    format: root.Dxgi = .DXGI_FORMAT_UNKNOWN,

    /// What `view` is of, where its bits came as whole numbers.
    cast: ?*Texture = null,

    /// For those that came in halves.
    joined: ?struct { halves: *View, texture: *Texture, target: *Target } = null,

    unused: u32 = 0,

    fn deinit(o: *Opened) void {
        o.unsee();
        com.release(o.texture);
    }

    fn unsee(o: *Opened) void {
        if (o.view) |x| com.release(x);
        if (o.cast) |x| com.release(x);
        if (o.joined) |x| {
            com.release(x.target);
            com.release(x.texture);
            com.release(x.halves);
        }
        o.view = null;
        o.cast = null;
        o.joined = null;
    }
};

pub fn init(on: On) Failure!Viewer {
    const d = on.device;
    var v: Viewer = .{ .on = on, .vs = undefined, .plains = undefined, .ps = undefined, .join = undefined, .smaller = undefined, .around = undefined, .cs = undefined, .plain = undefined, .look = undefined, .about = undefined, .raster = undefined, .samplers = undefined, .ranges = undefined, .ranges_in = undefined, .ranges_of = undefined, .fence = try .init(d, on.context) };
    errdefer v.fence.deinit();
    try check(d.CreateVertexShader(@constCast(code.vsWhole.ptr), code.vsWhole.len, null, &v.vs));
    errdefer com.release(v.vs);
    var made: usize = 0;
    errdefer for (v.plains[0..made]) |x| com.release(x);
    for ([_][]const u8{ code.psPlain, code.psPlainUint, code.psPlainSint, code.psPlainSampled, code.psPlainSampledUint, code.psPlainSampledSint }, &v.plains) |c, *to| {
        try check(d.CreatePixelShader(@constCast(c.ptr), c.len, null, to));
        made += 1;
    }
    try check(d.CreatePixelShader(@constCast(code.psLook.ptr), code.psLook.len, null, &v.ps));
    errdefer com.release(v.ps);
    try check(d.CreatePixelShader(@constCast(code.psJoin.ptr), code.psJoin.len, null, &v.join));
    errdefer com.release(v.join);
    try check(d.CreatePixelShader(@constCast(code.psSmaller.ptr), code.psSmaller.len, null, &v.smaller));
    errdefer com.release(v.smaller);
    try check(d.CreatePixelShader(@constCast(code.psAround.ptr), code.psAround.len, null, &v.around));
    errdefer com.release(v.around);
    try check(d.CreateComputeShader(@constCast(code.csRanges.ptr), code.csRanges.len, null, &v.cs));
    errdefer com.release(v.cs);
    var raster: D.D3D11_RASTERIZER_DESC = .{ .FillMode = .D3D11_FILL_SOLID, .CullMode = .D3D11_CULL_NONE, .DepthClipEnable = sys.of(true) };
    try check(d.CreateRasterizerState(&raster, &v.raster));
    errdefer com.release(v.raster);
    v.plain = try on.buffer(@sizeOf(Shaders.Plain), .{ .D3D11_BIND_CONSTANT_BUFFER = true });
    errdefer com.release(v.plain);
    v.look = try on.buffer(@sizeOf(Shaders.Look), .{ .D3D11_BIND_CONSTANT_BUFFER = true });
    errdefer com.release(v.look);
    v.about = try on.buffer(@sizeOf(Shaders.Around), .{ .D3D11_BIND_CONSTANT_BUFFER = true });
    errdefer com.release(v.about);
    var sampler: D.D3D11_SAMPLER_DESC = .{ .Filter = .D3D11_FILTER_ANISOTROPIC, .MaxAnisotropy = 16, .AddressU = .D3D11_TEXTURE_ADDRESS_CLAMP, .AddressV = .D3D11_TEXTURE_ADDRESS_CLAMP, .AddressW = .D3D11_TEXTURE_ADDRESS_CLAMP, .ComparisonFunc = .D3D11_COMPARISON_ALWAYS, .MaxLOD = std.math.floatMax(f32) };
    try check(d.CreateSamplerState(&sampler, &v.samplers[0]));
    errdefer com.release(v.samplers[0]);
    sampler.Filter = .D3D11_FILTER_MIN_MAG_MIP_POINT;
    sampler.MaxLOD = 0;
    try check(d.CreateSamplerState(&sampler, &v.samplers[1]));
    errdefer com.release(v.samplers[1]);
    var desc = ranges_desc;
    desc.Usage = .D3D11_USAGE_DEFAULT;
    desc.BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_UNORDERED_ACCESS = true };
    try check(d.CreateBuffer(&desc, null, &v.ranges));
    errdefer com.release(v.ranges);
    try check(d.CreateUnorderedAccessView(@ptrCast(v.ranges), null, &v.ranges_in));
    errdefer com.release(v.ranges_in);
    try check(d.CreateShaderResourceView(@ptrCast(v.ranges), null, &v.ranges_of));
    return v;
}

const ranges_desc: D.D3D11_BUFFER_DESC = .{ .ByteWidth = @sizeOf([4]Shaders.Range), .MiscFlags = .{ .D3D11_RESOURCE_MISC_BUFFER_STRUCTURED = true }, .StructureByteStride = @sizeOf(Shaders.Range) };

pub fn deinit(v: *Viewer, a: std.mem.Allocator) void {
    // Shared ones are unmapped at once, even while the GPU reads them
    if (v.opened.count() != 0) v.on.settle();
    for (v.reading.items) |r| r.it.release();
    v.reading.deinit(a);
    v.fence.deinit();
    for (v.opened.values()) |*o| o.deinit();
    v.opened.deinit(a);
    for (v.plains) |x| com.release(x);
    for (v.samplers) |x| com.release(x);
    inline for (.{ "ranges_of", "ranges_in", "ranges", "about", "look", "plain", "raster", "cs", "around", "smaller", "join", "ps", "vs" }) |name| com.release(@field(v, name));
    v.* = undefined;
}

/// Lets the game have those that have been read, and closes those that haven't been shown for a while. Once a frame.
pub fn tidy(v: *Viewer) void {
    var mark: ?u64 = null;
    for (v.reading.items) |*r| if (r.done == null) {
        // A lost device reads nothing
        mark = mark orelse (v.fence.mark() catch 0);
        r.done = mark;
    };
    const reached = v.fence.reached();
    while (v.reading.items.len != 0 and v.reading.items[0].done.? <= reached) v.reading.orderedRemove(0).it.release();
    var i = v.opened.count();
    while (i > 0) {
        i -= 1;
        const o = &v.opened.values()[i];
        o.unused += 1;
        if (o.unused <= lasts_for) continue;
        o.deinit();
        v.opened.swapRemoveAt(i);
    }
}

/// Closes them all. The GPU has to be done with them.
fn shut(v: *Viewer) void {
    for (v.opened.values()) |*o| o.deinit();
    v.opened.clearRetainingCapacity();
}

/// `x` on our device. Good till the next `tidy`.
pub fn open(v: *Viewer, a: std.mem.Allocator, x: *Shared) Failure!*Opened {
    const slot = try v.opened.getOrPut(a, x.turn);
    const o = slot.value_ptr;
    if (!slot.found_existing) {
        errdefer v.opened.swapRemoveAt(slot.index);
        const shape = &x.shape;
        o.* = .{ .texture = if (x.handle != 0) try v.openShared(x) else try v.on.texture(shape.size[0], shape.size[1], 1, shape.format, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_SHADER_RESOURCE = true }, .{}) };
    }
    o.unused = 0;
    if (x.handle == 0 and o.number != x.number) {
        x.lock.lock();
        defer x.lock.unlock();
        const m = x.memory orelse return error.DeviceLost;
        v.on.context.UpdateSubresource(@ptrCast(o.texture), 0, null, @constCast(m.bytes), m.row, 0);
        o.number = x.number;
    }
    return o;
}

fn openShared(v: *Viewer, x: *const Shared) Failure!*Texture {
    const handle: sys.Win32.Foundation.HANDLE = @fromBackingInt(@bitCast(x.handle));
    const iid = @constCast(&Texture.IID);
    var out: *anyopaque = undefined;
    if (x.is_nt) {
        const newer = com.query(D.ID3D11Device1, v.on.device) orelse return error.Failed;
        defer com.release(newer);
        try check(newer.OpenSharedResource1(handle, iid, &out));
    } else try check(v.on.device.OpenSharedResource(handle, iid, &out));
    return @ptrCast(@alignCast(out));
}

/// The caller releases it.
pub fn seen(v: *Viewer, texture: *Texture, format: root.Dxgi, levels: u32) Failure!*View {
    var desc: D.D3D11_SHADER_RESOURCE_VIEW_DESC = .{ .Format = format, .ViewDimension = .D3D_SRV_DIMENSION_TEXTURE2D };
    desc.Anonymous = .{ .Texture2D = .{ .MostDetailedMip = 0, .MipLevels = levels } };
    if (d3d11.describe(texture).SampleDesc.Count > 1) desc.ViewDimension = .D3D_SRV_DIMENSION_TEXTURE2DMS;
    var out: *View = undefined;
    try check(v.on.device.CreateShaderResourceView(@ptrCast(texture), &desc, &out));
    return out;
}

/// A shared texture as plain colors, in one of ours.
pub const Plain = struct {
    form: Form,
    size: [2]u32,
    texture: *Texture,
    view: *View,
    target: *Target,

    /// What holds all of a color's values.
    pub const Form = enum {
        rgba8,
        rgba16f,

        /// Only red.
        r32f,

        rgba32f,

        pub fn of(o: *const Shared.Of) Form {
            const f = o.format orelse return .rgba32f;
            const info = f.info() orelse return .rgba32f;
            return switch (info.numeric) {
                .uint, .sint, .snorm => .rgba32f,
                .ufloat, .sfloat => switch (f) {
                    .r16_sfloat, .r32_sfloat => .r32f,
                    .r32g32_sfloat, .r32g32b32_sfloat, .r32g32b32a32_sfloat => .rgba32f,
                    else => .rgba16f,
                },
                .unorm, .srgb => switch (f) {
                    .r16_unorm => .r32f,
                    .r16g16_unorm, .r16g16b16a16_unorm => .rgba32f,
                    .a2b10g10r10_unorm, .a2r10g10b10_unorm, .r10g10b10_xr_bias_a2_unorm => .rgba16f,
                    else => .rgba8,
                },
            };
        }

        pub fn dxgiOf(f: Form) root.Dxgi {
            return switch (f) {
                .rgba8 => .DXGI_FORMAT_R8G8B8A8_UNORM,
                .rgba16f => .DXGI_FORMAT_R16G16B16A16_FLOAT,
                .r32f => .DXGI_FORMAT_R32_FLOAT,
                .rgba32f => .DXGI_FORMAT_R32G32B32A32_FLOAT,
            };
        }

        fn pixel(f: Form, p: [*]const u8) [4]f32 {
            var out: [4]f32 = .{ 0, 0, 0, 1 };
            switch (f) {
                .rgba8 => for (&out, p[0..4]) |*o, c| {
                    o.* = @as(f32, @floatFromInt(c)) / 255;
                },
                .rgba16f => for (&out, @as([4]f16, @bitCast(p[0..8].*))) |*o, c| {
                    o.* = c;
                },
                .r32f => out[0] = @bitCast(p[0..4].*),
                .rgba32f => out = @bitCast(p[0..16].*),
            }
            return out;
        }
    };

    fn init(v: *Viewer, form: Form, size: [2]u32) Failure!Plain {
        var p: Plain = .{ .form = form, .size = size, .texture = undefined, .view = undefined, .target = undefined };
        p.texture = try v.on.texture(size[0], size[1], 1, form.dxgiOf(), .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true }, .{});
        errdefer com.release(p.texture);
        p.view = try v.seen(p.texture, form.dxgiOf(), 1);
        errdefer com.release(p.view);
        p.target = try v.on.view(p.texture);
        return p;
    }

    fn deinit(p: *const Plain) void {
        com.release(p.target);
        com.release(p.view);
        com.release(p.texture);
    }
};

/// `x` as plain colors, in `was` if that's like it.
fn plainOf(v: *Viewer, a: std.mem.Allocator, x: *Shared, was: *?Plain) Failure!void {
    const of = &x.of;
    const form: Plain.Form = .of(of);
    if (was.*) |p| if (p.form != form or !std.meta.eql(p.size, of.size)) {
        p.deinit();
        was.* = null;
    };
    if (was.* == null) was.* = try .init(v, form, of.size);
    const o = try v.open(a, x);
    const cx = v.on.context;
    if (o.view == null or o.format != of.view) try v.see(o, &x.shape, of.view);
    if (o.joined) |*j| {
        cx.PSSetShaderResources(code.psJoinAt.from, 1, @ptrCast(&j.halves));
        v.fill(v.join, j.target, .{ x.shape.size[0] / 2, x.shape.size[1] });
    }
    if (o.cast) |to| cx.CopySubresourceRegion(@ptrCast(to), 0, 0, 0, 0, @ptrCast(if (o.joined) |j| j.texture else o.texture), 0, null);
    const kind = dxgi.kindOf(of.view);
    const is_averaged = kind == .color and !of.isData();
    try v.put(Shaders.Plain, v.plain, .{ .unpack = of.unpack, .samples = if (is_averaged) x.shape.samples else 1 });
    const texel: usize = switch (kind) {
        .color, .depth => 0,
        .uint => 1,
        .sint => 2,
    };
    cx.PSSetConstantBuffers(code.psPlainAt.plain, 1, &v.plain);
    var from = o.view;
    cx.PSSetShaderResources(code.psPlainAt.from, 1, @ptrCast(&from));
    v.fill(v.plains[texel + @as(usize, if (x.shape.samples > 1) 3 else 0)], was.*.?.target, of.size);
}

/// Makes `o` ready to be seen as `format`.
fn see(v: *Viewer, o: *Opened, shape: *const Shared.Shape, format: root.Dxgi) Failure!void {
    o.unsee();
    errdefer o.unsee();
    const block = root.fromDxgi(format).?.block().?;
    var size = shape.size;
    const is_halved = block.bytes == 16 and shape.format == .DXGI_FORMAT_R16G16B16A16_UINT;
    if (is_halved) {
        size[0] /= 2;
        const texture = try v.on.texture(size[0], size[1], 1, .DXGI_FORMAT_R32G32B32A32_UINT, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_RENDER_TARGET = true }, .{});
        errdefer com.release(texture);
        const target = try v.on.view(texture);
        errdefer com.release(target);
        o.joined = .{ .halves = try v.seen(o.texture, shape.format, 1), .texture = texture, .target = target };
    }
    // Direct3D copies whole numbers into blocks and the like as they are
    if (is_halved or dxgi.isBlocks(format) != dxgi.isBlocks(shape.format) or (format == .DXGI_FORMAT_R9G9B9E5_SHAREDEXP and shape.format != format))
        o.cast = try v.on.texture(size[0] * block.width, size[1] * block.height, 1, format, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_SHADER_RESOURCE = true }, .{});
    o.view = try v.seen(o.cast orelse o.texture, format, 1);
    o.format = format;
}

fn put(v: *Viewer, comptime T: type, buffer: *D.ID3D11Buffer, value: T) Failure!void {
    var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
    try check(v.on.context.Map(@ptrCast(buffer), 0, .D3D11_MAP_WRITE_DISCARD, 0, &m));
    defer v.on.context.Unmap(@ptrCast(buffer), 0);
    @as(*T, @ptrCast(@alignCast(m.pData.?))).* = value;
}

/// All of `target` with `ps`, and leaves none of its state set.
fn fill(v: *Viewer, ps: *D.ID3D11PixelShader, target: *Target, size: [2]u32) void {
    const cx = v.on.context;
    var port: D.D3D11_VIEWPORT = .{ .Width = @floatFromInt(size[0]), .Height = @floatFromInt(size[1]), .MaxDepth = 1 };
    cx.RSSetViewports(1, &port);
    cx.RSSetState(v.raster);
    var to = target;
    cx.OMSetRenderTargets(1, &to, null);
    // Our UI's drawing leaves it blending
    cx.OMSetBlendState(null, null, 0xFFFFFFFF);
    cx.IASetPrimitiveTopology(.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    cx.VSSetShader(v.vs, null, 0);
    cx.PSSetShader(ps, null, 0);
    cx.Draw(3, 0);
    cx.ClearState();
}

/// `x` with no side longer than `side`, for its caller to `finish` and `release`. `was` is as `plainOf`'s.
fn shrink(v: *Viewer, a: std.mem.Allocator, x: *Shared, side: u32, was: *?Plain) Failure!*Shared {
    const form: Plain.Form = .of(&x.of);
    const format = form.dxgiOf();
    const all = x.of.size;
    const size = root.fitted(all[0], all[1], side);
    const made = try v.on.shareable(size, format, .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true });
    defer com.release(made.texture);
    var of = x.of;
    of.size = size;
    of.view = format;
    of.unpack = .none;
    const is_srgb = if (of.format) |f| if (f.info()) |i| i.numeric == .srgb else false else false;
    of.form = .{ .plain = if (is_srgb and form == .rgba8) .r8g8b8a8_srgb else root.fromDxgi(format).? };
    const out = Shared.create(a, .{ .size = size, .format = format }, of, @bitCast(@backingInt(made.handle))) catch |err| {
        _ = sys.Win32.Foundation.CloseHandle(made.handle);
        return err;
    };
    errdefer out.release();
    if (@max(all[0], all[1]) > most_side) try v.shrinkTiles(a, x, made.texture, size) else {
        try v.plainOf(a, x, was);
        const target = try v.on.view(made.texture);
        defer com.release(target);
        try v.average(&was.*.?, all, target, size, x.of.isData());
    }
    return out;
}

/// The longest side D3D11 has.
pub const most_side = 16384;

/// Of one too big to be open whole, which is only ever blocks carried by whole numbers.
fn shrinkTiles(v: *Viewer, a: std.mem.Allocator, x: *Shared, into: *Texture, size: [2]u32) Failure!void {
    const tile = 8192;
    const all = x.of.size;
    const block = (root.fromDxgi(x.of.view) orelse return error.Failed).block().?;
    if (!dxgi.isBlocks(x.of.view) or dxgi.isBlocks(x.shape.format)) return error.Failed;
    const o = try v.open(a, x);
    const cx = v.on.context;
    const cast = try v.on.texture(tile, tile, 1, x.of.view, .D3D11_USAGE_DEFAULT, .{ .D3D11_BIND_SHADER_RESOURCE = true }, .{});
    defer com.release(cast);
    const from = try v.seen(cast, x.of.view, 1);
    defer com.release(from);
    const whole: Plain = try .init(v, .of(&x.of), .{ tile, tile });
    defer whole.deinit();
    const small: Plain = try .init(v, whole.form, .{ @min(size[0], tile), @min(size[1], tile) });
    defer small.deinit();
    var y: u32 = 0;
    while (y < all[1]) : (y += tile) {
        var left: u32 = 0;
        while (left < all[0]) : (left += tile) {
            const wide: [2]u32 = .{ @min(all[0] - left, tile), @min(all[1] - y, tile) };
            const at: [2]u32 = .{ scaled(left, size[0], all[0]), scaled(y, size[1], all[1]) };
            const to: [2]u32 = .{ scaled(left + wide[0], size[0], all[0]) - at[0], scaled(y + wide[1], size[1], all[1]) - at[1] };
            if (to[0] == 0 or to[1] == 0) continue;
            var box: D.D3D11_BOX = .{ .left = left / block.width, .top = y / block.height, .front = 0, .right = std.math.divCeil(u32, left + wide[0], block.width) catch unreachable, .bottom = std.math.divCeil(u32, y + wide[1], block.height) catch unreachable, .back = 1 };
            cx.CopySubresourceRegion(@ptrCast(cast), 0, 0, 0, 0, @ptrCast(o.texture), 0, &box);
            try v.put(Shaders.Plain, v.plain, .{ .unpack = .none, .samples = 1 });
            cx.PSSetConstantBuffers(code.psPlainAt.plain, 1, &v.plain);
            var one: ?*View = from;
            cx.PSSetShaderResources(code.psPlainAt.from, 1, @ptrCast(&one));
            v.fill(v.plains[0], whole.target, wide);
            try v.average(&whole, wide, small.target, to, false);
            var part: D.D3D11_BOX = .{ .left = 0, .top = 0, .front = 0, .right = to[0], .bottom = to[1], .back = 1 };
            cx.CopySubresourceRegion(@ptrCast(into), 0, at[0], at[1], 0, @ptrCast(small.texture), 0, &part);
        }
    }
}

fn scaled(x: u32, to: u32, from: u32) u32 {
    return @intCast(@as(u64, x) * to / from);
}

/// Draws the first `from` pixels of `p` as `size` of `target`. Depths and numbers aren't averaged.
fn average(v: *Viewer, p: *const Plain, from: [2]u32, target: *Target, size: [2]u32, is_data: bool) Failure!void {
    try v.put(Shaders.Look, v.look, .{
        .channels = @splat(1),
        .size = .{ @floatFromInt(from[0]), @floatFromInt(from[1]) },
        .to = .{ @floatFromInt(size[0]), @floatFromInt(size[1]) },
        .points = if (is_data) 1 else @min(std.math.divCeil(u32, from[0], size[0]) catch unreachable, 8),
        .only = -1,
        .bright = 1,
        .grey = 0,
        .flipped = 0,
        .stretched = 0,
        .output = .srgb,
        .white = 80,
        .clipped = 0,
    });
    const cx = v.on.context;
    cx.PSSetConstantBuffers(code.psSmallerAt.look, 1, &v.look);
    var view: ?*View = p.view;
    cx.PSSetShaderResources(code.psSmallerAt.tex, 1, @ptrCast(&view));
    v.fill(v.smaller, target, size);
}

/// The ranges of what's in all of `plains`.
fn measure(v: *Viewer, plains: []const *const Plain) void {
    const cx = v.on.context;
    var none: [4]Shaders.Range = @splat(.{ .least = std.math.maxInt(u32), .most = 0 });
    cx.UpdateSubresource(@ptrCast(v.ranges), 0, null, @ptrCast(&none), 0, 0);
    cx.CSSetShader(v.cs, null, 0);
    var to: ?*D.ID3D11UnorderedAccessView = v.ranges_in;
    cx.CSSetUnorderedAccessViews(code.csRangesAt.ranging, 1, @ptrCast(&to), null);
    for (plains) |p| {
        var from: ?*View = p.view;
        cx.CSSetShaderResources(code.csRangesAt.tex, 1, @ptrCast(&from));
        cx.Dispatch(std.math.divCeil(u32, p.size[0], Shaders.rangeThreads) catch unreachable, std.math.divCeil(u32, p.size[1], Shaders.rangeThreads) catch unreachable, 1);
    }
    cx.ClearState();
}

/// What's drawn of one `Views.View`, with mipmaps. Stays once the game's is gone.
pub const Picture = struct {
    /// Only for a whole level, which can be looked at another way.
    plain: ?Plain = null,

    copy: ?Copy = null,

    /// Which copy it is.
    is: ?struct { number: u32, of: Shared.Of } = null,

    look: Look = .{},

    /// For the CPU.
    ranges: ?*D.ID3D11Buffer = null,

    pixel: ?struct { form: Plain.Form, texture: *Texture } = null,

    /// What's on its way there, only one at a time, and what's been read.
    reading: Asked = .{},

    read: Asked = .{},
    told: Views.Told = .{},

    const Asked = struct { range: bool = false, at: ?[2]u32 = null };

    pub fn deinit(p: *Picture) void {
        if (p.plain) |x| x.deinit();
        if (p.copy) |x| x.deinit();
        if (p.ranges) |x| com.release(x);
        if (p.pixel) |x| com.release(x.texture);
        p.* = .{};
    }

    /// `x`, which is `view`'s, as `look` says. The last one if that can't be opened, or 0. Clears the device's state.
    pub fn show(p: *Picture, v: *Viewer, a: std.mem.Allocator, view: *Views.View, x: *Shared, look: Look) shared.Texture {
        p.draw(v, a, view, x, look) catch |err| {
            if (err != error.DeviceLost) view.failedHere(err, &x.shape);
        };
        return if (p.copy) |c| @intFromPtr(c.view) else 0;
    }

    fn draw(p: *Picture, v: *Viewer, a: std.mem.Allocator, view: *Views.View, x: *Shared, look: Look) Failure!void {
        try p.hear(v, view);
        errdefer p.is = null;
        const of = &x.of;
        const is_small = view.side != 0;
        var shown = look;
        // It's the texture's
        shown.level = 0;
        if (is_small) shown.stretch = of.isData();
        const is_other = !std.meta.eql(shown, p.look);
        const is_drawn = try p.load(v, a, x, is_other) or is_other;
        try p.answer(v, view);
        if (!is_drawn) return;
        const size = if (is_small) root.fitted(of.size[0], of.size[1], view.side) else of.size;
        if (p.copy) |c| if (!std.meta.eql(c.size, size)) {
            c.deinit();
            p.copy = null;
        };
        if (p.copy == null) p.copy = try .init(v, size);
        if (shown.stretch) v.measure(&.{&p.plain.?});
        try p.paint(v, &shown, p.copy.?.target, size);
        v.on.context.GenerateMips(p.copy.?.levels);
        p.look = shown;
        if (!is_small) return;
        p.plain.?.deinit();
        p.plain = null;
    }

    /// Has `x` in `plain`, if it's another than it has or it's to be painted without one. False if it had it.
    fn load(p: *Picture, v: *Viewer, a: std.mem.Allocator, x: *Shared, is_painted: bool) Failure!bool {
        if (p.is) |is| if (is.number == x.number and (p.plain != null or !is_painted)) return false;
        p.is = null;
        try v.reading.ensureUnusedCapacity(a, 1);
        try v.plainOf(a, x, &p.plain);
        x.retain();
        v.reading.appendAssumeCapacity(.{ .it = x });
        p.read = .{};
        p.is = .{ .number = x.number, .of = x.of };
        return true;
    }

    /// Starts reading what `view` asks for.
    fn answer(p: *Picture, v: *Viewer, view: *Views.View) Failure!void {
        const of = &p.is.?.of;
        const plain = if (p.plain) |*x| x else return;
        var asked = view.asks();
        // A copy can be smaller than what it's of
        if (view.source == .copy) if (asked.at) |*at| for (at, of.size, of.full) |*n, now, all| {
            n.* = scaled(n.*, now, @max(all, 1));
        };
        if (asked.range and !p.read.range and !p.reading.range and p.reading.at == null) {
            v.measure(&.{plain});
            var desc = ranges_desc;
            desc.Usage = .D3D11_USAGE_STAGING;
            desc.CPUAccessFlags = .{ .D3D11_CPU_ACCESS_READ = true };
            if (p.ranges == null) {
                var made: *D.ID3D11Buffer = undefined;
                try check(v.on.device.CreateBuffer(&desc, null, &made));
                p.ranges = made;
            }
            v.on.context.CopyResource(@ptrCast(p.ranges.?), @ptrCast(v.ranges));
            p.reading.range = true;
        }
        const at = asked.at orelse return;
        if (p.reading.at != null or std.meta.eql(p.read.at, at) or at[0] >= of.size[0] or at[1] >= of.size[1]) return;
        try p.readPixel(v, at);
        p.reading.at = at;
    }

    /// Draws `plain` over `target`, of `size`, by the last ranges if it's stretched.
    fn paint(p: *const Picture, v: *Viewer, look: *const Look, target: *Target, size: [2]u32) Failure!void {
        const of = &p.is.?.of;
        var channels: [4]f32 = undefined;
        var only: i32 = -1;
        var count: u32 = 0;
        for (look.channels, &channels, 0..) |on, *c, i| {
            c.* = @floatFromInt(@intFromBool(on));
            if (!on) continue;
            count += 1;
            only = @intCast(i);
        }
        const frame: Shared.Frame = of.frame orelse .{ .output = if (of.isHdr()) .scRgb else .srgb };
        try v.put(Shaders.Look, v.look, .{
            .channels = channels,
            .size = .{ @floatFromInt(of.size[0]), @floatFromInt(of.size[1]) },
            .to = .{ @floatFromInt(size[0]), @floatFromInt(size[1]) },
            .points = if (std.meta.eql(size, of.size)) 1 else 8,
            .only = if (count == 1) only else -1,
            .bright = std.math.exp2(look.exposure),
            .grey = @backingInt(of.grey()),
            .flipped = @intFromBool(look.flip != of.is_up),
            .stretched = @intFromBool(look.stretch),
            .output = frame.output,
            .white = frame.white,
            .clipped = @intFromBool(look.clip),
        });
        const cx = v.on.context;
        cx.PSSetConstantBuffers(code.psLookAt.look, 1, &v.look);
        var from: ?*View = p.plain.?.view;
        cx.PSSetShaderResources(code.psLookAt.tex, 1, @ptrCast(&from));
        var ranges: ?*View = v.ranges_of;
        cx.PSSetShaderResources(code.psLookAt.ranges, 1, @ptrCast(&ranges));
        v.fill(v.ps, target, size);
    }

    fn readPixel(p: *Picture, v: *Viewer, at: [2]u32) Failure!void {
        const plain = &p.plain.?;
        if (p.pixel) |x| if (x.form != plain.form) {
            com.release(x.texture);
            p.pixel = null;
        };
        if (p.pixel == null) p.pixel = .{ .form = plain.form, .texture = try v.on.texture(1, 1, 1, plain.form.dxgiOf(), .D3D11_USAGE_STAGING, .{}, .{ .D3D11_CPU_ACCESS_READ = true }) };
        const y = if (p.is.?.of.is_up) plain.size[1] - 1 - at[1] else at[1];
        var box: D.D3D11_BOX = .{ .left = at[0], .top = y, .front = 0, .right = at[0] + 1, .bottom = y + 1, .back = 1 };
        v.on.context.CopySubresourceRegion(@ptrCast(p.pixel.?.texture), 0, 0, 0, 0, @ptrCast(plain.texture), 0, &box);
    }

    /// Tells `view` what's been read, if it's there.
    fn hear(p: *Picture, v: *Viewer, view: *Views.View) Failure!void {
        const is = if (p.is) |*is| &is.of else return;
        if (p.reading.range) {
            const m = try v.mapped(@ptrCast(p.ranges.?)) orelse return;
            defer v.on.context.Unmap(@ptrCast(p.ranges.?), 0);
            const raw: *const [4]Shaders.Range = @ptrCast(@alignCast(m.pData.?));
            var least: [4]f32 = undefined;
            var most: [4]f32 = undefined;
            for (&least, &most, raw) |*to_least, *to_most, r| {
                // None of it's a number
                const any = r.least <= r.most;
                to_least.* = if (any) unordered(r.least) else 0;
                to_most.* = if (any) unordered(r.most) else 0;
            }
            p.told.range = .{ .least = greyOf(is, least), .most = greyOf(is, most) };
            p.read.range = true;
            p.reading.range = false;
            view.tell(p.told);
        }
        if (p.reading.at) |at| {
            const out = &p.pixel.?;
            const m = try v.mapped(@ptrCast(out.texture)) orelse return;
            defer v.on.context.Unmap(@ptrCast(out.texture), 0);
            p.told.pixel = .{ .at = at, .is = greyOf(is, out.form.pixel(@ptrCast(m.pData.?))) };
            p.read.at = at;
            p.reading.at = null;
            view.tell(p.told);
        }
    }

    fn greyOf(of: *const Shared.Of, c: [4]f32) [4]f32 {
        return if (of.grey() == .red) .{ c[0], c[0], c[0], c[3] } else c;
    }
};

/// What's drawn of a whole cube. Stays once the game's is gone.
pub const CubePicture = struct {
    sides: [6]Picture = @splat(.{}),

    /// Its sides as they're shown, and how they were made.
    faces: ?Copy.Faces = null,

    look: Look = .{},

    /// They're drawn on this, as it's looked at.
    copy: ?Copy = null,

    how: ?struct { of: Cube, sharp: bool } = null,

    pub fn deinit(p: *CubePicture) void {
        for (&p.sides) |*x| x.deinit();
        if (p.faces) |x| x.deinit();
        if (p.copy) |x| x.deinit();
        p.* = .{};
    }

    /// `copies` of `what`'s sides, on `size` pixels. The last one if they can't be opened, or 0. Clears the device's state.
    pub fn show(p: *CubePicture, v: *Viewer, a: std.mem.Allocator, what: *const Views.ShownCube, copies: [6]*Shared, size: [2]u32) shared.Texture {
        p.draw(v, a, what, copies, size) catch |err| {
            if (err != error.DeviceLost) what.sides[0].failedHere(err, &copies[0].shape);
        };
        return if (p.copy) |c| @intFromPtr(c.view) else 0;
    }

    fn draw(p: *CubePicture, v: *Viewer, a: std.mem.Allocator, what: *const Views.ShownCube, copies: [6]*Shared, size: [2]u32) Failure!void {
        const side = copies[0].of.size[0];
        // Another level's come for some of them
        for (copies) |x| if (!std.meta.eql(x.of.size, .{ side, side })) return;
        errdefer for (&p.sides) |*x| {
            x.is = null;
        };
        var look = what.look;
        look.level = 0;
        // All of it is
        look.flip = false;
        var is_painted = !std.meta.eql(look, p.look);
        var plains: [6]*const Plain = undefined;
        for (&p.sides, copies, what.sides, &plains) |*x, copy, view, *plain| {
            try x.hear(v, view);
            if (try x.load(v, a, copy, true)) is_painted = true;
            try x.answer(v, view);
            plain.* = &x.plain.?;
        }
        const cx = v.on.context;
        if (is_painted) {
            if (p.faces) |f| if (f.size != side) {
                f.deinit();
                p.faces = null;
            };
            if (p.faces == null) p.faces = try .init(v, side);
            if (look.stretch) v.measure(&plains);
            for (&p.sides, p.faces.?.targets) |*x, target| try x.paint(v, &look, target, .{ side, side });
            cx.GenerateMips(p.faces.?.levels);
            p.look = look;
        }
        if (p.copy) |c| if (!std.meta.eql(c.size, size)) {
            c.deinit();
            p.copy = null;
        };
        const is_same = p.copy != null and p.how != null and p.how.?.sharp == what.sharp and std.meta.eql(p.how.?.of, what.how);
        if (is_same and !is_painted) return;
        if (p.copy == null) p.copy = try .init(v, size);
        try v.put(Shaders.Around, v.about, what.how.around(.{ @floatFromInt(size[0]), @floatFromInt(size[1]) }, @floatFromInt(side)));
        cx.PSSetConstantBuffers(code.psAroundAt.around, 1, &v.about);
        var from: ?*View = p.faces.?.view;
        cx.PSSetShaderResources(code.psAroundAt.sides, 1, @ptrCast(&from));
        cx.PSSetSamplers(code.psAroundAt.smp, 1, &v.samplers[@intFromBool(what.sharp)]);
        v.fill(v.around, p.copy.?.target, size);
        p.how = .{ .of = what.how, .sharp = what.sharp };
    }
};

/// Null if it isn't there yet.
fn mapped(v: *Viewer, what: *D.ID3D11Resource) Failure!?D.D3D11_MAPPED_SUBRESOURCE {
    var m: D.D3D11_MAPPED_SUBRESOURCE = .{};
    const hr = v.on.context.Map(what, 0, .D3D11_MAP_READ, @intCast(@backingInt(D.D3D11_MAP_FLAG.D3D11_MAP_FLAG_DO_NOT_WAIT)), &m);
    if (hr == sys.Win32.Graphics.Dxgi.DXGI_ERROR_WAS_STILL_DRAWING) return null;
    try check(hr);
    return m;
}

/// As the shader's.
fn unordered(x: u32) f32 {
    return @bitCast(if (x & 0x80000000 != 0) x & 0x7FFFFFFF else ~x);
}

/// A picture with mipmaps, drawn into and then drawn with.
pub const Copy = struct {
    size: [2]u32,
    target: *Target,

    /// The view it's drawn with, and the linear one its levels are made through.
    view: *View,

    levels: *View,

    pub fn init(v: *Viewer, size: [2]u32) Failure!Copy {
        var desc: D.D3D11_TEXTURE2D_DESC = .{
            .Width = size[0],
            .Height = size[1],
            .MipLevels = 0,
            .ArraySize = 1,
            .Format = .DXGI_FORMAT_R8G8B8A8_TYPELESS,
            .SampleDesc = .{ .Count = 1 },
            .Usage = .D3D11_USAGE_DEFAULT,
            .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true },
            .MiscFlags = .{ .D3D11_RESOURCE_MISC_GENERATE_MIPS = true },
        };
        var texture: *Texture = undefined;
        try check(v.on.device.CreateTexture2D(&desc, null, &texture));
        // Its views hold it
        defer com.release(texture);
        var to: D.D3D11_RENDER_TARGET_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D11_RTV_DIMENSION_TEXTURE2D };
        var target: *Target = undefined;
        try check(v.on.device.CreateRenderTargetView(@ptrCast(texture), &to, &target));
        errdefer com.release(target);
        const all = std.math.maxInt(u32);
        const view = try v.seen(texture, .DXGI_FORMAT_R8G8B8A8_UNORM, all);
        errdefer com.release(view);
        return .{ .size = size, .target = target, .view = view, .levels = try v.seen(texture, .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, all) };
    }

    pub fn deinit(c: Copy) void {
        com.release(c.levels);
        com.release(c.view);
        com.release(c.target);
    }

    /// As one of a cube, whose sides are drawn into.
    pub const Faces = struct {
        size: u32,
        targets: [6]*Target,
        view: *View,
        levels: *View,

        fn init(v: *Viewer, size: u32) Failure!Faces {
            const d = v.on.device;
            var desc: D.D3D11_TEXTURE2D_DESC = .{
                .Width = size,
                .Height = size,
                .MipLevels = 0,
                .ArraySize = 6,
                .Format = .DXGI_FORMAT_R8G8B8A8_TYPELESS,
                .SampleDesc = .{ .Count = 1 },
                .Usage = .D3D11_USAGE_DEFAULT,
                .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true },
                .MiscFlags = .{ .D3D11_RESOURCE_MISC_GENERATE_MIPS = true, .D3D11_RESOURCE_MISC_TEXTURECUBE = true },
            };
            var texture: *Texture = undefined;
            try check(d.CreateTexture2D(&desc, null, &texture));
            // Its views hold it
            defer com.release(texture);
            var f: Faces = .{ .size = size, .targets = undefined, .view = undefined, .levels = undefined };
            var made: usize = 0;
            errdefer for (f.targets[0..made]) |x| com.release(x);
            for (&f.targets, 0..) |*to, i| {
                var into: D.D3D11_RENDER_TARGET_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D11_RTV_DIMENSION_TEXTURE2DARRAY };
                into.Anonymous = .{ .Texture2DArray = .{ .FirstArraySlice = @intCast(i), .ArraySize = 1 } };
                try check(d.CreateRenderTargetView(@ptrCast(texture), &into, to));
                made += 1;
            }
            var look: D.D3D11_SHADER_RESOURCE_VIEW_DESC = .{ .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .ViewDimension = .D3D_SRV_DIMENSION_TEXTURECUBE };
            look.Anonymous = .{ .TextureCube = .{ .MipLevels = std.math.maxInt(u32) } };
            try check(d.CreateShaderResourceView(@ptrCast(texture), &look, &f.view));
            errdefer com.release(f.view);
            look.Format = .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB;
            try check(d.CreateShaderResourceView(@ptrCast(texture), &look, &f.levels));
            return f;
        }

        fn deinit(f: Faces) void {
            com.release(f.levels);
            com.release(f.view);
            for (f.targets) |x| com.release(x);
        }
    };
};

/// Gives the exact bytes of `Shared` textures, and makes smaller ones, on its own device. Any thread, one at a time.
pub const Reader = struct {
    lock: os.sync.Mutex = .{},
    made: ?struct { a: std.mem.Allocator, on: On, device: *d3d11.Device, viewer: Viewer } = null,

    /// How long the GPU gets, in milliseconds.
    const patience = 5000;

    pub fn deinit(r: *Reader) void {
        const m = if (r.made) |*x| x else return;
        m.viewer.deinit(m.a);
        m.device.release();
        m.on.release();
        r.made = null;
    }

    /// Allocated with `a`, and with `its` what it keeps for the next. Waits for the GPU.
    pub fn read(r: *Reader, its: std.mem.Allocator, a: std.mem.Allocator, x: *Shared) root.Error!root.Read {
        r.lock.lock();
        defer r.lock.unlock();
        try r.make(its);
        const m = &r.made.?;
        defer m.viewer.tidy();
        const of = &x.of;
        const is_as_is = x.shape.samples == 1 and of.unpack != .depth16;
        var plain: ?Plain = null;
        defer if (plain) |*p| p.deinit();
        if (!is_as_is) try m.viewer.plainOf(m.a, x, &plain);
        const reading = if (plain) |*p| try m.device.readAll(p.texture, dxgi.Form.of(p.form.dxgiOf()).?, of.size) else try m.device.readAll((try m.viewer.open(m.a, x)).texture, of.form, of.size);
        defer {
            reading.drop();
            m.device.step() catch {};
        }
        if (!reading.wait(patience)) return error.Failed;
        var out = try reading.get(a);
        if (of.is_up) out.turnOver();
        return out;
    }

    /// How much of theirs is open at once, in bytes.
    const most_open = 256 << 20;

    /// Puts one no longer than `side` in place of each of `all`, where it can, for its caller, who keeps what was there. Waits for the GPU.
    pub fn shrink(r: *Reader, its: std.mem.Allocator, all: []*Shared, side: u32) Failure!void {
        r.lock.lock();
        defer r.lock.unlock();
        try r.make(its);
        const m = &r.made.?;
        var plain: ?Plain = null;
        defer if (plain) |*p| p.deinit();
        var first: usize = 0;
        while (first < all.len) {
            var bytes: u64 = 0;
            var end = first;
            var made: std.ArrayList(*Shared) = .empty;
            defer made.deinit(its);
            while (end < all.len and bytes < most_open) : (end += 1) {
                const x = all[end];
                if (@max(x.of.size[0], x.of.size[1]) <= side or !x.wait(patience)) continue;
                try made.ensureUnusedCapacity(its, 1);
                bytes += x.shape.bytes();
                all[end] = m.viewer.shrink(its, x, side, &plain) catch |err| {
                    log.debug("a copy of {d}x{d} {t} stays as big: {t}", .{ x.of.size[0], x.of.size[1], x.shape.format, err });
                    continue;
                };
                made.appendAssumeCapacity(all[end]);
            }
            first = end;
            m.viewer.on.settle();
            for (made.items) |x| x.finish(.ready);
            m.viewer.shut();
        }
    }

    fn make(r: *Reader, its: std.mem.Allocator) Failure!void {
        if (r.made == null) {
            const on = On.createQuiet() catch return error.Failed;
            errdefer on.release();
            const device: *d3d11.Device = try .create(its, on.device, on.context, .d3d11);
            errdefer device.release();
            r.made = .{ .a = its, .on = on, .device = device, .viewer = try .init(on) };
        }
    }
};
