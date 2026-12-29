//! What a game's Vulkan devices make, and the layouts its images are in. A command buffer's barriers count once it's submitted.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Passing = @import("Passing.zig");
const Pipelines = @import("Pipelines.zig");
const Shaders = @import("../Shaders.zig");
const States = @import("../States.zig");
const Textures = @import("../Textures.zig");
const Uses = @import("Uses.zig");
const Views = @import("Views.zig");
const W = @import("wraith").Wraith;

const Vulkan = @This();
const Range = Vk.VkImageSubresourceRange;
pub const Layout = Vk.VkImageLayout;

const log = std.log.scoped(.render);

/// The longest an image's end waits for our copies of it, in milliseconds.
const patience = 2000;

a: std.mem.Allocator,
devices: Devices = .{},
makes: Makes = .{},
lists_group: Lists = .{},
views: Views,
pipelines: Pipelines,

uses: Uses,

/// Its images, as they're listed and replaced.
seen: Textures,

/// The device last looked at.
known: os.atomic.Value(usize) = .init(0),

/// Shared as the game submits or destroys, so nothing of its is while we have it.
submitting: os.sync.RwLock = .{},

/// For what follows.
lock: os.sync.Mutex = .{},

textures: std.hash_map.Auto(u64, Texture) = .empty,

/// How many images are in each memory.
memories: std.hash_map.Auto(u64, u32) = .empty,

/// The swap chain that's shown, whose images aren't in `textures`.
shown: ?Shown = null,

passes: std.hash_map.Auto(u64, Pass) = .empty,
framebuffers: std.hash_map.Auto(u64, Framebuffer) = .empty,

/// The queue family each command pool is for.
pools: std.hash_map.Auto(u64, Pool) = .empty,

/// By a part of a command buffer's address, so threads rarely wait for each other.
shards: [shard_count]Shard = @splat(.{}),

const shard_count = 64;

const Shard = struct {
    lock: os.sync.Mutex = .{},
    lists: std.hash_map.Auto(usize, *List) = .empty,
};

const Pool = struct { device: usize, family: u32 };

const Shown = struct {
    device: usize,
    swapchain: u64,
    images: []Vk.VkImage,
    what: gpu.Texture.What,

    /// Whether its images can be copied from.
    is_copyable: bool,
};

/// What one command buffer changes as it runs. On one thread at once.
pub const List = struct {
    /// 0 for one from before Wraith came.
    pool: u64 = 0,

    /// What it can be submitted to. Null as `pool` is 0.
    family: ?u32 = null,

    is_secondary: bool = false,

    uses: Uses.List,

    changes: std.ArrayList(Change) = .empty,

    /// What the render pass it's in changes as it ends.
    ending: std.ArrayList(Change) = .empty,

    /// The images that are copied into.
    writes: std.ArrayList(u64) = .empty,

    fn clear(l: *List) void {
        l.changes.clearRetainingCapacity();
        l.ending.clearRetainingCapacity();
        l.writes.clearRetainingCapacity();
    }

    fn destroy(l: *List, a: std.mem.Allocator) void {
        l.uses.deinit();
        l.changes.deinit(a);
        l.ending.deinit(a);
        l.writes.deinit(a);
        a.destroy(l);
    }
};

const Change = struct {
    image: u64,
    at: Range,
    to: Layout,

    /// The queue family that has it from here on, null for no change.
    family: ?u32 = null,
};

const Texture = struct {
    device: usize,
    states: States,
    what: gpu.Texture.What,

    /// 0 until it's bound to one, or once that's freed.
    memory: u64 = 0,

    is_volume: bool,

    /// Any queue can use it at any time.
    is_concurrent: bool,

    /// Our copies of it that may not be done.
    reads: std.ArrayList(gpu.vulkan.Sent) = .empty,

    fn deinit(t: *Texture, a: std.mem.Allocator) void {
        t.states.deinit(a);
        for (t.reads.items) |r| r.drop();
        t.reads.deinit(a);
    }
};

const Pass = struct {
    device: usize,

    /// What each attachment is left in.
    ends: []const End,

    /// What's drawn or resolved into, by each part of it.
    targets: []const Target,

    /// Null for one that can't be stopped partway.
    made: ?*Passing.Made,

    const End = struct { all: Layout, stencil: Layout };
    const Target = struct { part: u32, attachment: u32, is_depth: bool, is_resolved: bool = false };

    /// The game's done with it.
    fn end(p: Pass, a: std.mem.Allocator) void {
        if (p.made) |m| m.end();
        p.deinit(a);
    }

    fn deinit(p: Pass, a: std.mem.Allocator) void {
        a.free(p.ends);
        a.free(p.targets);
        if (p.made) |m| m.destroy(a);
    }
};

/// One with no attachments of its own has none.
const Framebuffer = struct { device: usize, parts: []const Part };

pub const Part = struct {
    image: u64 = 0,
    at: Range = .{},
    view: u64 = 0,
    format: Vk.VkFormat = .VK_FORMAT_UNDEFINED,

    /// `Views.View.id`.
    id: u64 = 0,
};

const Devices = hook.Group(*Vulkan, root.hooking, .{
    .vkCreateDevice = hook.Heard("render vkCreateDevice", *Vulkan, @typeInfo(@FieldType(Vk.Instance, "vkCreateDevice")).pointer.child, madeDevice),
});

const Makes = hook.Group(*Vulkan, root.hooking, .{
    .vkDestroyDevice = Around("vkDestroyDevice", goneDevice),
    .vkCreateImage = Heard("vkCreateImage", madeImage),
    .vkDestroyImage = Around("vkDestroyImage", goneImage),
    .vkBindImageMemory = Heard("vkBindImageMemory", bound),
    .vkBindImageMemory2 = Heard("vkBindImageMemory2", bound2),
    .vkFreeMemory = Around("vkFreeMemory", goneMemory),
    .vkCreateRenderPass = Heard("vkCreateRenderPass", madePass),
    .vkCreateRenderPass2 = Heard("vkCreateRenderPass2", madePass),
    .vkDestroyRenderPass = Around("vkDestroyRenderPass", gonePass),
    .vkCreateFramebuffer = Heard("vkCreateFramebuffer", madeFramebuffer),
    .vkDestroyFramebuffer = Around("vkDestroyFramebuffer", goneFramebuffer),
    .vkCreateCommandPool = Heard("vkCreateCommandPool", madePool),
    .vkDestroyCommandPool = Around("vkDestroyCommandPool", gonePool),
    .vkAllocateCommandBuffers = Heard("vkAllocateCommandBuffers", madeLists),
    .vkFreeCommandBuffers = Around("vkFreeCommandBuffers", goneLists),
    .vkTransitionImageLayout = Heard("vkTransitionImageLayout", movedByHost),
    .vkCopyMemoryToImage = Heard("vkCopyMemoryToImage", copiedByHost),
    .vkCopyImageToImage = Heard("vkCopyImageToImage", copiedByHost),
});

const Lists = hook.Group(*Vulkan, root.hooking, .{
    .vkBeginCommandBuffer = Heard("vkBeginCommandBuffer", began),
    .vkCmdPipelineBarrier = Heard("vkCmdPipelineBarrier", moved),
    .vkCmdPipelineBarrier2 = Heard("vkCmdPipelineBarrier2", moved2),
    .vkCmdWaitEvents = Heard("vkCmdWaitEvents", movedAfter),
    .vkCmdWaitEvents2 = Heard("vkCmdWaitEvents2", movedAfter2),
    .vkCmdBeginRenderPass = Heard("vkCmdBeginRenderPass", beganPass),
    .vkCmdBeginRenderPass2 = Heard("vkCmdBeginRenderPass2", beganPass),
    .vkCmdEndRenderPass = Heard("vkCmdEndRenderPass", endedPass),
    .vkCmdEndRenderPass2 = Heard("vkCmdEndRenderPass2", endedPass),
    .vkCmdExecuteCommands = Heard("vkCmdExecuteCommands", executed),
    .vkCmdCopyBufferToImage = Heard("vkCmdCopyBufferToImage", copiedToThird),
    .vkCmdCopyBufferToImage2 = Heard("vkCmdCopyBufferToImage2", copied),
    .vkCmdCopyImage = Heard("vkCmdCopyImage", copiedToFourth),
    .vkCmdCopyImage2 = Heard("vkCmdCopyImage2", copied),
    .vkCmdBlitImage = Heard("vkCmdBlitImage", copiedToFourth),
    .vkCmdBlitImage2 = Heard("vkCmdBlitImage2", copied),
    .vkQueueSubmit = Around("vkQueueSubmit", submitted),
    .vkQueueSubmit2 = Around("vkQueueSubmit2", submitted),
});

pub fn Of(comptime name: []const u8) type {
    return @typeInfo(@FieldType(Vk.Device, name)).pointer.child;
}

fn Heard(comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("render " ++ name, *Vulkan, Of(name), heard);
}

fn Around(comptime name: []const u8, comptime around: anytype) type {
    return hook.Around("render " ++ name, *Vulkan, Of(name), around);
}

pub fn handleOf(object: anytype) u64 {
    return @intCast(@backingInt(object));
}

pub fn slice(comptime T: type, first: ?*T, count: u32) []const T {
    return if (first) |p| @as([*]const T, @ptrCast(p))[0..count] else &.{};
}

/// The one of `T`'s type in what follows a struct.
pub fn chained(comptime T: type, first: ?*anyopaque) ?*const T {
    const kind = (T{}).sType;
    var next: ?*const Vk.VkBaseInStructure = @ptrCast(@alignCast(first));
    while (next) |one| : (next = one.pNext) if (one.sType == kind) return @ptrCast(@alignCast(one));
    return null;
}

/// Finds all of `group`'s that `device` has, by their names from before they were in Vulkan itself too.
pub fn findOn(device: Vk.VkDevice, group: anytype, ctx: anytype) void {
    inline for (@TypeOf(group.*).names) |name| {
        inline for (.{ "", "KHR", "EXT", "AMD" }) |suffix| {
            if (comptime @hasField(Vk.Device, name ++ suffix)) group.find(ctx, name, @intFromPtr(Vk.vkGetDeviceProcAddr(device, name ++ suffix)));
        }
    }
}

/// Takes out those of `device`.
pub fn forgetOf(map: anytype, device: usize) void {
    var it = map.iterator();
    while (it.next()) |e| if (e.value_ptr.device == device) map.removeByPtr(e.key_ptr);
}

pub fn init(a: std.mem.Allocator) Vulkan {
    var seen: Textures = .init(a);
    seen.by_draw = true;
    seen.tells_draws.store(true, .monotonic);
    return .{ .a = a, .seen = seen, .views = .{ .a = a }, .pipelines = .{ .a = a, .shaders = .{ .a = a } }, .uses = .{ .a = a, .taking = .{ .a = a } } };
}

/// Where `vulkan-1.dll`, at `base`, makes devices.
pub fn find(v: *Vulkan, base: usize) void {
    if (os.module.findExport(base, "vkCreateDevice")) |at| v.devices.find(v, "vkCreateDevice", at);
}

pub fn enter(v: *Vulkan) void {
    v.devices.enter(v);
    v.makes.enter(v);
    v.lists_group.enter(v);
    v.views.enter();
    v.pipelines.enter();
}

/// Until `enter`, and forgets what it knows.
pub fn leave(v: *Vulkan) void {
    _ = v.devices.leave();
    v.uses.dropClock();
    v.views.leave();
    _ = v.makes.leave();
    _ = v.lists_group.leave();
    v.forget();
    v.pipelines.leave();
}

/// False if a call never left, and then nothing's freed.
pub fn close(v: *Vulkan) bool {
    var is_clear = v.devices.close();
    if (!v.uses.close()) is_clear = false;
    if (!v.views.close()) is_clear = false;
    if (!v.makes.close()) is_clear = false;
    if (!v.lists_group.close()) is_clear = false;
    if (!is_clear) return false;
    v.forget();
    if (!v.pipelines.close()) return false;
    v.textures.deinit(v.a);
    v.memories.deinit(v.a);
    v.passes.deinit(v.a);
    v.framebuffers.deinit(v.a);
    v.pools.deinit(v.a);
    v.seen.deinit();
    for (&v.shards) |*s| s.lists.deinit(v.a);
    return true;
}

fn forget(v: *Vulkan) void {
    {
        v.lock.lock();
        defer v.lock.unlock();
        var all = v.textures.iterator();
        while (all.next()) |e| {
            v.seen.gone(e.key_ptr.*);
            e.value_ptr.deinit(v.a);
        }
        v.textures.clearRetainingCapacity();
        v.hide();
        v.memories.clearRetainingCapacity();
        var passes = v.passes.valueIterator();
        while (passes.next()) |p| p.deinit(v.a);
        v.passes.clearRetainingCapacity();
        var framebuffers = v.framebuffers.valueIterator();
        while (framebuffers.next()) |f| v.a.free(f.parts);
        v.framebuffers.clearRetainingCapacity();
        v.pools.clearRetainingCapacity();
    }
    for (&v.shards) |*s| {
        s.lock.lock();
        defer s.lock.unlock();
        var it = s.lists.valueIterator();
        while (it.next()) |l| l.*.destroy(v.a);
        s.lists.clearRetainingCapacity();
    }
}

/// Records what `device` makes from here on. Any thread.
pub fn watch(v: *Vulkan, device: Vk.VkDevice) void {
    if (v.known.swap(@backingInt(device), .acq_rel) == @backingInt(device)) return;
    findOn(device, &v.makes, v);
    findOn(device, &v.lists_group, v);
    v.views.watch(device);
    v.pipelines.watch(device);
    v.uses.watch(device);
}

/// Each frame, on the thread that shows it.
pub fn step(v: *Vulkan, handles: W.VulkanDevice) void {
    v.watch(@fromBackingInt(@bitCast(handles.device)));
    v.uses.step();
    v.pipelines.endFrame();
    v.views.step(handles);
    v.seen.endFrame();
}

/// Knows the images of the swap chain that's about to be shown, `size` big. On the thread that shows it.
pub fn showing(v: *Vulkan, handles: W.VulkanDevice, size: [2]u32) void {
    if (v.shown) |*s| if (s.device == handles.device and s.swapchain == handles.swapchain) return;
    const images = imagesOf(v.a, handles) catch |err| return log.warn("can't tell the images of the game's Vulkan swapchain: {t}", .{err});
    v.lock.lock();
    defer v.lock.unlock();
    v.hide();
    v.shown = .{
        .device = handles.device,
        .swapchain = handles.swapchain,
        .images = images,
        .what = .{ .format = @bitCast(handles.format), .width = size[0], .height = size[1], .levels = 1 },
        .is_copyable = handles.copyable,
    };
}

fn imagesOf(a: std.mem.Allocator, handles: W.VulkanDevice) ![]Vk.VkImage {
    const device: Vk.VkDevice = @fromBackingInt(@bitCast(handles.device));
    const swapchain: Vk.VkSwapchainKHR = @fromBackingInt(handles.swapchain);
    const list: *const Of("vkGetSwapchainImagesKHR") = @ptrCast(Vk.vkGetDeviceProcAddr(device, "vkGetSwapchainImagesKHR") orelse return error.Missing);
    var count: u32 = 0;
    if (list(device, swapchain, &count, null) != .VK_SUCCESS or count == 0) return error.Failed;
    const out = try a.alloc(Vk.VkImage, count);
    errdefer a.free(out);
    if (list(device, swapchain, &count, &out[0]) != .VK_SUCCESS) return error.Failed;
    return out;
}

/// Under `lock`.
fn hide(v: *Vulkan) void {
    if (v.shown) |s| v.a.free(s.images);
    v.shown = null;
}

/// What an image is. Null if it isn't known. Under `lock`.
pub fn knownAs(v: *Vulkan, handle: u64) ?*const gpu.Texture.What {
    if (v.textures.getPtr(handle)) |t| return &t.what;
    const s = if (v.shown) |*x| x else return null;
    return for (s.images) |i| {
        if (handleOf(i) == handle) break &s.what;
    } else null;
}

/// Every stage it's seen, in `a`. Any thread.
pub fn listShaders(v: *Vulkan, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
    return v.pipelines.list(a);
}

/// A shader's, by its hash, for the caller to drop. Null if it wasn't recorded.
pub fn findCode(v: *Vulkan, hash: u64) ?*Shaders.Code {
    return v.pipelines.shaders.find(hash);
}

/// Nothing of the game's is submitted or destroyed until `carryOn`. Not in a call that does.
pub fn hold(v: *Vulkan) void {
    v.submitting.lock();
}

pub fn carryOn(v: *Vulkan) void {
    v.submitting.unlock();
}

/// One of the game's images as it is after what's been submitted. While it's held.
pub fn borrow(v: *Vulkan, a: std.mem.Allocator, device: usize, handle: u64) error{OutOfMemory}!?Borrowed {
    v.lock.lock();
    defer v.lock.unlock();
    const t = v.textures.getPtr(handle) orelse return null;
    if (t.device != device) return null;
    if (t.memory == 0 and !t.what.is_sparse) return null;
    const states = try t.states.copy(a) orelse return null;
    return .{ .a = a, .texture = .{ .handle = handle, .states = states, .what = t.what } };
}

pub const Borrowed = struct {
    a: std.mem.Allocator,
    texture: gpu.Texture,

    pub fn drop(b: *const Borrowed) void {
        b.a.free(b.texture.states.others);
    }
};

/// `sent` reads image `handle`, which is only freed once that's done. While it's held.
pub fn readBy(v: *Vulkan, handle: u64, sent: gpu.vulkan.Sent) void {
    v.lock.lock();
    defer v.lock.unlock();
    const t = v.textures.getPtr(handle).?;
    var i: usize = 0;
    while (i < t.reads.items.len) {
        if (t.reads.items[i].wait(0)) t.reads.swapRemove(i).drop() else i += 1;
    }
    t.reads.append(v.a, sent) catch {
        // It can't be waited for later, so it's waited for now
        _ = sent.wait(patience);
        sent.drop();
    };
}

/// Null for one that isn't known, or can't be copied from.
pub fn whatOf(v: *Vulkan, handle: u64) ?gpu.Texture.What {
    v.lock.lock();
    defer v.lock.unlock();
    const what = v.knownAs(handle) orelse return null;
    return if (v.shown != null and what == &v.shown.?.what and !v.shown.?.is_copyable) null else what.*;
}

/// The layout of one part of an image, for tests. Null if it isn't known.
pub fn layoutOf(v: *Vulkan, handle: u64, index: u32) ?Layout {
    v.lock.lock();
    defer v.lock.unlock();
    const t = v.textures.getPtr(handle) orelse return null;
    if (t.states.is_lost) return null;
    const states: gpu.States = .{ .all = t.states.all, .others = t.states.others.items };
    return @fromBackingInt(states.of(index).layout);
}

// Devices

fn madeDevice(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    v.seen.saw_device.store(true, .monotonic);
    v.watch(a[3].?.*);
}

/// All that's its is known as gone first, as others can have their handles right after.
fn goneDevice(v: *Vulkan, original: anytype, a: anytype) void {
    if (!root.isOurs()) v.forgetDevice(@backingInt(a[0]));
    @call(.auto, original, a);
}

fn forgetDevice(v: *Vulkan, device: usize) void {
    v.forgetPools(device);
    v.pipelines.forget(device);
    v.views.goneDevice(device);
    if (v.known.load(.acquire) == device) v.known.store(0, .release);
    v.submitting.lockShared();
    defer v.submitting.unlockShared();
    v.lock.lock();
    defer v.lock.unlock();
    var all = v.textures.iterator();
    while (all.next()) |e| if (e.value_ptr.device == device) {
        v.seen.gone(e.key_ptr.*);
        v.unbind(e.value_ptr);
        e.value_ptr.deinit(v.a);
        v.textures.removeByPtr(e.key_ptr);
    };
    if (v.shown) |s| if (s.device == device) v.hide();
    var passes = v.passes.valueIterator();
    while (passes.next()) |p| if (p.device == device) p.end(v.a);
    forgetOf(&v.passes, device);
    var framebuffers = v.framebuffers.valueIterator();
    while (framebuffers.next()) |f| if (f.device == device) v.a.free(f.parts);
    forgetOf(&v.framebuffers, device);
}

// Images

fn madeImage(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs() or root.isDrivers(v.a)) return;
    const info = a[1].?;
    const handle = handleOf(a[3].?.*);
    const is_volume = info.imageType == .VK_IMAGE_TYPE_3D;
    v.add(handle, .{
        .device = @backingInt(a[0]),
        .states = .{
            .levels = info.mipLevels,
            .layers = if (is_volume) 1 else info.arrayLayers,
            .planes = if (gpu.vulkan.hasStencilToo(info.format)) 2 else 1,
            .all = .{ .layout = @backingInt(info.initialLayout) },
        },
        .what = .{
            .format = @bitCast(@backingInt(info.format)),
            .width = info.extent.width,
            .height = info.extent.height,
            .levels = info.mipLevels,
            .layers = if (is_volume) 1 else info.arrayLayers,
            .samples = @bitCast(info.samples),
            .depth = info.extent.depth,
            .is_2d = info.imageType == .VK_IMAGE_TYPE_2D,
            .is_sparse = info.flags.VK_IMAGE_CREATE_SPARSE_BINDING_BIT,
        },
        .is_volume = is_volume,
        .is_concurrent = info.sharingMode == .VK_SHARING_MODE_CONCURRENT,
    }) catch log.warn("out of memory to follow an image", .{});
    v.seen.made(.{
        .handle = handle,
        .shape = switch (info.imageType) {
            .VK_IMAGE_TYPE_1D => .line,
            .VK_IMAGE_TYPE_3D => .volume,
            else => if (info.flags.VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) .cube else .flat,
        },
        .size = .{ .width = info.extent.width, .height = info.extent.height },
        .depth = info.extent.depth,
        .layers = info.arrayLayers,
        .levels = info.mipLevels,
        .format = .from(nameOf(info.format)),
        .formatNumber = @bitCast(@backingInt(info.format)),
        .target = info.usage.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT or info.usage.VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT,
        .storage = info.usage.VK_IMAGE_USAGE_STORAGE_BIT,
    });
}

/// Like `BC7_UNORM_BLOCK`.
pub fn nameOf(format: Vk.VkFormat) []const u8 {
    const name = std.enums.tagName(Vk.VkFormat, format) orelse return "";
    return name["VK_FORMAT_".len..];
}

fn add(v: *Vulkan, handle: u64, t: Texture) error{OutOfMemory}!void {
    v.lock.lock();
    defer v.lock.unlock();
    const old = try v.textures.fetchPut(v.a, handle, t) orelse return;
    var was = old.value;
    v.unbind(&was);
    was.deinit(v.a);
}

fn goneImage(v: *Vulkan, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        const handle = handleOf(a[1]);
        v.seen.gone(handle);
        v.goneFor(handle);
    }
    @call(.auto, original, a);
}

/// Known as gone, and with none of our copies using it.
fn goneFor(v: *Vulkan, handle: u64) void {
    var t = taken: {
        // Not while one's being started
        v.submitting.lockShared();
        defer v.submitting.unlockShared();
        v.lock.lock();
        defer v.lock.unlock();
        const old = v.textures.fetchRemove(handle) orelse return;
        var was = old.value;
        v.unbind(&was);
        break :taken was;
    };
    defer t.deinit(v.a);
    finish(handle, t.reads.items);
}

fn finish(handle: u64, reads: []const gpu.vulkan.Sent) void {
    for (reads) |r| if (!r.wait(patience)) return log.warn("texture 0x{x} is freed by the game while it's still being read", .{handle});
}

/// Under `lock`.
fn unbind(v: *Vulkan, t: *Texture) void {
    if (t.memory == 0) return;
    const count = v.memories.getPtr(t.memory).?;
    count.* -= 1;
    if (count.* == 0) _ = v.memories.remove(t.memory);
    t.memory = 0;
}

fn bound(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result == .VK_SUCCESS and !root.isOurs()) v.bind(handleOf(a[1]), handleOf(a[2]));
}

fn bound2(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    for (slice(Vk.VkBindImageMemoryInfo, a[2], a[1])) |*b| v.bind(handleOf(b.image), handleOf(b.memory));
}

/// One of a swap chain's has no memory here, and isn't read.
fn bind(v: *Vulkan, image: u64, memory: u64) void {
    if (memory == 0) return;
    v.lock.lock();
    defer v.lock.unlock();
    const t = v.textures.getPtr(image) orelse return;
    // Each half of a video's is bound apart
    if (t.memory != 0) return;
    const count = v.memories.getOrPut(v.a, memory) catch return log.warn("out of memory to follow an image's", .{});
    if (!count.found_existing) count.value_ptr.* = 0;
    count.value_ptr.* += 1;
    t.memory = memory;
}

/// What's in it can't be read any more, though its images can still be there.
fn goneMemory(v: *Vulkan, original: anytype, a: anytype) void {
    if (!root.isOurs()) v.freed(handleOf(a[1]));
    @call(.auto, original, a);
}

fn freed(v: *Vulkan, memory: u64) void {
    var reads: std.ArrayList(gpu.vulkan.Sent) = .empty;
    defer reads.deinit(v.a);
    {
        v.submitting.lockShared();
        defer v.submitting.unlockShared();
        v.lock.lock();
        defer v.lock.unlock();
        if (memory == 0 or !v.memories.remove(memory)) return;
        var all = v.textures.iterator();
        while (all.next()) |e| {
            const t = e.value_ptr;
            if (t.memory != memory) continue;
            t.memory = 0;
            reads.appendSlice(v.a, t.reads.items) catch {
                // Rarely, so it's no harm to wait here
                finish(e.key_ptr.*, t.reads.items);
                for (t.reads.items) |r| r.drop();
            };
            t.reads.clearRetainingCapacity();
        }
    }
    finish(memory, reads.items);
    for (reads.items) |r| r.drop();
}

// Render passes

/// Either kind, whose attachments say the same.
fn madePass(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    const info = a[1].?;
    const T = @typeInfo(@typeInfo(@FieldType(@TypeOf(info.*), "pAttachments")).optional.child).pointer.child;
    const given = slice(T, info.pAttachments, info.attachmentCount);
    const ends = v.a.alloc(Pass.End, given.len) catch return log.warn("out of memory to follow a render pass", .{});
    for (given, ends) |*one, *end| {
        end.* = .{ .all = one.finalLayout, .stencil = one.finalLayout };
        if (comptime @hasField(T, "pNext")) {
            if (chained(Vk.VkAttachmentDescriptionStencilLayout, one.pNext)) |s| end.stencil = s.stencilFinalLayout;
        }
    }
    const targets = v.targetsOf(info) catch {
        v.a.free(ends);
        return log.warn("out of memory to follow a render pass", .{});
    };
    v.lock.lock();
    defer v.lock.unlock();
    const pass: Pass = .{ .device = @backingInt(a[0]), .ends = ends, .targets = targets, .made = Passing.Made.create(v.a, a[0], info) };
    const old = v.passes.fetchPut(v.a, handleOf(a[3].?.*), pass) catch return pass.deinit(v.a);
    if (old) |o| o.value.deinit(v.a);
}

fn targetsOf(v: *Vulkan, info: anytype) error{OutOfMemory}![]Pass.Target {
    const S = @typeInfo(@typeInfo(@FieldType(@TypeOf(info.*), "pSubpasses")).optional.child).pointer.child;
    const R = @typeInfo(@typeInfo(@FieldType(S, "pColorAttachments")).optional.child).pointer.child;
    var out: std.ArrayList(Pass.Target) = .empty;
    errdefer out.deinit(v.a);
    for (slice(S, info.pSubpasses, info.subpassCount), 0..) |*s, i| {
        for (slice(R, s.pColorAttachments, s.colorAttachmentCount)) |*r| if (r.attachment != Vk.VK_ATTACHMENT_UNUSED) try out.append(v.a, .{ .part = @intCast(i), .attachment = r.attachment, .is_depth = false });
        for (slice(R, s.pResolveAttachments, s.colorAttachmentCount)) |*r| if (r.attachment != Vk.VK_ATTACHMENT_UNUSED) try out.append(v.a, .{ .part = @intCast(i), .attachment = r.attachment, .is_depth = false, .is_resolved = true });
        if (s.pDepthStencilAttachment) |r| if (r.attachment != Vk.VK_ATTACHMENT_UNUSED) try out.append(v.a, .{ .part = @intCast(i), .attachment = r.attachment, .is_depth = true });
    }
    return out.toOwnedSlice(v.a);
}

fn gonePass(v: *Vulkan, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        v.lock.lock();
        defer v.lock.unlock();
        if (v.passes.fetchRemove(handleOf(a[1]))) |old| old.value.end(v.a);
    }
    @call(.auto, original, a);
}

fn madeFramebuffer(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    const info = a[1].?;
    const given: []const Vk.VkImageView = if (info.flags.VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT) &.{} else slice(Vk.VkImageView, info.pAttachments, info.attachmentCount);
    const parts = v.a.alloc(Part, given.len) catch return log.warn("out of memory to follow a framebuffer", .{});
    for (given, parts) |view, *part| part.* = v.partOf(view);
    v.lock.lock();
    defer v.lock.unlock();
    const old = v.framebuffers.fetchPut(v.a, handleOf(a[3].?.*), .{ .device = @backingInt(a[0]), .parts = parts }) catch return v.a.free(parts);
    if (old) |o| v.a.free(o.value.parts);
}

pub fn partOf(v: *Vulkan, view: Vk.VkImageView) Part {
    const known = v.views.viewAt(handleOf(view)) orelse return .{};
    return .{ .image = known.image, .at = known.range, .view = handleOf(view), .format = known.format, .id = known.id };
}

fn goneFramebuffer(v: *Vulkan, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        v.lock.lock();
        defer v.lock.unlock();
        if (v.framebuffers.fetchRemove(handleOf(a[1]))) |old| v.a.free(old.value.parts);
    }
    @call(.auto, original, a);
}

fn beganPass(v: *Vulkan, a: anytype, _: void) void {
    if (!root.isOurs()) v.begins(a[0], a[1].?);
}

/// What the game's render pass leaves is known from here, however it's begun.
pub fn begins(v: *Vulkan, commands: Vk.VkCommandBuffer, info: *const Vk.VkRenderPassBeginInfo) void {
    const l = v.listOf(@backingInt(commands)) orelse return;
    l.ending.clearRetainingCapacity();
    v.noteEnds(l, info) catch log.warn("out of memory for a render pass, so what it draws on may be read wrong", .{});
}

/// What a render pass is begun with. Under `lock`.
pub const Attached = struct {
    v: *Vulkan,
    given: []const Vk.VkImageView,
    parts: []const Part,

    pub fn of(v: *Vulkan, info: *const Vk.VkRenderPassBeginInfo) Attached {
        return .{
            .v = v,
            .given = if (chained(Vk.VkRenderPassAttachmentBeginInfo, info.pNext)) |x| slice(Vk.VkImageView, x.pAttachments, x.attachmentCount) else &.{},
            .parts = if (v.framebuffers.get(handleOf(info.framebuffer))) |f| f.parts else &.{},
        };
    }

    /// An image of 0 for none.
    pub fn at(x: *const Attached, i: usize) Part {
        if (x.given.len != 0) return if (i < x.given.len) x.v.partOf(x.given[i]) else .{};
        return if (i < x.parts.len) x.parts[i] else .{};
    }
};

fn noteEnds(v: *Vulkan, l: *List, info: *const Vk.VkRenderPassBeginInfo) error{OutOfMemory}!void {
    v.lock.lock();
    defer v.lock.unlock();
    const pass = v.passes.get(handleOf(info.renderPass)) orelse return;
    const attached: Attached = .of(v, info);
    try l.ending.ensureUnusedCapacity(v.a, pass.ends.len * 2);
    for (pass.ends, 0..) |end, i| {
        const part = attached.at(i);
        if (part.image == 0) continue;
        // Both of them, whichever the view's of
        var at = part.at;
        const is_depth = at.aspectMask.VK_IMAGE_ASPECT_DEPTH_BIT or at.aspectMask.VK_IMAGE_ASPECT_STENCIL_BIT;
        if (is_depth) at.aspectMask = .{ .VK_IMAGE_ASPECT_DEPTH_BIT = true };
        l.ending.appendAssumeCapacity(.{ .image = part.image, .at = at, .to = end.all });
        if (!is_depth) continue;
        at.aspectMask = .{ .VK_IMAGE_ASPECT_STENCIL_BIT = true };
        l.ending.appendAssumeCapacity(.{ .image = part.image, .at = at, .to = end.stencil });
    }
}

fn endedPass(v: *Vulkan, a: anytype, _: void) void {
    if (root.isOurs()) return;
    const l = v.listOf(@backingInt(a[0])) orelse return;
    for (l.ending.items) |c| v.note(l, c);
    l.ending.clearRetainingCapacity();
}

// Command buffers

/// It's empty from here.
fn began(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    const l = v.listOf(@backingInt(a[0])) orelse v.addList(a[0], .{ .uses = .init(v.a) }) orelse return;
    l.clear();
    v.uses.begin(l, a[0]);
}

fn addList(v: *Vulkan, commands: Vk.VkCommandBuffer, given: List) ?*List {
    const l = v.a.create(List) catch return null;
    l.* = given;
    const s = v.shardOf(@backingInt(commands));
    const old = put: {
        s.lock.lock();
        defer s.lock.unlock();
        const was = s.lists.fetchPut(v.a, @backingInt(commands), l) catch {
            l.destroy(v.a);
            return null;
        };
        if (was) |w| Uses.gone(w.value);
        break :put was;
    };
    // One whose end was missed
    if (old) |o| o.value.destroy(v.a);
    return l;
}

fn madePool(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    v.lock.lock();
    defer v.lock.unlock();
    v.pools.put(v.a, handleOf(a[3].?.*), .{ .device = @backingInt(a[0]), .family = a[1].?.queueFamilyIndex }) catch log.warn("out of memory to follow a command pool", .{});
}

/// Its command buffers go with it.
fn gonePool(v: *Vulkan, original: anytype, a: anytype) void {
    if (!root.isOurs() and handleOf(a[1]) != 0) v.forgetPool(handleOf(a[1]));
    @call(.auto, original, a);
}

fn forgetPool(v: *Vulkan, pool: u64) void {
    {
        v.lock.lock();
        defer v.lock.unlock();
        _ = v.pools.remove(pool);
    }
    for (&v.shards) |*s| while (true) {
        const l = taken: {
            s.lock.lock();
            defer s.lock.unlock();
            var it = s.lists.iterator();
            while (it.next()) |e| if (e.value_ptr.*.pool == pool) {
                const l = e.value_ptr.*;
                Uses.gone(l);
                s.lists.removeByPtr(e.key_ptr);
                break :taken l;
            };
            break;
        };
        l.destroy(v.a);
    };
}

fn forgetPools(v: *Vulkan, device: usize) void {
    while (true) {
        const pool = found: {
            v.lock.lock();
            defer v.lock.unlock();
            var it = v.pools.iterator();
            while (it.next()) |e| if (e.value_ptr.device == device) break :found e.key_ptr.*;
            return;
        };
        v.forgetPool(pool);
    }
}

fn madeLists(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    const info = a[1].?;
    const pool = handleOf(info.commandPool);
    const family: ?u32 = known: {
        v.lock.lock();
        defer v.lock.unlock();
        break :known if (v.pools.get(pool)) |p| p.family else null;
    };
    for (slice(Vk.VkCommandBuffer, a[2], info.commandBufferCount)) |one| {
        _ = v.addList(one, .{ .pool = pool, .family = family, .is_secondary = info.level == .VK_COMMAND_BUFFER_LEVEL_SECONDARY, .uses = .init(v.a) });
    }
}

fn goneLists(v: *Vulkan, original: anytype, a: anytype) void {
    if (!root.isOurs()) for (slice(Vk.VkCommandBuffer, a[3], a[2])) |one| {
        const s = v.shardOf(@backingInt(one));
        const old = taken: {
            s.lock.lock();
            defer s.lock.unlock();
            const was = s.lists.fetchRemove(@backingInt(one)) orelse continue;
            Uses.gone(was.value);
            break :taken was.value;
        };
        old.destroy(v.a);
    };
    @call(.auto, original, a);
}

fn shardOf(v: *Vulkan, list: usize) *Shard {
    return &v.shards[@as(usize, @truncate(std.hash.int(@as(u64, list)))) % shard_count];
}

/// Null for ours, and those last begun before Wraith came.
pub fn listOf(v: *Vulkan, list: usize) ?*List {
    const s = v.shardOf(list);
    s.lock.lock();
    defer s.lock.unlock();
    return s.lists.get(list);
}

fn note(v: *Vulkan, l: *List, change: Change) void {
    l.changes.append(v.a, change) catch log.warn("out of memory for a barrier, so texture 0x{x} may be read wrong", .{change.image});
}

/// Either kind of barrier.
fn noteAll(v: *Vulkan, commands: Vk.VkCommandBuffer, barriers: anytype) void {
    if (barriers.len == 0) return;
    const l = v.listOf(@backingInt(commands)) orelse return;
    for (barriers) |*b| {
        const is_given = b.srcQueueFamilyIndex != b.dstQueueFamilyIndex;
        // It stays as it is
        if (b.newLayout == .VK_IMAGE_LAYOUT_UNDEFINED or (b.oldLayout == b.newLayout and !is_given)) continue;
        v.note(l, .{ .image = handleOf(b.image), .at = b.subresourceRange, .to = b.newLayout, .family = if (is_given) b.dstQueueFamilyIndex else null });
    }
}

fn moved(v: *Vulkan, a: anytype, _: void) void {
    v.noteAll(a[0], slice(Vk.VkImageMemoryBarrier, a[9], a[8]));
}

fn moved2(v: *Vulkan, a: anytype, _: void) void {
    if (a[1]) |info| v.noteAll(a[0], slice(Vk.VkImageMemoryBarrier2, info.pImageMemoryBarriers, info.imageMemoryBarrierCount));
}

fn movedAfter(v: *Vulkan, a: anytype, _: void) void {
    v.noteAll(a[0], slice(Vk.VkImageMemoryBarrier, a[10], a[9]));
}

fn movedAfter2(v: *Vulkan, a: anytype, _: void) void {
    for (slice(Vk.VkDependencyInfo, a[3], a[1])) |*info| v.noteAll(a[0], slice(Vk.VkImageMemoryBarrier2, info.pImageMemoryBarriers, info.imageMemoryBarrierCount));
}

/// What others do is as if it was done here.
fn executed(v: *Vulkan, a: anytype, _: void) void {
    const l = v.listOf(@backingInt(a[0])) orelse return;
    for (slice(Vk.VkCommandBuffer, a[2], a[1])) |one| {
        const other = v.listOf(@backingInt(one)) orelse continue;
        for (other.changes.items) |c| v.note(l, c);
        for (other.writes.items) |image| v.noteWrite(l, image);
    }
}

/// `vkCmdCopyBufferToImage`'s third is where it goes.
fn copiedToThird(v: *Vulkan, a: anytype, _: void) void {
    v.noteWrite(v.listOf(@backingInt(a[0])) orelse return, handleOf(a[2]));
}

fn copiedToFourth(v: *Vulkan, a: anytype, _: void) void {
    v.noteWrite(v.listOf(@backingInt(a[0])) orelse return, handleOf(a[3]));
}

fn copied(v: *Vulkan, a: anytype, _: void) void {
    if (a[1]) |info| v.noteWrite(v.listOf(@backingInt(a[0])) orelse return, handleOf(info.dstImage));
}

fn noteWrite(v: *Vulkan, l: *List, image: u64) void {
    l.writes.append(v.a, image) catch log.warn("out of memory for a copy, so texture 0x{x} may be taken for what it was", .{image});
}

/// Either kind of submit.
fn submitted(v: *Vulkan, original: anytype, a: anytype) Vk.VkResult {
    if (root.isOurs()) return @call(.auto, original, a);
    v.submitting.lockShared();
    defer v.submitting.unlockShared();
    v.eachSubmitted(a, runs);
    const result = @call(.auto, original, a);
    if (result == .VK_SUCCESS) {
        v.uses.taking.sent(a[0]);
        v.eachSubmitted(a, ran);
    }
    return result;
}

fn eachSubmitted(v: *Vulkan, a: anytype, comptime call: fn (*Vulkan, Vk.VkQueue, Vk.VkCommandBuffer) void) void {
    const T = @typeInfo(@typeInfo(@TypeOf(a[2])).optional.child).pointer.child;
    for (slice(T, a[2], a[1])) |*s| {
        if (comptime T == Vk.VkSubmitInfo) {
            for (slice(Vk.VkCommandBuffer, s.pCommandBuffers, s.commandBufferCount)) |one| call(v, a[0], one);
        } else for (slice(Vk.VkCommandBufferSubmitInfo, s.pCommandBufferInfos, s.commandBufferInfoCount)) |*one| call(v, a[0], one.commandBuffer);
    }
}

fn runs(v: *Vulkan, queue: Vk.VkQueue, commands: Vk.VkCommandBuffer) void {
    const l = v.listOf(@backingInt(commands));
    if (l) |x| for (x.writes.items) |image| v.seen.wrote(image);
    v.uses.ran(queue, l);
}

fn ran(v: *Vulkan, _: Vk.VkQueue, commands: Vk.VkCommandBuffer) void {
    const l = v.listOf(@backingInt(commands)) orelse return;
    if (l.changes.items.len != 0) {
        v.lock.lock();
        defer v.lock.unlock();
        for (l.changes.items) |*c| v.apply(c);
    }
}

/// Under `lock`.
fn apply(v: *Vulkan, c: *const Change) void {
    const t = v.textures.getPtr(c.image) orelse return;
    if (c.family) |f| if (!t.is_concurrent) {
        t.what.family = f;
    };
    const s = &t.states;
    var at: States.Range = .{
        .first = c.at.baseMipLevel,
        .levels = @min(c.at.levelCount, s.levels -| c.at.baseMipLevel),
        // A 3D one's are its depth, which moves together
        .layer = if (t.is_volume) 0 else c.at.baseArrayLayer,
        .layers = if (t.is_volume) 1 else @min(c.at.layerCount, s.layers -| c.at.baseArrayLayer),
    };
    if (at.levels == 0 or at.layers == 0) return;
    if (s.planes == 2) {
        const has_depth = c.at.aspectMask.VK_IMAGE_ASPECT_DEPTH_BIT;
        const has_stencil = c.at.aspectMask.VK_IMAGE_ASPECT_STENCIL_BIT;
        at.plane = @intFromBool(!has_depth);
        at.planes = @as(u32, @intFromBool(has_depth)) + @intFromBool(has_stencil);
    } else if (c.at.aspectMask.VK_IMAGE_ASPECT_STENCIL_BIT and !c.at.aspectMask.VK_IMAGE_ASPECT_DEPTH_BIT and hasNoStencil(t)) return;
    s.set(v.a, at, .{ .layout = @backingInt(c.to) });
}

/// A pass's end says a stencil's too, for one that has none.
fn hasNoStencil(t: *const Texture) bool {
    return t.what.format != @as(u32, @bitCast(@backingInt(Vk.VkFormat.VK_FORMAT_S8_UINT)));
}

// By the CPU

fn movedByHost(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    v.lock.lock();
    defer v.lock.unlock();
    for (slice(Vk.VkHostImageLayoutTransitionInfo, a[2], a[1])) |*t| v.apply(&.{ .image = handleOf(t.image), .at = t.subresourceRange, .to = t.newLayout });
}

fn copiedByHost(v: *Vulkan, a: anytype, result: Vk.VkResult) void {
    if (result == .VK_SUCCESS and !root.isOurs()) if (a[1]) |info| v.seen.wrote(handleOf(info.dstImage));
}
