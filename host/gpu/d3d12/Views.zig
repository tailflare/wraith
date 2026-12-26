//! What each D3D12 descriptor shows, and what those of 2D textures were made with.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const root = @import("../root.zig");
const D3D12 = @import("D3D12.zig");
const Made = @import("Swaps.zig").Made;
const notices = @import("../Notice.zig");
const Notice = notices.Notice;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IDevice = D.ID3D12Device;
const IHeap = D.ID3D12DescriptorHeap;
const Handle = D.D3D12_CPU_DESCRIPTOR_HANDLE;
const HeapType = D.D3D12_DESCRIPTOR_HEAP_TYPE;
const Views = @This();

a: std.mem.Allocator,
makes: Makes = .{},

/// For `heaps`. Shared for each write of the game's, so none is halfway while `Swaps` writes.
lock: os.sync.RwLock = .{},

/// By where they start.
heaps: std.ArrayList(*Heap) = .empty,

/// Those shaders see.
visible: std.ArrayList(*Heap) = .empty,

/// How many notices there are.
watching: os.atomic.Value(u32) = .init(0),

clearing: notices.Clearing = .{},

const Makes = hook.Group(*Views, root.hooking, .{
    .CreateDescriptorHeap = Of(IDevice, "CreateDescriptorHeap", madeHeap),
    .CreateShaderResourceView = Around(IDevice, "CreateShaderResourceView", madeShown),
    .CreateUnorderedAccessView = Around(IDevice, "CreateUnorderedAccessView", madeUnordered),
    .CreateSamplerFeedbackUnorderedAccessView = Around(D.ID3D12Device8, "CreateSamplerFeedbackUnorderedAccessView", madeFeedback),
    .CreateRenderTargetView = Of(IDevice, "CreateRenderTargetView", madeView(.target)),
    .CreateDepthStencilView = Of(IDevice, "CreateDepthStencilView", madeView(.depth)),
    .CreateConstantBufferView = Around(IDevice, "CreateConstantBufferView", madeConstants),
    .CopyDescriptors = Around(IDevice, "CopyDescriptors", copied),
    .CopyDescriptorsSimple = Around(IDevice, "CopyDescriptorsSimple", copiedSimply),
});

fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("render " ++ @typeName(I) ++ name, *Views, FnOf(I, name), heard);
}

fn Around(comptime I: type, comptime name: []const u8, comptime around: anytype) type {
    return hook.Around("render " ++ @typeName(I) ++ name, *Views, FnOf(I, name), around);
}

fn FnOf(comptime I: type, comptime name: []const u8) type {
    return @typeInfo(@FieldType(I.VTable, name)).pointer.child;
}

pub const Kind = enum(u3) { none, shader, unordered, constants, target, depth };

/// What a descriptor shows. In one word, as any thread can change it while another reads.
pub const View = bitpack struct(u64) {
    /// 0 for none, or for a buffer an eighth of where it is on the GPU, as they're all a multiple of that.
    eighth: u44 = 0,

    /// The biggest it shows.
    level: u4 = 0,

    /// The first of an array it shows.
    layer: u11 = 0,

    kind: Kind = .none,

    /// A depth that's only tested against.
    is_read_only: bool = false,

    /// A target or depth that can have more than one layer.
    is_layered: bool = false,

    pub fn of(kind: Kind, it: usize) View {
        return .{ .eighth = @intCast(it >> 3), .kind = kind };
    }

    pub fn resource(v: View) usize {
        return @intCast(@as(u64, v.eighth) << 3);
    }
};

const Slot = os.atomic.Value(u64);

/// How much a guessed heap covers.
const page = 4096;

const Heap = struct {
    /// On nothing for a guessed one: part of a heap from before Wraith came.
    notice: Notice,

    of: *Views,
    device: usize,
    start: usize,

    /// 0 if shaders can't see it.
    gpu: u64,

    step: usize,
    slots: []Slot,

    /// As many as `slots`, once one shows a 2D texture.
    made_with: os.atomic.Value(?[*]Made) = .init(null),

    making: os.sync.Mutex = .{},

    fn end(h: *const Heap) usize {
        return h.start + h.step * h.slots.len;
    }

    /// It can be gone without a word, so it's never written to.
    pub fn isGuess(h: *const Heap) bool {
        return h.notice.handle == 0;
    }

    /// Frees it, once it's in no list.
    fn deinit(h: *Heap) void {
        const a = h.of.a;
        if (h.madeWith()) |all| a.free(all);
        a.free(h.slots);
        a.destroy(h);
    }

    pub fn madeWith(h: *const Heap) ?[]Made {
        return (h.made_with.load(.acquire) orelse return null)[0..h.slots.len];
    }

    fn roomForMade(h: *Heap) ?[]Made {
        if (h.madeWith()) |all| return all;
        h.making.lock();
        defer h.making.unlock();
        if (h.madeWith()) |all| return all;
        const all = h.of.a.alloc(Made, h.slots.len) catch return null;
        @memset(all, .{});
        h.made_with.store(all.ptr, .release);
        return all;
    }
};

pub fn enter(v: *Views) void {
    v.makes.enter(v);
}

/// Until `enter`, and forgets what it knows.
pub fn leave(v: *Views) void {
    _ = v.makes.leave();
    v.forget();
}

/// False if a call never left.
pub fn close(v: *Views) bool {
    if (!v.makes.close()) return false;
    v.forget();
    if (!notices.waitFor(&v.watching, "descriptor heaps")) return false;
    v.heaps.deinit(v.a);
    v.visible.deinit(v.a);
    return true;
}

fn forget(v: *Views) void {
    v.lock.lock();
    defer v.lock.unlock();
    v.clearing.begin();
    defer v.clearing.end();
    for (v.heaps.items) |h| if (h.isGuess()) h.deinit() else v.clearing.clear(@as(*IHeap, @ptrFromInt(h.notice.handle)));
    v.heaps.clearRetainingCapacity();
    v.visible.clearRetainingCapacity();
}

pub fn watch(v: *Views, device: *IDevice) void {
    inline for (Makes.names) |name| if (comptime @hasField(IDevice.VTable, name)) v.makes.find(v, name, @intFromPtr(@field(device.vtbl, name)));
    const newer = com.query(D.ID3D12Device8, device) orelse return;
    defer _ = newer.Release();
    v.makes.find(v, "CreateSamplerFeedbackUnorderedAccessView", @intFromPtr(newer.vtbl.CreateSamplerFeedbackUnorderedAccessView));
}

/// Null outside any heap that's known.
pub fn at(v: *Views, descriptor: usize) ?View {
    v.lock.lockShared();
    defer v.lock.unlockShared();
    const x = v.find(descriptor) orelse return null;
    return @bitCast(x.heap.slots[x.at].load(.monotonic));
}

/// Descriptors in a row.
pub const Run = struct {
    first: usize,
    step: usize,

    /// Until the end of its heap.
    count: usize,

    pub fn slot(r: Run, i: usize) ?usize {
        return if (i < r.count) r.first + i * r.step else null;
    }
};

/// From `descriptor` on.
pub fn runAt(v: *Views, descriptor: usize) ?Run {
    v.lock.lockShared();
    defer v.lock.unlockShared();
    const h = v.heapAt(descriptor) orelse return null;
    // Where a guessed one ends isn't known
    return .{ .first = descriptor, .step = h.step, .count = if (h.isGuess()) std.math.maxInt(usize) else (h.end() - descriptor) / h.step };
}

/// As `runAt`, by where shaders have it.
pub fn runOn(v: *Views, gpu: u64) ?Run {
    v.lock.lockShared();
    defer v.lock.unlockShared();
    for (v.visible.items) |h| if (gpu >= h.gpu and gpu < h.gpu + h.step * h.slots.len) {
        const i: usize = @intCast((gpu - h.gpu) / h.step);
        return .{ .first = h.start + i * h.step, .step = h.step, .count = h.slots.len - i };
    };
    return null;
}

/// Has each descriptor in `all` be the resource it shows, 0 for none.
pub fn resourcesAt(v: *Views, all: []u64) void {
    v.lock.lockShared();
    defer v.lock.unlockShared();
    for (all) |*x| {
        const place = v.find(@intCast(x.*)) orelse {
            x.* = 0;
            continue;
        };
        const view: View = @bitCast(place.heap.slots[place.at].load(.monotonic));
        x.* = view.resource();
    }
}

const Place = struct {
    heap: *Heap,
    at: usize,

    /// How many are `step` apart from here on.
    fn inRow(p: Place, step: usize) usize {
        return if (p.heap.step == step) p.heap.slots.len - p.at else 1;
    }
};

/// Null in a heap that isn't known. Under `lock`.
fn find(v: *Views, descriptor: usize) ?Place {
    const h = v.heapAt(descriptor) orelse return null;
    const from_start = descriptor - h.start;
    // Another heap's, beside a guessed one
    if (from_start % h.step != 0) return null;
    return .{ .heap = h, .at = from_start / h.step };
}

/// Under `lock`, shared.
fn put(v: *Views, descriptor: usize, view: View, made: ?Made) void {
    const to = v.find(descriptor) orelse return;
    to.heap.slots[to.at].store(@bitCast(view), .monotonic);
    const m = made orelse {
        if (to.heap.madeWith()) |all| all[to.at] = .{};
        return;
    };
    const all = to.heap.roomForMade() orelse return;
    all[to.at] = m;
    if (!to.heap.isGuess()) v.owner().swaps.follow(to.heap.device, descriptor, view, &all[to.at]);
}

/// What's from a heap that isn't known isn't either. Under `lock`, shared.
fn copy(v: *Views, step: usize, to_first: usize, from_first: usize, count: usize) void {
    var i: usize = 0;
    while (i < count) {
        const to = v.find(to_first + i * step) orelse {
            i += 1;
            continue;
        };
        const from = v.find(from_first + i * step);
        const n = @min(count - i, to.inRow(step), if (from) |f| f.inRow(step) else 1);
        v.copyRow(to, from, n);
        i += n;
    }
}

fn copyRow(v: *Views, to: Place, from: ?Place, count: usize) void {
    const slots = to.heap.slots[to.at..][0..count];
    const f = from orelse {
        for (slots) |*x| x.store(0, .monotonic);
        if (to.heap.madeWith()) |all| @memset(all[to.at..][0..count], .{});
        return;
    };
    for (slots, f.heap.slots[f.at..][0..count]) |*x, *y| x.store(y.load(.monotonic), .monotonic);
    // Ours goes along where it's shown, as the game has copied that
    const made = f.heap.madeWith() orelse {
        if (to.heap.madeWith()) |all| @memset(all[to.at..][0..count], .{});
        return;
    };
    const into = (to.heap.roomForMade() orelse return)[to.at..][0..count];
    @memmove(into, made[f.at..][0..count]);
    // Only the game's is in a guessed heap
    if (to.heap.isGuess() == f.heap.isGuess()) return;
    const swaps = &v.owner().swaps;
    for (into, slots, to.at..) |*m, *slot, i| {
        const descriptor = to.heap.start + i * to.heap.step;
        const view: View = @bitCast(slot.load(.monotonic));
        if (f.heap.isGuess()) {
            if (m.number != 0) swaps.follow(to.heap.device, descriptor, view, m);
        } else if (m.look.is_ours) swaps.putBack(to.heap.device, descriptor, view, m);
    }
}

/// `lock`, shared, with somewhere for all of `ranges`, which are the game's to write.
fn lockFor(v: *Views, device: *IDevice, kind: HeapType, ranges: Ranges) void {
    v.lock.lockShared();
    if (v.hasAll(ranges)) return;
    v.lock.unlockShared();
    const step = device.GetDescriptorHandleIncrementSize(kind);
    {
        v.lock.lock();
        defer v.lock.unlock();
        var r = ranges;
        while (r.left() != 0) : (r.done += 1) {
            const descriptor = r.now(step);
            if (v.heapAt(descriptor) == null) v.guess(@intFromPtr(device), step, descriptor) catch {};
        }
    }
    v.lock.lockShared();
}

fn hasAll(v: *Views, ranges: Ranges) bool {
    var r = ranges;
    while (true) {
        const n = r.left();
        if (n == 0) return true;
        const h = v.heapAt(r.now(0)) orelse return false;
        const first = r.now(h.step);
        const here = v.heapAt(first) orelse return false;
        r.done += @intCast(@min(n, (here.end() - first + here.step - 1) / here.step));
    }
}

/// Has the page around `descriptor` known, as far as nothing else is. Under `lock`.
fn guess(v: *Views, device: usize, step: usize, descriptor: usize) !void {
    const i = v.after(descriptor);
    const floor = @max(descriptor & ~@as(usize, page - 1), if (i == 0) 0 else v.heaps.items[i - 1].end());
    const start = descriptor - (descriptor - floor) / step * step;
    var count = std.math.divCeil(usize, (descriptor & ~@as(usize, page - 1)) + page - start, step) catch unreachable;
    if (i < v.heaps.items.len) count = @min(count, (v.heaps.items[i].start - start) / step);
    if (count != 0) _ = try v.addGuess(device, step, start, count);
}

fn addGuess(v: *Views, device: usize, step: usize, start: usize, count: usize) !*Heap {
    try v.heaps.ensureUnusedCapacity(v.a, 1);
    const h = try v.a.create(Heap);
    errdefer v.a.destroy(h);
    const slots = try v.a.alloc(Slot, count);
    @memset(slots, .init(0));
    h.* = .{ .notice = .{ .handle = 0, .gone = gone }, .of = v, .device = device, .start = start, .gpu = 0, .step = step, .slots = slots };
    v.heaps.insertAssumeCapacity(v.after(start), h);
    return h;
}

/// Puts `h` in place of what was guessed there. Under `lock`.
fn settle(v: *Views, h: *Heap, is_same: bool) !void {
    var i: usize = 0;
    while (i < v.heaps.items.len) {
        const g = v.heaps.items[i];
        if (!g.isGuess() or g.end() <= h.start or g.start >= h.end()) {
            i += 1;
            continue;
        }
        _ = v.heaps.orderedRemove(i);
        defer g.deinit();
        if (is_same) for (0..g.slots.len) |at_| {
            const descriptor = g.start + at_ * g.step;
            if (descriptor < h.start or descriptor >= h.end() or (descriptor - h.start) % h.step != 0) continue;
            move(.{ .heap = h, .at = (descriptor - h.start) / h.step }, .{ .heap = g, .at = at_ });
        };
        // Its ends can be of the heaps beside this one
        if (g.start < h.start) try v.keepPart(g, 0, (h.start - g.start) / g.step);
        if (g.end() > h.end()) try v.keepPart(g, @min(g.slots.len, (h.end() - g.start + g.step - 1) / g.step), g.slots.len);
    }
}

fn keepPart(v: *Views, g: *Heap, first: usize, last: usize) !void {
    if (first >= last) return;
    const part = try v.addGuess(g.device, g.step, g.start + first * g.step, last - first);
    for (first..last, 0..) |from, to| move(.{ .heap = part, .at = to }, .{ .heap = g, .at = from });
}

fn move(to: Place, from: Place) void {
    to.heap.slots[to.at].store(from.heap.slots[from.at].load(.monotonic), .monotonic);
    const made = from.heap.madeWith() orelse return;
    if (made[from.at].number != 0) if (to.heap.roomForMade()) |all| {
        all[to.at] = made[from.at];
    };
}

/// One that's set on a list, which can be from before Wraith came.
pub fn sawHeap(v: *Views, object: *IHeap) void {
    if (v.knows(object)) return;
    const desc = object.GetDesc();
    if (desc.Type == .D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER or !desc.Flags.D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE) return;
    var out: *anyopaque = undefined;
    if (!com.ok(object.GetDevice(@constCast(&IDevice.IID), &out))) return;
    const device: *IDevice = @ptrCast(@alignCast(out));
    defer _ = device.Release();
    v.add(device, object, desc, true) catch return;
    // What's replaced can be in it already
    v.owner().swaps.is_late.store(true, .release);
}

fn knows(v: *Views, object: *IHeap) bool {
    v.lock.lockShared();
    defer v.lock.unlockShared();
    return v.hasVisible(object);
}

fn hasVisible(v: *const Views, object: *IHeap) bool {
    for (v.visible.items) |h| if (h.notice.handle == @intFromPtr(object)) return true;
    return false;
}

fn madeHeap(v: *Views, a: anytype, hr: HRESULT) void {
    // Success with nowhere to put it only checks its arguments
    if (!com.ok(hr) or root.isOurs() or @intFromPtr(a[3]) == 0) return;
    const desc = a[1];
    if (desc.Type == .D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER or desc.NumDescriptors == 0) return;
    const object = com.query(IHeap, a[3].*) orelse return;
    defer _ = object.Release();
    v.add(@ptrCast(@alignCast(a[0])), object, desc.*, false) catch {};
}

/// `is_old` for one that's been written to since Wraith came, but was made before.
fn add(v: *Views, device: *IDevice, object: *IHeap, desc: D.D3D12_DESCRIPTOR_HEAP_DESC, is_old: bool) error{OutOfMemory}!void {
    const gpu = if (desc.Flags.D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE) object.GetGPUDescriptorHandleForHeapStart().ptr else 0;
    const slots = try v.a.alloc(Slot, desc.NumDescriptors);
    @memset(slots, .init(0));
    const h = v.a.create(Heap) catch |err| {
        v.a.free(slots);
        return err;
    };
    h.* = .{ .notice = .{ .handle = @intFromPtr(object), .gone = gone }, .of = v, .device = @intFromPtr(device), .start = object.GetCPUDescriptorHandleForHeapStart().ptr, .gpu = gpu, .step = device.GetDescriptorHandleIncrementSize(desc.Type), .slots = slots };
    _ = v.watching.fetchAdd(1, .acq_rel);
    defer _ = h.notice.Release();
    {
        v.lock.lock();
        defer v.lock.unlock();
        // Another thread's
        if (is_old and v.hasVisible(object)) return;
        try v.visible.ensureUnusedCapacity(v.a, 1);
        try v.settle(h, is_old);
        try v.heaps.insert(v.a, v.after(h.start), h);
        if (gpu != 0) v.visible.appendAssumeCapacity(h);
    }
    // It isn't known if it can't be told when it's freed
    _ = h.notice.put(object);
}

fn gone(n: *Notice) callconv(.c) void {
    const h: *Heap = @alignCast(@fieldParentPtr("notice", n));
    const v = h.of;
    if (!v.clearing.isHere()) {
        v.lock.lock();
        defer v.lock.unlock();
        if (std.mem.findScalar(*Heap, v.heaps.items, h)) |i| _ = v.heaps.orderedRemove(i);
        if (std.mem.findScalar(*Heap, v.visible.items, h)) |i| _ = v.visible.swapRemove(i);
    }
    h.deinit();
    _ = v.watching.fetchSub(1, .acq_rel);
}

fn madeView(comptime kind: Kind) fn (*Views, anytype, void) void {
    return struct {
        fn heard(v: *Views, a: anytype, _: void) void {
            if (root.isOurs()) return;
            v.lockFor(a[0], if (kind == .target) .D3D12_DESCRIPTOR_HEAP_TYPE_RTV else .D3D12_DESCRIPTOR_HEAP_TYPE_DSV, .one(&a[a.len - 1]));
            defer v.lock.unlockShared();
            v.put(a[a.len - 1].ptr, viewOf(kind, a[1], a[a.len - 2]), null);
        }
    }.heard;
}

fn viewOf(kind: Kind, resource: ?*D.ID3D12Resource, desc: anytype) View {
    var v: View = .of(kind, @intFromPtr(resource));
    const d = desc orelse {
        v.is_layered = kind == .target or kind == .depth;
        return v;
    };
    v.level = levelOf(d);
    v.layer = layerOf(d);
    if (kind == .target or kind == .depth) inline for (.{ "Texture2DArray", "Texture2DMSArray" }) |name| {
        if (isShown(d.ViewDimension, name)) v.is_layered = @field(d.Anonymous, name).ArraySize != 1;
    };
    if (@hasField(@TypeOf(d.*), "Flags")) if (@hasField(@TypeOf(d.Flags), "D3D12_DSV_FLAG_READ_ONLY_DEPTH")) {
        v.is_read_only = d.Flags.D3D12_DSV_FLAG_READ_ONLY_DEPTH;
    };
    return v;
}

/// Hooks in what it calls take it for ours, and don't wait for the lock again.
fn call(original: anytype, a: anytype) void {
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    @call(.auto, original, a);
}

/// Where it goes is `a`'s last.
fn write(v: *Views, original: anytype, a: anytype, view: View, made: ?Made) void {
    v.lockFor(@ptrCast(a[0]), .D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, .one(&a[a.len - 1]));
    defer v.lock.unlockShared();
    call(original, a);
    v.put(a[a.len - 1].ptr, view, made);
}

fn madeShown(v: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    v.write(original, a, viewOf(.shader, a[1], a[2]), v.madeOf(a[1], a[2]));
}

/// Null for anything but a 2D texture that can be replaced.
fn madeOf(v: *Views, resource: ?*D.ID3D12Resource, desc: ?*const D.D3D12_SHADER_RESOURCE_VIEW_DESC) ?Made {
    const it = resource orelse return null;
    if (desc) |x| if (x.ViewDimension == .D3D12_SRV_DIMENSION_BUFFER) return null;
    const d = v.owner();
    d.seeTexture(it);
    if (desc) |x| switch (x.ViewDimension) {
        .D3D12_SRV_DIMENSION_TEXTURECUBE, .D3D12_SRV_DIMENSION_TEXTURECUBEARRAY => d.seen.isCube(@intFromPtr(it)),
        else => {},
    };
    const number = d.seen.numberOf(@intFromPtr(it));
    return if (number == 0) null else .of(number, desc);
}

fn madeUnordered(v: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    v.write(original, a, viewOf(.unordered, a[1], a[3]), null);
}

fn madeFeedback(v: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    v.write(original, a, .of(.unordered, @intFromPtr(@as(?*D.ID3D12Resource, a[2]))), null);
}

fn owner(v: *Views) *D3D12 {
    return @alignCast(@fieldParentPtr("views", v));
}

/// The biggest level a view of any kind shows. Buffers and multisampled ones have one.
fn levelOf(d: anytype) u4 {
    const Kinds = @TypeOf(d.Anonymous);
    inline for (.{ "Texture1D", "Texture1DArray", "Texture2D", "Texture2DArray", "Texture3D", "TextureCube", "TextureCubeArray" }) |name| {
        if (comptime !@hasField(Kinds, name)) continue;
        if (isShown(d.ViewDimension, name)) {
            const view = &@field(d.Anonymous, name);
            const level = if (@hasField(@TypeOf(view.*), "MipSlice")) view.MipSlice else view.MostDetailedMip;
            return @intCast(@min(level, std.math.maxInt(u4)));
        }
    }
    return 0;
}

fn layerOf(d: anytype) u11 {
    const Kinds = @TypeOf(d.Anonymous);
    inline for (.{ "Texture1DArray", "Texture2DArray", "Texture2DMSArray" }) |name| {
        if (comptime !@hasField(Kinds, name)) continue;
        if (isShown(d.ViewDimension, name)) return @intCast(@min(@field(d.Anonymous, name).FirstArraySlice, std.math.maxInt(u11)));
    }
    return 0;
}

/// Whether `dimension` is the one named like `Texture2D`.
fn isShown(dimension: anytype, comptime name: []const u8) bool {
    const E = @TypeOf(dimension);
    inline for (@typeInfo(E).@"enum".field_names) |f| {
        const start = comptime std.mem.find(u8, f, "DIMENSION_").? + "DIMENSION_".len;
        if (comptime std.ascii.eqlIgnoreCase(f[start..], name)) return dimension == @field(E, f);
    }
    return false;
}

fn madeConstants(v: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    v.write(original, a, .{ .kind = .constants }, null);
}

fn copiedSimply(v: *Views, original: anytype, a: anytype) void {
    if (root.isOurs() or a[4] == .D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER) return @call(.auto, original, a);
    const count = [_]u32{a[1]};
    v.lockFor(a[0], a[4], .init(1, @ptrCast(&a[2]), &count));
    defer v.lock.unlockShared();
    call(original, a);
    v.copy(a[0].GetDescriptorHandleIncrementSize(a[4]), a[2].ptr, a[3].ptr, a[1]);
}

/// Ranges, which end in different places on each side. No sizes is one each.
fn copied(v: *Views, original: anytype, a: anytype) void {
    if (root.isOurs() or a[7] == .D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER) return @call(.auto, original, a);
    var to: Ranges = .init(a[1], @ptrCast(a[2]), @ptrCast(a[3]));
    v.lockFor(a[0], a[7], to);
    defer v.lock.unlockShared();
    call(original, a);
    const step = a[0].GetDescriptorHandleIncrementSize(a[7]);
    var source: Ranges = .init(a[4], @ptrCast(a[5]), @ptrCast(a[6]));
    while (to.left() != 0 and source.left() != 0) {
        const n = @min(to.left(), source.left());
        v.copy(step, to.now(step), source.now(step), n);
        to.done += n;
        source.done += n;
    }
}

/// Under `lock`.
fn heapAt(v: *Views, descriptor: usize) ?*Heap {
    const i = v.after(descriptor);
    if (i == 0) return null;
    const h = v.heaps.items[i - 1];
    return if (descriptor < h.end()) h else null;
}

/// The place of the first heap that starts after `descriptor`. Under `lock`.
fn after(v: *Views, descriptor: usize) usize {
    return std.sort.upperBound(*Heap, v.heaps.items, descriptor, struct {
        fn order(start: usize, h: *Heap) std.math.Order {
            return std.math.order(start, h.start);
        }
    }.order);
}

const Ranges = struct {
    starts: []const Handle,
    sizes: ?[*]const u32,
    at: usize = 0,

    /// Of the range at `at`.
    done: u32 = 0,

    fn init(count: u32, starts: [*]const Handle, sizes: ?[*]const u32) Ranges {
        return .{ .starts = starts[0..count], .sizes = sizes };
    }

    fn one(start: *const Handle) Ranges {
        return .{ .starts = start[0..1], .sizes = null };
    }

    fn left(r: *Ranges) u32 {
        while (r.at < r.starts.len) : ({
            r.at += 1;
            r.done = 0;
        }) {
            const size = if (r.sizes) |s| s[r.at] else 1;
            if (size > r.done) return size - r.done;
        }
        return 0;
    }

    fn now(r: *const Ranges, step: usize) usize {
        return r.starts[r.at].ptr + r.done * step;
    }
};
