//! Where a D3D12 root signature puts what shaders read.

const std = @import("std");
const os = @import("lib_os");
const Kind = @import("lib_gpu").bytecode.Kind;
const Notice = @import("../Notice.zig").Notice;
const Pipelines = @import("Pipelines.zig");
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const RootSignature = @This();

notice: Notice,
of: *Pipelines,

/// The notice's, and any that hold it.
has: os.atomic.Value(u32) = .init(1),

/// Of every table.
ranges: []const Range,

/// Its shaders can pick from the whole heap.
is_direct: bool,

const open = std.math.maxInt(u32);

/// Descriptors in a table.
pub const Range = struct {
    parameter: u32,

    /// Null for all of them.
    stage: ?W.ShaderStage,

    kind: Kind,
    space: u32,
    first: u32,

    /// Or `open`.
    count: u32,

    /// From the table's start, in descriptors.
    offset: u32,
};

/// Null if it can't be read.
pub fn create(of: *Pipelines, handle: usize, bytes: []const u8) error{OutOfMemory}!?*RootSignature {
    var is_direct = false;
    const ranges = try read(of.a, bytes, &is_direct) orelse return null;
    errdefer of.a.free(ranges);
    const r = try of.a.create(RootSignature);
    r.* = .{ .notice = .{ .handle = handle, .gone = gone }, .of = of, .ranges = ranges, .is_direct = is_direct };
    _ = of.watching.fetchAdd(1, .acq_rel);
    return r;
}

pub fn drop(r: *RootSignature) void {
    if (r.has.fetchSub(1, .acq_rel) != 1) return;
    const of = r.of;
    of.a.free(r.ranges);
    of.a.destroy(r);
    _ = of.watching.fetchSub(1, .acq_rel);
}

fn gone(n: *Notice) callconv(.c) void {
    const r: *RootSignature = @alignCast(@fieldParentPtr("notice", n));
    if (!r.of.clearing.isHere()) {
        r.of.lock.lock();
        defer r.of.lock.unlock();
        // Another can be at its address by now
        if (r.of.roots.get(n.handle) == r) _ = r.of.roots.remove(n.handle);
    }
    r.drop();
}

/// The range that has a shader's `register`. Null if it isn't in a table.
pub fn find(r: *const RootSignature, stage: W.ShaderStage, kind: Kind, space: u32, register: u32) ?*const Range {
    for (r.ranges) |*x| {
        if (x.kind != kind or x.space != space or register < x.first) continue;
        if (x.stage != null and x.stage != stage) continue;
        if (x.count == open or register - x.first < x.count) return x;
    }
    return null;
}

fn read(a: std.mem.Allocator, bytes: []const u8, is_direct: *bool) error{OutOfMemory}!?[]Range {
    const parse = os.module.lazy("d3d12.dll", "D3D12CreateVersionedRootSignatureDeserializer", D.D3D12CreateVersionedRootSignatureDeserializer_fn) orelse return null;
    var out: *anyopaque = undefined;
    if (!com.ok(parse(@constCast(bytes.ptr), bytes.len, @constCast(&D.ID3D12VersionedRootSignatureDeserializer.IID), &out))) return null;
    const it: *D.ID3D12VersionedRootSignatureDeserializer = @ptrCast(@alignCast(out));
    defer _ = it.Release();
    var desc: *D.D3D12_VERSIONED_ROOT_SIGNATURE_DESC = undefined;
    if (!com.ok(it.GetRootSignatureDescAtVersion(.D3D_ROOT_SIGNATURE_VERSION_1_1, &desc))) return null;
    const d = &desc.Anonymous.Desc_1_1;
    is_direct.* = d.Flags.D3D12_ROOT_SIGNATURE_FLAG_CBV_SRV_UAV_HEAP_DIRECTLY_INDEXED;
    var ranges: std.ArrayList(Range) = .empty;
    errdefer ranges.deinit(a);
    const parameters = @as([*]const D.D3D12_ROOT_PARAMETER1, @ptrCast(d.pParameters orelse return try a.alloc(Range, 0)))[0..d.NumParameters];
    for (parameters, 0..) |*p, i| {
        if (p.ParameterType != .D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE) continue;
        const table = &p.Anonymous.DescriptorTable;
        const all = @as([*]const D.D3D12_DESCRIPTOR_RANGE1, @ptrCast(table.pDescriptorRanges orelse continue))[0..table.NumDescriptorRanges];
        var next: u32 = 0;
        for (all) |x| {
            const offset = if (x.OffsetInDescriptorsFromTableStart == open) next else x.OffsetInDescriptorsFromTableStart;
            next = offset +| x.NumDescriptors;
            try ranges.append(a, .{
                .parameter = @intCast(i),
                .stage = stageOf(p.ShaderVisibility),
                .kind = switch (x.RangeType) {
                    .D3D12_DESCRIPTOR_RANGE_TYPE_SRV => .shader,
                    .D3D12_DESCRIPTOR_RANGE_TYPE_UAV => .unordered,
                    .D3D12_DESCRIPTOR_RANGE_TYPE_CBV => .constants,
                    else => .sampler,
                },
                .space = x.RegisterSpace,
                .first = x.BaseShaderRegister,
                .count = x.NumDescriptors,
                .offset = offset,
            });
        }
    }
    return try ranges.toOwnedSlice(a);
}

fn stageOf(v: D.D3D12_SHADER_VISIBILITY) ?W.ShaderStage {
    return switch (v) {
        .D3D12_SHADER_VISIBILITY_VERTEX => .vertex,
        .D3D12_SHADER_VISIBILITY_HULL => .hull,
        .D3D12_SHADER_VISIBILITY_DOMAIN => .domain,
        .D3D12_SHADER_VISIBILITY_GEOMETRY => .geometry,
        .D3D12_SHADER_VISIBILITY_PIXEL => .pixel,
        .D3D12_SHADER_VISIBILITY_AMPLIFICATION => .amplification,
        .D3D12_SHADER_VISIBILITY_MESH => .mesh,
        else => null,
    };
}
