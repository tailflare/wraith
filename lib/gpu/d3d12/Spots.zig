//! Adds which pixels each D3D12 draw writes to its lists, in the game's own list, by drawing it again into a target of ours, or a copy of the depth if it writes no color.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const d3d12 = @import("root.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D12;
const FORMAT = sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT;
const Handle = D.D3D12_CPU_DESCRIPTOR_HANDLE;
const Heap = D.ID3D12DescriptorHeap;
const Resource = D.ID3D12Resource;
const List = D.ID3D12GraphicsCommandList;
const Lists = root.Lists;
const Added = Lists.Added;
const Failure = root.Failure;
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;
const check = dxgi.check;
const Move = d3d12.Move;
const made = d3d12.made;
const move = d3d12.move;
const Spots = @This();

/// Where the shaders have each. Every one of `csSpots`' variants is alike.
const At = root.shaders.dxil.csSpotsDepthAt;

/// Its signature's parameters.
const Parameter = enum(u32) { lists, views };

const constants = @sizeOf(Shaders.Lists) / 4;

pub const most_targets = D.D3D12_SIMULTANEOUS_RENDER_TARGET_COUNT;

/// Of what's drawn into, which starts at 1.
pub const format: FORMAT = .DXGI_FORMAT_R8_UNORM;

const all_parts = D.D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
const drawn_into: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true };
const depth_written: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_DEPTH_WRITE = true };
const copied_to: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_DEST = true };
const read: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE = true };
const for_shaders: D.D3D12_DESCRIPTOR_HEAP_TYPE = .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;

a: std.mem.Allocator,
refs: os.atomic.Value(u32) = .init(1),

/// One reference is its own.
device: *d3d12.Device,

lists: *Lists,

/// The device's mark once they're empty.
cleared: u64 = 0,

/// Their texture, which is in the common state between lists.
into: *Resource,

/// It alone, for clearing: what shaders see, then the same where they don't.
views: [2]*Heap,

signature: *D.ID3D12RootSignature,

/// For one sample a pixel and for more, of what's drawn, then the same of depths.
packs: [4]*D.ID3D12PipelineState,

/// For what follows, as a game records on any thread.
lock: os.sync.Mutex = .{},

/// What's drawn into, one of each shape. Lists run one after another, and leave them as they were.
canvases: std.ArrayList(Canvas) = .empty,

depths: std.ArrayList(Depths) = .empty,

pub const Shape = struct { width: u32, height: u32, samples: u32, quality: u32, layers: u32 };

const Canvas = struct {
    shape: Shape,
    texture: *Resource,

    /// It, then nothing.
    targets: *Heap,

    /// It, nothing, then the lists.
    views: *Heap,

    fn drop(c: *const Canvas) void {
        com.release(c.texture);
        com.release(c.targets);
        com.release(c.views);
    }
};

const Depths = struct {
    shape: Shape,
    format: FORMAT,

    /// One that's drawn into, and one as it was before.
    textures: [2]*Resource,

    target: *Heap,

    /// Both, then the lists.
    views: *Heap,

    fn drop(x: *const Depths) void {
        for (x.textures) |t| com.release(t);
        com.release(x.target);
        com.release(x.views);
    }
};

/// With its lists empty.
pub fn create(a: std.mem.Allocator, d: *d3d12.Device, room: Lists.Room) root.Error!*Spots {
    const code = root.shaders.dxil;
    const s = try a.create(Spots);
    errdefer a.destroy(s);
    const signature = try signatureOn(d.device);
    errdefer com.release(signature);
    const lists = try Lists.create(a, room);
    errdefer lists.release();
    // So it needs no barriers
    const flags: D.D3D12_RESOURCE_FLAGS = .{ .D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS = true, .D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_ACCESS = true };
    const into = try d.makeTexture(try room.size(), .DXGI_FORMAT_R32_UINT, flags, .{});
    errdefer com.release(into);
    const views = try heapOf(d.device, for_shaders, 1);
    errdefer com.release(views);
    const unseen = try heapSeen(d.device, for_shaders, 1, false);
    errdefer com.release(unseen);
    for ([_]*Heap{ views, unseen }) |x| d.device.CreateUnorderedAccessView(into, null, null, x.GetCPUDescriptorHandleForHeapStart());
    s.* = .{ .a = a, .device = d, .lists = lists, .into = into, .views = .{ views, unseen }, .signature = signature, .packs = undefined };
    var count: usize = 0;
    errdefer for (s.packs[0..count]) |x| com.release(x);
    for ([_][]const u8{ code.csSpots, code.csSpotsSampled, code.csSpotsDepth, code.csSpotsDepthSampled }, &s.packs) |c, *to| {
        var desc: D.D3D12_COMPUTE_PIPELINE_STATE_DESC = .{ .pRootSignature = signature, .CS = .{ .pShaderBytecode = @constCast(c.ptr), .BytecodeLength = c.len } };
        to.* = try made(D.ID3D12PipelineState, D.ID3D12Device.CreateComputePipelineState, .{ d.device, &desc });
        count += 1;
    }
    try s.clear();
    _ = d.refs.fetchAdd(1, .monotonic);
    return s;
}

pub fn hold(s: *Spots) *Spots {
    _ = s.refs.fetchAdd(1, .monotonic);
    return s;
}

/// Lets go of a reference. The game's lists hold what they use of it. Any thread.
pub fn drop(s: *Spots) void {
    if (s.refs.fetchSub(1, .acq_rel) != 1) return;
    for (s.canvases.items) |*c| c.drop();
    s.canvases.deinit(s.a);
    for (s.depths.items) |*x| x.drop();
    s.depths.deinit(s.a);
    for (s.packs) |x| com.release(x);
    com.release(s.signature);
    // They may still be being cleared
    for ([_]*anyopaque{ s.views[0], s.views[1], s.into }) |x| s.device.retire(x);
    s.lists.release();
    s.device.drop();
    s.a.destroy(s);
}

/// Empties its lists, for what's submitted from here. On the thread the game presents on.
pub fn clear(s: *Spots) Failure!void {
    const d = s.device;
    s.lists.clear();
    const c = try d.takeCommands();
    {
        errdefer c.deinit();
        var heap = s.views[0];
        c.list.SetDescriptorHeaps(1, &heap);
        const none: [4]u32 = @splat(0);
        const empty: *const d3d12.ClearUnordered = @ptrCast(c.list.vtbl.ClearUnorderedAccessViewUint);
        empty(c.list, heap.GetGPUDescriptorHandleForHeapStart().ptr, s.views[1].GetCPUDescriptorHandleForHeapStart(), s.into, &none, 0, null);
        try check(c.list.Close());
    }
    s.cleared = try d.submit(c);
}

/// Waits till its lists are empty, for what runs on another queue. False if they aren't in time.
pub fn settle(s: *Spots) bool {
    return s.device.waitFor(s.cleared, d3d12.Device.patience);
}

/// Has a copy of what's been added in the lists, in what the device sends next.
pub fn finish(s: *Spots) root.Error!void {
    var why: root.Unsupported = undefined;
    s.lists.it = try s.device.share(null, .{ .handle = @intFromPtr(s.into), .states = .{ .all = .{ .access = 0 } } }, .{}, null, &why);
}

fn signatureOn(device: *D.ID3D12Device) Failure!*D.ID3D12RootSignature {
    comptime std.debug.assert(At.before == At.drawn + 1);
    var ranges = [_]D.D3D12_DESCRIPTOR_RANGE{
        .{ .RangeType = .D3D12_DESCRIPTOR_RANGE_TYPE_SRV, .NumDescriptors = 2, .BaseShaderRegister = At.drawn },
        .{ .RangeType = .D3D12_DESCRIPTOR_RANGE_TYPE_UAV, .NumDescriptors = 1, .BaseShaderRegister = At.into, .OffsetInDescriptorsFromTableStart = 2 },
    };
    var all: [2]D.D3D12_ROOT_PARAMETER = undefined;
    all[@backingInt(Parameter.lists)] = .{ .ParameterType = .D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS, .Anonymous = .{ .Constants = .{ .ShaderRegister = At.lists, .Num32BitValues = constants } } };
    all[@backingInt(Parameter.views)] = .{ .ParameterType = .D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE, .Anonymous = .{ .DescriptorTable = .{ .NumDescriptorRanges = ranges.len, .pDescriptorRanges = &ranges[0] } } };
    var desc: D.D3D12_ROOT_SIGNATURE_DESC = .{ .NumParameters = all.len, .pParameters = &all[0] };
    return d3d12.signatureOf(device, &desc);
}

fn canvasOf(s: *Spots, shape: Shape) Failure!Canvas {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.canvases.items) |c| if (std.meta.eql(c.shape, shape)) return c;
    try s.canvases.ensureUnusedCapacity(s.a, 1);
    const device = s.device.device;
    var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
    var desc = describe(shape, format);
    desc.Flags = .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true };
    var ones: D.D3D12_CLEAR_VALUE = .{ .Format = format, .Anonymous = .{ .Color = @splat(1) } };
    const texture = try made(Resource, D.ID3D12Device.CreateCommittedResource, .{ device, &heap, D.D3D12_HEAP_FLAGS{}, &desc, drawn_into, &ones });
    errdefer com.release(texture);
    const targets = try heapOf(device, .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 2);
    errdefer com.release(targets);
    const views = try heapOf(device, for_shaders, 3);
    var view: D.D3D12_RENDER_TARGET_VIEW_DESC = .{ .Format = format };
    if (shape.samples > 1) {
        view.ViewDimension = .D3D12_RTV_DIMENSION_TEXTURE2DMSARRAY;
        view.Anonymous = .{ .Texture2DMSArray = .{ .ArraySize = shape.layers } };
    } else {
        view.ViewDimension = .D3D12_RTV_DIMENSION_TEXTURE2DARRAY;
        view.Anonymous = .{ .Texture2DArray = .{ .ArraySize = shape.layers } };
    }
    const first = targets.GetCPUDescriptorHandleForHeapStart();
    device.CreateRenderTargetView(texture, &view, first);
    device.CreateRenderTargetView(null, &view, after(device, .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, first));
    var at = views.GetCPUDescriptorHandleForHeapStart();
    show(device, texture, format, shape, at);
    at = after(device, for_shaders, at);
    show(device, null, format, shape, at);
    device.CreateUnorderedAccessView(s.into, null, null, after(device, for_shaders, at));
    const c: Canvas = .{ .shape = shape, .texture = texture, .targets = targets, .views = views };
    s.canvases.appendAssumeCapacity(c);
    return c;
}

fn depthsOf(s: *Spots, shape: Shape, as: *const dxgi.Seen) Failure!Depths {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.depths.items) |x| if (std.meta.eql(x.shape, shape) and x.format == as.copy) return x;
    try s.depths.ensureUnusedCapacity(s.a, 1);
    const device = s.device.device;
    var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
    var desc = describe(shape, as.copy);
    desc.Flags = .{ .D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = true };
    var x: Depths = .{ .shape = shape, .format = as.copy, .textures = undefined, .target = undefined, .views = undefined };
    var count: usize = 0;
    errdefer for (x.textures[0..count]) |t| com.release(t);
    for ([_]D.D3D12_RESOURCE_STATES{ depth_written, read }, &x.textures) |state, *to| {
        to.* = try made(Resource, D.ID3D12Device.CreateCommittedResource, .{ device, &heap, D.D3D12_HEAP_FLAGS{}, &desc, state, null });
        count += 1;
    }
    x.target = try heapOf(device, .D3D12_DESCRIPTOR_HEAP_TYPE_DSV, 1);
    errdefer com.release(x.target);
    x.views = try heapOf(device, for_shaders, 3);
    var view: D.D3D12_DEPTH_STENCIL_VIEW_DESC = .{ .Format = switch (as.copy) {
        .DXGI_FORMAT_R32G8X24_TYPELESS => .DXGI_FORMAT_D32_FLOAT_S8X24_UINT,
        .DXGI_FORMAT_R24G8_TYPELESS => .DXGI_FORMAT_D24_UNORM_S8_UINT,
        .DXGI_FORMAT_R16_TYPELESS => .DXGI_FORMAT_D16_UNORM,
        else => .DXGI_FORMAT_D32_FLOAT,
    } };
    if (shape.samples > 1) {
        view.ViewDimension = .D3D12_DSV_DIMENSION_TEXTURE2DMSARRAY;
        view.Anonymous = .{ .Texture2DMSArray = .{ .ArraySize = shape.layers } };
    } else {
        view.ViewDimension = .D3D12_DSV_DIMENSION_TEXTURE2DARRAY;
        view.Anonymous = .{ .Texture2DArray = .{ .ArraySize = shape.layers } };
    }
    device.CreateDepthStencilView(x.textures[0], &view, x.target.GetCPUDescriptorHandleForHeapStart());
    var at = x.views.GetCPUDescriptorHandleForHeapStart();
    for (x.textures) |t| {
        show(device, t, as.view, shape, at);
        at = after(device, for_shaders, at);
    }
    device.CreateUnorderedAccessView(s.into, null, null, at);
    s.depths.appendAssumeCapacity(x);
    return x;
}

fn describe(shape: Shape, as: FORMAT) D.D3D12_RESOURCE_DESC {
    return .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = shape.width, .Height = shape.height, .DepthOrArraySize = @intCast(shape.layers), .MipLevels = 1, .Format = as, .SampleDesc = .{ .Count = shape.samples, .Quality = shape.quality } };
}

/// Shaders only see one of what they read.
fn heapOf(device: *D.ID3D12Device, kind: D.D3D12_DESCRIPTOR_HEAP_TYPE, count: u32) Failure!*Heap {
    return heapSeen(device, kind, count, kind == for_shaders);
}

fn heapSeen(device: *D.ID3D12Device, kind: D.D3D12_DESCRIPTOR_HEAP_TYPE, count: u32, is_seen: bool) Failure!*Heap {
    var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = kind, .NumDescriptors = count, .Flags = .{ .D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE = is_seen } };
    return made(Heap, D.ID3D12Device.CreateDescriptorHeap, .{ device, &desc });
}

fn after(device: *D.ID3D12Device, kind: D.D3D12_DESCRIPTOR_HEAP_TYPE, at: Handle) Handle {
    return .{ .ptr = at.ptr + device.GetDescriptorHandleIncrementSize(kind) };
}

/// Has `at` show the first layer.
fn show(device: *D.ID3D12Device, texture: ?*Resource, as: FORMAT, shape: Shape, at: Handle) void {
    var view: D.D3D12_SHADER_RESOURCE_VIEW_DESC = .{ .Format = as, .Shader4ComponentMapping = D.D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING };
    if (shape.samples > 1) {
        view.ViewDimension = .D3D12_SRV_DIMENSION_TEXTURE2DMSARRAY;
        view.Anonymous = .{ .Texture2DMSArray = .{ .ArraySize = 1 } };
    } else {
        view.ViewDimension = .D3D12_SRV_DIMENSION_TEXTURE2DARRAY;
        view.Anonymous = .{ .Texture2DArray = .{ .MipLevels = 1, .ArraySize = 1 } };
    }
    device.CreateShaderResourceView(texture, &view, at);
}

/// Adds what the draw that `again.run()` does would write. `pipeline` is the game's, but draws 0 into only `place`, of `format`.
/// `holder.hold` holds an object for as long as `list` can be run. The list's pipeline, targets, heaps and computing aren't put back.
pub fn add(s: *Spots, list: *List, holder: anytype, shape: Shape, pipeline: *D.ID3D12PipelineState, place: usize, depth: ?Handle, again: anytype) root.Error!Added {
    const canvas = try s.canvasOf(shape);
    try s.holdAll(holder);
    try holder.hold(canvas.texture);
    try holder.hold(canvas.views);
    const target = canvas.targets.GetCPUDescriptorHandleForHeapStart();
    var into: [most_targets]Handle = @splat(after(s.device.device, .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, target));
    into[place] = target;
    var ones: [4]f32 = @splat(1);
    list.ClearRenderTargetView(target, &ones[0], 0, null);
    var tested = depth;
    list.OMSetRenderTargets(@intCast(place + 1), &into[0], sys.of(false), if (tested) |*x| x else null);
    list.SetPipelineState(pipeline);
    again.run();
    move(list, canvas.texture, all_parts, drawn_into, read);
    const added = s.pack(list, shape, canvas.views, false);
    move(list, canvas.texture, all_parts, read, drawn_into);
    return added;
}

/// A part of a depth that's drawn into: its place there, and in a copy.
pub const Part = struct { from: u32, to: u32, way: Move };

/// As `add`, for a draw that only writes `from`, with the game's pipeline set.
pub fn addDepth(s: *Spots, list: *List, holder: anytype, shape: Shape, from: *Resource, parts: []const Part, again: anytype) root.Error!Added {
    const its = from.GetDesc();
    if (!its.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL) return error.Unsupported;
    const as = dxgi.Seen.of(its.Format) orelse return error.Unsupported;
    const depths = try s.depthsOf(shape, &as);
    try s.holdAll(holder);
    for (depths.textures) |t| try holder.hold(t);
    try holder.hold(depths.views);
    move(list, depths.textures[0], all_parts, depth_written, copied_to);
    move(list, depths.textures[1], all_parts, read, copied_to);
    for (parts) |p| {
        try p.way.go(list, from, p.from, true);
        var source: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = from, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = p.from } };
        for (depths.textures) |t| {
            var to: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = t, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = p.to } };
            list.CopyTextureRegion(&to, 0, 0, 0, &source, null);
        }
        try p.way.go(list, from, p.from, false);
    }
    move(list, depths.textures[0], all_parts, copied_to, depth_written);
    move(list, depths.textures[1], all_parts, copied_to, read);
    var into = depths.target.GetCPUDescriptorHandleForHeapStart();
    list.OMSetRenderTargets(0, null, sys.of(false), &into);
    again.run();
    move(list, depths.textures[0], all_parts, depth_written, read);
    const added = s.pack(list, shape, depths.views, true);
    move(list, depths.textures[0], all_parts, read, depth_written);
    return added;
}

fn holdAll(s: *Spots, holder: anytype) !void {
    for (s.packs) |x| try holder.hold(x);
    try holder.hold(s.signature);
    try holder.hold(s.into);
}

/// Adds what `views` show: what was drawn, or a depth as it was drawn and before.
fn pack(s: *Spots, list: *List, shape: Shape, views: *Heap, is_depth: bool) root.Error!Added {
    var it = try s.lists.add(shape.width, shape.height, shape.samples);
    var heap = views;
    list.SetDescriptorHeaps(1, &heap);
    list.SetComputeRootSignature(s.signature);
    list.SetPipelineState(s.packs[@as(usize, @intFromBool(is_depth)) * 2 + @intFromBool(shape.samples > 1)]);
    list.SetComputeRoot32BitConstants(@backingInt(Parameter.lists), constants, @ptrCast(&it.how), 0);
    list.SetComputeRootDescriptorTable(@backingInt(Parameter.views), views.GetGPUDescriptorHandleForHeapStart());
    list.Dispatch(it.groups[0], it.groups[1], 1);
    return it.added;
}
