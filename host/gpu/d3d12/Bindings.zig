//! What a D3D12 list has set that adding spots changes, to put it back.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const IDevice = D.ID3D12Device;
const IHeap = D.ID3D12DescriptorHeap;
const IList = D.ID3D12GraphicsCommandList;
const IPipeline = D.ID3D12PipelineState;
const Handle = D.D3D12_CPU_DESCRIPTOR_HANDLE;
const Bindings = @This();

const most_targets = D.D3D12_SIMULTANEOUS_RENDER_TARGET_COUNT;

/// The list's, till it begins again.
a: std.mem.Allocator,

heaps: [2]*IHeap = undefined,
heap_count: u32 = 0,

/// Draws' and computing's.
roots: [2]Root = .{ .{}, .{} },

/// How many targets it draws into, and whether it has a depth.
targets: u32 = 0,

has_depth: bool = false,

pub const Root = struct {
    signature: ?*D.ID3D12RootSignature = null,

    /// By parameter and offset.
    arguments: std.ArrayList(Argument) = .empty,
};

pub const Argument = struct {
    parameter: u32,

    /// Of a constant.
    offset: u32 = 0,

    it: union(enum) { table: u64, constant: u32, constants: u64, shader: u64, unordered: u64 },
};

/// Where a list's targets are copied to, as the game can change its own once they're set.
pub const Copies = struct {
    targets: *IHeap,
    depth: *IHeap,

    pub fn create(device: *IDevice) error{Failed}!Copies {
        const targets = try heapOf(device, .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, most_targets);
        errdefer com.release(targets);
        return .{ .targets = targets, .depth = try heapOf(device, .D3D12_DESCRIPTOR_HEAP_TYPE_DSV, 1) };
    }

    pub fn drop(c: Copies) void {
        com.release(c.targets);
        com.release(c.depth);
    }

    /// Where the depth is.
    pub fn depthAt(c: Copies) Handle {
        return c.depth.GetCPUDescriptorHandleForHeapStart();
    }

    fn heapOf(device: *IDevice, kind: D.D3D12_DESCRIPTOR_HEAP_TYPE, count: u32) error{Failed}!*IHeap {
        var desc: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = kind, .NumDescriptors = count };
        var out: *anyopaque = undefined;
        if (!com.ok(device.CreateDescriptorHeap(&desc, @constCast(&IHeap.IID), &out))) return error.Failed;
        return @ptrCast(@alignCast(out));
    }
};

pub fn setHeaps(b: *Bindings, heaps: []const *IHeap) void {
    b.heap_count = @intCast(@min(heaps.len, b.heaps.len));
    @memcpy(b.heaps[0..b.heap_count], heaps[0..b.heap_count]);
}

/// The same one again leaves its arguments.
pub fn setRoot(b: *Bindings, which: u1, signature: ?*D.ID3D12RootSignature) void {
    const r = &b.roots[which];
    if (r.signature == signature) return;
    r.signature = signature;
    r.arguments.clearRetainingCapacity();
}

pub fn set(b: *Bindings, which: u1, argument: Argument) error{OutOfMemory}!void {
    const r = &b.roots[which];
    for (r.arguments.items) |*x| if (x.parameter == argument.parameter and x.offset == argument.offset) {
        x.it = argument.it;
        return;
    };
    try r.arguments.append(b.a, argument);
}

/// As a bundle that has `other` leaves it.
pub fn follow(b: *Bindings, other: *const Bindings) error{OutOfMemory}!void {
    for (&b.roots, &other.roots, 0..) |*to, *from, which| {
        if (from.signature) |s| if (s != to.signature) b.setRoot(@intCast(which), s);
        for (from.arguments.items) |x| try b.set(@intCast(which), x);
    }
}

/// Right after they're set. `first` has each, or the first of them in a row.
pub fn setTargets(b: *Bindings, device: *IDevice, copies: Copies, count: u32, first: ?[*]const Handle, is_run: bool, depth: ?Handle) void {
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    const kind: D.D3D12_DESCRIPTOR_HEAP_TYPE = .D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    b.targets = if (first != null) @min(count, most_targets) else 0;
    if (b.targets != 0) {
        var to = copies.targets.GetCPUDescriptorHandleForHeapStart();
        if (is_run) {
            device.CopyDescriptorsSimple(b.targets, to, first.?[0], kind);
        } else for (first.?[0..b.targets]) |from| {
            device.CopyDescriptorsSimple(1, to, from, kind);
            to.ptr += device.GetDescriptorHandleIncrementSize(kind);
        }
    }
    b.has_depth = depth != null;
    if (depth) |from| device.CopyDescriptorsSimple(1, copies.depthAt(), from, .D3D12_DESCRIPTOR_HEAP_TYPE_DSV);
}

/// Has `list` as it was, with its pipeline. `other` is any signature but its own.
pub fn putBack(b: *const Bindings, list: *IList, copies: ?Copies, pipeline: *IPipeline, other: *D.ID3D12RootSignature) void {
    list.SetPipelineState(pipeline);
    var first: Handle = undefined;
    var depth: Handle = undefined;
    if (copies) |c| {
        first = c.targets.GetCPUDescriptorHandleForHeapStart();
        depth = c.depthAt();
    }
    list.OMSetRenderTargets(b.targets, if (b.targets != 0) &first else null, os.sys.of(true), if (b.has_depth) &depth else null);
    // The tables of both are of these
    if (b.heap_count != 0) list.SetDescriptorHeaps(b.heap_count, @constCast(&b.heaps[0]));
    // One with the whole heap has to be set anew, as the same again may do nothing
    list.SetGraphicsRootSignature(other);
    b.putRoot(list, 0);
    b.putRoot(list, 1);
}

fn putRoot(b: *const Bindings, list: *IList, comptime which: u1) void {
    const kind = if (which == 0) "Graphics" else "Compute";
    const r = &b.roots[which];
    const call = struct {
        fn call(on: *IList, comptime name: []const u8, args: anytype) void {
            @call(.auto, @field(IList, "Set" ++ kind ++ name), .{on} ++ args);
        }
    }.call;
    call(list, "RootSignature", .{r.signature});
    for (r.arguments.items) |x| switch (x.it) {
        .table => |at| call(list, "RootDescriptorTable", .{ x.parameter, D.D3D12_GPU_DESCRIPTOR_HANDLE{ .ptr = at } }),
        .constant => |value| call(list, "Root32BitConstant", .{ x.parameter, value, x.offset }),
        .constants => |at| call(list, "RootConstantBufferView", .{ x.parameter, at }),
        .shader => |at| call(list, "RootShaderResourceView", .{ x.parameter, at }),
        .unordered => |at| call(list, "RootUnorderedAccessView", .{ x.parameter, at }),
    };
}
