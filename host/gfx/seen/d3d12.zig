//! What a game's D3D12 device makes and draws with. A shader is known by its pipeline.

const std = @import("std");
const os = @import("lib_os");
const Heard = @import("host_hook").Heard;
const freed = @import("freed.zig");
const Resources = @import("Resources.zig");
const resource = @import("resource.zig");
const Group = @import("Group.zig").Group;
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const Dxgi = os.sys.Win32.Graphics.Dxgi;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IDevice = D.ID3D12Device;
const IList = D.ID3D12GraphicsCommandList;
const Recorder = @This();

seen: *Resources,

/// The device last looked at, and the one whose lists were.
known: ?*IDevice = null,

listed: ?*IDevice = null,
makes: Makes = .{},
uses: Uses = .{},

const Makes = Group(*Recorder, .{
    .CreateCommittedResource = Of(IDevice, "CreateCommittedResource", made),
    .CreatePlacedResource = Of(IDevice, "CreatePlacedResource", made),
    .CreateReservedResource = Of(IDevice, "CreateReservedResource", made),
    .CreateCommittedResource1 = Of(D.ID3D12Device4, "CreateCommittedResource1", made),
    .CreateReservedResource1 = Of(D.ID3D12Device4, "CreateReservedResource1", made),
    .CreateCommittedResource2 = Of(D.ID3D12Device8, "CreateCommittedResource2", made),
    .CreatePlacedResource1 = Of(D.ID3D12Device8, "CreatePlacedResource1", made),
    .CreateCommittedResource3 = Of(D.ID3D12Device10, "CreateCommittedResource3", made),
    .CreatePlacedResource2 = Of(D.ID3D12Device10, "CreatePlacedResource2", made),
    .CreateReservedResource2 = Of(D.ID3D12Device10, "CreateReservedResource2", made),
    .CreateGraphicsPipelineState = Of(IDevice, "CreateGraphicsPipelineState", madeDescribed),
    .CreateComputePipelineState = Of(IDevice, "CreateComputePipelineState", madeDescribed),
    .CreatePipelineState = Of(D.ID3D12Device2, "CreatePipelineState", madeDescribed),
    .CreateStateObject = Of(D.ID3D12Device5, "CreateStateObject", madeStateObject),
    .LoadGraphicsPipeline = Of(D.ID3D12PipelineLibrary, "LoadGraphicsPipeline", madeLoaded),
    .LoadComputePipeline = Of(D.ID3D12PipelineLibrary, "LoadComputePipeline", madeLoaded),
    .LoadPipeline = Of(D.ID3D12PipelineLibrary1, "LoadPipeline", madeLoaded),
});

const Uses = Group(*Recorder, .{
    .CreateShaderResourceView = Of(IDevice, "CreateShaderResourceView", madeView),
    .CreateCommandList = Of(IDevice, "CreateCommandList", madeList),
    .Reset = Of(IList, "Reset", reset),
    .SetPipelineState = Of(IList, "SetPipelineState", setPipeline),
    .CopyTextureRegion = Of(IList, "CopyTextureRegion", copiedRegion),
    .CopyResource = Of(IList, "CopyResource", copied),
    .DrawInstanced = Of(IList, "DrawInstanced", drew),
    .DrawIndexedInstanced = Of(IList, "DrawIndexedInstanced", drew),
    // What it does is the signature's to say, which can't be asked
    .ExecuteIndirect = Of(IList, "ExecuteIndirect", drew),
    .Dispatch = Of(IList, "Dispatch", dispatched),
    .SetPipelineState1 = Of(D.ID3D12GraphicsCommandList4, "SetPipelineState1", setPipeline),
    .DispatchRays = Of(D.ID3D12GraphicsCommandList4, "DispatchRays", dispatched),
    .DispatchMesh = Of(D.ID3D12GraphicsCommandList6, "DispatchMesh", drew),
});

fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return Heard(@typeName(I) ++ name, *Recorder, @typeInfo(@FieldType(I.VTable, name)).pointer.child, heard);
}

/// Finds `names` of `I`'s in `group`, if `object` is one.
fn find(r: *Recorder, group: anytype, comptime I: type, object: *anyopaque, comptime names: anytype) void {
    const newer = com.query(I, object) orelse return;
    defer _ = newer.Release();
    inline for (names) |name| group.find(r, name, @intFromPtr(@field(newer.vtbl, name)));
}

/// Records what `device` makes from here on. Any thread.
pub fn watch(r: *Recorder, device: *IDevice) void {
    const makes = &r.makes;
    r.find(makes, IDevice, device, .{ "CreateCommittedResource", "CreatePlacedResource", "CreateReservedResource", "CreateGraphicsPipelineState", "CreateComputePipelineState" });
    r.find(makes, D.ID3D12Device2, device, .{"CreatePipelineState"});
    r.find(makes, D.ID3D12Device4, device, .{ "CreateCommittedResource1", "CreateReservedResource1" });
    r.find(makes, D.ID3D12Device5, device, .{"CreateStateObject"});
    r.find(makes, D.ID3D12Device8, device, .{ "CreateCommittedResource2", "CreatePlacedResource1" });
    r.find(makes, D.ID3D12Device10, device, .{ "CreateCommittedResource3", "CreatePlacedResource2", "CreateReservedResource2" });
    r.findLibrary(device);
    makes.enter(r);
}

/// Where pipelines are loaded from a library, which an empty one of ours tells.
fn findLibrary(r: *Recorder, device: *IDevice) void {
    const newer = com.query(D.ID3D12Device1, device) orelse return;
    defer _ = newer.Release();
    var nothing: u8 = 0;
    var out: *anyopaque = undefined;
    if (!com.ok(newer.CreatePipelineLibrary(&nothing, 0, @constCast(&D.ID3D12PipelineLibrary.IID), &out))) return;
    defer com.release(out);
    r.find(&r.makes, D.ID3D12PipelineLibrary, out, .{ "LoadGraphicsPipeline", "LoadComputePipeline" });
    r.find(&r.makes, D.ID3D12PipelineLibrary1, out, .{"LoadPipeline"});
}

/// Each frame of `device`'s.
pub fn step(r: *Recorder, device: *IDevice) void {
    if (r.known != device) r.watch(device);
    r.known = device;
    if (!Resources.counting.load(.monotonic)) {
        _ = r.uses.leave();
        return;
    }
    if (r.listed != device) {
        r.listed = device;
        r.find(&r.uses, IDevice, device, .{ "CreateShaderResourceView", "CreateCommandList" });
        r.findLists(device);
    }
    r.uses.enter(r);
}

/// A list's functions, from one of ours.
fn findLists(r: *Recorder, device: *IDevice) void {
    var out: *anyopaque = undefined;
    if (!com.ok(device.CreateCommandAllocator(.D3D12_COMMAND_LIST_TYPE_DIRECT, @constCast(&D.ID3D12CommandAllocator.IID), &out))) return;
    const allocator: *D.ID3D12CommandAllocator = @ptrCast(@alignCast(out));
    defer _ = allocator.Release();
    if (!com.ok(device.CreateCommandList(0, .D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null, @constCast(&IList.IID), &out))) return;
    defer com.release(out);
    r.findList(out);
}

fn findList(r: *Recorder, list: *anyopaque) void {
    const uses = &r.uses;
    r.find(uses, IList, list, .{ "Reset", "SetPipelineState", "CopyTextureRegion", "CopyResource", "DrawInstanced", "DrawIndexedInstanced", "ExecuteIndirect", "Dispatch" });
    r.find(uses, D.ID3D12GraphicsCommandList4, list, .{ "SetPipelineState1", "DispatchRays" });
    r.find(uses, D.ID3D12GraphicsCommandList6, list, .{"DispatchMesh"});
}

/// False if a call never left.
pub fn close(r: *Recorder) bool {
    const uses = r.uses.close();
    return r.makes.close() and uses and r.seen.unwatch();
}

// Textures

fn made(r: *Recorder, a: anytype, hr: HRESULT) void {
    // Success with nowhere to put it only checks its arguments
    if (!com.ok(hr) or Resources.isOurs()) return;
    const out = a[a.len - 1] orelse return;
    const it = com.query(D.ID3D12Resource, out.*) orelse return;
    defer _ = it.Release();
    r.note(it);
}

fn note(r: *Recorder, it: *D.ID3D12Resource) void {
    r.seen.madeTexture(resource.describe12(it) orelse return);
    freed.watch(r.seen, it);
}

fn madeView(r: *Recorder, a: anytype, _: void) void {
    const it = a[1] orelse return;
    if (Resources.isOurs()) return;
    // One that was made before Wraith came
    if (!r.seen.knowsTexture(@intFromPtr(it))) r.note(it);
    const desc = a[2] orelse return;
    switch (desc.ViewDimension) {
        .D3D12_SRV_DIMENSION_TEXTURECUBE, .D3D12_SRV_DIMENSION_TEXTURECUBEARRAY => r.seen.isCube(@intFromPtr(it)),
        else => {},
    }
}

fn copiedRegion(r: *Recorder, a: anytype, _: void) void {
    if (a[1].pResource) |it| r.seen.wroteTexture(@intFromPtr(it));
}

fn copied(r: *Recorder, a: anytype, _: void) void {
    r.seen.wroteTexture(@intFromPtr(a[1]));
}

// Pipelines

/// Every stage a pipeline can have.
const Parts = struct {
    seen: ?*Resources,
    all: [8]Resources.Part = undefined,
    len: usize = 0,

    fn add(p: *Parts, stage: W.ShaderStage, code: *const D.D3D12_SHADER_BYTECODE) void {
        const start = code.pShaderBytecode orelse return;
        if (code.BytecodeLength == 0 or p.len == p.all.len) return;
        const bytes = @as([*]const u8, @ptrCast(start))[0..code.BytecodeLength];
        p.all[p.len] = .{ .stage = stage, .code = if (p.seen) |seen| seen.hashed(bytes) else .of(bytes) };
        p.len += 1;
    }

    /// Their code's saved in `seen`.
    fn of(desc: anytype, seen: ?*Resources) Parts {
        var p: Parts = .{ .seen = seen };
        switch (@TypeOf(desc)) {
            *D.D3D12_GRAPHICS_PIPELINE_STATE_DESC => {
                p.add(.vertex, &desc.VS);
                p.add(.hull, &desc.HS);
                p.add(.domain, &desc.DS);
                p.add(.geometry, &desc.GS);
                p.add(.pixel, &desc.PS);
            },
            *D.D3D12_COMPUTE_PIPELINE_STATE_DESC => p.add(.compute, &desc.CS),
            *D.D3D12_PIPELINE_STATE_STREAM_DESC => p.walk(desc),
            else => comptime unreachable,
        }
        return p;
    }

    /// A stream's a list of a type and what it's of, each at a pointer's alignment.
    fn walk(p: *Parts, desc: *const D.D3D12_PIPELINE_STATE_STREAM_DESC) void {
        const start = @intFromPtr(desc.pPipelineStateSubobjectStream orelse return);
        var at: usize = 0;
        while (at + @sizeOf(u32) <= desc.SizeInBytes) {
            const kind: D.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE = @fromBackingInt(@as(*const i32, @ptrFromInt(start + at)).*);
            at = switch (kind) {
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS => p.addAt(.vertex, start, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS => p.addAt(.pixel, start, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DS => p.addAt(.domain, start, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_HS => p.addAt(.hull, start, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_GS => p.addAt(.geometry, start, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CS => p.addAt(.compute, start, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS => p.addAt(.amplification, start, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS => p.addAt(.mesh, start, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE => after(*anyopaque, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_STREAM_OUTPUT => after(D.D3D12_STREAM_OUTPUT_DESC, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND => after(D.D3D12_BLEND_DESC, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER => after(D.D3D12_RASTERIZER_DESC, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER1 => after(D.D3D12_RASTERIZER_DESC1, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER2 => after(D.D3D12_RASTERIZER_DESC2, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL => after(D.D3D12_DEPTH_STENCIL_DESC, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL1 => after(D.D3D12_DEPTH_STENCIL_DESC1, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL2 => after(D.D3D12_DEPTH_STENCIL_DESC2, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT => after(D.D3D12_INPUT_LAYOUT_DESC, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS => after(D.D3D12_RT_FORMAT_ARRAY, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_DESC => after(Dxgi.Common.DXGI_SAMPLE_DESC, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CACHED_PSO => after(D.D3D12_CACHED_PIPELINE_STATE, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VIEW_INSTANCING => after(D.D3D12_VIEW_INSTANCING_DESC, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SERIALIZED_ROOT_SIGNATURE => after(D.D3D12_SERIALIZED_ROOT_SIGNATURE_DESC, at),
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_MASK,
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_IB_STRIP_CUT_VALUE,
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PRIMITIVE_TOPOLOGY,
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL_FORMAT,
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_NODE_MASK,
                .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_FLAGS,
                => after(u32, at),
                // Newer than we know, so where the next is isn't known
                else => return,
            };
        }
    }

    fn inner(comptime T: type, at: usize) usize {
        return std.mem.alignForward(usize, at + @sizeOf(u32), @alignOf(T));
    }

    fn after(comptime T: type, at: usize) usize {
        return std.mem.alignForward(usize, inner(T, at) + @sizeOf(T), @alignOf(*anyopaque));
    }

    fn addAt(p: *Parts, stage: W.ShaderStage, start: usize, at: usize) usize {
        const T = D.D3D12_SHADER_BYTECODE;
        p.add(stage, @ptrFromInt(start + inner(T, at)));
        return after(T, at);
    }
};

/// The pipeline at `out`, whichever of its interfaces was asked for.
fn madePipeline(r: *Recorder, desc: anytype, out: **anyopaque) void {
    if (Resources.isOurs()) return;
    const it = com.query(D.ID3D12PipelineState, out.*) orelse return;
    defer _ = it.Release();
    const parts: Parts = .of(desc, r.seen);
    r.seen.madePipeline(@intFromPtr(it), parts.all[0..parts.len]);
}

fn madeDescribed(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) r.madePipeline(a[1], a[3]);
}

fn madeLoaded(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) r.madePipeline(a[2], a[4]);
}

/// For ray tracing. All its libraries count as one shader.
fn madeStateObject(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or Resources.isOurs()) return;
    const it = com.query(D.ID3D12StateObject, a[3].*) orelse return;
    defer _ = it.Release();
    const all = @as([*]const D.D3D12_STATE_SUBOBJECT, @ptrCast(a[1].pSubobjects orelse return))[0..a[1].NumSubobjects];
    var code: Resources.Hashed = .{};
    for (all) |one| if (one.Type == .D3D12_STATE_SUBOBJECT_TYPE_DXIL_LIBRARY) {
        const library: *const D.D3D12_DXIL_LIBRARY_DESC = @ptrCast(@alignCast(one.pDesc orelse continue));
        const start = library.DXILLibrary.pShaderBytecode orelse continue;
        code = r.seen.joined(code, r.seen.hashed(@as([*]const u8, @ptrCast(start))[0..library.DXILLibrary.BytecodeLength]));
    };
    r.seen.madePipeline(@intFromPtr(it), &.{.{ .stage = null, .code = code }});
}

// Lists

fn madeList(r: *Recorder, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or Resources.isOurs()) return;
    r.findList(a[6].*);
    if (a[4]) |initial| r.seen.usedOldPipeline(@intFromPtr(initial), null);
}

fn reset(r: *Recorder, a: anytype, _: HRESULT) void {
    if (Resources.isOurs()) return;
    r.seen.usedOldPipeline(@intFromPtr(a[2] orelse return), null);
}

fn setPipeline(r: *Recorder, a: anytype, _: void) void {
    if (!Resources.isOurs()) r.seen.usedOldPipeline(@intFromPtr(a[1]), null);
}

fn drew(r: *Recorder, _: anytype, _: void) void {
    r.seen.drew();
}

fn dispatched(r: *Recorder, _: anytype, _: void) void {
    r.seen.dispatched();
}

test "a pipeline's shaders from a stream" {
    const T = D.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE;
    const Shader = extern struct { kind: T align(@alignOf(*anyopaque)), code: D.D3D12_SHADER_BYTECODE };
    const Mask = extern struct { kind: T align(@alignOf(*anyopaque)) = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_MASK, mask: u32 = 1 };
    const Blend = extern struct { kind: T align(@alignOf(*anyopaque)) = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND, blend: D.D3D12_BLEND_DESC = .{} };
    const Stream = extern struct { mask: Mask, mesh: Shader, blend: Blend, pixel: Shader };
    var one = "one".*;
    var three = "three".*;
    var stream: Stream = .{
        .mask = .{},
        .mesh = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS, .code = .{ .pShaderBytecode = &one, .BytecodeLength = 3 } },
        .blend = .{},
        .pixel = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS, .code = .{ .pShaderBytecode = &three, .BytecodeLength = 5 } },
    };
    var desc: D.D3D12_PIPELINE_STATE_STREAM_DESC = .{ .SizeInBytes = @sizeOf(Stream), .pPipelineStateSubobjectStream = &stream };
    const parts: Parts = .of(&desc, null);
    try std.testing.expectEqual(2, parts.len);
    try std.testing.expectEqual(.mesh, parts.all[0].stage.?);
    try std.testing.expectEqual(.pixel, parts.all[1].stage.?);
    try std.testing.expectEqual(5, parts.all[1].code.length);
}
