//! What a game's D3D12 device makes, and the states its textures are in. A list's barriers count once it's submitted.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const notices = @import("../Notice.zig");
const Notice = notices.Notice;
const States = @import("../States.zig");
const Lent = @import("Lent.zig");
const Pipelines = @import("Pipelines.zig");
const Uses = @import("Uses.zig");
const Shaders = @import("../Shaders.zig");
const Swaps = @import("Swaps.zig");
const Textures = @import("../Textures.zig");
const Views = @import("Views.zig");
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IUnknown = os.sys.Win32.System.Com.IUnknown;
const IDevice = D.ID3D12Device;
const IList = D.ID3D12GraphicsCommandList;
const IQueue = D.ID3D12CommandQueue;
const D3D12 = @This();

const log = std.log.scoped(.render);

a: std.mem.Allocator,
devices: Devices = .{},
makes: Makes = .{},
lists_group: Lists = .{},
views: Views,
pipelines: Pipelines,
uses: Uses,
swaps: Swaps = .{},
lent: Lent,

/// Its textures, as they're listed and replaced.
seen: Textures,

/// The device last looked at.
known: os.atomic.Value(usize) = .init(0),

/// Shared as the game submits, so nothing of its is while we have it.
submitting: os.sync.RwLock = .{},

/// For `textures` and what's in them.
lock: os.sync.Mutex = .{},

textures: std.hash_map.Auto(usize, *Texture) = .empty,

/// How many notices there are.
watching: os.atomic.Value(u32) = .init(0),

clearing: notices.Clearing = .{},

/// By a part of a list's address, so threads rarely wait for each other.
shards: [shard_count]Shard = @splat(.{}),

/// The function tables lists have had.
tables: [8]os.atomic.Value(usize) = @splat(.init(0)),

const shard_count = 64;

const Shard = struct {
    lock: os.sync.Mutex = .{},
    lists: std.hash_map.Auto(usize, *List) = .empty,
};

/// What one list changes as it runs. On one thread at once.
const List = struct {
    changes: std.ArrayList(Change) = .empty,

    /// The textures that are copied into.
    writes: std.ArrayList(usize) = .empty,
};

const Change = struct { texture: usize, at: States.Range, to: gpu.State };

const Texture = struct {
    notice: Notice,
    of: *D3D12,
    states: States,
    width: u32,
    height: u32,
    format: os.sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT,

    /// Its state goes back to common after each submit.
    is_shared: bool,
};

const Devices = hook.Group(*D3D12, root.hooking, .{
    .D3D12CreateDevice = hook.Heard("render D3D12CreateDevice", *D3D12, @typeInfo(D.D3D12CreateDevice_fn).pointer.child, madeDevice),
});

const Makes = hook.Group(*D3D12, root.hooking, .{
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
    .CreateCommandList = Of(IDevice, "CreateCommandList", madeList),
    .CreateCommandList1 = Of(D.ID3D12Device4, "CreateCommandList1", madeList),
    .CreateCommandQueue = Of(IDevice, "CreateCommandQueue", madeQueue),
    .CreateCommandQueue1 = Of(D.ID3D12Device9, "CreateCommandQueue1", madeQueue),
});

const Lists = hook.Group(*D3D12, root.hooking, .{
    .Reset = Of(IList, "Reset", reset),
    .SetDescriptorHeaps = Of(IList, "SetDescriptorHeaps", setHeaps),
    .ResourceBarrier = Of(IList, "ResourceBarrier", moved),
    .Barrier = Of(D.ID3D12GraphicsCommandList7, "Barrier", movedLayouts),
    .CopyTextureRegion = Of(IList, "CopyTextureRegion", copiedRegion),
    .CopyResource = Of(IList, "CopyResource", copied),
    .ExecuteCommandLists = hook.Around("render ExecuteCommandLists", *D3D12, FnOf(IQueue, "ExecuteCommandLists"), submitted),
});

fn FnOf(comptime I: type, comptime name: []const u8) type {
    return @typeInfo(@FieldType(I.VTable, name)).pointer.child;
}

fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("render " ++ @typeName(I) ++ name, *D3D12, FnOf(I, name), heard);
}

pub fn init(a: std.mem.Allocator) D3D12 {
    var seen: Textures = .init(a);
    seen.is_counted = true;
    seen.by_draw = true;
    seen.tells_draws.store(true, .monotonic);
    return .{ .a = a, .seen = seen, .views = .{ .a = a }, .pipelines = .{ .a = a, .shaders = .{ .a = a } }, .uses = .{ .a = a, .taking = .{ .a = a } }, .lent = .{ .a = a } };
}

/// Finds `names` of `I`'s in `group`, if `object` is one.
fn findIn(d: *D3D12, group: anytype, comptime I: type, object: *anyopaque, comptime names: anytype) void {
    const newer = com.query(I, object) orelse return;
    defer _ = newer.Release();
    inline for (names) |name| group.find(d, name, @intFromPtr(@field(newer.vtbl, name)));
}

/// Where `d3d12.dll`, at `base`, makes devices.
pub fn find(d: *D3D12, base: usize) void {
    if (os.module.findExport(base, "D3D12CreateDevice")) |at| d.devices.find(d, "D3D12CreateDevice", at);
}

pub fn enter(d: *D3D12) void {
    d.devices.enter(d);
    d.makes.enter(d);
    d.lists_group.enter(d);
    d.views.enter();
    d.pipelines.enter();
}

/// Until `enter`, and forgets what it knows.
pub fn leave(d: *D3D12) void {
    _ = d.devices.leave();
    _ = d.makes.leave();
    _ = d.lists_group.leave();
    d.swaps.close();
    d.views.leave();
    // What lists have is the pipelines'
    d.uses.dropClock();
    d.pipelines.leave();
    d.forget();
}

/// False if a call never left.
pub fn close(d: *D3D12) bool {
    var is_clear = d.devices.close();
    if (!d.makes.close()) is_clear = false;
    if (!d.lists_group.close()) is_clear = false;
    // Theirs are back before what they were is forgotten
    d.swaps.close();
    if (!d.views.close()) is_clear = false;
    if (!d.uses.close()) is_clear = false;
    if (!d.lent.close()) is_clear = false;
    if (!is_clear or !d.pipelines.close()) return false;
    d.forget();
    if (!notices.waitFor(&d.watching, "textures")) return false;
    d.textures.deinit(d.a);
    d.seen.deinit();
    for (&d.shards) |*s| {
        var it = s.lists.valueIterator();
        while (it.next()) |l| {
            l.*.changes.deinit(d.a);
            l.*.writes.deinit(d.a);
            d.a.destroy(l.*);
        }
        s.lists.deinit(d.a);
    }
    return true;
}

/// Takes the notices off, which frees each texture's here.
fn forget(d: *D3D12) void {
    d.lock.lock();
    defer d.lock.unlock();
    d.clearing.begin();
    defer d.clearing.end();
    var it = d.textures.keyIterator();
    while (it.next()) |handle| d.clearing.clear(@as(*D.ID3D12Resource, @ptrFromInt(handle.*)));
    d.textures.clearRetainingCapacity();
}

/// Records what `device` makes from here on. Any thread.
pub fn watch(d: *D3D12, device: *IDevice) void {
    if (d.known.swap(@intFromPtr(device), .acq_rel) == @intFromPtr(device)) return;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    const makes = &d.makes;
    d.findIn(makes, IDevice, device, .{ "CreateCommittedResource", "CreatePlacedResource", "CreateReservedResource", "CreateCommandList", "CreateCommandQueue" });
    d.findIn(makes, D.ID3D12Device4, device, .{ "CreateCommittedResource1", "CreateReservedResource1", "CreateCommandList1" });
    d.findIn(makes, D.ID3D12Device8, device, .{ "CreateCommittedResource2", "CreatePlacedResource1" });
    d.findIn(makes, D.ID3D12Device9, device, .{"CreateCommandQueue1"});
    d.findIn(makes, D.ID3D12Device10, device, .{ "CreateCommittedResource3", "CreatePlacedResource2", "CreateReservedResource2" });
    d.views.watch(device);
    d.pipelines.watch(device);
    d.findList(device);
}

/// A list's functions, from one of ours, as the game's may be made already.
fn findList(d: *D3D12, device: *IDevice) void {
    var out: *anyopaque = undefined;
    if (!com.ok(device.CreateCommandAllocator(.D3D12_COMMAND_LIST_TYPE_DIRECT, @constCast(&D.ID3D12CommandAllocator.IID), &out))) return;
    const allocator: *D.ID3D12CommandAllocator = @ptrCast(@alignCast(out));
    defer _ = allocator.Release();
    if (!com.ok(device.CreateCommandList(0, .D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null, @constCast(&IList.IID), &out))) return;
    defer com.release(out);
    d.seeList(out);
}

fn seeList(d: *D3D12, list: *anyopaque) void {
    const table = @as(*const usize, @ptrCast(@alignCast(list))).*;
    for (&d.tables) |*t| {
        const had = t.load(.acquire);
        if (had == table) return;
        if (had == 0) break;
    }
    d.findIn(&d.lists_group, IList, list, .{ "Reset", "SetDescriptorHeaps", "ResourceBarrier", "CopyTextureRegion", "CopyResource" });
    d.findIn(&d.lists_group, D.ID3D12GraphicsCommandList7, list, .{"Barrier"});
    d.uses.findList(list);
    for (&d.tables) |*t| if (t.cmpxchgStrong(0, table, .acq_rel, .acquire) == null) return;
}

/// Each frame, on the thread that shows it.
pub fn step(d: *D3D12, device: *IDevice, queue: *IQueue) void {
    d.watch(device);
    d.lists_group.find(d, "ExecuteCommandLists", @intFromPtr(queue.vtbl.ExecuteCommandLists));
    d.uses.step();
    d.pipelines.endFrame();
    d.seen.endFrame();
    d.swaps.step(device, queue);
}

/// Every stage it's seen, in `a`. Any thread.
pub fn listShaders(d: *D3D12, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
    return d.pipelines.list(a);
}

/// A shader's, by its hash, for the caller to drop. Null if it wasn't recorded.
pub fn findCode(d: *D3D12, hash: u64) ?*Shaders.Code {
    return d.pipelines.shaders.find(hash);
}

/// Nothing of the game's is submitted until `carryOn`. Not in a call that submits.
pub fn hold(d: *D3D12) void {
    d.submitting.lock();
}

pub fn carryOn(d: *D3D12) void {
    d.submitting.unlock();
}

/// A texture of the game's, not freed until it's dropped.
pub const Borrowed = struct {
    a: std.mem.Allocator,
    texture: gpu.Texture,

    pub fn drop(b: *const Borrowed) void {
        b.a.free(b.texture.states.others);
        com.release(@ptrFromInt(@as(usize, @intCast(b.texture.handle))));
    }
};

/// As it is after what's been submitted. Null if it's freed, or what it's in isn't known.
pub fn borrow(d: *D3D12, a: std.mem.Allocator, handle: u64) error{OutOfMemory}!?Borrowed {
    d.lock.lock();
    defer d.lock.unlock();
    const t = d.textures.get(std.math.cast(usize, handle) orelse return null) orelse return null;
    const states = try t.states.copy(a) orelse return null;
    if (!hasTaken(@ptrFromInt(t.notice.handle))) {
        a.free(states.others);
        return null;
    }
    return .{ .a = a, .texture = .{ .handle = handle, .states = states } };
}

/// Takes a reference, unless another thread is freeing it, which waits for `lock`.
fn hasTaken(object: *D.ID3D12Resource) bool {
    return object.AddRef() > 1;
}

// Devices

fn madeDevice(d: *D3D12, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or root.isOurs()) return;
    const out = a[3] orelse return;
    // Success with nowhere to put it only says it can be made
    if (@intFromPtr(out.*) == 0) return;
    d.seen.saw_device.store(true, .monotonic);
    d.watch(@ptrCast(@alignCast(out.*)));
}

// Textures

fn made(d: *D3D12, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or root.isOurs()) return;
    const out = a[a.len - 1] orelse return;
    const it = com.query(D.ID3D12Resource, out.*) orelse return;
    defer _ = it.Release();
    d.add(it, stateOf(a));
}

/// The state it's made in, among a call's arguments.
fn stateOf(a: anytype) gpu.State {
    inline for (a) |x| switch (@TypeOf(x)) {
        D.D3D12_RESOURCE_STATES => return .{ .access = @bitCast(x) },
        D.D3D12_BARRIER_LAYOUT => return .{ .layout = @backingInt(x) },
        else => {},
    };
    comptime unreachable;
}

/// Has it known, if it was made before Wraith came.
pub fn seeTexture(d: *D3D12, it: *D.ID3D12Resource) void {
    if (!d.seen.knows(@intFromPtr(it))) d.add(it, null);
}

/// Null for one whose state isn't known.
fn add(d: *D3D12, it: *D.ID3D12Resource, state: ?gpu.State) void {
    const what = it.GetDesc();
    const layers: u32 = switch (what.Dimension) {
        .D3D12_RESOURCE_DIMENSION_TEXTURE1D, .D3D12_RESOURCE_DIMENSION_TEXTURE2D => what.DepthOrArraySize,
        .D3D12_RESOURCE_DIMENSION_TEXTURE3D => 1,
        else => return,
    };
    if (root.isDrivers(d.a)) return;
    const t = d.a.create(Texture) catch return;
    t.* = .{
        .notice = .{ .handle = @intFromPtr(it), .gone = gone },
        .of = d,
        .states = .{ .levels = what.MipLevels, .layers = layers, .planes = planesOf(what.Format), .all = state orelse .{ .access = 0 }, .is_lost = state == null },
        .width = @truncate(what.Width),
        .height = what.Height,
        .format = what.Format,
        .is_shared = what.Flags.D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_ACCESS,
    };
    _ = d.watching.fetchAdd(1, .acq_rel);
    {
        d.lock.lock();
        defer d.lock.unlock();
        d.textures.put(d.a, @intFromPtr(it), t) catch {};
    }
    d.seen.made(describe(it, &what));
    d.seen.watched(@intFromPtr(it), t);
    // It isn't known if it can't be told when it's freed
    _ = t.notice.put(it);
    _ = t.notice.Release();
}

fn describe(it: *D.ID3D12Resource, what: *const D.D3D12_RESOURCE_DESC) W.SeenTexture {
    const is_volume = what.Dimension == .D3D12_RESOURCE_DIMENSION_TEXTURE3D;
    return .{
        .handle = @intFromPtr(it),
        .shape = switch (what.Dimension) {
            .D3D12_RESOURCE_DIMENSION_TEXTURE1D => .line,
            .D3D12_RESOURCE_DIMENSION_TEXTURE3D => .volume,
            else => .flat,
        },
        .size = .{ .width = @truncate(what.Width), .height = what.Height },
        .depth = if (is_volume) what.DepthOrArraySize else 1,
        .layers = if (is_volume) 1 else what.DepthOrArraySize,
        .levels = what.MipLevels,
        .format = .from(gpu.dxgi.nameOf(what.Format)),
        .formatNumber = @bitCast(@backingInt(what.Format)),
        .target = what.Flags.D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET or what.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL,
        .storage = what.Flags.D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,
    };
}

/// The depth and stencil of a texture are apart, as are a video frame's.
fn planesOf(format: os.sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT) u32 {
    return switch (format) {
        .DXGI_FORMAT_R32G8X24_TYPELESS, .DXGI_FORMAT_D32_FLOAT_S8X24_UINT, .DXGI_FORMAT_R24G8_TYPELESS, .DXGI_FORMAT_D24_UNORM_S8_UINT, .DXGI_FORMAT_NV12, .DXGI_FORMAT_P010, .DXGI_FORMAT_P016 => 2,
        else => 1,
    };
}

/// As the texture's freed, or its notice taken off.
fn gone(n: *Notice) callconv(.c) void {
    const t: *Texture = @alignCast(@fieldParentPtr("notice", n));
    const d = t.of;
    if (!d.clearing.isHere()) {
        d.lock.lock();
        defer d.lock.unlock();
        // Another can be at its address by now
        if (d.textures.get(n.handle) == t) _ = d.textures.remove(n.handle);
    }
    d.seen.freed(n.handle, t);
    t.states.deinit(d.a);
    d.a.destroy(t);
    _ = d.watching.fetchSub(1, .acq_rel);
}

// Lists

fn madeQueue(d: *D3D12, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or root.isOurs()) return;
    const queue = com.query(IQueue, a[a.len - 1].*) orelse return;
    defer _ = queue.Release();
    d.lists_group.find(d, "ExecuteCommandLists", @intFromPtr(queue.vtbl.ExecuteCommandLists));
}

fn madeList(d: *D3D12, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or root.isOurs()) return;
    const list = a[a.len - 1].*;
    d.seeList(list);
    d.begin(@intFromPtr(list));
    d.uses.begin(@ptrCast(@alignCast(list)), if (a.len == 7) a[4] else null);
}

fn reset(d: *D3D12, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or root.isOurs()) return;
    d.lent.begin(@ptrCast(a[0]));
    d.begin(@intFromPtr(a[0]));
}

fn setHeaps(d: *D3D12, a: anytype, _: void) void {
    if (root.isOurs() or a[1] == 0) return;
    for (@as([*]const *D.ID3D12DescriptorHeap, @ptrCast(a[2]))[0..a[1]]) |heap| d.views.sawHeap(heap);
}

/// `list` is empty from here.
fn begin(d: *D3D12, list: usize) void {
    const s = d.shardOf(list);
    s.lock.lock();
    defer s.lock.unlock();
    if (s.lists.get(list)) |l| {
        l.changes.clearRetainingCapacity();
        l.writes.clearRetainingCapacity();
        return;
    }
    const l = d.a.create(List) catch return;
    l.* = .{};
    s.lists.put(d.a, list, l) catch d.a.destroy(l);
}

fn shardOf(d: *D3D12, list: usize) *Shard {
    return &d.shards[@as(usize, @truncate(std.hash.int(@as(u64, list)))) % shard_count];
}

/// Null for ours, and those made before Wraith came that haven't been reset since.
fn listOf(d: *D3D12, list: usize) ?*List {
    const s = d.shardOf(list);
    s.lock.lock();
    defer s.lock.unlock();
    return s.lists.get(list);
}

/// What `list` has one part of a texture in now. Null if that isn't known.
pub fn stateIn(d: *D3D12, list: *IList, texture: *D.ID3D12Resource, levels: u32, target: *const Uses.Target, plane: States.Range.Plane) ?gpu.State {
    if (d.listOf(@intFromPtr(list))) |l| {
        var i = l.changes.items.len;
        while (i != 0) {
            i -= 1;
            const c = &l.changes.items[i];
            if (c.texture == @intFromPtr(texture) and c.at.has(levels, target.level, target.layer, plane)) return c.to;
        }
    }
    if (target.is_read_only) return null;
    d.lock.lock();
    defer d.lock.unlock();
    const t = d.textures.get(@intFromPtr(texture));
    if (t != null and t.?.states.all == .layout) return .{ .layout = @backingInt(@as(D.D3D12_BARRIER_LAYOUT, switch (target.how) {
        .drawn => if (target.is_depth) .D3D12_BARRIER_LAYOUT_DEPTH_STENCIL_WRITE else .D3D12_BARRIER_LAYOUT_RENDER_TARGET,
        .copied => .D3D12_BARRIER_LAYOUT_COPY_DEST,
        .resolved => .D3D12_BARRIER_LAYOUT_RESOLVE_DEST,
        .unordered => .D3D12_BARRIER_LAYOUT_UNORDERED_ACCESS,
    })) };
    return .{ .access = @bitCast(@as(D.D3D12_RESOURCE_STATES, switch (target.how) {
        .drawn => if (target.is_depth) .{ .D3D12_RESOURCE_STATE_DEPTH_WRITE = true } else .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true },
        .copied => .{ .D3D12_RESOURCE_STATE_COPY_DEST = true },
        .resolved => .{ .D3D12_RESOURCE_STATE_RESOLVE_DEST = true },
        .unordered => .{ .D3D12_RESOURCE_STATE_UNORDERED_ACCESS = true },
    })) };
}

/// Ours are always moved back.
fn moved(d: *D3D12, a: anytype, _: void) void {
    if (root.isOurs()) return;
    const l = d.listOf(@intFromPtr(a[0])) orelse return;
    for (@as([*]const D.D3D12_RESOURCE_BARRIER, @ptrCast(a[2]))[0..a[1]]) |*b| {
        if (b.Type != .D3D12_RESOURCE_BARRIER_TYPE_TRANSITION or b.Flags.D3D12_RESOURCE_BARRIER_FLAG_BEGIN_ONLY) continue;
        const t = &b.Anonymous.Transition;
        d.note(l, .{ .texture = @intFromPtr(t.pResource), .at = .{ .first = t.Subresource }, .to = .{ .access = @bitCast(t.StateAfter) } });
    }
}

fn movedLayouts(d: *D3D12, a: anytype, _: void) void {
    if (root.isOurs()) return;
    const l = d.listOf(@intFromPtr(a[0])) orelse return;
    for (@as([*]const D.D3D12_BARRIER_GROUP, @ptrCast(a[2]))[0..a[1]]) |*g| {
        if (g.Type != .D3D12_BARRIER_TYPE_TEXTURE or g.NumBarriers == 0) continue;
        for (@as([*]const D.D3D12_TEXTURE_BARRIER, @ptrCast(g.Anonymous.pTextureBarriers orelse continue))[0..g.NumBarriers]) |*b| {
            // The second half of a split one says it again
            if (b.SyncAfter.D3D12_BARRIER_SYNC_SPLIT) continue;
            const r = &b.Subresources;
            d.note(l, .{ .texture = @intFromPtr(b.pResource), .at = .{
                .first = r.IndexOrFirstMipLevel,
                .levels = r.NumMipLevels,
                .layer = r.FirstArraySlice,
                .layers = @max(r.NumArraySlices, 1),
                .plane = r.FirstPlane,
                .planes = @max(r.NumPlanes, 1),
            }, .to = .{ .layout = @backingInt(b.LayoutAfter) } });
        }
    }
}

fn note(d: *D3D12, l: *List, change: Change) void {
    l.changes.append(d.a, change) catch log.warn("out of memory for a barrier, so texture 0x{x} may be read wrong", .{change.texture});
}

fn copiedRegion(d: *D3D12, a: anytype, _: void) void {
    if (a[1].pResource) |it| d.noteWrite(@intFromPtr(a[0]), @intFromPtr(it));
}

fn copied(d: *D3D12, a: anytype, _: void) void {
    d.noteWrite(@intFromPtr(a[0]), @intFromPtr(a[1]));
}

fn noteWrite(d: *D3D12, list: usize, texture: usize) void {
    const l = d.listOf(list) orelse return;
    l.writes.append(d.a, texture) catch log.warn("out of memory for a copy, so texture 0x{x} may be taken for what it was", .{texture});
}

fn submitted(d: *D3D12, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    d.submitting.lockShared();
    defer d.submitting.unlockShared();
    const lists = @as([*]const *D.ID3D12CommandList, @ptrCast(a[2]))[0..a[1]];
    for (lists) |one| {
        const l = d.listOf(@intFromPtr(one)) orelse continue;
        for (l.writes.items) |texture| d.seen.wrote(texture);
    }
    d.uses.submits(a);
    @call(.auto, original, a);
    // What a copy queue has used goes back to common
    const is_copy = a[0].GetDesc().Type == .D3D12_COMMAND_LIST_TYPE_COPY;
    for (lists) |one| {
        const l = d.listOf(@intFromPtr(one)) orelse continue;
        if (l.changes.items.len != 0) d.apply(l, is_copy);
    }
}

fn apply(d: *D3D12, l: *const List, is_copy: bool) void {
    d.lock.lock();
    defer d.lock.unlock();
    for (l.changes.items) |c| {
        const t = d.textures.get(c.texture) orelse continue;
        const goes_back = c.to == .access and (is_copy or t.is_shared);
        t.states.set(d.a, c.at, if (goes_back) .{ .access = 0 } else c.to);
    }
}
