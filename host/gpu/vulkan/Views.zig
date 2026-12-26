//! The game's Vulkan image views, and which each descriptor shows.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Replaced = @import("../Replaced.zig");
const Textures = @import("../Textures.zig");
const Vulkan = @import("Vulkan.zig");
const W = @import("wraith").Wraith;

const Views = @This();
const Device = gpu.vulkan.Device;
const handleOf = Vulkan.handleOf;
const slice = Vulkan.slice;

const log = std.log.scoped(.render);

/// Frames until the GPU can't be using what's been taken out.
const frames_in_flight = 8;

/// The longest wait for the game's queue, in milliseconds.
const patience = 1000;

a: std.mem.Allocator,
makes: Makes = .{},

/// For the sets and pools. Shared for each write of the game's, so none is halfway while theirs are changed.
lock: os.sync.RwLock = .{},

sets: std.hash_map.Auto(u64, Set) = .empty,

/// The sets of each pool.
pools: std.hash_map.Auto(u64, std.ArrayList(u64)) = .empty,

/// Emptied, for the next sets.
spare: std.ArrayList(*Slots) = .empty,

/// For what follows. Taken after `lock`.
made_lock: os.sync.RwLock = .{},

views: std.hash_map.Auto(u64, View) = .empty,

/// Of the last view that was made.
last_id: u64 = 0,

templates: std.hash_map.Auto(u64, Template) = .empty,

/// What had one of these can't be written again.
gone_samplers: std.hash_map.Auto(u64, void) = .empty,

is_off: os.atomic.Value(bool) = .init(false),

/// The one the game shows frames with.
device: os.atomic.Value(usize) = .init(0),

/// Its functions. Under `lock`.
fns: Vk.Device = undefined,

/// Held in `step` and by what ends it, for what follows.
turn: os.sync.Mutex = .{},

/// Ours, once something's been replaced.
on: ?*Device = null,

/// `Replaced.changes`, as of what's shown.
applied: u32 = 0,

frame: os.atomic.Value(u32) = .init(0),

/// Ours that aren't shown any more.
leaving: std.ArrayList(*Ours) = .empty,

leaving_lock: os.sync.Mutex = .{},

const Makes = hook.Group(*Views, root.hooking, .{
    .vkCreateImageView = Heard("vkCreateImageView", madeView),
    .vkDestroyImageView = Around("vkDestroyImageView", goneView),
    .vkCreateDescriptorUpdateTemplate = Heard("vkCreateDescriptorUpdateTemplate", madeTemplate),
    .vkDestroyDescriptorUpdateTemplate = Around("vkDestroyDescriptorUpdateTemplate", goneTemplate),
    .vkCreateSampler = Heard("vkCreateSampler", madeSampler),
    .vkDestroySampler = Around("vkDestroySampler", goneSampler),
    .vkAllocateDescriptorSets = Heard("vkAllocateDescriptorSets", madeSets),
    .vkFreeDescriptorSets = Around("vkFreeDescriptorSets", goneSets),
    .vkResetDescriptorPool = Around("vkResetDescriptorPool", emptied),
    .vkDestroyDescriptorPool = Around("vkDestroyDescriptorPool", gonePool),
    .vkUpdateDescriptorSets = Around("vkUpdateDescriptorSets", updated),
    .vkUpdateDescriptorSetWithTemplate = Around("vkUpdateDescriptorSetWithTemplate", updatedByTemplate),
    .vkCmdPushDescriptorSet = Around("vkCmdPushDescriptorSet", pushed),
    .vkCmdPushDescriptorSet2 = Around("vkCmdPushDescriptorSet2", pushed2),
    .vkCmdPushDescriptorSetWithTemplate = Around("vkCmdPushDescriptorSetWithTemplate", pushedByTemplate),
    .vkCmdPushDescriptorSetWithTemplate2 = Around("vkCmdPushDescriptorSetWithTemplate2", pushedByTemplate2),
});

fn Heard(comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("views " ++ name, *Views, Vulkan.Of(name), heard);
}

fn Around(comptime name: []const u8, comptime around: anytype) type {
    return hook.Around("views " ++ name, *Views, Vulkan.Of(name), around);
}

/// What the game sees a texture through.
pub const View = struct {
    device: usize,
    image: u64,
    range: Vk.VkImageSubresourceRange,
    format: Vk.VkFormat,

    /// The texture's `Textures.numberOf`, as another can be made with its handle.
    number: u64,

    /// Another view with its handle has another.
    id: u64,

    /// Null for one of a texture that can't be replaced.
    look: ?Look,
};

/// How a texture's read.
const Look = struct {
    is_array: bool,
    srgb: bool,
    channels: Vk.VkComponentMapping,
};

/// Where a descriptor is in its set.
pub const Place = struct { binding: u32, element: u32 };

/// What one descriptor shows, small as games have many. A `handle` of 0 for anything but a view.
const Slot = struct {
    handle: u64 = 0,

    /// The view's.
    id: u64 = 0,

    sampler: Vk.VkSampler = undefined,
    layout: Vk.VkImageLayout = undefined,
    kind: Vk.VkDescriptorType = undefined,

    /// Our view, or 0 while it's theirs.
    shown: u64 = 0,
};

const Slots = struct {
    /// Room for more than this isn't used again, as emptying it takes too long.
    const most_spare = 256;

    /// The game can write several parts of a set at once.
    lock: os.sync.Mutex = .{},

    all: std.hash_map.Auto(Place, Slot) = .empty,
};

const Set = struct {
    device: usize,
    pool: u64,

    /// Where it is in its pool's.
    at: usize,

    slots: *Slots,
};

const Template = struct {
    entries: []const Vk.VkDescriptorUpdateTemplateEntry,

    /// Only for one that's pushed.
    point: Vk.VkPipelineBindPoint,
};

/// A texture in place of the game's.
const Ours = struct {
    of: *Views,
    device: usize,
    image: gpu.vulkan.Image,
    format: gpu.Format,
    levels: u32,

    /// For its views.
    lock: os.sync.Mutex = .{},

    /// 0 for one that can't be made.
    views: std.ArrayList(struct { look: Look, view: u64 }) = .empty,

    /// When it was taken out.
    frame: u32 = 0,

    /// 0 if there can't be one. Under `Views.lock`.
    fn viewOf(o: *Ours, look: Look) u64 {
        o.lock.lock();
        defer o.lock.unlock();
        for (o.views.items) |v| if (std.meta.eql(v.look, look)) return v.view;
        o.views.ensureUnusedCapacity(o.of.a, 1) catch return 0;
        var info: Vk.VkImageViewCreateInfo = .{
            .image = o.image.image,
            .viewType = if (look.is_array) .VK_IMAGE_VIEW_TYPE_2D_ARRAY else .VK_IMAGE_VIEW_TYPE_2D,
            .format = @fromBackingInt(@intCast(gpu.withSrgb(o.format, look.srgb).toVulkan().?)),
            .components = look.channels,
            .subresourceRange = .{ .aspectMask = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true }, .levelCount = o.levels, .layerCount = 1 },
        };
        var out: Vk.VkImageView = undefined;
        const result = o.of.fns.vkCreateImageView(@fromBackingInt(@bitCast(o.device)), &info, null, &out);
        if (result != .VK_SUCCESS) log.warn("can't make a view of what replaces a texture: {d}", .{@backingInt(result)});
        const view = if (result == .VK_SUCCESS) handleOf(out) else 0;
        o.views.appendAssumeCapacity(.{ .look = look, .view = view });
        return view;
    }

    /// Only while its device is there. Under `turn`.
    fn free(o: *Ours) void {
        const on = o.of.on orelse return;
        for (o.views.items) |v| on.fns.vkDestroyImageView(on.device, @fromBackingInt(@intCast(v.view)), null);
        o.image.deinit(on);
    }

    fn destroy(o: *Ours) void {
        const a = o.of.a;
        o.views.deinit(a);
        a.destroy(o);
    }
};

fn of(d: *Views) *Vulkan {
    return @alignCast(@fieldParentPtr("views", d));
}

fn seen(d: *Views) *Textures {
    return &d.of().seen;
}

pub fn watch(d: *Views, device: Vk.VkDevice) void {
    Vulkan.findOn(device, &d.makes, d);
}

pub fn enter(d: *Views) void {
    d.is_off.store(false, .release);
    d.makes.enter(d);
}

/// Each frame, on the thread that shows it.
pub fn step(d: *Views, handles: W.VulkanDevice) void {
    if (d.is_off.load(.acquire)) return;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    d.turn.lock();
    defer d.turn.unlock();
    const frame = d.frame.fetchAdd(1, .monotonic) + 1;
    const replaced = &d.seen().replaced;
    if (d.device.load(.acquire) != handles.device) d.meet(handles.device);
    const changes = replaced.changes.load(.acquire);
    if (changes != d.applied) {
        d.applied = changes;
        d.change(handles);
    }
    replaced.sweep(true);
    d.free(frame);
    if (replaced.isAny() or replaced.changes.load(.acquire) != d.applied) return;
    if (d.leaving.items.len == 0) d.letGo();
}

/// Makes what isn't yet, and shows what's newest. Under `turn`.
fn change(d: *Views, handles: W.VulkanDevice) void {
    const replaced = &d.seen().replaced;
    if (d.on == null and !replaced.isAny()) return;
    if (d.on == null) d.on = Device.create(d.a, handles) catch |err| return log.warn("can't replace the game's textures: {t}", .{err});
    // Only here, as it takes the queue
    while (replaced.nextUnmade()) |one| {
        defer one.release();
        _ = one.object(false, d, make);
    }
    // Before the lock, as the queue can be waiting for something the game's yet to do
    d.on.?.finish(patience) catch |err| log.debug("the game's queue is still busy as its textures change: {t}", .{err});
    d.apply();
}

/// Under `turn`.
fn letGo(d: *Views) void {
    if (d.on) |on| on.release();
    d.on = null;
}

/// Another device shows frames now. Under `turn`.
fn meet(d: *Views, device: usize) void {
    {
        d.lock.lock();
        defer d.lock.unlock();
        d.fns = .load(@fromBackingInt(@bitCast(device)));
        d.device.store(device, .release);
    }
    const replaced = &d.seen().replaced;
    // The last one's can still be in use
    replaced.letGo(true);
    d.drop();
    d.letGo();
    d.applied = replaced.changes.load(.acquire) -% 1;
}

/// Those of `device`, or all.
fn forgetSets(d: *Views, device: ?usize) void {
    d.lock.lock();
    defer d.lock.unlock();
    var pools = d.pools.valueIterator();
    while (pools.next()) |all| {
        if (all.items.len == 0) continue;
        if (device) |x| if (d.sets.get(all.items[0]).?.device != x) continue;
        d.empty(all);
    }
}

/// Has each show what's newest.
fn apply(d: *Views) void {
    d.lock.lock();
    defer d.lock.unlock();
    var sets = d.sets.iterator();
    while (sets.next()) |set| {
        if (set.value_ptr.device != d.device.load(.acquire)) continue;
        var slots = set.value_ptr.slots.all.iterator();
        while (slots.next()) |slot| d.show(set.key_ptr.*, slot.key_ptr.*, slot.value_ptr);
    }
}

/// Frees those of ours unused for long enough, or all at `null`. Under `turn`.
fn free(d: *Views, frame: ?u32) void {
    d.leaving_lock.lock();
    defer d.leaving_lock.unlock();
    var i: usize = 0;
    while (i < d.leaving.items.len) {
        const one = d.leaving.items[i];
        if (frame) |now| if (now -% one.frame < frames_in_flight) {
            i += 1;
            continue;
        };
        one.free();
        one.destroy();
        _ = d.leaving.swapRemove(i);
    }
}

/// Leaves what's ours to go with its device.
fn drop(d: *Views) void {
    d.leaving_lock.lock();
    defer d.leaving_lock.unlock();
    for (d.leaving.items) |one| one.destroy();
    d.leaving.clearRetainingCapacity();
}

/// Puts the game's back until `enter`, and forgets what it knows.
pub fn leave(d: *Views) void {
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    d.turn.lock();
    defer d.turn.unlock();
    d.is_off.store(true, .release);
    if (d.device.load(.acquire) != 0) d.apply();
    _ = d.makes.leave();
    d.forgetSets(null);
    // The game can still be drawing with them
    d.seen().replaced.letGo(true);
    d.drop();
    d.letGo();
    d.device.store(0, .release);
    d.made_lock.lock();
    defer d.made_lock.unlock();
    var templates = d.templates.valueIterator();
    while (templates.next()) |t| d.a.free(t.entries);
    d.templates.clearRetainingCapacity();
    d.views.clearRetainingCapacity();
    d.gone_samplers.clearRetainingCapacity();
}

/// False if a call never left, and then nothing's freed.
pub fn close(d: *Views) bool {
    const a = d.a;
    d.leave();
    if (!d.makes.close()) return false;
    d.leaving.deinit(a);
    d.sets.deinit(a);
    var pools = d.pools.valueIterator();
    while (pools.next()) |all| all.deinit(a);
    d.pools.deinit(a);
    for (d.spare.items) |slots| {
        slots.all.deinit(a);
        a.destroy(slots);
    }
    d.spare.deinit(a);
    d.templates.deinit(a);
    d.views.deinit(a);
    d.gone_samplers.deinit(a);
    return true;
}

pub fn viewAt(d: *Views, view: u64) ?View {
    d.made_lock.lockShared();
    defer d.made_lock.unlockShared();
    return d.views.get(view);
}

/// Hooks in what it calls take it for ours, and don't wait for a lock again.
fn call(original: anytype, a: anytype) void {
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    @call(.auto, original, a);
}

// Views, samplers and templates

fn madeView(d: *Views, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    const info = a[1].?;
    const look = lookOf(info);
    const number = if (look == null) 0 else d.seen().numberOf(handleOf(info.image));
    if (info.viewType == .VK_IMAGE_VIEW_TYPE_CUBE or info.viewType == .VK_IMAGE_VIEW_TYPE_CUBE_ARRAY) d.seen().isCube(handleOf(info.image));
    d.made_lock.lock();
    defer d.made_lock.unlock();
    d.last_id += 1;
    d.views.put(d.a, handleOf(a[3].?.*), .{
        .device = @backingInt(a[0]),
        .image = handleOf(info.image),
        .range = info.subresourceRange,
        .format = info.format,
        .number = number,
        .id = d.last_id,
        .look = if (number == 0) null else look,
    }) catch log.warn("out of memory to follow a view", .{});
}

/// Null for one that ours can't be read as.
fn lookOf(info: *const Vk.VkImageViewCreateInfo) ?Look {
    const is_array = switch (info.viewType) {
        .VK_IMAGE_VIEW_TYPE_2D => false,
        .VK_IMAGE_VIEW_TYPE_2D_ARRAY => true,
        else => return null,
    };
    // A video's, whose sampler would convert ours too
    if (Vulkan.chained(Vk.VkSamplerYcbcrConversionInfo, info.pNext) != null) return null;
    const format = gpu.Format.fromVulkan(@intCast(@backingInt(info.format)));
    return .{ .is_array = is_array, .srgb = if (format) |f| f.isSrgb() else false, .channels = info.components };
}

/// Known as gone first, as another can have its handle right after.
fn goneView(d: *Views, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        d.made_lock.lock();
        defer d.made_lock.unlock();
        _ = d.views.remove(handleOf(a[1]));
    }
    @call(.auto, original, a);
}

fn madeSampler(d: *Views, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    d.made_lock.lock();
    defer d.made_lock.unlock();
    _ = d.gone_samplers.remove(handleOf(a[3].?.*));
}

fn goneSampler(d: *Views, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        d.made_lock.lock();
        defer d.made_lock.unlock();
        d.gone_samplers.put(d.a, handleOf(a[1]), {}) catch log.warn("out of memory to follow a sampler", .{});
    }
    @call(.auto, original, a);
}

fn madeTemplate(d: *Views, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    const info = a[1].?;
    const entries = slice(Vk.VkDescriptorUpdateTemplateEntry, info.pDescriptorUpdateEntries, info.descriptorUpdateEntryCount);
    d.know(handleOf(a[3].?.*), entries, info.pipelineBindPoint) catch log.warn("out of memory to follow a descriptor template", .{});
}

fn know(d: *Views, handle: u64, entries: []const Vk.VkDescriptorUpdateTemplateEntry, point: Vk.VkPipelineBindPoint) error{OutOfMemory}!void {
    const a = d.a;
    const copy = try a.dupe(Vk.VkDescriptorUpdateTemplateEntry, entries);
    errdefer a.free(copy);
    d.made_lock.lock();
    defer d.made_lock.unlock();
    if (try d.templates.fetchPut(a, handle, .{ .entries = copy, .point = point })) |old| a.free(old.value.entries);
}

fn goneTemplate(d: *Views, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        d.made_lock.lock();
        defer d.made_lock.unlock();
        if (d.templates.fetchRemove(handleOf(a[1]))) |old| d.a.free(old.value.entries);
    }
    @call(.auto, original, a);
}

/// The game's done with `device`, so ours go before it does.
pub fn goneDevice(d: *Views, device: usize) void {
    d.forgetSets(device);
    if (d.device.load(.acquire) == device) {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        d.turn.lock();
        defer d.turn.unlock();
        if (d.on) |on| _ = on.settle();
        d.seen().replaced.letGo(true);
        d.free(null);
        d.letGo();
        d.device.store(0, .release);
    }
    d.made_lock.lock();
    defer d.made_lock.unlock();
    Vulkan.forgetOf(&d.views, device);
}

// Sets

fn madeSets(d: *Views, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    const info = a[1].?;
    d.lock.lock();
    defer d.lock.unlock();
    for (slice(Vk.VkDescriptorSet, a[2], info.descriptorSetCount)) |set| {
        d.add(@backingInt(a[0]), handleOf(info.descriptorPool), handleOf(set)) catch log.warn("out of memory to follow a descriptor set", .{});
    }
}

/// Under `lock`.
fn add(d: *Views, device: usize, pool: u64, set: u64) error{OutOfMemory}!void {
    const a = d.a;
    d.remove(set);
    const entry = try d.pools.getOrPut(a, pool);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
    try entry.value_ptr.ensureUnusedCapacity(a, 1);
    try d.sets.ensureUnusedCapacity(a, 1);
    // Room for all of them to come back, which can't fail
    try d.spare.ensureTotalCapacity(a, d.sets.count() + d.spare.items.len + 1);
    const slots = d.spare.pop() orelse blk: {
        const new = try a.create(Slots);
        new.* = .{};
        break :blk new;
    };
    d.sets.putAssumeCapacity(set, .{ .device = device, .pool = pool, .at = entry.value_ptr.items.len, .slots = slots });
    entry.value_ptr.appendAssumeCapacity(set);
}

/// Under `lock`.
fn remove(d: *Views, set: u64) void {
    const old = (d.sets.fetchRemove(set) orelse return).value;
    d.giveBack(old.slots);
    const all = d.pools.getPtr(old.pool).?;
    _ = all.swapRemove(old.at);
    if (old.at < all.items.len) d.sets.getPtr(all.items[old.at]).?.at = old.at;
}

/// Under `lock`.
fn empty(d: *Views, pool: *std.ArrayList(u64)) void {
    for (pool.items) |set| d.giveBack(d.sets.fetchRemove(set).?.value.slots);
    pool.clearRetainingCapacity();
}

fn giveBack(d: *Views, slots: *Slots) void {
    if (slots.all.capacity() > Slots.most_spare) slots.all.clearAndFree(d.a) else slots.all.clearRetainingCapacity();
    d.spare.appendAssumeCapacity(slots);
}

/// Known as gone first, as others can have their handles right after.
fn goneSets(d: *Views, original: anytype, a: anytype) Vk.VkResult {
    if (!root.isOurs()) {
        d.lock.lock();
        defer d.lock.unlock();
        for (slice(Vk.VkDescriptorSet, a[3], a[2])) |set| d.remove(handleOf(set));
    }
    return @call(.auto, original, a);
}

fn emptied(d: *Views, original: anytype, a: anytype) Vk.VkResult {
    if (!root.isOurs()) {
        d.lock.lock();
        defer d.lock.unlock();
        if (d.pools.getPtr(handleOf(a[1]))) |all| d.empty(all);
    }
    return @call(.auto, original, a);
}

fn gonePool(d: *Views, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        d.lock.lock();
        defer d.lock.unlock();
        if (d.pools.fetchRemove(handleOf(a[1]))) |old| {
            var all = old.value;
            d.empty(&all);
            all.deinit(d.a);
        }
    }
    @call(.auto, original, a);
}

// The game's writes

/// Descriptors written in a row.
const Write = struct {
    at: Place,
    count: u32,
    kind: Vk.VkDescriptorType,

    /// A `VkDescriptorImageInfo` every `stride`, if it's of images.
    infos: ?[*]const u8,

    stride: usize,

    fn of(w: *const Vk.VkWriteDescriptorSet) Write {
        return .{ .at = .{ .binding = w.dstBinding, .element = w.dstArrayElement }, .count = w.descriptorCount, .kind = w.descriptorType, .infos = @ptrCast(w.pImageInfo), .stride = @sizeOf(Vk.VkDescriptorImageInfo) };
    }

    fn ofEntry(e: *const Vk.VkDescriptorUpdateTemplateEntry, data: ?*anyopaque) Write {
        const bytes: ?[*]const u8 = @ptrCast(data);
        return .{ .at = .{ .binding = e.dstBinding, .element = e.dstArrayElement }, .count = e.descriptorCount, .kind = e.descriptorType, .infos = if (bytes) |b| b + e.offset else null, .stride = e.stride };
    }

    fn hasImages(w: *const Write) bool {
        return isRead(w.kind) or w.kind == .VK_DESCRIPTOR_TYPE_STORAGE_IMAGE or w.kind == .VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT;
    }

    fn placeOf(w: *const Write, i: u32) Place {
        return .{ .binding = w.at.binding, .element = w.at.element + i };
    }

    /// Nothing for what isn't one of the game's views.
    fn slotOf(w: *const Write, d: *Views, i: u32) Slot {
        const infos = w.infos orelse return .{};
        if (!w.hasImages()) return .{};
        const info: *align(1) const Vk.VkDescriptorImageInfo = @ptrCast(infos + i * w.stride);
        const handle = handleOf(info.imageView);
        d.made_lock.lockShared();
        defer d.made_lock.unlockShared();
        const view = d.views.getPtr(handle) orelse return .{};
        return .{ .handle = handle, .id = view.id, .sampler = info.sampler, .layout = info.imageLayout, .kind = w.kind };
    }
};

/// Ours can be in place of one of these.
fn isRead(kind: Vk.VkDescriptorType) bool {
    return kind == .VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER or kind == .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
}

fn updated(d: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    d.lock.lockShared();
    defer d.lock.unlockShared();
    call(original, a);
    for (slice(Vk.VkWriteDescriptorSet, a[2], a[1])) |*w| if (d.sets.get(handleOf(w.dstSet))) |set| d.record(handleOf(w.dstSet), set.slots, .of(w));
    for (slice(Vk.VkCopyDescriptorSet, a[4], a[3])) |*c| d.move(c);
}

fn updatedByTemplate(d: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    d.lock.lockShared();
    defer d.lock.unlockShared();
    call(original, a);
    const set = d.sets.get(handleOf(a[1])) orelse return;
    if (d.templateOf(a[2])) |t| {
        for (t.entries) |*e| d.record(handleOf(a[1]), set.slots, .ofEntry(e, a[3]));
        return;
    }
    // One from before Wraith came, so what it wrote isn't known
    set.slots.lock.lock();
    defer set.slots.lock.unlock();
    set.slots.all.clearRetainingCapacity();
}

/// Valid while the game uses it.
fn templateOf(d: *Views, template: Vk.VkDescriptorUpdateTemplate) ?Template {
    d.made_lock.lockShared();
    defer d.made_lock.unlockShared();
    return d.templates.get(handleOf(template));
}

/// Under `lock`.
fn record(d: *Views, set: u64, slots: *Slots, w: Write) void {
    // Its count is of bytes
    if (w.kind == .VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK) return;
    slots.lock.lock();
    defer slots.lock.unlock();
    if (!w.hasImages() and slots.all.count() == 0) return;
    for (0..w.count) |i| d.put(set, slots, w.placeOf(@intCast(i)), w.slotOf(d, @intCast(i)));
}

/// Under `lock` and the slots'.
fn put(d: *Views, set: u64, slots: *Slots, place: Place, now: Slot) void {
    if (now.handle == 0) {
        if (slots.all.getPtr(place)) |slot| slot.* = .{};
        return;
    }
    const entry = slots.all.getOrPut(d.a, place) catch return log.warn("out of memory to follow a descriptor", .{});
    entry.value_ptr.* = now;
    d.show(set, place, entry.value_ptr);
}

/// What's shown goes with the rest, as the game has copied that. Under `lock`.
fn move(d: *Views, c: *const Vk.VkCopyDescriptorSet) void {
    const to = d.sets.get(handleOf(c.dstSet)) orelse return;
    const from = d.sets.get(handleOf(c.srcSet));
    for (0..c.descriptorCount) |n| {
        const i: u32 = @intCast(n);
        const slot: Slot = if (from) |f| blk: {
            f.slots.lock.lock();
            defer f.slots.lock.unlock();
            break :blk f.slots.all.get(.{ .binding = c.srcBinding, .element = c.srcArrayElement + i }) orelse .{};
        } else .{};
        to.slots.lock.lock();
        defer to.slots.lock.unlock();
        d.put(handleOf(c.dstSet), to.slots, .{ .binding = c.dstBinding, .element = c.dstArrayElement + i }, slot);
    }
}

// What a command buffer is given with no set

/// Where it goes.
const To = struct {
    commands: Vk.VkCommandBuffer,
    point: Vk.VkPipelineBindPoint,
    layout: Vk.VkPipelineLayout,
    set: u32,
};

fn pushed(d: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    call(original, a);
    const to: To = .{ .commands = a[0], .point = a[1], .layout = a[2], .set = a[3] };
    const writes = slice(Vk.VkWriteDescriptorSet, a[5], a[4]);
    d.of().uses.gave(to.commands, to.point, to.layout, to.set, writes);
    for (writes) |*w| d.pushOurs(to, .of(w));
}

fn pushed2(d: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    call(original, a);
    const info = a[1].?;
    for ([_]Vk.VkPipelineBindPoint{ .VK_PIPELINE_BIND_POINT_GRAPHICS, .VK_PIPELINE_BIND_POINT_COMPUTE, .VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR }) |point| {
        if (!isFor(info.stageFlags, point)) continue;
        const writes = slice(Vk.VkWriteDescriptorSet, info.pDescriptorWrites, info.descriptorWriteCount);
        d.of().uses.gave(a[0], point, info.layout, info.set, writes);
        for (writes) |*w| d.pushOurs(.{ .commands = a[0], .point = point, .layout = info.layout, .set = info.set }, .of(w));
    }
}

pub fn isFor(stages: Vk.VkShaderStageFlags, point: Vk.VkPipelineBindPoint) bool {
    const compute: u32 = @bitCast(Vk.VkShaderStageFlags{ .VK_SHADER_STAGE_COMPUTE_BIT = true });
    const rays: u32 = @bitCast(Vk.VkShaderStageFlags{
        .VK_SHADER_STAGE_RAYGEN_BIT_KHR = true,
        .VK_SHADER_STAGE_ANY_HIT_BIT_KHR = true,
        .VK_SHADER_STAGE_CLOSEST_HIT_BIT_KHR = true,
        .VK_SHADER_STAGE_MISS_BIT_KHR = true,
        .VK_SHADER_STAGE_INTERSECTION_BIT_KHR = true,
        .VK_SHADER_STAGE_CALLABLE_BIT_KHR = true,
    });
    const all: u32 = @bitCast(stages);
    return all & switch (point) {
        .VK_PIPELINE_BIND_POINT_COMPUTE => compute,
        .VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR => rays,
        else => ~(compute | rays),
    } != 0;
}

fn pushedByTemplate(d: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    call(original, a);
    d.pushEntries(a[0], a[1], a[2], a[3], a[4]);
}

fn pushedByTemplate2(d: *Views, original: anytype, a: anytype) void {
    if (root.isOurs()) return @call(.auto, original, a);
    call(original, a);
    const info = a[1].?;
    d.pushEntries(a[0], info.descriptorUpdateTemplate, info.layout, info.set, info.pData);
}

fn pushEntries(d: *Views, commands: Vk.VkCommandBuffer, template: Vk.VkDescriptorUpdateTemplate, layout: Vk.VkPipelineLayout, set: u32, data: ?*anyopaque) void {
    const t = d.templateOf(template) orelse return;
    if (data) |from| d.of().uses.gaveBy(commands, t.point, layout, set, t.entries, @ptrCast(from));
    for (t.entries) |*e| d.pushOurs(.{ .commands = commands, .point = t.point, .layout = layout, .set = set }, .ofEntry(e, data));
}

/// Pushes ours over each that's replaced, once what's pushed is noted.
fn pushOurs(d: *Views, to: To, w: Write) void {
    if (!w.hasImages()) return;
    const uses = &d.of().uses;
    if (uses.isFollowing()) for (0..w.count) |i| uses.pushed(to.commands, to.point, to.set, w.placeOf(@intCast(i)), w.slotOf(d, @intCast(i)).handle);
    if (!isRead(w.kind) or !d.seen().replaced.isAny()) return;
    d.lock.lockShared();
    defer d.lock.unlockShared();
    for (0..w.count) |n| {
        const i: u32 = @intCast(n);
        const slot = w.slotOf(d, i);
        const theirs = d.viewOf(&slot) orelse continue;
        if (theirs.device != d.device.load(.acquire)) continue;
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const view = d.oursFor(&theirs);
        if (view == 0) continue;
        var info: Vk.VkDescriptorImageInfo = undefined;
        var write = writeOf(&slot, view, w.placeOf(i), &info);
        d.of().uses.gave(to.commands, to.point, to.layout, to.set, &.{write});
        // The older one's there with the extension it was in
        if (d.fns.has(.vkCmdPushDescriptorSet)) {
            d.fns.vkCmdPushDescriptorSet(to.commands, to.point, to.layout, to.set, 1, &write);
        } else if (d.fns.has(.vkCmdPushDescriptorSetKHR)) d.fns.vkCmdPushDescriptorSetKHR(to.commands, to.point, to.layout, to.set, 1, &write);
    }
}

// Showing

/// The view it was filled with. Null if that's gone.
fn viewOf(d: *Views, slot: *const Slot) ?View {
    if (slot.handle == 0) return null;
    const view = d.viewAt(slot.handle) orelse return null;
    return if (view.id == slot.id) view else null;
}

/// What the game has in one place of a set. Null if it isn't known.
pub fn viewIn(d: *Views, set: u64, place: Place) ?View {
    const slot = found: {
        d.lock.lockShared();
        defer d.lock.unlockShared();
        const s = d.sets.getPtr(set) orelse return null;
        s.slots.lock.lock();
        defer s.slots.lock.unlock();
        break :found s.slots.all.get(place) orelse return null;
    };
    return d.viewOf(&slot);
}

/// Our view in place of `view`, or 0 for none. Under `lock`.
fn oursFor(d: *Views, view: *const View) u64 {
    if (d.is_off.load(.acquire) or view.look == null) return 0;
    const one = d.seen().replaced.get(view.image) orelse return 0;
    defer one.release();
    const object = one.ready(false) orelse return 0;
    const ours: *Ours = @ptrCast(@alignCast(object.ctx.?));
    return ours.viewOf(view.look.?);
}

/// One descriptor, with `view` or theirs at 0. `info` is what it points to.
fn writeOf(slot: *const Slot, view: u64, place: Place, info: *Vk.VkDescriptorImageInfo) Vk.VkWriteDescriptorSet {
    info.* = if (view != 0)
        .{ .sampler = slot.sampler, .imageView = @fromBackingInt(@intCast(view)), .imageLayout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL }
    else
        .{ .sampler = slot.sampler, .imageView = @fromBackingInt(@intCast(slot.handle)), .imageLayout = slot.layout };
    return .{ .dstBinding = place.binding, .dstArrayElement = place.element, .descriptorCount = 1, .descriptorType = slot.kind, .pImageInfo = info };
}

/// Under `lock`, by whoever writes to the slot.
fn show(d: *Views, set: u64, place: Place, slot: *Slot) void {
    if (slot.handle == 0 or !isRead(slot.kind)) return;
    if (slot.shown == 0 and !d.seen().replaced.isAny()) return;
    // The game can't draw with it any more
    const view = d.viewOf(slot) orelse {
        slot.* = .{};
        return;
    };
    if (view.look == null or view.device != d.device.load(.acquire)) return;
    if (slot.shown == 0 and !d.seen().replaced.has(view.image)) return;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    if (!d.isThere(slot, &view)) {
        slot.* = .{};
        return;
    }
    const now = d.oursFor(&view);
    if (now == slot.shown) return;
    var info: Vk.VkDescriptorImageInfo = undefined;
    var write = writeOf(slot, now, place, &info);
    write.dstSet = @fromBackingInt(@intCast(set));
    d.fns.vkUpdateDescriptorSets(@fromBackingInt(@bitCast(view.device)), 1, &write, 0, null);
    slot.shown = now;
}

/// Whether what the game wrote is all still there.
fn isThere(d: *Views, slot: *const Slot, view: *const View) bool {
    if (d.seen().numberOf(view.image) != view.number) return false;
    if (slot.kind != .VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER) return true;
    d.made_lock.lockShared();
    defer d.made_lock.unlockShared();
    return !d.gone_samplers.contains(handleOf(slot.sampler));
}

/// Under `turn`.
fn make(d: *Views, picture: *const Replaced.Picture, _: bool) ?Replaced.Object {
    const ours = d.a.create(Ours) catch return null;
    const image = d.on.?.make(picture) catch |err| {
        log.warn("can't make a Vulkan texture: {t}", .{err});
        d.a.destroy(ours);
        return null;
    };
    ours.* = .{ .of = d, .device = d.device.load(.acquire), .image = image, .format = picture.format, .levels = picture.levels };
    return .{ .handle = handleOf(image.image), .bound = handleOf(image.image), .free = retire, .ctx = ours };
}

/// It goes once no frame can be using it.
fn retire(o: Replaced.Object) void {
    const ours: *Ours = @ptrCast(@alignCast(o.ctx.?));
    const d = ours.of;
    d.leaving_lock.lock();
    defer d.leaving_lock.unlock();
    ours.frame = d.frame.load(.monotonic);
    // Out of memory, it stays
    d.leaving.append(d.a, ours) catch {};
}
