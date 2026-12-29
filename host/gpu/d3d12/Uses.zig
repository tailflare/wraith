//! What a game's D3D12 lists do, while it's counted, marked or taken.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Bindings = @import("Bindings.zig");
const D3D12 = @import("D3D12.zig");
const Frame = @import("../Frame.zig");
const Program = @import("../Program.zig");
const Listed = @import("../Listed.zig");
const Lent = @import("Lent.zig");
const Pipelines = @import("Pipelines.zig");
const Point = @import("../Point.zig");
const RootSignature = @import("RootSignature.zig");
const States = @import("../States.zig");
const With = @import("../Taking.zig").With;
const Taking = @import("../Taking.zig").Taking(Clock, gpu.d3d12.Device, gpu.d3d12.Spots);
const Views = @import("Views.zig");
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const RECT = os.sys.Win32.Foundation.RECT;
const IDevice = D.ID3D12Device;
const IList = D.ID3D12GraphicsCommandList;
const IList4 = D.ID3D12GraphicsCommandList4;
const Clock = gpu.d3d12.Clock;
const Counter = os.atomic.Value(u32);
const Spots = gpu.d3d12.Spots;
const Handle = D.D3D12_CPU_DESCRIPTOR_HANDLE;

const log = std.log.scoped(.render);
const Uses = @This();

/// An array of textures bigger than this is a table that shaders pick from.
const most_listed = 256;

a: std.mem.Allocator,
calls: Calls = .{},

/// In only while there are `spots`.
sets: Sets = .{},

/// Whether they're in.
is_following: os.atomic.Value(bool) = .init(false),

/// By a part of a list's address, so threads rarely wait for each other.
shards: [64]Shard = @splat(.{}),

/// Shared by what's heard even while these aren't, so its list isn't freed under it.
settling: os.sync.RwLock = .{},

/// This frame's, then the last one's.
draws: Counter = .init(0),

dispatches: Counter = .init(0),
last_draws: Counter = .init(0),
last_dispatches: Counter = .init(0),

taking: Taking,

/// Render passes that are done without, which have to end that way too.
passes: Counter = .init(0),

const Shard = struct {
    lock: os.sync.Mutex = .{},
    lists: std.hash_map.Auto(usize, *List) = .empty,
};

/// What one list has set, and does. On one thread at once.
const List = struct {
    /// For what follows, until it begins again.
    arena: std.heap.ArenaAllocator,

    pipeline: ?*Pipelines.Pipeline = null,

    /// The taking it began in, 0 if none.
    taken_in: u32 = 0,

    /// Draws' and computing's.
    bound: [2]Bound = .{ .{}, .{} },

    /// What's drawn into, as each was set.
    targets: std.ArrayList([]const Target) = .empty,

    /// The one that's set, or `none`.
    into: u32 = none,

    commands: std.ArrayList(Noted) = .empty,
    textures: std.ArrayList(Read) = .empty,

    /// What the last draw read, while `reads_of` says whose `bound` it was by.
    reads: std.ArrayList(u64) = .empty,

    reads_of: ?u1 = null,

    /// The game's names for what it's in, the innermost last.
    names: std.ArrayList([]const u8) = .empty,

    clock: ?*Clock = null,

    /// The first of those like the last, whose time's being told, or `none`.
    run: u32 = none,

    /// What its passes leave is copied.
    is_saving: bool = false,

    /// The last command of the pass it's in, or `none`.
    last: u32 = none,

    /// `last`, while that's still to be copied after, or `none`.
    due: u32 = none,

    /// Made since that pass began.
    copies: std.ArrayList(Frame.Copy) = .empty,

    /// What that pass wrote besides what it drew into, while that's still to be copied.
    wrote: std.ArrayList(Target) = .empty,

    /// Nothing can be copied here, in a render pass or a bundle that hasn't run yet.
    is_closed: bool = false,

    /// The render pass it's in goes on in another list.
    is_suspending: bool = false,

    lent: ?*Lent.To = null,

    /// The first that's set, and how many are.
    view: Point.Viewport = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

    views: u32 = 0,

    /// What it draws goes into buffers too.
    fills: bool = false,

    /// Where which pixels it writes go, if that's wanted.
    spots: ?*Spots = null,

    /// All it has set, while there are `spots`.
    bindings: ?Bindings = null,

    target_copies: ?Bindings.Copies = null,

    /// What the render pass it's in resolves as it ends.
    resolves: []const Resolve = &.{},

    /// Its render pass is done without.
    is_without: bool = false,

    fn deinit(l: *List) void {
        l.letGo();
        if (l.spots) |s| s.drop();
        if (l.target_copies) |c| c.drop();
        l.arena.deinit();
    }

    pub fn mark(l: *List, list: *IList) u32 {
        return l.clock.?.mark(list);
    }

    pub fn canMark(l: *const List) bool {
        return l.clock != null;
    }

    fn letGo(l: *List) void {
        if (l.pipeline) |p| p.drop();
        l.pipeline = null;
        l.reads_of = null;
        for (&l.bound) |*b| b.set(null);
    }
};

const Bound = struct {
    signature: ?*RootSignature = null,

    /// Where shaders have each parameter's table, 0 for none.
    tables: [64]u64 = @splat(0),

    fn set(b: *Bound, r: ?*RootSignature) void {
        if (b.signature) |x| x.drop();
        b.* = .{ .signature = r };
    }
};

pub const Target = struct {
    handle: usize,
    level: u32,
    layer: u32,
    is_depth: bool = false,
    is_read_only: bool = false,
    is_layered: bool = false,

    /// What it has to be for that.
    how: enum { drawn, copied, resolved, unordered } = .drawn,
};

const Resolve = D.D3D12_RENDER_PASS_ENDING_ACCESS_RESOLVE_PARAMETERS;

/// A texture something reads, by its descriptor, which can be filled until the list's submitted.
const Read = struct { slot: usize = 0, resource: usize = 0, layer: u32 = 0, it: W.DrawnTexture };

const Noted = Listed.Noted;
const lose = Listed.lose;
const none = Frame.none;

const Calls = hook.Group(*Uses, root.hooking, .{
    .Reset = Of(IList, "Reset", reset),
    .Close = Before(IList, "Close", closing),
    .ClearState = Of(IList, "ClearState", cleared),
    .SetPipelineState = Of(IList, "SetPipelineState", setPipeline),
    .SetPipelineState1 = Of(IList4, "SetPipelineState1", setPipeline),
    .SetGraphicsRootSignature = Of(IList, "SetGraphicsRootSignature", setRoot(0)),
    .SetComputeRootSignature = Of(IList, "SetComputeRootSignature", setRoot(1)),
    .SetGraphicsRootDescriptorTable = Of(IList, "SetGraphicsRootDescriptorTable", setTable(0)),
    .SetComputeRootDescriptorTable = Of(IList, "SetComputeRootDescriptorTable", setTable(1)),
    .OMSetRenderTargets = Of(IList, "OMSetRenderTargets", setTargets),
    .RSSetViewports = Of(IList, "RSSetViewports", setViews),
    .SOSetTargets = Of(IList, "SOSetTargets", setBuffers),
    .BeginRenderPass = Instead(IList4, "BeginRenderPass", beginPass),
    .EndRenderPass = Instead(IList4, "EndRenderPass", endPass),
    .ResourceBarrier = Before(IList, "ResourceBarrier", moved),
    .Barrier = Before(D.ID3D12GraphicsCommandList7, "Barrier", movesLayouts),
    .DiscardResource = Before(IList, "DiscardResource", discards),
    .BeginEvent = Of(IList, "BeginEvent", beganEvent),
    .EndEvent = Of(IList, "EndEvent", endedEvent),
    .ClearRenderTargetView = Before(IList, "ClearRenderTargetView", clearsTarget(false)),
    .ClearDepthStencilView = Before(IList, "ClearDepthStencilView", clearsTarget(true)),
    .ClearUnorderedAccessViewUint = Before(IList, "ClearUnorderedAccessViewUint", clears),
    .ClearUnorderedAccessViewFloat = Before(IList, "ClearUnorderedAccessViewFloat", clears),
    .CopyTextureRegion = Before(IList, "CopyTextureRegion", copiesRegion),
    .CopyResource = Before(IList, "CopyResource", copies),
    .CopyBufferRegion = Before(IList, "CopyBufferRegion", copiesBuffer),
    .CopyTiles = Before(IList, "CopyTiles", copiesTiles),
    .ResolveSubresource = Before(IList, "ResolveSubresource", resolves),
    .ResolveSubresourceRegion = Before(D.ID3D12GraphicsCommandList1, "ResolveSubresourceRegion", resolvesRegion),
    .ExecuteBundle = Before(IList, "ExecuteBundle", runsBundle),
    .DrawInstanced = Drawn(IList, "DrawInstanced", .draw),
    .DrawIndexedInstanced = Drawn(IList, "DrawIndexedInstanced", .draw),
    // What it does is the signature's to say, which can't be asked
    .ExecuteIndirect = Drawn(IList, "ExecuteIndirect", .unknown),
    .Dispatch = Drawn(IList, "Dispatch", .dispatch),
    .DispatchRays = Drawn(IList4, "DispatchRays", .rays),
    .DispatchMesh = Drawn(D.ID3D12GraphicsCommandList6, "DispatchMesh", .draw),
});

/// What else a list sets, for `Bindings`.
const Sets = hook.Group(*Uses, root.hooking, .{
    .SetDescriptorHeaps = Of(IList, "SetDescriptorHeaps", setHeaps),
    .SetGraphicsRoot32BitConstant = Of(IList, "SetGraphicsRoot32BitConstant", setArgument(0, .constant)),
    .SetComputeRoot32BitConstant = Of(IList, "SetComputeRoot32BitConstant", setArgument(1, .constant)),
    .SetGraphicsRoot32BitConstants = Of(IList, "SetGraphicsRoot32BitConstants", setConstants(0)),
    .SetComputeRoot32BitConstants = Of(IList, "SetComputeRoot32BitConstants", setConstants(1)),
    .SetGraphicsRootConstantBufferView = Of(IList, "SetGraphicsRootConstantBufferView", setArgument(0, .constants)),
    .SetComputeRootConstantBufferView = Of(IList, "SetComputeRootConstantBufferView", setArgument(1, .constants)),
    .SetGraphicsRootShaderResourceView = Of(IList, "SetGraphicsRootShaderResourceView", setArgument(0, .shader)),
    .SetComputeRootShaderResourceView = Of(IList, "SetComputeRootShaderResourceView", setArgument(1, .shader)),
    .SetGraphicsRootUnorderedAccessView = Of(IList, "SetGraphicsRootUnorderedAccessView", setArgument(0, .unordered)),
    .SetComputeRootUnorderedAccessView = Of(IList, "SetComputeRootUnorderedAccessView", setArgument(1, .unordered)),
});

fn FnOf(comptime I: type, comptime name: []const u8) type {
    if (std.mem.startsWith(u8, name, "ClearUnorderedAccessView")) return gpu.d3d12.ClearUnordered;
    return @typeInfo(@FieldType(I.VTable, name)).pointer.child;
}

/// Hears of the game's calls, after each.
fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("uses " ++ @typeName(I) ++ name, *Uses, FnOf(I, name), struct {
        fn call(u: *Uses, a: anytype, result: anytype) void {
            if (!root.isOurs()) heard(u, a, result);
        }
    }.call);
}

/// As `Of`, before each.
fn Before(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return hook.Around("uses " ++ @typeName(I) ++ name, *Uses, FnOf(I, name), struct {
        fn call(u: *Uses, original: anytype, a: anytype) @typeInfo(FnOf(I, name)).@"fn".return_type.? {
            if (!root.isOurs()) heard(u, a);
            return @call(.auto, original, a);
        }
    }.call);
}

/// Has `heard` call it, or do what it would.
fn Instead(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return hook.Around("uses " ++ @typeName(I) ++ name, *Uses, FnOf(I, name), struct {
        fn call(u: *Uses, original: anytype, a: anytype) void {
            if (root.isOurs()) return @call(.auto, original, a);
            heard(u, original, a);
        }
    }.call);
}

fn Drawn(comptime I: type, comptime name: []const u8, comptime kind: W.DrawnKind) type {
    return hook.Around("uses " ++ @typeName(I) ++ name, *Uses, FnOf(I, name), struct {
        fn call(u: *Uses, original: anytype, a: anytype) void {
            if (root.isOurs()) return @call(.auto, original, a);
            u.drawn(original, a, kind, name);
        }
    }.call);
}

pub fn of(u: *Uses) *D3D12 {
    return @alignCast(@fieldParentPtr("uses", u));
}

/// False if a call never left.
pub fn close(u: *Uses) bool {
    u.taking.stop();
    if (u.passes.load(.seq_cst) != 0) return false;
    if (!u.calls.close() or !u.sets.close()) return false;
    u.forget();
    return true;
}

/// What lists have isn't known once they're not followed. With the hooks out.
fn forget(u: *Uses) void {
    u.settling.lock();
    defer u.settling.unlock();
    for (&u.shards) |*s| {
        s.lock.lock();
        defer s.lock.unlock();
        var it = s.lists.valueIterator();
        while (it.next()) |l| {
            l.*.deinit();
            u.a.destroy(l.*);
        }
        s.lists.clearAndFree(u.a);
    }
}

/// Out until the next `step` that needs it.
pub fn leave(u: *Uses) void {
    // They end in here too
    if (u.passes.load(.seq_cst) != 0) return;
    u.is_following.store(false, .monotonic);
    _ = u.sets.leave();
    if (u.calls.leave()) u.forget();
}

/// Where a list's functions are, by `list`.
pub fn findList(u: *Uses, list: *anyopaque) void {
    u.findIn(&u.sets, IList, list, Sets.names);
    u.findIn(&u.calls, IList, list, .{
        "Reset",                    "Close",                        "ClearState",                     "SetPipelineState",
        "SetGraphicsRootSignature", "SetComputeRootSignature",      "SetGraphicsRootDescriptorTable", "SetComputeRootDescriptorTable",
        "OMSetRenderTargets",       "BeginEvent",                   "EndEvent",                       "ClearRenderTargetView",
        "ClearDepthStencilView",    "ClearUnorderedAccessViewUint", "ClearUnorderedAccessViewFloat",  "CopyTextureRegion",
        "CopyResource",             "CopyBufferRegion",             "CopyTiles",                      "ResolveSubresource",
        "ExecuteBundle",            "DrawInstanced",                "DrawIndexedInstanced",           "ExecuteIndirect",
        "Dispatch",                 "ResourceBarrier",              "DiscardResource",                "RSSetViewports",
        "SOSetTargets",
    });
    u.findIn(&u.calls, D.ID3D12GraphicsCommandList1, list, .{"ResolveSubresourceRegion"});
    u.findIn(&u.calls, IList4, list, .{ "SetPipelineState1", "BeginRenderPass", "EndRenderPass", "DispatchRays" });
    u.findIn(&u.calls, D.ID3D12GraphicsCommandList6, list, .{"DispatchMesh"});
    u.findIn(&u.calls, D.ID3D12GraphicsCommandList7, list, .{"Barrier"});
}

fn findIn(u: *Uses, group: anytype, comptime I: type, object: *anyopaque, comptime names: anytype) void {
    const newer = com.query(I, object) orelse return;
    defer _ = newer.Release();
    inline for (names) |name| group.find(u, name, @intFromPtr(@field(newer.vtbl, name)));
}

/// Each frame, on the thread that shows it.
pub fn step(u: *Uses) void {
    u.last_draws.store(u.draws.swap(0, .monotonic), .monotonic);
    u.last_dispatches.store(u.dispatches.swap(0, .monotonic), .monotonic);
    {
        // What's being submitted is with its queue by then
        const waits = u.taking.isOn();
        if (waits) u.of().hold();
        defer if (waits) u.of().carryOn();
        u.taking.endFrame();
    }
    if (root.counting.load(.monotonic) or root.getMarked() != null or u.taking.isOn()) u.enter(u.taking.spots != null) else u.leave();
}

fn enter(u: *Uses, sets: bool) void {
    u.is_following.store(true, .monotonic);
    u.calls.enter(u);
    if (sets) u.sets.enter(u) else _ = u.sets.leave();
}

// Taking a frame

/// As `Taking.start`.
pub fn take(u: *Uses, clock: ?*Clock, device: ?*gpu.d3d12.Device, with: With) error{ OutOfMemory, DeviceLost, Failed }!bool {
    if (u.taking.isAny()) return false;
    // Before it starts, so all that a list in it sets is known
    u.enter(with.spots);
    return u.taking.start(clock, device, with);
}

/// Nothing marks with the clock from here, though what's recorded still has it.
pub fn dropClock(u: *Uses) void {
    u.taking.stop();
    u.leave();
}

// Lists

fn shardOf(u: *Uses, list: usize) *Shard {
    return &u.shards[@as(usize, @truncate(std.hash.int(@as(u64, list)))) % u.shards.len];
}

/// Null if it isn't known.
fn find(u: *Uses, list: anytype) ?*List {
    const s = u.shardOf(@intFromPtr(list));
    s.lock.lock();
    defer s.lock.unlock();
    return s.lists.get(@intFromPtr(list));
}

/// As `find`, noting a new one.
fn at(u: *Uses, list: anytype) ?*List {
    const s = u.shardOf(@intFromPtr(list));
    s.lock.lock();
    defer s.lock.unlock();
    if (s.lists.get(@intFromPtr(list))) |l| return l;
    const l = u.a.create(List) catch return null;
    l.* = .{ .arena = .init(u.a) };
    s.lists.put(u.a, @intFromPtr(list), l) catch {
        u.a.destroy(l);
        return null;
    };
    return l;
}

/// All it does is written down.
pub fn isWhole(u: *Uses, l: *const List) bool {
    return u.taking.isOn() and l.taken_in == u.taking.number.load(.monotonic);
}

/// Null for one whose commands aren't written down.
fn whole(u: *Uses, list: anytype) ?*List {
    if (!u.taking.isOn()) return null;
    const l = u.find(list) orelse return null;
    return if (u.isWhole(l)) l else null;
}

/// A new list, or one that's empty again.
pub fn begin(u: *Uses, list: *IList, pipeline: ?*D.ID3D12PipelineState) void {
    u.settling.lockShared();
    defer u.settling.unlockShared();
    if (!u.is_following.load(.monotonic)) return;
    const l = u.at(list) orelse return;
    l.letGo();
    if (l.spots) |s| s.drop();
    if (l.is_without) _ = u.passes.fetchSub(1, .seq_cst);
    _ = l.arena.reset(.retain_capacity);
    l.* = .{ .arena = l.arena, .taken_in = u.taking.current(), .target_copies = l.target_copies };
    if (l.taken_in != 0) switch (list.GetType()) {
        .D3D12_COMMAND_LIST_TYPE_DIRECT => {
            l.spots = u.taking.holdSpots();
            if (l.spots != null) l.bindings = .{ .a = l.arena.allocator() };
            l.clock = u.taking.getClock();
            l.is_saving = u.taking.isSaving();
        },
        .D3D12_COMMAND_LIST_TYPE_COMPUTE => l.clock = u.taking.getClock(),
        // What it sets, the list that runs it has after
        .D3D12_COMMAND_LIST_TYPE_BUNDLE => l.bindings = .{ .a = l.arena.allocator() },
        else => {},
    };
    if (pipeline) |p| u.set(l, p);
}

fn set(u: *Uses, l: *List, pipeline: anytype) void {
    if (l.pipeline) |p| {
        if (p.notice.handle == @intFromPtr(pipeline)) return p.used();
        p.drop();
    }
    l.reads_of = null;
    l.pipeline = u.of().pipelines.findOld(pipeline);
    if (l.pipeline) |p| p.used();
}

fn reset(u: *Uses, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) u.begin(@ptrCast(a[0]), a[2]);
}

/// All of it but its commands is as new.
fn cleared(u: *Uses, a: anytype, _: void) void {
    const l = u.at(a[0]) orelse return;
    l.letGo();
    l.into = none;
    l.views = 0;
    l.fills = false;
    if (l.bindings) |*b| b.* = .{ .a = b.a };
    if (a[1]) |p| u.set(l, p);
}

fn setPipeline(u: *Uses, a: anytype, _: void) void {
    if (u.at(a[0])) |l| u.set(l, a[1]);
}

fn setRoot(comptime which: usize) fn (*Uses, anytype, void) void {
    return struct {
        fn heard(u: *Uses, a: anytype, _: void) void {
            const l = u.at(a[0]) orelse return;
            const b = &l.bound[which];
            const handle: usize = @intFromPtr(a[1]);
            if (l.bindings) |*x| x.setRoot(which, a[1]);
            // The same one again leaves its tables
            if (b.signature) |x| if (x.notice.handle == handle) return;
            b.set(u.of().pipelines.findRoot(handle));
            l.reads_of = null;
        }
    }.heard;
}

fn setTable(comptime which: usize) fn (*Uses, anytype, void) void {
    return struct {
        fn heard(u: *Uses, a: anytype, _: void) void {
            const l = u.at(a[0]) orelse return;
            u.bind(l, which, .{ .parameter = a[1], .it = .{ .table = a[2].ptr } });
            if (a[1] >= l.bound[which].tables.len) return;
            l.bound[which].tables[a[1]] = a[2].ptr;
            l.reads_of = null;
        }
    }.heard;
}

fn bind(_: *Uses, l: *List, which: u1, argument: Bindings.Argument) void {
    if (l.bindings) |*b| b.set(which, argument) catch lose(l);
}

fn setHeaps(u: *Uses, a: anytype, _: void) void {
    const l = u.find(a[0]) orelse return;
    if (l.bindings) |*b| b.setHeaps(@as([*]const *D.ID3D12DescriptorHeap, @ptrCast(a[2]))[0..a[1]]);
}

fn setArgument(comptime which: u1, comptime kind: @EnumLiteral()) fn (*Uses, anytype, void) void {
    return struct {
        fn heard(u: *Uses, a: anytype, _: void) void {
            const l = u.find(a[0]) orelse return;
            u.bind(l, which, .{ .parameter = a[1], .offset = if (kind == .constant) a[3] else 0, .it = @unionInit(@FieldType(Bindings.Argument, "it"), @tagName(kind), a[2]) });
        }
    }.heard;
}

fn setConstants(comptime which: u1) fn (*Uses, anytype, void) void {
    return struct {
        fn heard(u: *Uses, a: anytype, _: void) void {
            const l = u.find(a[0]) orelse return;
            if (l.bindings == null) return;
            const values: [*]align(1) const u32 = @ptrCast(a[3]);
            for (values[0..a[2]], a[4]..) |value, offset| u.bind(l, which, .{ .parameter = a[1], .offset = @intCast(offset), .it = .{ .constant = value } });
        }
    }.heard;
}

// Where it's drawn to

fn setViews(u: *Uses, a: anytype, _: void) void {
    const l = u.at(a[0]) orelse return;
    l.views = a[1];
    const v = a[2];
    if (a[1] != 0) l.view = .{ .x = v.TopLeftX, .y = v.TopLeftY, .width = v.Width, .height = v.Height };
}

fn setBuffers(u: *Uses, a: anytype, _: void) void {
    const l = u.at(a[0]) orelse return;
    const views = @as(?[*]const D.D3D12_STREAM_OUTPUT_BUFFER_VIEW, @ptrCast(a[3])) orelse return;
    // Any other slot's are left
    if (a[1] == 0) l.fills = false;
    for (views[0..a[2]]) |*v| l.fills = l.fills or v.SizeInBytes != 0;
}

// Which pixels a draw writes

/// None for what can't be told, as it's drawn in several places, fills buffers, or can't be left.
fn spotsOf(u: *Uses, list: *IList, l: *List, original: anytype, a: anytype) Frame.Spots {
    const s = l.spots orelse return .{};
    if (l.views != 1 or l.fills or l.into == none or l.is_closed) return .{};
    // So it isn't in what the draws before it take
    Listed.endRun(l, list);
    const it = u.addSpots(list, l, s, original, a) catch |err| {
        if (err != error.Unsupported) log.debug("can't tell where a draw writes: {t}", .{err});
        return .{};
    };
    return .{ .draw = it.draw, .size = .{ it.width, it.height }, .view = l.view };
}

fn addSpots(u: *Uses, list: *IList, l: *List, s: *Spots, original: anytype, a: anytype) gpu.Error!gpu.Lists.Added {
    const p = l.pipeline orelse return error.Unsupported;
    const theirs: *D.ID3D12PipelineState = @ptrFromInt(p.notice.handle);
    var color: ?*const Target = null;
    var depth: ?*const Target = null;
    for (l.targets.items[l.into]) |*t| if (t.is_depth) {
        depth = t;
    } else if (color == null) {
        color = t;
    };
    const shape = shapeOf(color orelse depth orelse return error.Unsupported) orelse return error.Unsupported;
    const device = s.device;
    const Again = struct {
        original: @TypeOf(original),
        a: @TypeOf(a),

        pub fn run(x: @This()) void {
            @call(.auto, x.original, x.a);
        }
    };
    const again: Again = .{ .original = original, .a = a };
    const holder: Holder = .{ .u = u, .l = l, .list = list, .device = device };
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    if (p.outputs() == 0) {
        const t = depth orelse return s.lists.next(shape.width, shape.height);
        if (t.is_read_only or (p.it.state != null and !p.it.state.?.writesDepth)) return s.lists.next(shape.width, shape.height);
        const its = shapeOf(t) orelse return error.Unsupported;
        const from: *D.ID3D12Resource = @ptrFromInt(t.handle);
        const parts = try u.partsOf(list, l, t, from, its.layers, p.it.state != null and p.it.state.?.stencil);
        defer l.bindings.?.putBack(list, l.target_copies, theirs, s.signature);
        return s.addDepth(list, holder, its, from, parts, again);
    }
    const ours = p.spotOn(device.device) orelse return error.Unsupported;
    defer l.bindings.?.putBack(list, l.target_copies, theirs, s.signature);
    return s.add(list, holder, shape, ours, p.firstOutput(), if (l.bindings.?.has_depth) l.target_copies.?.depthAt() else null, again);
}

/// Has what a list uses last for as long as it can be run.
const Holder = struct {
    u: *Uses,
    l: *List,
    list: *IList,
    device: *gpu.d3d12.Device,

    pub fn hold(h: Holder, object: *anyopaque) error{ OutOfMemory, Failed }!void {
        const to = try h.u.of().lent.room(h.list, h.l.lent, h.device);
        h.l.lent = to;
        try to.hold(object);
    }
};

/// Null for what isn't a 2D texture.
fn shapeOf(t: *const Target) ?Spots.Shape {
    const desc = @as(*D.ID3D12Resource, @ptrFromInt(t.handle)).GetDesc();
    if (desc.Dimension != .D3D12_RESOURCE_DIMENSION_TEXTURE2D) return null;
    const level: u5 = @intCast(@min(t.level, 31));
    return .{
        .width = @max(@as(u32, @intCast(desc.Width)) >> level, 1),
        .height = @max(desc.Height >> level, 1),
        .samples = desc.SampleDesc.Count,
        .quality = desc.SampleDesc.Quality,
        .layers = if (t.is_layered) desc.DepthOrArraySize - @min(t.layer, desc.DepthOrArraySize - 1) else 1,
    };
}

/// What `t` shows of a depth, with its stencil if that's tested. In `l`'s arena.
fn partsOf(u: *Uses, list: *IList, l: *List, t: *const Target, from: *D.ID3D12Resource, layers: u32, stencil: bool) gpu.Error![]const Spots.Part {
    const desc = from.GetDesc();
    const has_stencil = switch (desc.Format) {
        .DXGI_FORMAT_R32G8X24_TYPELESS, .DXGI_FORMAT_D32_FLOAT_S8X24_UINT, .DXGI_FORMAT_R24G8_TYPELESS, .DXGI_FORMAT_D24_UNORM_S8_UINT => true,
        else => false,
    };
    const planes: u32 = if (stencil and has_stencil) 2 else 1;
    const parts = try l.arena.allocator().alloc(Spots.Part, layers * planes);
    for (0..planes) |plane| for (0..layers) |layer| {
        var one = t.*;
        one.layer += @intCast(layer);
        const of_it: States.Range.Plane = .{ .at = @intCast(plane), .layers = desc.DepthOrArraySize };
        var why: gpu.Unsupported = .not_2d;
        const state = u.of().stateIn(list, from, desc.MipLevels, &one, of_it);
        parts[plane * layers + layer] = .{ .from = one.level + (one.layer + of_it.at * of_it.layers) * desc.MipLevels, .to = @intCast(plane * layers + layer), .way = try .of(.copy, state, &why) };
    };
    return parts;
}

// What's drawn into

fn setTargets(u: *Uses, a: anytype, _: void) void {
    const l = u.at(a[0]) orelse return;
    u.copyTargets(l, a[1], @ptrCast(a[2]), os.sys.ok(a[3]), if (a[4]) |d| d.* else null);
    u.intoViews(l, a[1], a[2], os.sys.ok(a[3]), if (a[4]) |d| d.ptr else null) catch lose(l);
}

fn intoViews(u: *Uses, l: *List, count: u32, first: ?*D.D3D12_CPU_DESCRIPTOR_HANDLE, is_run: bool, depth: ?usize) !void {
    const views = &u.of().views;
    var all: std.ArrayList(Target) = .empty;
    if (first) |f| {
        const handles: [*]const D.D3D12_CPU_DESCRIPTOR_HANDLE = @ptrCast(f);
        const run = if (is_run) views.runAt(f.ptr) else null;
        for (0..count) |i| {
            const slot = if (!is_run) handles[i].ptr else (run orelse break).slot(i) orelse break;
            try u.addTarget(l, &all, slot, false);
        }
    }
    if (depth) |d| try u.addTarget(l, &all, d, true);
    l.into = try Listed.addInto(l, all.items);
}

/// So they can be set again. The game's descriptors can be others by then.
fn copyTargets(_: *Uses, l: *List, count: u32, first: ?[*]const Handle, is_run: bool, depth: ?Handle) void {
    const s = l.spots orelse return;
    const device = s.device.device;
    if (l.target_copies == null) {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        l.target_copies = Bindings.Copies.create(device) catch return lose(l);
    }
    l.bindings.?.setTargets(device, l.target_copies.?, count, first, is_run, depth);
}

fn addTarget(u: *Uses, l: *List, all: *std.ArrayList(Target), slot: usize, depth: bool) !void {
    const view = u.of().views.at(slot) orelse return;
    if (root.counting.load(.monotonic)) _ = u.of().seen.used(view.resource());
    if (view.eighth != 0) try all.append(l.arena.allocator(), .{ .handle = view.resource(), .level = view.level, .layer = view.layer, .is_depth = depth, .is_read_only = view.is_read_only, .is_layered = view.is_layered });
}

fn beginPass(u: *Uses, original: anytype, a: anytype) void {
    const l = u.at(a[0]) orelse return @call(.auto, original, a);
    u.copyDue(@ptrCast(a[0]), l);
    l.is_closed = true;
    l.is_suspending = a[4].D3D12_RENDER_PASS_FLAG_SUSPENDING_PASS;
    var all: std.ArrayList(Target) = .empty;
    u.intoPass(l, &all, a[1], a[2], a[3]) catch lose(l);
    l.resolves = resolvesOf(l.arena.allocator(), a) catch return lose(l);
    if (u.goWithout(l, a) catch false) return;
    @call(.auto, original, a);
}

/// Sets the pass's targets as if it weren't one, as little can be done inside it. False if it has to stay one.
fn goWithout(u: *Uses, l: *List, a: anytype) error{OutOfMemory}!bool {
    // One that goes on in another list has to be a pass in both
    if (l.spots == null or l.is_suspending or a[4].D3D12_RENDER_PASS_FLAG_RESUMING_PASS or a[1] > Spots.most_targets) return false;
    const targets = targetsOf(a);
    // Counted before it's looked at, so the hooks stay for its end
    _ = u.passes.fetchAdd(1, .seq_cst);
    if (!u.isWhole(l)) {
        _ = u.passes.fetchSub(1, .seq_cst);
        return false;
    }
    l.is_without = true;
    l.is_closed = false;
    var into: [Spots.most_targets]Handle = undefined;
    for (targets, into[0..targets.len]) |*t, *to| to.* = t.cpuDescriptor;
    var depth: ?Handle = if (a[3]) |d| d.cpuDescriptor else null;
    u.copyTargets(l, @intCast(targets.len), &into, false, depth);
    const list: *IList = @ptrCast(a[0]);
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    list.OMSetRenderTargets(@intCast(targets.len), if (targets.len != 0) &into[0] else null, os.sys.of(false), if (depth) |*x| x else null);
    for (targets) |*t| if (t.BeginningAccess.Type == .D3D12_RENDER_PASS_BEGINNING_ACCESS_TYPE_CLEAR) {
        var color = t.BeginningAccess.Anonymous.Clear.ClearValue.Anonymous.Color;
        list.ClearRenderTargetView(t.cpuDescriptor, &color[0], 0, null);
    };
    if (a[3]) |d| {
        const clear = &d.DepthBeginningAccess;
        const stencil = &d.StencilBeginningAccess;
        if (clear.Type == .D3D12_RENDER_PASS_BEGINNING_ACCESS_TYPE_CLEAR) list.ClearDepthStencilView(d.cpuDescriptor, .{ .D3D12_CLEAR_FLAG_DEPTH = true }, clear.Anonymous.Clear.ClearValue.Anonymous.DepthStencil.Depth, 0, 0, null);
        if (stencil.Type == .D3D12_RENDER_PASS_BEGINNING_ACCESS_TYPE_CLEAR) list.ClearDepthStencilView(d.cpuDescriptor, .{ .D3D12_CLEAR_FLAG_STENCIL = true }, 0, stencil.Anonymous.Clear.ClearValue.Anonymous.DepthStencil.Stencil, 0, null);
    }
    return true;
}

fn targetsOf(a: anytype) []const D.D3D12_RENDER_PASS_RENDER_TARGET_DESC {
    return if (a[2]) |first| @as([*]const D.D3D12_RENDER_PASS_RENDER_TARGET_DESC, @ptrCast(first))[0..a[1]] else &.{};
}

/// What the render pass that `a` begins resolves as it ends.
fn resolvesOf(arena: std.mem.Allocator, a: anytype) error{OutOfMemory}![]const Resolve {
    var all: std.ArrayList(Resolve) = .empty;
    for (targetsOf(a)) |*t| try addResolve(arena, &all, &t.EndingAccess);
    if (a[3]) |d| {
        try addResolve(arena, &all, &d.DepthEndingAccess);
        try addResolve(arena, &all, &d.StencilEndingAccess);
    }
    return all.items;
}

fn addResolve(arena: std.mem.Allocator, all: *std.ArrayList(Resolve), ending: *const D.D3D12_RENDER_PASS_ENDING_ACCESS) error{OutOfMemory}!void {
    if (ending.Type != .D3D12_RENDER_PASS_ENDING_ACCESS_TYPE_RESOLVE) return;
    var r = ending.Anonymous.Resolve;
    if (r.SubresourceCount == 0) return;
    const parts = @as([*]const D.D3D12_RENDER_PASS_ENDING_ACCESS_RESOLVE_SUBRESOURCE_PARAMETERS, @ptrCast(r.pSubresourceParameters orelse return))[0..r.SubresourceCount];
    r.pSubresourceParameters = &(try arena.dupe(@TypeOf(parts[0]), parts))[0];
    try all.append(arena, r);
}

/// Ends one that `goWithout` began.
fn endWithout(u: *Uses, list: *IList, l: *List, resolved: []const Resolve) void {
    u.copyDue(list, l);
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    for (resolved) |*r| u.resolve(list, r) catch |err| log.debug("can't resolve as a render pass would: {t}", .{err});
    list.OMSetRenderTargets(0, null, os.sys.of(false), null);
    if (l.bindings) |*b| {
        b.targets = 0;
        b.has_depth = false;
    }
    l.is_without = false;
    _ = u.passes.fetchSub(1, .seq_cst);
}

fn partsResolved(r: *const Resolve) []const D.D3D12_RENDER_PASS_ENDING_ACCESS_RESOLVE_SUBRESOURCE_PARAMETERS {
    return @as([*]const D.D3D12_RENDER_PASS_ENDING_ACCESS_RESOLVE_SUBRESOURCE_PARAMETERS, @ptrCast(r.pSubresourceParameters.?))[0..r.SubresourceCount];
}

fn resolve(u: *Uses, list: *IList, r: *const Resolve) gpu.Error!void {
    const from = r.pSrcResource orelse return;
    const to = r.pDstResource orelse return;
    const newer = com.query(D.ID3D12GraphicsCommandList1, list) orelse return error.Failed;
    defer com.release(newer);
    const desc = from.GetDesc();
    const parts = partsResolved(r);
    for (parts) |*p| {
        const levels: u32 = desc.MipLevels;
        const layers: u32 = desc.DepthOrArraySize;
        const layer = p.SrcSubresource / levels;
        const part: Target = .{ .handle = @intFromPtr(from), .level = p.SrcSubresource % levels, .layer = layer % layers, .is_depth = desc.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL, .is_read_only = false, .is_layered = false };
        var why: gpu.Unsupported = .not_2d;
        const way: gpu.d3d12.Move = try .of(.resolve, u.of().stateIn(list, from, levels, &part, .{ .at = layer / layers, .layers = layers }), &why);
        try way.goTo(.resolve, list, from, p.SrcSubresource, true);
        var rect = p.SrcRect;
        newer.ResolveSubresourceRegion(to, p.DstSubresource, p.DstX, p.DstY, from, p.SrcSubresource, &rect, r.Format, r.ResolveMode);
        try way.goTo(.resolve, list, from, p.SrcSubresource, false);
    }
}

fn intoPass(u: *Uses, l: *List, all: *std.ArrayList(Target), count: u32, first: ?*D.D3D12_RENDER_PASS_RENDER_TARGET_DESC, depth: ?*D.D3D12_RENDER_PASS_DEPTH_STENCIL_DESC) !void {
    if (first) |f| for (@as([*]const D.D3D12_RENDER_PASS_RENDER_TARGET_DESC, @ptrCast(f))[0..count]) |*t| try u.addTarget(l, all, t.cpuDescriptor.ptr, false);
    if (depth) |d| try u.addTarget(l, all, d.cpuDescriptor.ptr, true);
    l.into = try Listed.addInto(l, all.items);
}

fn endPass(u: *Uses, original: anytype, a: anytype) void {
    const l = u.find(a[0]) orelse return @call(.auto, original, a);
    const list: *IList = @ptrCast(a[0]);
    if (l.is_without) u.endWithout(list, l, l.resolves) else @call(.auto, original, a);
    l.into = none;
    l.is_closed = false;
    if (l.is_suspending) {
        l.due = none;
        return;
    }
    u.copyDue(list, l);
    if (u.isWhole(l)) for (l.resolves) |*r| for (partsResolved(r)) |*p| {
        u.note(list, l, .{ .it = .{ .kind = .resolve, .name = .from("EndRenderPass") } }, &.{ read(r.pSrcResource), writtenAt(r.pDstResource, p.DstSubresource) });
    };
    l.resolves = &.{};
}

fn beganEvent(u: *Uses, a: anytype, _: void) void {
    const l = u.whole(a[0]) orelse return;
    u.addName(l, a[1], a[2], a[3]) catch lose(l);
}

fn addName(_: *Uses, l: *List, kind: u32, data: ?*anyopaque, size: u32) !void {
    const arena = l.arena.allocator();
    const bytes: []const u8 = if (data) |d| @as([*]const u8, @ptrCast(d))[0..size] else "";
    const name = switch (kind) {
        0 => wide: {
            const units = try arena.alloc(u16, bytes.len / 2);
            @memcpy(std.mem.sliceAsBytes(units), bytes[0 .. units.len * 2]);
            break :wide std.unicode.utf16LeToUtf8Alloc(arena, std.mem.trimEnd(u16, units, &.{0})) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
        },
        1 => try arena.dupe(u8, std.mem.trimEnd(u8, bytes, &.{0})),
        // PIX's own, which only it reads
        else => "",
    };
    try l.names.append(arena, name);
}

fn endedEvent(u: *Uses, a: anytype, _: void) void {
    if (u.whole(a[0])) |l| _ = l.names.pop();
}

// What's done

fn note(u: *Uses, list: *IList, l: *List, n: Noted, textures: []const Read) void {
    u.tryNote(list, l, n, textures) catch lose(l);
}

fn tryNote(u: *Uses, list: *IList, l: *List, n: Noted, textures: []const Read) !void {
    if (!l.is_saving) return Listed.note(l, list, n, textures);
    if (!Listed.goesOn(l, &n)) {
        u.copyDue(list, l);
        l.copies = .empty;
        l.wrote = .empty;
    }
    try Listed.note(l, list, n, textures);
    for (textures) |*r| if (u.writtenBy(n.it.kind, r)) |t| try Listed.addWrote(l, t);
    l.last = @intCast(l.commands.items.len - 1);
    l.due = l.last;
}

/// Null for what isn't to be copied.
fn writtenBy(u: *Uses, kind: W.DrawnKind, r: *const Read) ?Target {
    if (!r.it.written) return null;
    const it = u.readNow(r) orelse return null;
    if (!Frame.isLeft(&it)) return null;
    const d = u.of();
    d.lock.lock();
    defer d.lock.unlock();
    // Not a buffer
    if (!d.textures.contains(@intCast(it.handle))) return null;
    return .{ .handle = @intCast(it.handle), .level = 0, .layer = if (r.slot == 0) r.layer else (u.of().views.at(r.slot) orelse return null).layer, .how = switch (kind) {
        .copy => .copied,
        .resolve => .resolved,
        else => .unordered,
    } };
}

/// Copies what the pass it's in has drawn, unless nothing can be here.
fn copyDue(u: *Uses, list: *IList, l: *List) void {
    if (!l.is_closed) Listed.copyDue(u, list, l);
}

/// Over `had`, if that can still be.
pub fn copyOf(u: *Uses, list: *IList, l: *List, s: *Taking.Saving, t: *const Target, had: ?*gpu.Shared, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
    // The game has it, as it's drawing into it
    const texture: *D.ID3D12Resource = @ptrFromInt(t.handle);
    const state = u.of().stateIn(list, texture, texture.GetDesc().MipLevels, t, .{});
    const it: gpu.Texture = .{ .handle = t.handle, .states = .{ .all = state } };
    const to = try u.of().lent.room(list, l.lent, s.device);
    l.lent = to;
    const x = try s.device.share(list, it, .{ .level = .{ .at = t.level }, .layer = t.layer }, had, why);
    if (x != had) to.lend(x);
    return x;
}

/// Whether what's to be copied has `resource`.
fn isDue(l: *const List, resource: anytype) bool {
    return Listed.isDue(l, @intFromPtr(resource));
}

/// Copies what's wanted before it's something else.
fn moved(u: *Uses, a: anytype) void {
    const l = u.find(a[0]) orelse return;
    if (l.due == none) return;
    for (@as([*]const D.D3D12_RESOURCE_BARRIER, @ptrCast(a[2]))[0..a[1]]) |*b| {
        const is_its = switch (b.Type) {
            .D3D12_RESOURCE_BARRIER_TYPE_TRANSITION => isDue(l, b.Anonymous.Transition.pResource),
            .D3D12_RESOURCE_BARRIER_TYPE_ALIASING => true,
            else => false,
        };
        if (is_its) return u.copyDue(@ptrCast(a[0]), l);
    }
}

fn movesLayouts(u: *Uses, a: anytype) void {
    const l = u.find(a[0]) orelse return;
    if (l.due == none) return;
    for (@as([*]const D.D3D12_BARRIER_GROUP, @ptrCast(a[2]))[0..a[1]]) |*g| {
        if (g.Type != .D3D12_BARRIER_TYPE_TEXTURE or g.NumBarriers == 0) continue;
        for (@as([*]const D.D3D12_TEXTURE_BARRIER, @ptrCast(g.Anonymous.pTextureBarriers orelse continue))[0..g.NumBarriers]) |*b| {
            if (isDue(l, b.pResource)) return u.copyDue(@ptrCast(a[0]), l);
        }
    }
}

fn discards(u: *Uses, a: anytype) void {
    const l = u.find(a[0]) orelse return;
    if (isDue(l, a[1])) u.copyDue(@ptrCast(a[0]), l);
}

fn clearsTarget(comptime depth: bool) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            const l = u.whole(a[0]) orelse return;
            var all: std.ArrayList(Target) = .empty;
            u.addTarget(l, &all, a[1].ptr, depth) catch return lose(l);
            const into = Listed.addInto(l, all.items) catch return lose(l);
            u.note(@ptrCast(a[0]), l, .{ .it = .{ .kind = .clear, .name = .from(if (depth) "ClearDepthStencilView" else "ClearRenderTargetView") }, .targets = into }, &.{});
        }
    }.heard;
}

fn clears(u: *Uses, a: anytype) void {
    const l = u.whole(a[0]) orelse return;
    u.note(@ptrCast(a[0]), l, .{ .it = .{ .kind = .clear, .name = .from("ClearUnorderedAccessView") } }, &.{written(a[3])});
}

fn read(resource: ?*D.ID3D12Resource) Read {
    return .{ .resource = @intFromPtr(resource), .it = .{ .handle = 0 } };
}

fn written(resource: ?*D.ID3D12Resource) Read {
    return .{ .resource = @intFromPtr(resource), .it = .{ .handle = 0, .written = true } };
}

/// One level of one layer.
fn writtenAt(resource: ?*D.ID3D12Resource, part: u32) Read {
    var r = written(resource);
    const desc = (resource orelse return r).GetDesc();
    if (desc.Dimension == .D3D12_RESOURCE_DIMENSION_BUFFER) return r;
    const levels: u32 = @max(desc.MipLevels, 1);
    r.it.level = part % levels;
    r.layer = (part / levels) % @max(desc.DepthOrArraySize, 1);
    return r;
}

fn moves(u: *Uses, list: anytype, kind: W.DrawnKind, name: []const u8, textures: []const Read) void {
    const l = u.whole(list) orelse return;
    u.note(@ptrCast(list), l, .{ .it = .{ .kind = kind, .name = .from(name) } }, textures);
}

fn copiesRegion(u: *Uses, a: anytype) void {
    u.moves(a[0], .copy, "CopyTextureRegion", &.{ read(a[5].pResource), if (a[1].Type == .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX) writtenAt(a[1].pResource, a[1].Anonymous.SubresourceIndex) else written(a[1].pResource) });
}

fn copies(u: *Uses, a: anytype) void {
    u.moves(a[0], .copy, "CopyResource", &.{ read(a[2]), written(a[1]) });
}

fn copiesBuffer(u: *Uses, a: anytype) void {
    u.moves(a[0], .copy, "CopyBufferRegion", &.{});
}

fn copiesTiles(u: *Uses, a: anytype) void {
    const is_read = a[6].D3D12_TILE_COPY_FLAG_SWIZZLED_TILED_RESOURCE_TO_LINEAR_BUFFER;
    u.moves(a[0], .copy, "CopyTiles", &.{if (is_read) read(a[1]) else written(a[1])});
}

fn resolves(u: *Uses, a: anytype) void {
    u.moves(a[0], .resolve, "ResolveSubresource", &.{ read(a[3]), writtenAt(a[1], a[2]) });
}

fn resolvesRegion(u: *Uses, a: anytype) void {
    u.moves(a[0], .resolve, "ResolveSubresourceRegion", &.{ read(a[5]), writtenAt(a[1], a[2]) });
}

/// A bundle's commands are this list's, and draw into what this does.
fn runsBundle(u: *Uses, a: anytype) void {
    const l = u.whole(a[0]) orelse return;
    const bundle = u.whole(a[1]) orelse {
        // What it sets isn't known, so nothing can be put back after
        if (l.spots) |s| s.drop();
        l.spots = null;
        return u.note(@ptrCast(a[0]), l, .{ .it = .{ .kind = .unknown, .name = .from("ExecuteBundle") }, .targets = l.into }, &.{});
    };
    // It hasn't run yet
    const was_closed = l.is_closed;
    l.is_closed = true;
    defer l.is_closed = was_closed;
    for (bundle.commands.items) |*c| u.note(@ptrCast(a[0]), l, .{ .it = c.it, .targets = l.into, .program = c.program }, bundle.textures.items[c.textures.first..][0..c.textures.count]);
    u.follow(l, bundle);
}

/// What a bundle sets stays in the list that runs it.
fn follow(u: *Uses, l: *List, bundle: *const List) void {
    if (bundle.pipeline) |p| u.set(l, @as(*D.ID3D12PipelineState, @ptrFromInt(p.notice.handle)));
    l.reads_of = null;
    for (&l.bound, &bundle.bound) |*to, *from| {
        if (from.signature) |x| if (to.signature != x) {
            _ = x.has.fetchAdd(1, .monotonic);
            to.set(x);
        };
        for (&to.tables, from.tables) |*table, x| if (x != 0) {
            table.* = x;
        };
    }
    if (l.bindings) |*b| if (bundle.bindings) |*x| b.follow(x) catch lose(l);
}

fn closing(u: *Uses, a: anytype) void {
    const l = u.find(a[0]) orelse return;
    u.copyDue(@ptrCast(a[0]), l);
    Listed.endRun(l, @as(*IList, @ptrCast(a[0])));
}

fn drawn(u: *Uses, original: anytype, a: anytype, comptime kind: W.DrawnKind, comptime name: []const u8) void {
    const list: *IList = @ptrCast(a[0]);
    const l = u.find(list);
    const p = if (l) |x| x.pipeline else null;
    const computes = switch (kind) {
        .dispatch, .rays => true,
        .unknown => p != null and p.?.it.hasStage(.compute),
        else => false,
    };
    _ = (if (computes) &u.dispatches else &u.draws).fetchAdd(1, .monotonic);
    if (p) |x| _ = x.it.draws.fetchAdd(1, .monotonic);
    if (l) |x| if (u.isWhole(x)) {
        var it: W.DrawnCommand = .{ .kind = if (kind != .unknown) kind else if (computes) .dispatch else .draw, .name = .from(name) };
        switch (kind) {
            .rays => it.count = a[1].Width *| a[1].Height *| a[1].Depth,
            .unknown => {},
            else => if (a.len == 4) {
                it.count = a[1] *| a[2] *| a[3];
            } else {
                it.count = a[1];
                it.instances = a[2];
            },
        }
        const spots: Frame.Spots = if (computes) .{} else u.spotsOf(list, x, original, a);
        if (u.noteDrawn(list, x, it, computes)) {
            x.commands.items[x.commands.items.len - 1].spots = spots;
        } else |_| lose(x);
    };
    const marked = root.getMarked();
    const reads: []const u64 = if (p != null and (root.counting.load(.monotonic) or (marked != null and marked.?.what == .texture))) u.readsOf(l.?, p.?, computes) else &.{};
    if (reads.len != 0) u.of().seen.drewWith(reads);
    const m = marked orelse return @call(.auto, original, a);
    const is_there = p != null and switch (m.what) {
        .pipeline => m.handle == p.?.notice.handle,
        .texture => std.mem.findScalar(u64, reads, m.handle) != null,
    };
    if (!is_there) return @call(.auto, original, a);
    if (m.how == .hide) return;
    if (computes) return @call(.auto, original, a);
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    const flat = flatOf(list, p.?) orelse return @call(.auto, original, a);
    list.SetPipelineState(flat);
    defer list.SetPipelineState(@ptrFromInt(p.?.notice.handle));
    @call(.auto, original, a);
}

fn flatOf(list: *IList, p: *Pipelines.Pipeline) ?*D.ID3D12PipelineState {
    var out: *anyopaque = undefined;
    if (!com.ok(list.GetDevice(@constCast(&IDevice.IID), &out))) return null;
    const device: *IDevice = @ptrCast(@alignCast(out));
    defer _ = device.Release();
    return p.flatOn(device);
}

/// The textures a draw with `p` reads now. Some can be 0, or there twice.
fn readsOf(u: *Uses, l: *List, p: *Pipelines.Pipeline, computes: bool) []const u64 {
    const which = @intFromBool(computes);
    if (l.reads_of == which) return l.reads.items;
    l.reads.clearRetainingCapacity();
    _ = u.eachRead(p, &l.bound[which], Slots{ .l = l }) catch return &.{};
    u.of().views.resourcesAt(l.reads.items);
    l.reads_of = which;
    return l.reads.items;
}

const Slots = struct {
    l: *List,

    fn add(s: Slots, slot: usize, _: W.DrawnTexture) !void {
        try s.l.reads.append(s.l.arena.allocator(), slot);
    }
};

const Noting = struct {
    l: *List,
    all: *std.ArrayList(Read),

    fn add(n: Noting, slot: usize, it: W.DrawnTexture) !void {
        try n.all.append(n.l.arena.allocator(), .{ .slot = slot, .it = it });
    }
};

fn noteDrawn(u: *Uses, list: *IList, l: *List, given: W.DrawnCommand, computes: bool) !void {
    var n: Noted = .{ .it = given, .targets = if (computes) none else l.into };
    var all: std.ArrayList(Read) = .empty;
    if (l.pipeline) |x| {
        n.program = try l.arena.allocator().dupe(*const Program, &.{&x.it});
        n.it.pipeline = x.notice.handle;
        n.it.picks = try u.eachRead(x, &l.bound[@intFromBool(computes)], Noting{ .l = l, .all = &all });
    }
    try u.tryNote(list, l, n, all.items);
}

/// Gives `to` each descriptor `p`'s shaders read by `b`. True if they pick others themselves.
fn eachRead(u: *Uses, p: *Pipelines.Pipeline, b: *const Bound, to: anytype) !bool {
    const signature = b.signature orelse return false;
    var picks = signature.is_direct;
    // Most are in the same table as the one before
    var table: u64 = 0;
    var run: Views.Run = undefined;
    for (p.it.stages) |s| {
        const stage = s.stage orelse return true;
        for ((s.code orelse continue).bindings orelse {
            picks = true;
            continue;
        }) |x| {
            if (x.kind != .shader and x.kind != .unordered) continue;
            if (x.last - x.first >= most_listed) {
                picks = true;
                continue;
            }
            for (x.first..@as(usize, x.last) + 1) |i| {
                const register: u32 = @intCast(i);
                const range = signature.find(stage, x.kind, x.space, register) orelse continue;
                if (range.parameter >= b.tables.len or b.tables[range.parameter] == 0) continue;
                if (table != b.tables[range.parameter]) {
                    run = u.of().views.runOn(b.tables[range.parameter]) orelse continue;
                    table = b.tables[range.parameter];
                }
                const slot = run.slot(range.offset + (register - range.first)) orelse continue;
                try to.add(slot, .{ .handle = 0, .stage = .from(stage), .register = register, .space = x.space, .written = x.kind == .unordered });
            }
        }
    }
    return picks;
}

// Giving them to the frame

/// Before they are, so what a taken frame copies is there by its mark.
pub fn submits(u: *Uses, a: anytype) void {
    if (!u.taking.isOn()) return;
    var rate: u64 = 0;
    _ = a[0].GetTimestampFrequency(&rate);
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    const f = u.taking.frame orelse return;
    if (!u.taking.isOn()) return;
    for (@as([*]const *D.ID3D12CommandList, @ptrCast(a[2]))[0..a[1]]) |one| {
        Listed.ran(u, f, a[0], u.find(one), "ExecuteCommandLists", rate);
    }
}

/// What the game's submit waits for on other queues has been waited for before it.
pub const waits_first = true;

/// A texture as it is before what's being submitted, in what `sendReads` runs.
pub fn copyRead(u: *Uses, on: *gpu.d3d12.Device, handle: u64, level: u32, layer: u32, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
    const held = try u.of().borrow(u.a, handle) orelse return error.Failed;
    defer held.drop();
    return on.share(null, held.texture, .{ .level = .{ .at = level }, .layer = layer }, null, why);
}

pub fn sendReads(_: *Uses, on: *gpu.d3d12.Device) void {
    if (on.open == null) return;
    _ = on.send() catch |err| log.debug("can't copy what a list reads: {t}", .{err});
}

/// What `l` uses of ours stays till that queue's done too.
pub fn ranOn(_: *Uses, l: *List, on: *gpu.d3d12.Device) error{OutOfMemory}!void {
    if (l.lent) |to| try to.ranOn(on);
}

/// What something reads now. Under the textures' lock.
pub fn readNow(u: *Uses, r: *const Read) ?W.DrawnTexture {
    var it = r.it;
    it.handle = if (r.slot == 0) r.resource else viewed: {
        const view = u.of().views.at(r.slot) orelse return null;
        it.level = view.level;
        break :viewed view.resource();
    };
    return it;
}

/// Under the textures' lock.
pub fn aboutTarget(u: *Uses, resource: u64) ?Listed.About {
    const x = u.of().textures.get(@intCast(resource)) orelse return null;
    return .{ .width = @intCast(x.width), .height = x.height, .format = gpu.dxgi.nameOf(x.format) };
}
