//! What a game's D3D11 device makes and draws with.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const hook = @import("host_hook");
const freed = @import("freed.zig");
const Resources = @import("Resources.zig");
const resource = @import("resource.zig");
const Group = @import("Group.zig").Group;
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D11;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IDevice = D.ID3D11Device;
const IContext = D.ID3D11DeviceContext;
const Recorder = @This();

seen: *Resources,

/// The device last looked at, and the one whose deferred contexts were.
known: ?*IDevice = null,

deferred: ?*IDevice = null,
makes: Makes = .{},
uses: Uses = .{},
flat: Flat = .{},

const Makes = Group(*Recorder, .{
    .CreateTexture1D = Of(IDevice, "CreateTexture1D", made),
    .CreateTexture2D = Of(IDevice, "CreateTexture2D", made),
    .CreateTexture3D = Of(IDevice, "CreateTexture3D", made),
    .CreateTexture2D1 = Of(D.ID3D11Device3, "CreateTexture2D1", made),
    .CreateTexture3D1 = Of(D.ID3D11Device3, "CreateTexture3D1", made),
    .CreateVertexShader = Of(IDevice, "CreateVertexShader", madeShader(.vertex)),
    .CreateHullShader = Of(IDevice, "CreateHullShader", madeShader(.hull)),
    .CreateDomainShader = Of(IDevice, "CreateDomainShader", madeShader(.domain)),
    .CreateGeometryShader = Of(IDevice, "CreateGeometryShader", madeShader(.geometry)),
    .CreateGeometryShaderWithStreamOutput = Of(IDevice, "CreateGeometryShaderWithStreamOutput", madeShader(.geometry)),
    .CreatePixelShader = Of(IDevice, "CreatePixelShader", madeShader(.pixel)),
    .CreateComputeShader = Of(IDevice, "CreateComputeShader", madeShader(.compute)),
});

const Uses = Group(*Recorder, .{
    .VSSetShader = Of(IContext, "VSSetShader", setShader(.vertex)),
    .HSSetShader = Of(IContext, "HSSetShader", setShader(.hull)),
    .DSSetShader = Of(IContext, "DSSetShader", setShader(.domain)),
    .GSSetShader = Of(IContext, "GSSetShader", setShader(.geometry)),
    .PSSetShader = Of(IContext, "PSSetShader", setShader(.pixel)),
    .CSSetShader = Of(IContext, "CSSetShader", setShader(.compute)),
    .VSSetShaderResources = Of(IContext, "VSSetShaderResources", setViews),
    .HSSetShaderResources = Of(IContext, "HSSetShaderResources", setViews),
    .DSSetShaderResources = Of(IContext, "DSSetShaderResources", setViews),
    .GSSetShaderResources = Of(IContext, "GSSetShaderResources", setViews),
    .PSSetShaderResources = Of(IContext, "PSSetShaderResources", setViews),
    .CSSetShaderResources = Of(IContext, "CSSetShaderResources", setViews),
    .Map = Of(IContext, "Map", mapped),
    .UpdateSubresource = Of(IContext, "UpdateSubresource", wrote),
    .CopyResource = Of(IContext, "CopyResource", wrote),
    .CopySubresourceRegion = Of(IContext, "CopySubresourceRegion", wrote),
    .UpdateSubresource1 = Of(D.ID3D11DeviceContext1, "UpdateSubresource1", wrote),
    .CopySubresourceRegion1 = Of(D.ID3D11DeviceContext1, "CopySubresourceRegion1", wrote),
    .Draw = Drawn("Draw"),
    .DrawIndexed = Drawn("DrawIndexed"),
    .DrawInstanced = Drawn("DrawInstanced"),
    .DrawIndexedInstanced = Drawn("DrawIndexedInstanced"),
    .DrawAuto = Drawn("DrawAuto"),
    .DrawInstancedIndirect = Drawn("DrawInstancedIndirect"),
    .DrawIndexedInstancedIndirect = Drawn("DrawIndexedInstancedIndirect"),
    .Dispatch = Dispatched("Dispatch"),
    .DispatchIndirect = Dispatched("DispatchIndirect"),
});

const making = .{ "CreateTexture1D", "CreateTexture2D", "CreateTexture3D", "CreateVertexShader", "CreateHullShader", "CreateDomainShader", "CreateGeometryShader", "CreateGeometryShaderWithStreamOutput", "CreatePixelShader", "CreateComputeShader" };
const using = .{
    "VSSetShader",          "HSSetShader",          "DSSetShader",          "GSSetShader",           "PSSetShader",                  "CSSetShader",
    "VSSetShaderResources", "HSSetShaderResources", "DSSetShaderResources", "GSSetShaderResources",  "PSSetShaderResources",         "CSSetShaderResources",
    "Map",                  "UpdateSubresource",    "CopyResource",         "CopySubresourceRegion", "Draw",                         "DrawIndexed",
    "DrawInstanced",        "DrawIndexedInstanced", "DrawAuto",             "DrawInstancedIndirect", "DrawIndexedInstancedIndirect", "Dispatch",
    "DispatchIndirect",
};

fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard(@typeName(I) ++ name, *Recorder, @typeInfo(@FieldType(I.VTable, name)).pointer.child, heard);
}

fn Drawn(comptime name: []const u8) type {
    return hook.Around(@typeName(IContext) ++ name, *Recorder, @typeInfo(@FieldType(IContext.VTable, name)).pointer.child, draw);
}

fn Dispatched(comptime name: []const u8) type {
    return hook.Around(@typeName(IContext) ++ name, *Recorder, @typeInfo(@FieldType(IContext.VTable, name)).pointer.child, dispatch);
}

/// Records what `device` makes from here on. Any thread.
pub fn watch(r: *Recorder, device: *IDevice) void {
    inline for (making) |name| r.makes.find(r, name, @intFromPtr(@field(device.vtbl, name)));
    // Windows 10's
    if (com.query(D.ID3D11Device3, device)) |newer| {
        defer _ = newer.Release();
        inline for (.{ "CreateTexture2D1", "CreateTexture3D1" }) |name| r.makes.find(r, name, @intFromPtr(@field(newer.vtbl, name)));
    }
    r.makes.enter(r);
}

/// Each frame of `device`'s.
pub fn step(r: *Recorder, device: *IDevice, context: *IContext) void {
    if (r.known != device) {
        r.watch(device);
        r.flat.drop();
    }
    r.known = device;
    r.seen.tells_draws.store(true, .monotonic);
    if (Resources.getMarked() == null) r.flat.drop();
    if (!Resources.isFollowing()) {
        _ = r.uses.leave();
        return;
    }
    // Each time, as the runtime swaps a context's functions for others as its state changes
    r.findUses(context);
    if (r.deferred != device) {
        r.deferred = device;
        var ours: *IContext = undefined;
        // Their functions are others than the immediate one's
        if (com.ok(device.CreateDeferredContext(0, &ours))) {
            r.findUses(ours);
            _ = ours.Release();
        }
    }
    r.uses.enter(r);
}

fn findUses(r: *Recorder, context: *IContext) void {
    inline for (using) |name| r.uses.find(r, name, @intFromPtr(@field(context.vtbl, name)));
    // Windows 8's
    const newer = com.query(D.ID3D11DeviceContext1, context) orelse return;
    defer _ = newer.Release();
    inline for (.{ "UpdateSubresource1", "CopySubresourceRegion1" }) |name| r.uses.find(r, name, @intFromPtr(@field(newer.vtbl, name)));
}

/// False if a call never left.
pub fn close(r: *Recorder) bool {
    const uses = r.uses.close();
    r.flat.drop();
    return r.makes.close() and uses and r.seen.unwatch();
}

fn made(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or Resources.isOurs()) return;
    const out = a[3] orelse return;
    var what = resource.describe(D, "D3D11", @ptrCast(out.*)) orelse return;
    what.writes = @intFromBool(a[2] != null);
    r.seen.madeTexture(what);
    freed.watch(r.seen, @as(*D.ID3D11Resource, @ptrCast(out.*)));
}

fn madeShader(comptime stage: W.ShaderStage) fn (*Recorder, anytype, HRESULT) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (!com.ok(hr) or Resources.isOurs()) return;
            const out = a[a.len - 1] orelse return;
            const code = @as([*]const u8, @ptrCast(a[1]))[0..a[2]];
            r.seen.madePipeline(@intFromPtr(out.*), &.{.{ .stage = stage, .code = r.seen.hashed(code) }});
        }
    }.heard;
}

fn setShader(comptime stage: W.ShaderStage) fn (*Recorder, anytype, void) void {
    return struct {
        fn heard(r: *Recorder, a: anytype, _: void) void {
            if (Resources.isOurs()) return;
            r.seen.usedOldPipeline(@intFromPtr(a[1] orelse return), stage);
        }
    }.heard;
}

fn setViews(r: *Recorder, a: anytype, _: void) void {
    resource.usedViews(D, "D3D11", r.seen, a[2], a[3]);
}

fn wrote(r: *Recorder, a: anytype, _: void) void {
    r.seen.wroteTexture(@intFromPtr(a[1]));
}

fn mapped(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr) and a[3] != .D3D11_MAP_READ) r.seen.wroteTexture(@intFromPtr(a[1]));
}

/// What a draw uses, with references. Asked for each time, as a context can be changed in many ways.
const Bindings = struct {
    shaders: [stages.len]?*IUnknown = @splat(null),
    views: [most]?*D.ID3D11ShaderResourceView = @splat(null),
    textures: [most]u64 = @splat(0),

    const most = 32;
    const IUnknown = os.sys.Win32.System.Com.IUnknown;
    const stages = .{ .{ W.ShaderStage.vertex, "VS" }, .{ W.ShaderStage.hull, "HS" }, .{ W.ShaderStage.domain, "DS" }, .{ W.ShaderStage.geometry, "GS" }, .{ W.ShaderStage.pixel, "PS" } };

    fn of(context: *IContext) Bindings {
        var b: Bindings = .{};
        inline for (stages, &b.shaders) |stage, *to| @field(IContext, stage[1] ++ "GetShader")(context, @ptrCast(to), null, null);
        context.PSGetShaderResources(0, most, @ptrCast(&b.views));
        for (b.views, &b.textures) |view, *to| if (view) |v| {
            var resource_: *D.ID3D11Resource = undefined;
            v.GetResource(&resource_);
            // The view has one too
            _ = resource_.Release();
            to.* = @intFromPtr(resource_);
        };
        return b;
    }

    fn drop(b: *const Bindings) void {
        for (b.shaders) |s| if (s) |x| {
            _ = x.Release();
        };
        for (b.views) |v| if (v) |x| {
            _ = x.Release();
        };
    }

    fn bound(b: *const Bindings) [stages.len]Resources.Bound {
        var out: [stages.len]Resources.Bound = undefined;
        inline for (stages, b.shaders, &out) |stage, s, *to| to.* = .{ .stage = stage[0], .handle = if (s) |x| @intFromPtr(x) else 0 };
        return out;
    }
};

fn draw(r: *Recorder, original: anytype, a: anytype) void {
    if (Resources.isOurs()) return @call(.auto, original, a);
    r.seen.drew();
    const context: *IContext = @ptrCast(a[0]);
    const b: Bindings = .of(context);
    defer b.drop();
    const shaders = b.bound();
    r.seen.drewWith(&b.textures, &shaders);
    const m = Resources.getMarked() orelse return @call(.auto, original, a);
    const is_there = switch (m.what) {
        .texture => |t| std.mem.findScalar(u64, &b.textures, t) != null,
        .shader => for (shaders) |s| {
            if (m.isShader(s.stage, s.handle)) break true;
        } else false,
    };
    if (!is_there) return @call(.auto, original, a);
    if (m.how == .hide) return;
    _ = Resources.ours.enter();
    defer _ = Resources.ours.leave();
    const with = r.flat.take(context);
    defer with.drop();
    switch (m.what) {
        .texture => |t| {
            const flat = with.view orelse return @call(.auto, original, a);
            for (b.textures, b.views, 0..) |x, view, slot| if (x == t and isFlat(view.?)) context.PSSetShaderResources(@intCast(slot), 1, @ptrCast(@constCast(&flat)));
            defer for (b.textures, 0..) |x, slot| if (x == t) context.PSSetShaderResources(@intCast(slot), 1, @ptrCast(@constCast(&b.views[slot])));
            @call(.auto, original, a);
        },
        .shader => {
            const theirs: ?*D.ID3D11PixelShader = @ptrCast(b.shaders[Bindings.stages.len - 1]);
            const flat = with.shader orelse return @call(.auto, original, a);
            context.PSSetShader(flat, null, 0);
            defer context.PSSetShader(theirs, null, 0);
            @call(.auto, original, a);
        },
    }
}

/// A shader takes only the kind of view it's written for.
fn isFlat(view: *D.ID3D11ShaderResourceView) bool {
    var desc: D.D3D11_SHADER_RESOURCE_VIEW_DESC = undefined;
    view.GetDesc(&desc);
    return desc.ViewDimension == .D3D_SRV_DIMENSION_TEXTURE2D;
}

fn dispatch(r: *Recorder, original: anytype, a: anytype) void {
    if (Resources.isOurs()) return @call(.auto, original, a);
    r.seen.dispatched();
    const context: *IContext = @ptrCast(a[0]);
    var shader: ?*D.ID3D11ComputeShader = null;
    context.CSGetShader(@ptrCast(&shader), null, null);
    defer if (shader) |s| {
        _ = s.Release();
    };
    const handle = if (shader) |s| @intFromPtr(s) else 0;
    r.seen.drewWith(&.{}, &.{.{ .stage = .compute, .handle = handle }});
    if (Resources.getMarked()) |m| if (m.how == .hide and m.isShader(.compute, handle)) return;
    @call(.auto, original, a);
}

/// What marked things are drawn with, made once it's needed. Deferred contexts can be on any thread.
const Flat = struct {
    lock: os.sync.Mutex = .{},
    tried: bool = false,
    made: Made = .{},

    const Made = struct {
        view: ?*D.ID3D11ShaderResourceView = null,
        shader: ?*D.ID3D11PixelShader = null,

        fn drop(m: *const Made) void {
            if (m.view) |x| _ = x.Release();
            if (m.shader) |x| _ = x.Release();
        }
    };

    fn drop(f: *Flat) void {
        f.lock.lock();
        defer f.lock.unlock();
        f.made.drop();
        f.made = .{};
        f.tried = false;
    }

    /// With references for the caller, as another thread can `drop` meanwhile.
    fn take(f: *Flat, context: *IContext) Made {
        f.lock.lock();
        defer f.lock.unlock();
        if (!f.tried) f.make(context);
        if (f.made.view) |x| _ = x.AddRef();
        if (f.made.shader) |x| _ = x.AddRef();
        return f.made;
    }

    /// Under `lock`.
    fn make(f: *Flat, context: *IContext) void {
        f.tried = true;
        var device: *IDevice = undefined;
        context.GetDevice(&device);
        defer _ = device.Release();
        var shader: *D.ID3D11PixelShader = undefined;
        if (com.ok(device.CreatePixelShader(@constCast(gpu.flat_shader.ptr), gpu.flat_shader.len, null, &shader))) f.made.shader = shader;
        const magenta: u32 = 0xFFFF00FF;
        var desc: D.D3D11_TEXTURE2D_DESC = .{ .Width = 1, .Height = 1, .MipLevels = 1, .ArraySize = 1, .Format = .DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = .{ .Count = 1 }, .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true } };
        var data: D.D3D11_SUBRESOURCE_DATA = .{ .pSysMem = @constCast(&magenta), .SysMemPitch = 4 };
        var texture: *D.ID3D11Texture2D = undefined;
        if (!com.ok(device.CreateTexture2D(&desc, &data, &texture))) return;
        defer _ = texture.Release();
        var view: *D.ID3D11ShaderResourceView = undefined;
        if (com.ok(device.CreateShaderResourceView(@ptrCast(texture), null, &view))) f.made.view = view;
    }
};
