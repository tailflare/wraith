//! Draws with Vulkan, using our own command buffers on the game's present queue. They take over the present's semaphores, and load the game's image and leave it ready to present.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const root = @import("root.zig");
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;
const compiled = @import("compiled_shaders");
const d3d11 = @import("d3d11.zig");
const dxgi = @import("dxgi.zig");
const Live = @import("Live.zig");
const Awaited = @import("awaited.zig").Awaited;

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Dxgi = sys.Win32.Graphics.Dxgi;
const Error = root.Error;
const forever = std.math.maxInt(u64);

fn none(comptime T: type) T {
    return sys.none(T);
}

fn check(result: Vk.VkResult) Error!void {
    if (@backingInt(result) >= 0) return;
    return if (result == .VK_ERROR_DEVICE_LOST) error.DeviceLost else error.Failed;
}

const drawing: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT = true };
const color: Vk.VkImageAspectFlags = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true };
const shading: Vk.VkShaderStageFlags = .{ .VK_SHADER_STAGE_VERTEX_BIT = true, .VK_SHADER_STAGE_FRAGMENT_BIT = true };

/// Memory we write to, mapped while it's there.
const Buffer = struct {
    buffer: Vk.VkBuffer = none(Vk.VkBuffer),
    memory: Vk.VkDeviceMemory = none(Vk.VkDeviceMemory),
    at: ?*anyopaque = null,
    room: usize = 0,

    fn init(g: *const Guest, size: usize, usage: Vk.VkBufferUsageFlags) Error!Buffer {
        var b: Buffer = .{ .room = size };
        errdefer b.deinit(g);
        var info: Vk.VkBufferCreateInfo = .{ .size = size, .usage = usage };
        try check(g.fns.vkCreateBuffer(g.device, &info, null, &b.buffer));
        var needs: Vk.VkMemoryRequirements = .{};
        g.fns.vkGetBufferMemoryRequirements(g.device, b.buffer, &needs);
        b.memory = try g.allocate(needs, .{ .VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT = true, .VK_MEMORY_PROPERTY_HOST_COHERENT_BIT = true });
        try check(g.fns.vkBindBufferMemory(g.device, b.buffer, b.memory, 0));
        try check(g.fns.vkMapMemory(g.device, b.memory, 0, Vk.VK_WHOLE_SIZE, .{}, &b.at));
        return b;
    }

    fn deinit(b: *Buffer, g: *const Guest) void {
        g.fns.vkDestroyBuffer(g.device, b.buffer, null);
        g.fns.vkFreeMemory(g.device, b.memory, null);
        b.* = .{};
    }

    /// Made again if it can't hold `want`. Nothing may be drawing from it.
    fn grow(b: *Buffer, g: *const Guest, want: usize, usage: Vk.VkBufferUsageFlags) Error!void {
        if (want <= b.room) return;
        const bigger: Buffer = try .init(g, root.roomFor(want), usage);
        b.deinit(g);
        b.* = bigger;
    }
};

/// One of our submits, and what it draws from.
const Slot = struct {
    commands: Vk.VkCommandBuffer = undefined,

    fence: Vk.VkFence = none(Vk.VkFence),

    /// Its fence needs waiting for.
    pending: bool = false,

    /// What the present, or who's next, waits on.
    semaphore: Vk.VkSemaphore = none(Vk.VkSemaphore),
    vertices: Buffer = .{},
    indices: Buffer = .{},
};

const Texture = struct {
    image: Vk.VkImage = none(Vk.VkImage),
    memory: Vk.VkDeviceMemory = none(Vk.VkDeviceMemory),
    view: Vk.VkImageView = none(Vk.VkImageView),

    /// Its set for drawing, from `pools`, by where the texture is.
    set: Vk.VkDescriptorSet = none(Vk.VkDescriptorSet),
};

/// How many textures a descriptor pool has.
const pool_size = 256;

/// See `root.Guest`.
pub const Guest = struct {
    /// So many that a semaphore's only signalled again once the present that waited on it is long past.
    const in_flight = 16;

    a: std.mem.Allocator,
    device: Vk.VkDevice,
    queue: Vk.VkQueue,
    fns: Vk.Device,
    memory: Vk.VkPhysicalDeviceMemoryProperties = .{},

    /// Takes our place in what the game's present waits on.
    chain: root.Chain,
    commands: Vk.VkCommandPool = none(Vk.VkCommandPool),
    upload: Slot = .{},
    slots: [in_flight]Slot = @splat(.{}),
    next: usize = 0,

    /// `drawing` for each semaphore waited on. Reused.
    stages: std.ArrayList(Vk.VkPipelineStageFlags) = .empty,
    sampler: Vk.VkSampler = none(Vk.VkSampler),
    set_layout: Vk.VkDescriptorSetLayout = none(Vk.VkDescriptorSetLayout),
    layout: Vk.VkPipelineLayout = none(Vk.VkPipelineLayout),

    // For images of `format`
    format: Vk.VkFormat = .VK_FORMAT_UNDEFINED,
    pass: Vk.VkRenderPass = none(Vk.VkRenderPass),
    pipeline: Vk.VkPipeline = none(Vk.VkPipeline),

    // Of `swapchain` at `width` by `height`
    swapchain: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    targets: std.ArrayList(Target) = .empty,

    /// Each is found by where it is here, one less than its `root.Texture`. Null is free.
    textures: std.ArrayList(?Texture) = .empty,
    pools: std.ArrayList(Vk.VkDescriptorPool) = .empty,

    const Target = struct { view: Vk.VkImageView = none(Vk.VkImageView), frame: Vk.VkFramebuffer = none(Vk.VkFramebuffer) };

    /// Can only submit.
    fn bare(a: std.mem.Allocator, handles: anytype, chain: root.Chain) Error!Guest {
        const device: Vk.VkDevice = @fromBackingInt(@bitCast(handles.device));
        var g: Guest = .{ .a = a, .device = device, .queue = @fromBackingInt(@bitCast(handles.queue)), .fns = .load(device), .chain = chain };
        const instance: Vk.Instance = .load(@fromBackingInt(@bitCast(handles.instance)));
        if (!instance.has(.vkGetPhysicalDeviceMemoryProperties)) return error.Failed;
        instance.vkGetPhysicalDeviceMemoryProperties(@fromBackingInt(@bitCast(handles.physicalDevice)), &g.memory);
        errdefer g.deinit();

        var pool: Vk.VkCommandPoolCreateInfo = .{ .flags = .{ .VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT = true }, .queueFamilyIndex = handles.queueFamily };
        try check(g.fns.vkCreateCommandPool(device, &pool, null, &g.commands));
        try g.make(&g.upload);
        return g;
    }

    pub fn init(a: std.mem.Allocator, handles: anytype, chain: root.Chain) Error!Guest {
        var g: Guest = try .bare(a, handles, chain);
        errdefer g.deinit();
        const device = g.device;
        for (&g.slots) |*s| try g.make(s);
        var sampler: Vk.VkSamplerCreateInfo = .{ .magFilter = .VK_FILTER_LINEAR, .minFilter = .VK_FILTER_LINEAR, .mipmapMode = .VK_SAMPLER_MIPMAP_MODE_LINEAR, .addressModeU = .VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .addressModeV = .VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .addressModeW = .VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .maxLod = Vk.VK_LOD_CLAMP_NONE };
        try check(g.fns.vkCreateSampler(device, &sampler, null, &g.sampler));
        // Must match the bindings in `draw.slang`
        var bindings = [_]Vk.VkDescriptorSetLayoutBinding{
            .{ .binding = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .descriptorCount = 1, .stageFlags = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true } },
            .{ .binding = 2, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLER, .descriptorCount = 1, .stageFlags = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true }, .pImmutableSamplers = &g.sampler },
        };
        var set: Vk.VkDescriptorSetLayoutCreateInfo = .{ .bindingCount = bindings.len, .pBindings = &bindings[0] };
        try check(g.fns.vkCreateDescriptorSetLayout(device, &set, null, &g.set_layout));
        var range: Vk.VkPushConstantRange = .{ .stageFlags = shading, .size = @sizeOf(Shaders.Frame) };
        var layout: Vk.VkPipelineLayoutCreateInfo = .{ .setLayoutCount = 1, .pSetLayouts = &g.set_layout, .pushConstantRangeCount = 1, .pPushConstantRanges = &range };
        try check(g.fns.vkCreatePipelineLayout(device, &layout, null, &g.layout));
        return g;
    }

    fn make(g: *Guest, s: *Slot) Error!void {
        var commands: Vk.VkCommandBufferAllocateInfo = .{ .commandPool = g.commands, .level = .VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1 };
        try check(g.fns.vkAllocateCommandBuffers(g.device, &commands, &s.commands));
        var fence: Vk.VkFenceCreateInfo = .{};
        try check(g.fns.vkCreateFence(g.device, &fence, null, &s.fence));
        var semaphore: Vk.VkSemaphoreCreateInfo = .{};
        try check(g.fns.vkCreateSemaphore(g.device, &semaphore, null, &s.semaphore));
    }

    /// Vulkan takes destroying none as nothing to do.
    pub fn deinit(g: *Guest) void {
        const f = &g.fns;
        const d = g.device;
        g.letGo();
        g.forgetFormat();
        g.targets.deinit(g.a);
        g.stages.deinit(g.a);
        for (g.pools.items) |p| f.vkDestroyDescriptorPool(d, p, null);
        g.pools.deinit(g.a);
        g.textures.deinit(g.a);
        f.vkDestroyPipelineLayout(d, g.layout, null);
        f.vkDestroyDescriptorSetLayout(d, g.set_layout, null);
        f.vkDestroySampler(d, g.sampler, null);
        g.unmake(&g.upload);
        for (&g.slots) |*s| g.unmake(s);
        // Its command buffers go with it
        f.vkDestroyCommandPool(d, g.commands, null);
    }

    fn unmake(g: *Guest, s: *Slot) void {
        s.vertices.deinit(g);
        s.indices.deinit(g);
        g.fns.vkDestroySemaphore(g.device, s.semaphore, null);
        g.fns.vkDestroyFence(g.device, s.fence, null);
    }

    pub fn letGo(g: *Guest) void {
        g.settle();
        for (g.targets.items) |t| {
            g.fns.vkDestroyFramebuffer(g.device, t.frame, null);
            g.fns.vkDestroyImageView(g.device, t.view, null);
        }
        g.targets.clearRetainingCapacity();
        g.swapchain = 0;
    }

    /// Waits until the GPU has finished all of ours.
    fn settle(g: *Guest) void {
        for (&g.slots) |*s| g.wait(s) catch {};
    }

    fn wait(g: *Guest, s: *Slot) Error!void {
        if (!s.pending) return;
        s.pending = false;
        return check(g.fns.vkWaitForFences(g.device, 1, &s.fence, 1, forever));
    }

    fn allocate(g: *const Guest, needs: Vk.VkMemoryRequirements, want: Vk.VkMemoryPropertyFlags) Error!Vk.VkDeviceMemory {
        const wanted: u32 = @bitCast(want);
        const kind = for (g.memory.memoryTypes[0..g.memory.memoryTypeCount], 0..) |t, i| {
            if ((needs.memoryTypeBits >> @intCast(i)) & 1 == 0) continue;
            if (@as(u32, @bitCast(t.propertyFlags)) & wanted == wanted) break i;
        } else return error.Failed;
        var info: Vk.VkMemoryAllocateInfo = .{ .allocationSize = needs.size, .memoryTypeIndex = @intCast(kind) };
        var out: Vk.VkDeviceMemory = undefined;
        try check(g.fns.vkAllocateMemory(g.device, &info, null, &out));
        return out;
    }

    /// Once its last use is done.
    fn begin(g: *Guest, s: *Slot) Error!void {
        try g.wait(s);
        var info: Vk.VkCommandBufferBeginInfo = .{ .flags = .{ .VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT = true } };
        try check(g.fns.vkBeginCommandBuffer(s.commands, &info));
    }

    /// Submits after `waits` and signals `signals`. Passes them on even with nothing recorded, so a present never waits forever.
    fn submit(g: *Guest, s: *Slot, waits: []const u64, signals: []const u64) Error!void {
        const recorded = check(g.fns.vkEndCommandBuffer(s.commands));
        try g.stages.appendNTimes(g.a, drawing, waits.len -| g.stages.items.len);
        var info: Vk.VkSubmitInfo = .{
            .waitSemaphoreCount = @intCast(waits.len),
            .pWaitSemaphores = if (waits.len > 0) @ptrCast(@constCast(waits.ptr)) else null,
            .pWaitDstStageMask = if (waits.len > 0) &g.stages.items[0] else null,
            .commandBufferCount = if (recorded) 1 else |_| 0,
            .pCommandBuffers = &s.commands,
            .signalSemaphoreCount = @intCast(signals.len),
            .pSignalSemaphores = if (signals.len > 0) @ptrCast(@constCast(signals.ptr)) else null,
        };
        try check(g.fns.vkResetFences(g.device, 1, &s.fence));
        try check(g.fns.vkQueueSubmit(g.queue, 1, &info, s.fence));
        s.pending = true;
        return recorded;
    }

    // Textures

    pub fn create(g: *Guest, levels: []const root.Pixels) Error!root.Texture {
        var t: Texture = .{};
        errdefer g.free(&t);
        var image: Vk.VkImageCreateInfo = .{
            .imageType = .VK_IMAGE_TYPE_2D,
            .format = .VK_FORMAT_R8G8B8A8_UNORM,
            .extent = .{ .width = levels[0].width, .height = levels[0].height, .depth = 1 },
            .mipLevels = @intCast(levels.len),
            .arrayLayers = 1,
            .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
            .usage = .{ .VK_IMAGE_USAGE_SAMPLED_BIT = true, .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true },
        };
        try check(g.fns.vkCreateImage(g.device, &image, null, &t.image));
        var needs: Vk.VkMemoryRequirements = .{};
        g.fns.vkGetImageMemoryRequirements(g.device, t.image, &needs);
        t.memory = try g.allocate(needs, .{ .VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT = true });
        try check(g.fns.vkBindImageMemory(g.device, t.image, t.memory, 0));
        t.view = try g.viewOf(t.image, image.format, image.mipLevels);
        for (levels, 0..) |l, i| try g.fill(t.image, @intCast(i), .VK_IMAGE_LAYOUT_UNDEFINED, .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);

        const at = for (g.textures.items, 0..) |other, i| {
            if (other == null) break i;
        } else g.textures.items.len;
        if (at / pool_size == g.pools.items.len) {
            try g.pools.ensureUnusedCapacity(g.a, 1);
            var sizes = [_]Vk.VkDescriptorPoolSize{ .{ .type = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .descriptorCount = pool_size }, .{ .type = .VK_DESCRIPTOR_TYPE_SAMPLER, .descriptorCount = pool_size } };
            var info: Vk.VkDescriptorPoolCreateInfo = .{ .flags = .{ .VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT = true }, .maxSets = pool_size, .poolSizeCount = sizes.len, .pPoolSizes = &sizes[0] };
            var pool: Vk.VkDescriptorPool = undefined;
            try check(g.fns.vkCreateDescriptorPool(g.device, &info, null, &pool));
            g.pools.appendAssumeCapacity(pool);
        }
        if (at == g.textures.items.len) try g.textures.append(g.a, null);
        var info: Vk.VkDescriptorSetAllocateInfo = .{ .descriptorPool = g.pools.items[at / pool_size], .descriptorSetCount = 1, .pSetLayouts = &g.set_layout };
        try check(g.fns.vkAllocateDescriptorSets(g.device, &info, &t.set));
        var what: Vk.VkDescriptorImageInfo = .{ .imageView = t.view, .imageLayout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL };
        var write: Vk.VkWriteDescriptorSet = .{ .dstSet = t.set, .dstBinding = 1, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .pImageInfo = &what };
        g.fns.vkUpdateDescriptorSets(g.device, 1, &write, 0, null);
        g.textures.items[at] = t;
        return at + 1;
    }

    pub fn update(g: *Guest, texture: root.Texture, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        // Frames in flight may be sampling it
        g.settle();
        return g.fill(g.textures.items[@intCast(texture - 1)].?.image, 0, .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, at, pixels, pitch);
    }

    /// One level of `image`, which is in `layout`. Waits for it.
    fn fill(g: *Guest, image: Vk.VkImage, level: u32, layout: Vk.VkImageLayout, at: root.Region, pixels: [*]const u8, pitch: u32) Error!void {
        const row = @as(usize, at.width) * 4;
        var buffer: Buffer = try .init(g, row * at.height, .{ .VK_BUFFER_USAGE_TRANSFER_SRC_BIT = true });
        defer buffer.deinit(g);
        const out: [*]u8 = @ptrCast(buffer.at.?);
        for (0..at.height) |y| @memcpy(out[y * row ..][0..row], pixels[y * pitch ..][0..row]);

        const s = &g.upload;
        try g.begin(s);
        var barrier: Vk.VkImageMemoryBarrier = .{
            .dstAccessMask = .{ .VK_ACCESS_TRANSFER_WRITE_BIT = true },
            .oldLayout = layout,
            .newLayout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            .srcQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
            .image = image,
            .subresourceRange = .{ .aspectMask = color, .baseMipLevel = level, .levelCount = 1, .layerCount = 1 },
        };
        const transfer: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true };
        g.fns.vkCmdPipelineBarrier(s.commands, .{ .VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT = true }, transfer, .{}, 0, null, 0, null, 1, &barrier);
        var part: Vk.VkBufferImageCopy = .{
            .imageSubresource = .{ .aspectMask = color, .mipLevel = level, .layerCount = 1 },
            .imageOffset = .{ .x = @intCast(at.x), .y = @intCast(at.y) },
            .imageExtent = .{ .width = at.width, .height = at.height, .depth = 1 },
        };
        g.fns.vkCmdCopyBufferToImage(s.commands, buffer.buffer, image, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &part);
        barrier.srcAccessMask = barrier.dstAccessMask;
        barrier.dstAccessMask = .{ .VK_ACCESS_SHADER_READ_BIT = true };
        barrier.oldLayout = barrier.newLayout;
        barrier.newLayout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        g.fns.vkCmdPipelineBarrier(s.commands, transfer, .{ .VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT = true }, .{}, 0, null, 0, null, 1, &barrier);
        try g.submit(s, &.{}, &.{});
        try g.wait(s);
    }

    pub fn destroy(g: *Guest, texture: root.Texture) void {
        g.settle();
        const at: usize = @intCast(texture - 1);
        const held = &g.textures.items[at];
        _ = g.fns.vkFreeDescriptorSets(g.device, g.pools.items[at / pool_size], 1, &held.*.?.set);
        g.free(&held.*.?);
        held.* = null;
    }

    /// All but its set.
    fn free(g: *Guest, t: *const Texture) void {
        g.fns.vkDestroyImageView(g.device, t.view, null);
        g.fns.vkDestroyImage(g.device, t.image, null);
        g.fns.vkFreeMemory(g.device, t.memory, null);
    }

    fn viewOf(g: *Guest, image: Vk.VkImage, format: Vk.VkFormat, levels: u32) Error!Vk.VkImageView {
        var info: Vk.VkImageViewCreateInfo = .{ .image = image, .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = format, .subresourceRange = .{ .aspectMask = color, .levelCount = levels, .layerCount = 1 } };
        var out: Vk.VkImageView = undefined;
        try check(g.fns.vkCreateImageView(g.device, &info, null, &out));
        return out;
    }

    // Drawing

    pub fn draw(g: *Guest, handles: anytype, f: root.Frame) Error!void {
        const format: Vk.VkFormat = @fromBackingInt(@bitCast(handles.format));
        if (g.format != format) {
            g.letGo();
            try g.makeFormat(format);
        }
        if (g.swapchain != handles.swapchain or g.width != f.width or g.height != f.height) try g.makeTargets(@fromBackingInt(handles.swapchain), f.width, f.height);
        if (handles.imageIndex >= g.targets.items.len) return error.Failed;

        const s = &g.slots[g.next];
        g.next = (g.next + 1) % g.slots.len;
        try g.begin(s);
        const recorded = g.record(s, g.targets.items[handles.imageIndex].frame, &f);
        // Passed on whatever happened, as the present's still to come
        if (g.chain.pass(g.chain.ctx, @backingInt(s.semaphore))) |waits| try g.submit(s, waits, &.{@backingInt(s.semaphore)}) else try g.submit(s, &.{}, &.{});
        return recorded;
    }

    fn record(g: *Guest, s: *Slot, target: Vk.VkFramebuffer, f: *const root.Frame) Error!void {
        const n = f.count();
        try s.vertices.grow(g, n.vertices * @sizeOf(root.Vertex), .{ .VK_BUFFER_USAGE_VERTEX_BUFFER_BIT = true });
        try s.indices.grow(g, n.indices * @sizeOf(root.Index), .{ .VK_BUFFER_USAGE_INDEX_BUFFER_BIT = true });
        f.gather(@ptrCast(@alignCast(s.vertices.at.?)), @ptrCast(@alignCast(s.indices.at.?)));

        const c = s.commands;
        var pass: Vk.VkRenderPassBeginInfo = .{ .renderPass = g.pass, .framebuffer = target, .renderArea = .{ .extent = .{ .width = f.width, .height = f.height } } };
        g.fns.vkCmdBeginRenderPass(c, &pass, .VK_SUBPASS_CONTENTS_INLINE);
        defer g.fns.vkCmdEndRenderPass(c);
        var view: Vk.VkViewport = .{ .width = @floatFromInt(f.width), .height = @floatFromInt(f.height), .maxDepth = 1 };
        g.fns.vkCmdSetViewport(c, 0, 1, &view);
        g.fns.vkCmdBindPipeline(c, .VK_PIPELINE_BIND_POINT_GRAPHICS, g.pipeline);
        var constants = f.constants(switch (g.format) {
            .VK_FORMAT_R8G8B8A8_SRGB, .VK_FORMAT_B8G8R8A8_SRGB, .VK_FORMAT_A8B8G8R8_SRGB_PACK32 => true,
            else => false,
        });
        // Its clip space has y down
        constants.scale[1] *= -1;
        constants.offset[1] *= -1;
        var start: Vk.VkDeviceSize = 0;
        g.fns.vkCmdBindVertexBuffers(c, 0, 1, &s.vertices.buffer, &start);
        g.fns.vkCmdBindIndexBuffer(c, s.indices.buffer, 0, .VK_INDEX_TYPE_UINT32);
        var draws = f.draws();
        while (draws.next()) |one| {
            var cut: Vk.VkRect2D = .{ .offset = .{ .x = one.cut[0], .y = one.cut[1] }, .extent = .{ .width = @intCast(one.cut[2] - one.cut[0]), .height = @intCast(one.cut[3] - one.cut[1]) } };
            g.fns.vkCmdSetScissor(c, 0, 1, &cut);
            constants.sharp = @intFromBool(one.sharp);
            g.fns.vkCmdPushConstants(c, g.layout, shading, 0, @sizeOf(Shaders.Frame), &constants);
            g.fns.vkCmdBindDescriptorSets(c, .VK_PIPELINE_BIND_POINT_GRAPHICS, g.layout, 0, 1, &g.textures.items[@intCast(one.texture - 1)].?.set, 0, null);
            g.fns.vkCmdDrawIndexed(c, one.count, 1, one.first, @intCast(one.vertex), 0);
        }
    }

    fn makeTargets(g: *Guest, swapchain: Vk.VkSwapchainKHR, width: u32, height: u32) Error!void {
        g.letGo();
        errdefer g.letGo();
        var count: u32 = 0;
        try check(g.fns.vkGetSwapchainImagesKHR(g.device, swapchain, &count, null));
        if (count == 0) return error.Failed;
        const images = try g.a.alloc(Vk.VkImage, count);
        defer g.a.free(images);
        try check(g.fns.vkGetSwapchainImagesKHR(g.device, swapchain, &count, &images[0]));
        try g.targets.ensureTotalCapacity(g.a, count);
        for (images) |image| {
            const t = g.targets.addOneAssumeCapacity();
            t.* = .{};
            t.view = try g.viewOf(image, g.format, 1);
            var info: Vk.VkFramebufferCreateInfo = .{ .renderPass = g.pass, .attachmentCount = 1, .pAttachments = &t.view, .width = width, .height = height, .layers = 1 };
            try check(g.fns.vkCreateFramebuffer(g.device, &info, null, &t.frame));
        }
        g.swapchain = @backingInt(swapchain);
        g.width = width;
        g.height = height;
    }

    fn forgetFormat(g: *Guest) void {
        g.fns.vkDestroyPipeline(g.device, g.pipeline, null);
        g.fns.vkDestroyRenderPass(g.device, g.pass, null);
        g.pipeline = none(Vk.VkPipeline);
        g.pass = none(Vk.VkRenderPass);
        g.format = .VK_FORMAT_UNDEFINED;
    }

    fn makeFormat(g: *Guest, format: Vk.VkFormat) Error!void {
        g.forgetFormat();
        errdefer g.forgetFormat();
        var attachment: Vk.VkAttachmentDescription = .{
            .format = format,
            .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
            .loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD,
            .storeOp = .VK_ATTACHMENT_STORE_OP_STORE,
            .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .initialLayout = .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
            .finalLayout = .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
        };
        var reference: Vk.VkAttachmentReference = .{ .layout = .VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
        var subpass: Vk.VkSubpassDescription = .{ .colorAttachmentCount = 1, .pColorAttachments = &reference };
        // After whatever drew on it before, on this queue or behind the semaphores
        var after: Vk.VkSubpassDependency = .{
            .srcSubpass = Vk.VK_SUBPASS_EXTERNAL,
            .srcStageMask = drawing,
            .dstStageMask = drawing,
            .dstAccessMask = .{ .VK_ACCESS_COLOR_ATTACHMENT_READ_BIT = true, .VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT = true },
        };
        var pass: Vk.VkRenderPassCreateInfo = .{ .attachmentCount = 1, .pAttachments = &attachment, .subpassCount = 1, .pSubpasses = &subpass, .dependencyCount = 1, .pDependencies = &after };
        try check(g.fns.vkCreateRenderPass(g.device, &pass, null, &g.pass));

        const vs = try g.shader(compiled.spirv.vsList);
        defer g.fns.vkDestroyShaderModule(g.device, vs, null);
        const ps = try g.shader(compiled.spirv.psList);
        defer g.fns.vkDestroyShaderModule(g.device, ps, null);
        var stages = [_]Vk.VkPipelineShaderStageCreateInfo{
            .{ .stage = .{ .VK_SHADER_STAGE_VERTEX_BIT = true }, .module = vs, .pName = "main" },
            .{ .stage = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true }, .module = ps, .pName = "main" },
        };
        var binding: Vk.VkVertexInputBindingDescription = .{ .stride = @sizeOf(root.Vertex), .inputRate = .VK_VERTEX_INPUT_RATE_VERTEX };
        var attributes = [_]Vk.VkVertexInputAttributeDescription{
            .{ .location = 0, .format = .VK_FORMAT_R32G32_SFLOAT, .offset = @offsetOf(root.Vertex, "x") },
            .{ .location = 1, .format = .VK_FORMAT_R32G32_SFLOAT, .offset = @offsetOf(root.Vertex, "u") },
            .{ .location = 2, .format = .VK_FORMAT_R8G8B8A8_UNORM, .offset = @offsetOf(root.Vertex, "color") },
        };
        var input: Vk.VkPipelineVertexInputStateCreateInfo = .{ .vertexBindingDescriptionCount = 1, .pVertexBindingDescriptions = &binding, .vertexAttributeDescriptionCount = attributes.len, .pVertexAttributeDescriptions = &attributes[0] };
        var assembly: Vk.VkPipelineInputAssemblyStateCreateInfo = .{ .topology = .VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
        var view: Vk.VkPipelineViewportStateCreateInfo = .{ .viewportCount = 1, .scissorCount = 1 };
        var raster: Vk.VkPipelineRasterizationStateCreateInfo = .{ .polygonMode = .VK_POLYGON_MODE_FILL, .lineWidth = 1 };
        var samples: Vk.VkPipelineMultisampleStateCreateInfo = .{ .rasterizationSamples = .{ .VK_SAMPLE_COUNT_1_BIT = true } };
        var blend: Vk.VkPipelineColorBlendAttachmentState = .{
            .blendEnable = 1,
            .srcColorBlendFactor = .VK_BLEND_FACTOR_SRC_ALPHA,
            .dstColorBlendFactor = .VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .colorBlendOp = .VK_BLEND_OP_ADD,
            .srcAlphaBlendFactor = .VK_BLEND_FACTOR_ONE,
            .dstAlphaBlendFactor = .VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .alphaBlendOp = .VK_BLEND_OP_ADD,
            .colorWriteMask = .{ .VK_COLOR_COMPONENT_R_BIT = true, .VK_COLOR_COMPONENT_G_BIT = true, .VK_COLOR_COMPONENT_B_BIT = true, .VK_COLOR_COMPONENT_A_BIT = true },
        };
        var blending: Vk.VkPipelineColorBlendStateCreateInfo = .{ .attachmentCount = 1, .pAttachments = &blend };
        var changing = [_]Vk.VkDynamicState{ .VK_DYNAMIC_STATE_VIEWPORT, .VK_DYNAMIC_STATE_SCISSOR };
        var dynamic: Vk.VkPipelineDynamicStateCreateInfo = .{ .dynamicStateCount = changing.len, .pDynamicStates = &changing[0] };
        var info: Vk.VkGraphicsPipelineCreateInfo = .{
            .stageCount = stages.len,
            .pStages = &stages[0],
            .pVertexInputState = &input,
            .pInputAssemblyState = &assembly,
            .pViewportState = &view,
            .pRasterizationState = &raster,
            .pMultisampleState = &samples,
            .pColorBlendState = &blending,
            .pDynamicState = &dynamic,
            .layout = g.layout,
            .renderPass = g.pass,
        };
        try check(g.fns.vkCreateGraphicsPipelines(g.device, none(Vk.VkPipelineCache), 1, &info, null, &g.pipeline));
        g.format = format;
    }

    fn shader(g: *Guest, comptime code: []const u8) Error!Vk.VkShaderModule {
        const words: [code.len / 4]u32 = @bitCast(code[0..code.len].*);
        var info: Vk.VkShaderModuleCreateInfo = .{ .codeSize = code.len, .pCode = @constCast(&words[0]) };
        var out: Vk.VkShaderModule = undefined;
        try check(g.fns.vkCreateShaderModule(g.device, &info, null, &out));
        return out;
    }
};

/// What a swapchain's images are read back as, and if red and blue are the other way round.
fn readAs(format: Vk.VkFormat) ?struct { root.Format, bool } {
    return switch (format) {
        .VK_FORMAT_R8G8B8A8_UNORM, .VK_FORMAT_A8B8G8R8_UNORM_PACK32 => .{ .DXGI_FORMAT_R8G8B8A8_UNORM, false },
        .VK_FORMAT_R8G8B8A8_SRGB, .VK_FORMAT_A8B8G8R8_SRGB_PACK32 => .{ .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, false },
        .VK_FORMAT_B8G8R8A8_UNORM => .{ .DXGI_FORMAT_B8G8R8A8_UNORM, false },
        .VK_FORMAT_B8G8R8A8_SRGB => .{ .DXGI_FORMAT_B8G8R8A8_UNORM_SRGB, false },
        .VK_FORMAT_A2B10G10R10_UNORM_PACK32 => .{ .DXGI_FORMAT_R10G10B10A2_UNORM, false },
        .VK_FORMAT_A2R10G10B10_UNORM_PACK32 => .{ .DXGI_FORMAT_R10G10B10A2_UNORM, true },
        .VK_FORMAT_R16G16B16A16_SFLOAT => .{ .DXGI_FORMAT_R16G16B16A16_FLOAT, false },
        else => null,
    };
}

/// See `root.capture`. Signals the semaphores it waited on again, so the present works as before. Everything made here is freed after.
pub fn capture(a: std.mem.Allocator, handles: anytype, size: [2]u32, chain: root.Chain) root.CaptureError!root.Captured {
    if (!handles.copyable) return error.Unsupported;
    const format, const swaps = readAs(@fromBackingInt(@bitCast(handles.format))) orelse return error.Unsupported;
    var g: Guest = try .bare(a, handles, chain);
    defer g.deinit();
    const swapchain: Vk.VkSwapchainKHR = @fromBackingInt(handles.swapchain);
    var count: u32 = 0;
    try check(g.fns.vkGetSwapchainImagesKHR(g.device, swapchain, &count, null));
    if (handles.imageIndex >= count) return error.Failed;
    const images = try a.alloc(Vk.VkImage, count);
    defer a.free(images);
    try check(g.fns.vkGetSwapchainImagesKHR(g.device, swapchain, &count, &images[0]));
    const pitch = @as(usize, size[0]) * root.Captured.bytesOf(format).?;
    var buffer: Buffer = try .init(&g, pitch * size[1], .{ .VK_BUFFER_USAGE_TRANSFER_DST_BIT = true });
    defer buffer.deinit(&g);

    const s = &g.upload;
    try g.begin(s);
    const transfer: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true };
    const all: Vk.VkAccessFlags = .{ .VK_ACCESS_MEMORY_READ_BIT = true, .VK_ACCESS_MEMORY_WRITE_BIT = true };
    var barrier: Vk.VkImageMemoryBarrier = .{
        .srcAccessMask = all,
        .dstAccessMask = .{ .VK_ACCESS_TRANSFER_READ_BIT = true },
        .oldLayout = .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
        .newLayout = .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        .srcQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
        .image = images[handles.imageIndex],
        .subresourceRange = .{ .aspectMask = color, .levelCount = 1, .layerCount = 1 },
    };
    g.fns.vkCmdPipelineBarrier(s.commands, drawing, transfer, .{}, 0, null, 0, null, 1, &barrier);
    var part: Vk.VkBufferImageCopy = .{ .imageSubresource = .{ .aspectMask = color, .layerCount = 1 }, .imageExtent = .{ .width = size[0], .height = size[1], .depth = 1 } };
    g.fns.vkCmdCopyImageToBuffer(s.commands, barrier.image, .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buffer.buffer, 1, &part);
    std.mem.swap(Vk.VkImageLayout, &barrier.oldLayout, &barrier.newLayout);
    barrier.srcAccessMask = .{};
    barrier.dstAccessMask = all;
    var written: Vk.VkMemoryBarrier = .{ .srcAccessMask = .{ .VK_ACCESS_TRANSFER_WRITE_BIT = true }, .dstAccessMask = .{ .VK_ACCESS_HOST_READ_BIT = true } };
    g.fns.vkCmdPipelineBarrier(s.commands, transfer, .{ .VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT = true, .VK_PIPELINE_STAGE_HOST_BIT = true }, .{}, 1, &written, 0, null, 1, &barrier);
    const waits = chain.pass(chain.ctx, 0) orelse &.{};
    try g.submit(s, waits, waits);
    try g.wait(s);
    const c: root.Captured = try .copy(a, @ptrCast(buffer.at.?), pitch, size[0], size[1], format, false);
    if (swaps) c.swapTens();
    return c;
}

/// See `root.read`. Every level, copied to a buffer packed as `root.Levels` is, in the layout it says it's in between frames.
pub fn readTexture(a: std.mem.Allocator, handles: anytype, texture: root.Texture2D, chain: root.Chain) root.CaptureError!root.Read {
    if (texture.handle == 0) return error.Failed;
    var levels: root.Levels = try .init(a, formatOf(texture.format) orelse return error.Unsupported, texture.width, texture.height, texture.levels);
    errdefer levels.deinit(a);
    var g: Guest = try .bare(a, handles, chain);
    defer g.deinit();
    var buffer: Buffer = try .init(&g, levels.read.pixels.len, .{ .VK_BUFFER_USAGE_TRANSFER_DST_BIT = true });
    defer buffer.deinit(&g);
    const parts = try a.alloc(Vk.VkBufferImageCopy, texture.levels);
    defer a.free(parts);
    var offset: usize = 0;
    for (parts, 0..) |*p, l| {
        const level: u5 = @intCast(l);
        p.* = .{
            .bufferOffset = offset,
            .imageSubresource = .{ .aspectMask = color, .mipLevel = @intCast(l), .layerCount = 1 },
            .imageExtent = .{ .width = @max(texture.width >> level, 1), .height = @max(texture.height >> level, 1), .depth = 1 },
        };
        const shape = levels.shape(@intCast(l));
        offset += shape.row * shape.rows;
    }

    const s = &g.upload;
    try g.begin(s);
    const transfer: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true };
    const all: Vk.VkAccessFlags = .{ .VK_ACCESS_MEMORY_READ_BIT = true, .VK_ACCESS_MEMORY_WRITE_BIT = true };
    // Shader read only, as Unity leaves textures, unless it's said
    const between: Vk.VkImageLayout = @fromBackingInt(@intCast(if (texture.state == 0) 5 else texture.state));
    var barrier: Vk.VkImageMemoryBarrier = .{
        .srcAccessMask = all,
        .dstAccessMask = .{ .VK_ACCESS_TRANSFER_READ_BIT = true },
        .oldLayout = between,
        .newLayout = .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        .srcQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
        .image = @fromBackingInt(texture.handle),
        .subresourceRange = .{ .aspectMask = color, .levelCount = texture.levels, .layerCount = 1 },
    };
    const every: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_ALL_COMMANDS_BIT = true };
    g.fns.vkCmdPipelineBarrier(s.commands, every, transfer, .{}, 0, null, 0, null, 1, &barrier);
    g.fns.vkCmdCopyImageToBuffer(s.commands, barrier.image, .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buffer.buffer, @intCast(parts.len), &parts[0]);
    std.mem.swap(Vk.VkImageLayout, &barrier.oldLayout, &barrier.newLayout);
    barrier.srcAccessMask = .{};
    barrier.dstAccessMask = all;
    var written: Vk.VkMemoryBarrier = .{ .srcAccessMask = .{ .VK_ACCESS_TRANSFER_WRITE_BIT = true }, .dstAccessMask = .{ .VK_ACCESS_HOST_READ_BIT = true } };
    g.fns.vkCmdPipelineBarrier(s.commands, transfer, .{ .VK_PIPELINE_STAGE_ALL_COMMANDS_BIT = true, .VK_PIPELINE_STAGE_HOST_BIT = true }, .{}, 1, &written, 0, null, 1, &barrier);
    const waits = chain.pass(chain.ctx, 0) orelse &.{};
    try g.submit(s, waits, waits);
    try g.wait(s);
    @memcpy(levels.read.pixels, @as([*]const u8, @ptrCast(buffer.at.?))[0..levels.read.pixels.len]);
    return levels.read;
}

/// A `VkFormat` as DXGI has it, of those read back.
fn formatOf(format: u32) ?root.Format {
    return switch (format) {
        37 => .DXGI_FORMAT_R8G8B8A8_UNORM,
        43 => .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB,
        44 => .DXGI_FORMAT_B8G8R8A8_UNORM,
        50 => .DXGI_FORMAT_B8G8R8A8_UNORM_SRGB,
        64 => .DXGI_FORMAT_R10G10B10A2_UNORM,
        97 => .DXGI_FORMAT_R16G16B16A16_FLOAT,
        109 => .DXGI_FORMAT_R32G32B32A32_FLOAT,
        131, 133 => .DXGI_FORMAT_BC1_UNORM,
        132, 134 => .DXGI_FORMAT_BC1_UNORM_SRGB,
        135 => .DXGI_FORMAT_BC2_UNORM,
        137 => .DXGI_FORMAT_BC3_UNORM,
        138 => .DXGI_FORMAT_BC3_UNORM_SRGB,
        139 => .DXGI_FORMAT_BC4_UNORM,
        141 => .DXGI_FORMAT_BC5_UNORM,
        143 => .DXGI_FORMAT_BC6H_UF16,
        145 => .DXGI_FORMAT_BC7_UNORM,
        146 => .DXGI_FORMAT_BC7_UNORM_SRGB,
        else => null,
    };
}

/// A `Live`'s textures, for games whose device can open D3D11 ones. Made on our own device and opened on theirs.
pub const Shared = struct {
    on: d3d11.Device,

    /// Where it stays, for the textures.
    g: *Guest,
    family: u32,
    swapchain: u64,
    format: u32,
    images: []Vk.VkImage,

    /// Red and blue are the other way round in theirs.
    swaps: bool,
    desc: struct { Width: u32, Height: u32 },
    awaited: Awaited(Opened),
    timer: ?Timer,

    /// The last finished one, until its time is read.
    timed: ?u8 = null,

    const as: Vk.VkExternalMemoryHandleTypeFlags = .{ .VK_EXTERNAL_MEMORY_HANDLE_TYPE_D3D11_TEXTURE_KMT_BIT = true };

    const Opened = struct {
        g: *Guest,
        texture: *D.ID3D11Texture2D,
        image: Vk.VkImage = none(Vk.VkImage),
        memory: Vk.VkDeviceMemory = none(Vk.VkDeviceMemory),

        /// Its copy's.
        slot: Slot = .{},

        pub fn deinit(t: Opened) void {
            var slot = t.slot;
            t.g.wait(&slot) catch {};
            t.g.unmake(&slot);
            t.g.fns.vkDestroyImage(t.g.device, t.image, null);
            t.g.fns.vkFreeMemory(t.g.device, t.memory, null);
            com.release(t.texture);
        }

        pub fn arrived(t: *Opened) Error!bool {
            const done = t.g.fns.vkGetFenceStatus(t.g.device, t.slot.fence);
            if (done == .VK_NOT_READY) return false;
            try check(done);
            t.slot.pending = false;
            return true;
        }
    };

    /// The frame about to be shown.
    pub const Back = struct {
        device: usize,
        queue: usize,
        swapchain: u64,
        instance: usize,
        physicalDevice: usize,
        queueFamily: u32,
        format: u32,
        imageIndex: u32,
        copyable: bool,
        with: Live.With,

        pub fn of(handles: anytype, with: Live.With) Error!Back {
            var b: Back = undefined;
            b.with = with;
            inline for (.{ "device", "queue", "swapchain", "instance", "physicalDevice", "queueFamily", "format", "imageIndex", "copyable" }) |name| @field(b, name) = @field(handles, name);
            return b;
        }

        pub fn release(_: *const Back) void {}
    };

    pub fn init(back: *const Back) (Error || error{TooLate})!Shared {
        const device: Vk.VkDevice = @fromBackingInt(@bitCast(back.device));
        if (Vk.vkGetDeviceProcAddr(device, "vkGetMemoryWin32HandlePropertiesKHR") == null) return error.TooLate;
        if (!back.copyable) return error.Failed;
        const format, const swaps = readAs(@fromBackingInt(@bitCast(back.format))) orelse return error.Failed;
        const a = back.with.a;
        const g = try a.create(Guest);
        errdefer a.destroy(g);
        g.* = try .bare(a, back, back.with.chain);
        errdefer g.deinit();
        const swapchain: Vk.VkSwapchainKHR = @fromBackingInt(back.swapchain);
        var count: u32 = 0;
        try check(g.fns.vkGetSwapchainImagesKHR(device, swapchain, &count, null));
        if (count == 0) return error.Failed;
        const images = try a.alloc(Vk.VkImage, count);
        errdefer a.free(images);
        try check(g.fns.vkGetSwapchainImagesKHR(device, swapchain, &count, &images[0]));

        // Nothing but its textures is asked of it
        const on = d3d11.Device.createQuiet() catch return error.Failed;
        errdefer on.release();
        const size = back.with.size;
        const awaited: Awaited(Opened) = try .init(Make{ .on = on, .g = g, .size = size, .format = dxgi.plain(format) });
        return .{
            .on = on,
            .g = g,
            .family = back.queueFamily,
            .swapchain = back.swapchain,
            .format = back.format,
            .images = images,
            .swaps = swaps,
            .desc = .{ .Width = size[0], .Height = size[1] },
            .awaited = awaited,
            .timer = Timer.init(g, back),
        };
    }

    const Make = struct {
        on: d3d11.Device,
        g: *Guest,
        size: [2]u32,
        format: root.Format,

        pub fn texture(m: Make, handle: *usize) Error!Opened {
            const g = m.g;
            var desc: D.D3D11_TEXTURE2D_DESC = .{
                .Width = m.size[0],
                .Height = m.size[1],
                .MipLevels = 1,
                .ArraySize = 1,
                .Format = m.format,
                .SampleDesc = .{ .Count = 1 },
                .BindFlags = .{ .D3D11_BIND_SHADER_RESOURCE = true, .D3D11_BIND_RENDER_TARGET = true },
                .MiscFlags = .{ .D3D11_RESOURCE_MISC_SHARED = true },
            };
            var t: Opened = .{ .g = g, .texture = undefined };
            try dxgi.check(m.on.device.CreateTexture2D(&desc, null, &t.texture));
            errdefer t.deinit();
            const resource = com.query(Dxgi.IDXGIResource, t.texture) orelse return error.Failed;
            defer com.release(resource);
            var shared: sys.Win32.Foundation.HANDLE = undefined;
            try dxgi.check(resource.GetSharedHandle(&shared));
            handle.* = @bitCast(@backingInt(shared));

            var opened: Vk.VkExternalMemoryImageCreateInfo = .{ .handleTypes = as };
            var image: Vk.VkImageCreateInfo = .{
                .pNext = &opened,
                .imageType = .VK_IMAGE_TYPE_2D,
                .format = switch (m.format) {
                    .DXGI_FORMAT_R8G8B8A8_UNORM => .VK_FORMAT_R8G8B8A8_UNORM,
                    .DXGI_FORMAT_B8G8R8A8_UNORM => .VK_FORMAT_B8G8R8A8_UNORM,
                    .DXGI_FORMAT_R10G10B10A2_UNORM => .VK_FORMAT_A2B10G10R10_UNORM_PACK32,
                    .DXGI_FORMAT_R16G16B16A16_FLOAT => .VK_FORMAT_R16G16B16A16_SFLOAT,
                    else => return error.Failed,
                },
                .extent = .{ .width = m.size[0], .height = m.size[1], .depth = 1 },
                .mipLevels = 1,
                .arrayLayers = 1,
                .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
                .usage = .{ .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true, .VK_IMAGE_USAGE_SAMPLED_BIT = true, .VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT = true },
            };
            try check(g.fns.vkCreateImage(g.device, &image, null, &t.image));
            var needs: Vk.VkMemoryRequirements = .{};
            g.fns.vkGetImageMemoryRequirements(g.device, t.image, &needs);
            const given_as: Vk.HANDLE = @bitCast(handle.*);
            var can_be: Vk.VkMemoryWin32HandlePropertiesKHR = .{};
            try check(g.fns.vkGetMemoryWin32HandlePropertiesKHR(g.device, as, given_as, &can_be));
            needs.memoryTypeBits &= can_be.memoryTypeBits;
            // It's on another GPU
            if (needs.memoryTypeBits == 0) return error.Failed;
            var only: Vk.VkMemoryDedicatedAllocateInfo = .{ .image = t.image };
            var from: Vk.VkImportMemoryWin32HandleInfoKHR = .{ .pNext = &only, .handleType = as, .handle = given_as };
            var info: Vk.VkMemoryAllocateInfo = .{ .pNext = &from, .allocationSize = needs.size, .memoryTypeIndex = @ctz(needs.memoryTypeBits) };
            try check(g.fns.vkAllocateMemory(g.device, &info, null, &t.memory));
            try check(g.fns.vkBindImageMemory(g.device, t.image, t.memory, 0));
            try g.make(&t.slot);
            return t;
        }
    };

    pub fn deinit(s: *Shared) void {
        s.awaited.deinit();
        if (s.timer) |*t| t.deinit(s.g);
        const a = s.g.a;
        a.free(s.images);
        s.g.deinit();
        a.destroy(s.g);
        s.on.release();
        s.* = undefined;
    }

    /// It's for frames like `back`.
    pub fn fits(s: *const Shared, back: *const Back) bool {
        const same_device = s.g.device == @as(Vk.VkDevice, @fromBackingInt(@bitCast(back.device))) and s.g.queue == @as(Vk.VkQueue, @fromBackingInt(@bitCast(back.queue)));
        return same_device and s.swapchain == back.swapchain and s.format == back.format and s.desc.Width == back.with.size[0] and s.desc.Height == back.with.size[1];
    }

    /// False if there's no free texture to copy to.
    pub fn copy(s: *Shared, back: *const Back, sent: Live.Sent, reading: [Live.most]bool) Error!bool {
        if (back.imageIndex >= s.images.len) return error.Failed;
        const t = s.awaited.take(reading) orelse return false;
        const g = s.g;
        try g.begin(&t.slot);
        const c = t.slot.commands;
        if (s.timer) |*x| x.begin(g, c, s.awaited.last);
        const transfer: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true };
        const all: Vk.VkAccessFlags = .{ .VK_ACCESS_MEMORY_READ_BIT = true, .VK_ACCESS_MEMORY_WRITE_BIT = true };
        var barriers = [_]Vk.VkImageMemoryBarrier{
            .{
                .srcAccessMask = all,
                .dstAccessMask = .{ .VK_ACCESS_TRANSFER_READ_BIT = true },
                .oldLayout = .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
                .newLayout = .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                .srcQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
                .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
                .image = s.images[back.imageIndex],
                .subresourceRange = .{ .aspectMask = color, .levelCount = 1, .layerCount = 1 },
            },
            // The old contents aren't needed, so there's no need to take it back from the reader
            .{
                .dstAccessMask = .{ .VK_ACCESS_TRANSFER_WRITE_BIT = true },
                .oldLayout = .VK_IMAGE_LAYOUT_UNDEFINED,
                .newLayout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                .srcQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
                .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
                .image = t.image,
                .subresourceRange = .{ .aspectMask = color, .levelCount = 1, .layerCount = 1 },
            },
        };
        g.fns.vkCmdPipelineBarrier(c, drawing, transfer, .{}, 0, null, 0, null, barriers.len, &barriers[0]);
        const one: Vk.VkImageSubresourceLayers = .{ .aspectMask = color, .layerCount = 1 };
        if (s.swaps) {
            const corner: Vk.VkOffset3D = .{ .x = @intCast(s.desc.Width), .y = @intCast(s.desc.Height), .z = 1 };
            var part: Vk.VkImageBlit = .{ .srcSubresource = one, .srcOffsets = .{ .{}, corner }, .dstSubresource = one, .dstOffsets = .{ .{}, corner } };
            g.fns.vkCmdBlitImage(c, barriers[0].image, .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, t.image, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &part, .VK_FILTER_NEAREST);
        } else {
            var part: Vk.VkImageCopy = .{ .srcSubresource = one, .dstSubresource = one, .extent = .{ .width = s.desc.Width, .height = s.desc.Height, .depth = 1 } };
            g.fns.vkCmdCopyImage(c, barriers[0].image, .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, t.image, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &part);
        }
        barriers[0].srcAccessMask = .{};
        barriers[0].dstAccessMask = all;
        std.mem.swap(Vk.VkImageLayout, &barriers[0].oldLayout, &barriers[0].newLayout);
        // Given over to D3D11
        barriers[1].srcAccessMask = .{ .VK_ACCESS_TRANSFER_WRITE_BIT = true };
        barriers[1].dstAccessMask = .{};
        barriers[1].oldLayout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        barriers[1].newLayout = .VK_IMAGE_LAYOUT_GENERAL;
        barriers[1].srcQueueFamilyIndex = s.family;
        barriers[1].dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_EXTERNAL;
        g.fns.vkCmdPipelineBarrier(c, transfer, drawing, .{}, 0, null, 0, null, barriers.len, &barriers[0]);
        if (s.timer) |*x| x.end(g, c, s.awaited.last);
        // The present still waits on its original semaphores
        const chain = back.with.chain;
        const waits = chain.pass(chain.ctx, 0) orelse &.{};
        try g.submit(&t.slot, waits, waits);
        s.awaited.sent(sent);
        return true;
    }

    pub fn arrived(s: *Shared) Error!?Live.Arrived {
        const a = try s.awaited.arrived() orelse return null;
        s.timed = a.place;
        return a;
    }

    pub fn given(s: *const Shared) Live.Given {
        return s.awaited.given;
    }

    /// What one took of the GPU, in nanoseconds, once each time it's known.
    pub fn took(s: *Shared) ?u64 {
        defer s.timed = null;
        return if (s.timer) |*t| t.read(s.g, s.timed orelse return null) else null;
    }
};

/// How long each place's copy takes the GPU.
const Timer = struct {
    pool: Vk.VkQueryPool,

    /// Nanoseconds in each of its ticks.
    period: f32,

    /// The bits of its times that count.
    mask: u64,

    /// Null if the queue can't say.
    fn init(g: *const Guest, back: *const Shared.Back) ?Timer {
        const instance: Vk.Instance = .load(@fromBackingInt(@bitCast(back.instance)));
        const gpu: Vk.VkPhysicalDevice = @fromBackingInt(@bitCast(back.physicalDevice));
        var families: [16]Vk.VkQueueFamilyProperties = undefined;
        var count: u32 = families.len;
        instance.vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, &families[0]);
        if (back.queueFamily >= count) return null;
        const bits = families[back.queueFamily].timestampValidBits;
        if (bits == 0 or bits > 64) return null;
        var properties: Vk.VkPhysicalDeviceProperties = undefined;
        instance.vkGetPhysicalDeviceProperties(gpu, &properties);
        var info: Vk.VkQueryPoolCreateInfo = .{ .queryType = .VK_QUERY_TYPE_TIMESTAMP, .queryCount = Live.most * 2 };
        var t: Timer = .{ .pool = undefined, .period = properties.limits.timestampPeriod, .mask = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - bits) };
        check(g.fns.vkCreateQueryPool(g.device, &info, null, &t.pool)) catch return null;
        return t;
    }

    fn deinit(t: *Timer, g: *const Guest) void {
        g.fns.vkDestroyQueryPool(g.device, t.pool, null);
    }

    fn begin(t: *Timer, g: *const Guest, c: Vk.VkCommandBuffer, place: u8) void {
        g.fns.vkCmdResetQueryPool(c, t.pool, @as(u32, place) * 2, 2);
        g.fns.vkCmdWriteTimestamp(c, drawing, t.pool, @as(u32, place) * 2);
    }

    fn end(t: *Timer, g: *const Guest, c: Vk.VkCommandBuffer, place: u8) void {
        g.fns.vkCmdWriteTimestamp(c, .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true }, t.pool, @as(u32, place) * 2 + 1);
    }

    fn read(t: *Timer, g: *const Guest, place: u8) ?u64 {
        var times: [2]u64 = undefined;
        if (g.fns.vkGetQueryPoolResults(g.device, t.pool, @as(u32, place) * 2, 2, @sizeOf(@TypeOf(times)), &times, @sizeOf(u64), .{ .VK_QUERY_RESULT_64_BIT = true }) != .VK_SUCCESS) return null;
        return @intFromFloat(@as(f64, @floatFromInt((times[1] -% times[0]) & t.mask)) * t.period);
    }
};
