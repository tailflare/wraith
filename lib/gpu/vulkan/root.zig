//! `Device` for Vulkan, by our own command buffers on the game's queue.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const root = @import("../root.zig");
const Shared = @import("../Shared.zig");

const Error = root.Error;
const Failure = root.Failure;

const sharing = @import("sharing.zig");

pub const Painter = @import("Painter.zig");

pub const color: Vk.VkImageAspectFlags = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true };

pub const every: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_ALL_COMMANDS_BIT = true };
pub const any: Vk.VkAccessFlags = .{ .VK_ACCESS_MEMORY_READ_BIT = true, .VK_ACCESS_MEMORY_WRITE_BIT = true };

pub fn none(comptime T: type) T {
    return os.sys.none(T);
}

pub fn check(result: Vk.VkResult) Failure!void {
    if (@backingInt(result) >= 0) return;
    return if (result == .VK_ERROR_DEVICE_LOST) error.DeviceLost else error.Failed;
}

/// What an image is read back as.
pub fn formatOf(format: Vk.VkFormat) ?root.Format {
    return switch (format) {
        .VK_FORMAT_A8B8G8R8_UNORM_PACK32 => .r8g8b8a8_unorm,
        .VK_FORMAT_A8B8G8R8_SRGB_PACK32 => .r8g8b8a8_srgb,
        .VK_FORMAT_S8_UINT => .r8_uint,
        else => .fromVulkan(@bitCast(@backingInt(format))),
    };
}

/// A depth format's depth, and what it's read back as.
pub const Depth = struct {
    format: root.Format,

    /// 24 bits under 8 of anything, made R32.
    is_24: bool = false,

    has_stencil: bool = false,

    /// As Direct3D has it.
    pub fn dxgi(x: Depth) root.Dxgi {
        return if (x.is_24) .DXGI_FORMAT_D24_UNORM_S8_UINT else if (x.format == .r16_unorm) .DXGI_FORMAT_D16_UNORM else .DXGI_FORMAT_D32_FLOAT;
    }

    pub fn of(format: Vk.VkFormat) ?Depth {
        return switch (format) {
            .VK_FORMAT_D16_UNORM => .{ .format = .r16_unorm },
            .VK_FORMAT_D16_UNORM_S8_UINT => .{ .format = .r16_unorm, .has_stencil = true },
            .VK_FORMAT_X8_D24_UNORM_PACK32 => .{ .format = .r32_sfloat, .is_24 = true },
            .VK_FORMAT_D24_UNORM_S8_UINT => .{ .format = .r32_sfloat, .is_24 = true, .has_stencil = true },
            .VK_FORMAT_D32_SFLOAT => .{ .format = .r32_sfloat },
            .VK_FORMAT_D32_SFLOAT_S8_UINT => .{ .format = .r32_sfloat, .has_stencil = true },
            else => null,
        };
    }
};

/// Whether its depth and stencil are apart, as planes of `States`.
pub fn hasStencilToo(format: Vk.VkFormat) bool {
    return (Depth.of(format) orelse return false).has_stencil;
}

/// What's read of one: its color, its depth, or its stencil if that's all it has.
pub fn aspectsOf(format: Vk.VkFormat) Vk.VkImageAspectFlags {
    if (format == .VK_FORMAT_S8_UINT) return .{ .VK_IMAGE_ASPECT_STENCIL_BIT = true };
    return if (Depth.of(format) != null) .{ .VK_IMAGE_ASPECT_DEPTH_BIT = true } else color;
}

/// With its stencil, as an image's layout is for both.
pub fn allAspectsOf(format: Vk.VkFormat) Vk.VkImageAspectFlags {
    var out = aspectsOf(format);
    if (hasStencilToo(format)) out.VK_IMAGE_ASPECT_STENCIL_BIT = true;
    return out;
}

/// The caller's to destroy.
pub fn shader(d: *const Device, comptime code: []const u8) Failure!Vk.VkShaderModule {
    const words: [code.len / 4]u32 = @bitCast(code[0..code.len].*);
    var info: Vk.VkShaderModuleCreateInfo = .{ .codeSize = code.len, .pCode = @constCast(&words[0]) };
    var out: Vk.VkShaderModule = undefined;
    try check(d.fns.vkCreateShaderModule(d.device, &info, null, &out));
    return out;
}

/// A texture of ours. `view` is none where nothing draws with it.
pub const Image = struct {
    image: Vk.VkImage = none(Vk.VkImage),
    memory: Vk.VkDeviceMemory = none(Vk.VkDeviceMemory),
    view: Vk.VkImageView = none(Vk.VkImageView),

    /// Vulkan takes destroying none as nothing to do.
    pub fn deinit(i: Image, d: *const Device) void {
        d.fns.vkDestroyImageView(d.device, i.view, null);
        d.fns.vkDestroyImage(d.device, i.image, null);
        d.fns.vkFreeMemory(d.device, i.memory, null);
    }
};

/// A buffer of ours that shaders use.
pub const Storage = struct {
    buffer: Vk.VkBuffer = none(Vk.VkBuffer),
    memory: Vk.VkDeviceMemory = none(Vk.VkDeviceMemory),

    pub fn deinit(s: Storage, d: *const Device) void {
        d.fns.vkDestroyBuffer(d.device, s.buffer, null);
        d.fns.vkFreeMemory(d.device, s.memory, null);
    }
};

/// Made for one format.
pub const Pipeline = struct {
    pass: Vk.VkRenderPass = none(Vk.VkRenderPass),
    pipeline: Vk.VkPipeline = none(Vk.VkPipeline),

    pub const all: Vk.VkColorComponentFlags = .{ .VK_COLOR_COMPONENT_R_BIT = true, .VK_COLOR_COMPONENT_G_BIT = true, .VK_COLOR_COMPONENT_B_BIT = true, .VK_COLOR_COMPONENT_A_BIT = true };

    pub const How = struct {
        /// Of what it draws in, whose layout is `left` before and after.
        format: Vk.VkFormat,

        left: Vk.VkImageLayout,
        layout: Vk.VkPipelineLayout,
        vs: Vk.VkShaderModule,
        ps: Vk.VkShaderModule,
        input: Vk.VkPipelineVertexInputStateCreateInfo = .{},
        blend: Vk.VkPipelineColorBlendAttachmentState = .{ .colorWriteMask = all },
    };

    /// Draws triangles over what's there.
    pub fn init(d: *const Device, how: How) Failure!Pipeline {
        var x: Pipeline = .{};
        errdefer x.deinit(d);
        var attachment: Vk.VkAttachmentDescription = .{
            .format = how.format,
            .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
            .loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD,
            .storeOp = .VK_ATTACHMENT_STORE_OP_STORE,
            .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .initialLayout = how.left,
            .finalLayout = how.left,
        };
        var reference: Vk.VkAttachmentReference = .{ .layout = .VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
        var subpass: Vk.VkSubpassDescription = .{ .colorAttachmentCount = 1, .pColorAttachments = &reference };
        const target: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT = true };
        // After whatever drew on it before, on this queue or behind the semaphores
        var after: Vk.VkSubpassDependency = .{
            .srcSubpass = Vk.VK_SUBPASS_EXTERNAL,
            .srcStageMask = every,
            .dstStageMask = target,
            .srcAccessMask = .{ .VK_ACCESS_MEMORY_WRITE_BIT = true },
            .dstAccessMask = .{ .VK_ACCESS_COLOR_ATTACHMENT_READ_BIT = true, .VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT = true },
        };
        var pass: Vk.VkRenderPassCreateInfo = .{ .attachmentCount = 1, .pAttachments = &attachment, .subpassCount = 1, .pSubpasses = &subpass, .dependencyCount = 1, .pDependencies = &after };
        try check(d.fns.vkCreateRenderPass(d.device, &pass, null, &x.pass));
        var stages = [_]Vk.VkPipelineShaderStageCreateInfo{
            .{ .stage = .{ .VK_SHADER_STAGE_VERTEX_BIT = true }, .module = how.vs, .pName = "main" },
            .{ .stage = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true }, .module = how.ps, .pName = "main" },
        };
        var input = how.input;
        var blend = how.blend;
        var assembly: Vk.VkPipelineInputAssemblyStateCreateInfo = .{ .topology = .VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
        var view: Vk.VkPipelineViewportStateCreateInfo = .{ .viewportCount = 1, .scissorCount = 1 };
        var raster: Vk.VkPipelineRasterizationStateCreateInfo = .{ .polygonMode = .VK_POLYGON_MODE_FILL, .lineWidth = 1 };
        var samples: Vk.VkPipelineMultisampleStateCreateInfo = .{ .rasterizationSamples = .{ .VK_SAMPLE_COUNT_1_BIT = true } };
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
            .layout = how.layout,
            .renderPass = x.pass,
        };
        try check(d.fns.vkCreateGraphicsPipelines(d.device, none(Vk.VkPipelineCache), 1, &info, null, &x.pipeline));
        return x;
    }

    pub fn deinit(p: Pipeline, d: *const Device) void {
        d.fns.vkDestroyPipeline(d.device, p.pipeline, null);
        d.fns.vkDestroyRenderPass(d.device, p.pass, null);
    }
};

pub const Spots = @import("Spots.zig");

/// The game's `VkDevice` can't be held, so it's released before that goes. A `Reading` still about gives `DeviceLost`.
pub const Device = struct {
    /// Buffers that are free are let go past this many bytes.
    const most_free = 64 << 20;

    /// The longest wait for the GPU as it's closed, in milliseconds.
    pub const patience = 2000;

    a: std.mem.Allocator,
    shares: Shared.Shares(Device) = .{},

    /// Makes what's shared. Null until there is any, and under the lock of `shares`.
    sharer: ?*os.sys.Win32.Graphics.Direct3D11.ID3D11Device = null,

    /// What `send` submits, once there is any.
    next: ?*Commands = null,

    /// Of the last frame's swapchain. Reused.
    images: std.ArrayList(Vk.VkImage) = .empty,

    refs: os.atomic.Value(u32) = .init(1),
    device: Vk.VkDevice,
    gpu: Vk.VkPhysicalDevice,
    instance: Vk.Instance,
    queue: Vk.VkQueue,
    family: u32,
    fns: Vk.Device,
    memory: Vk.VkPhysicalDeviceMemoryProperties = .{},
    pool: Vk.VkCommandPool = none(Vk.VkCommandPool),

    /// The number of our last submit, and of the last known to be done.
    sent: u64 = 0,
    finished: os.atomic.Value(u64) = .init(0),

    /// To wait for each semaphore. Reused.
    stages: std.ArrayList(Vk.VkPipelineStageFlags) = .empty,

    /// Shared while a `Reading` uses the game's device.
    open: os.sync.RwLock = .{},

    is_closed: bool = false,

    /// For what follows.
    lock: os.sync.Mutex = .{},

    commands: std.ArrayList(*Commands) = .empty,
    buffers: std.ArrayList(*Buffer) = .empty,
    retired: std.ArrayList(Retired) = .empty,

    const Object = union(enum) { image: Image, pipeline: Pipeline, spots: *Spots, set: Spots.Set };

    /// Freed once submit `done` is.
    const Retired = struct { object: Object, done: u64 };

    pub const Commands = struct {
        buffer: Vk.VkCommandBuffer = undefined,
        fence: Vk.VkFence = none(Vk.VkFence),
        is_taken: bool = true,

        /// Its last submit's number, and how many wait for that.
        done: u64 = 0,
        waiting: u32 = 0,
    };

    /// Mapped while it's there. Free once it's given back and submit `done` is.
    pub const Buffer = struct {
        kind: Kind,
        buffer: Vk.VkBuffer = none(Vk.VkBuffer),
        memory: Vk.VkDeviceMemory = none(Vk.VkDeviceMemory),
        bytes: [*]u8 = undefined,
        size: u64,
        is_taken: bool = true,
        done: u64 = 0,

        /// What we do to it.
        pub const Kind = enum { read, write };

        /// Under the device's lock.
        fn isFree(b: *const Buffer) bool {
            return !b.is_taken;
        }
    };

    /// A `Shared` one there.
    pub const Held = sharing.Held;

    pub fn makeShared(d: *Device, shape: *const Shared.Shape, x: *Shared) Failure!Held {
        return .init(d, shape, x);
    }

    pub fn freeShared(d: *Device, held: *Held) void {
        held.deinit(d);
    }

    pub fn arrived(d: *Device, x: *Shared, held: *const Held) Failure!void {
        return held.arrived(d, x);
    }

    /// Nothing's to be done, as its memory is always mapped.
    pub fn again(_: *Device, _: *Held) void {}

    /// The number of the last submit, or of the one that's being recorded.
    pub fn mark(d: *Device) Failure!u64 {
        return d.sent + @intFromBool(d.next != null);
    }

    pub fn reached(d: *Device) Failure!u64 {
        d.lock.lock();
        defer d.lock.unlock();
        _ = d.look(d.finished.load(.acquire) +| 1);
        const at = d.finished.load(.acquire);
        return if (at == std.math.maxInt(u64)) error.DeviceLost else at;
    }

    /// Submits what's been shared, after the semaphores the game's present `waits` on. Gives its number.
    pub fn send(d: *Device, waits: []const u64) Failure!u64 {
        const c = d.next orelse try d.takeCommands();
        d.next = null;
        return d.submit(c, waits);
    }

    /// Copies `part` of `texture` in `commands` of the game's, outside a render pass, or in the next to `send`. Over what the same commands copied to `into` if it can.
    pub fn share(d: *Device, commands: ?Vk.VkCommandBuffer, texture: root.Texture, part: Shared.Part, into: ?*Shared, why: *root.Unsupported) Error!*Shared {
        const way: sharing.Way = try .init(d, &texture, part, why);
        if (into) |x| if (d.shares.find(x)) |one| if (way.fits(x, &one.held)) {
            way.record(d, commands.?, &one.held);
            return x;
        };
        const one = try d.shares.take(d, way.shape, way.of);
        errdefer one.it.release();
        try way.prepare(d, &one.held);
        // Last, as one that's begun is always sent
        const c = commands orelse c: {
            if (d.next == null) d.next = try d.takeCommands();
            break :c d.next.?.buffer;
        };
        one.held.is_lent = commands != null;
        way.record(d, c, &one.held);
        return one.it;
    }

    /// The frame about to be shown, which is `size` big.
    pub fn shareFrame(d: *Device, on: anytype, size: [2]u32, why: *root.Unsupported) Error!*Shared {
        return d.share(null, try d.backOf(on, size, why), .{}, null, why);
    }

    /// The next submit, if there's any to make. For the caller to drop.
    pub fn sending(d: *Device) ?Sent {
        if (d.next == null) return null;
        d.ref();
        return .{ .device = d, .number = d.sent + 1 };
    }

    pub fn step(d: *Device) Failure!void {
        try d.shares.step(d);
    }

    /// `on` has the game's handles.
    pub fn create(a: std.mem.Allocator, on: anytype) Failure!*Device {
        const instance: Vk.Instance = .load(@fromBackingInt(@bitCast(on.instance)));
        if (!instance.has(.vkGetPhysicalDeviceMemoryProperties)) return error.Failed;
        const device: Vk.VkDevice = @fromBackingInt(@bitCast(on.device));
        const d = try a.create(Device);
        errdefer a.destroy(d);
        d.* = .{ .a = a, .device = device, .gpu = @fromBackingInt(@bitCast(on.physicalDevice)), .instance = instance, .queue = @fromBackingInt(@bitCast(on.queue)), .family = on.queueFamily, .fns = .load(device) };
        instance.vkGetPhysicalDeviceMemoryProperties(d.gpu, &d.memory);
        var pool: Vk.VkCommandPoolCreateInfo = .{ .flags = .{ .VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT = true }, .queueFamilyIndex = on.queueFamily };
        try check(d.fns.vkCreateCommandPool(device, &pool, null, &d.pool));
        return d;
    }

    /// One for another of the game's queues, which is only `follow`ed.
    pub fn like(d: *const Device, queue: Vk.VkQueue) Failure!*Device {
        const x = try d.a.create(Device);
        errdefer d.a.destroy(x);
        x.* = .{ .a = d.a, .device = d.device, .gpu = d.gpu, .instance = d.instance, .queue = queue, .family = d.family, .fns = d.fns, .memory = d.memory };
        var pool: Vk.VkCommandPoolCreateInfo = .{ .flags = .{ .VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT = true }, .queueFamilyIndex = d.family };
        try check(d.fns.vkCreateCommandPool(d.device, &pool, null, &x.pool));
        return x;
    }

    /// Has `sent` be what's reached once the GPU's done with all the queue's been given.
    pub fn follow(d: *Device) Failure!void {
        const c = try d.freeCommands();
        errdefer d.giveCommands(c);
        try check(d.fns.vkResetFences(d.device, 1, &c.fence));
        try check(d.fns.vkQueueSubmit(d.queue, 0, null, c.fence));
        d.lock.lock();
        defer d.lock.unlock();
        d.sent += 1;
        c.done = d.sent;
        c.is_taken = false;
    }

    /// Before the game's device goes.
    pub fn release(d: *Device) void {
        {
            d.open.lock();
            defer d.open.unlock();
            // The GPU may still use the rest
            const is_done = d.waitFor(d.sent, patience);
            for (d.shares.all.items) |one| {
                // As can commands of the game's that copy into one
                if (!is_done or (one.held.is_lent and one.it.refs.holders() > 1)) one.held = .{};
            }
            d.shares.deinit(d);
            if (d.sharer) |x| os.com.release(x);
            if (is_done) {
                for (d.retired.items) |r| d.free(r.object);
                for (d.buffers.items) |b| d.freeBuffer(b);
                for (d.commands.items) |c| d.fns.vkDestroyFence(d.device, c.fence, null);
                // Its command buffers go with it
                d.fns.vkDestroyCommandPool(d.device, d.pool, null);
            }
            for (d.buffers.items) |b| d.a.destroy(b);
            for (d.commands.items) |c| d.a.destroy(c);
            d.retired.deinit(d.a);
            d.buffers.deinit(d.a);
            d.commands.deinit(d.a);
            d.stages.deinit(d.a);
            d.images.deinit(d.a);
            d.is_closed = true;
            d.finished.store(std.math.maxInt(u64), .release);
        }
        d.unref();
    }

    pub fn ref(d: *Device) void {
        _ = d.refs.fetchAdd(1, .monotonic);
    }

    pub fn unref(d: *Device) void {
        if (d.refs.fetchSub(1, .acq_rel) == 1) d.a.destroy(d);
    }

    pub fn isOf(d: *const Device, on: anytype) bool {
        return d.device == @as(Vk.VkDevice, @fromBackingInt(@bitCast(on.device))) and d.queue == @as(Vk.VkQueue, @fromBackingInt(@bitCast(on.queue)));
    }

    pub fn fenceOf(d: *Device) ?Shared.Fence {
        return .{ .vulkan = d };
    }

    /// Whether submit `value` is done, on any thread. False once it's closed or lost.
    pub fn isAt(d: *Device, value: u64) bool {
        // Closing it can wait for our caller
        if (!d.open.tryLockShared()) return false;
        defer d.open.unlockShared();
        return !d.is_closed and d.isDone(value) and d.finished.load(.acquire) != std.math.maxInt(u64);
    }

    pub fn isDone(d: *Device, value: u64) bool {
        if (d.finished.load(.acquire) >= value) return true;
        d.lock.lock();
        defer d.lock.unlock();
        return d.look(value);
    }

    /// Under `lock`. Each fence is also after all that was submitted before it.
    fn look(d: *Device, value: u64) bool {
        var finished = d.finished.load(.acquire);
        if (finished >= value) return true;
        for (d.commands.items) |c| {
            if (c.done < value or c.done <= finished) continue;
            const status = d.fns.vkGetFenceStatus(d.device, c.fence);
            if (status == .VK_NOT_READY) continue;
            // Nothing's left to wait for on a lost one
            finished = if (status == .VK_SUCCESS) c.done else std.math.maxInt(u64);
        }
        d.finished.store(finished, .release);
        return finished >= value;
    }

    pub fn waitFor(d: *Device, value: u64, ms: u32) bool {
        if (d.isDone(value)) return true;
        const c = found: {
            d.lock.lock();
            defer d.lock.unlock();
            var first: ?*Commands = null;
            for (d.commands.items) |c| {
                if (c.done >= value and (first == null or c.done < first.?.done)) first = c;
            }
            const c = first orelse return false;
            // Its fence isn't used again meanwhile
            c.waiting += 1;
            break :found c;
        };
        _ = d.fns.vkWaitForFences(d.device, 1, &c.fence, 1, @as(u64, ms) * std.time.ns_per_ms);
        d.lock.lock();
        defer d.lock.unlock();
        c.waiting -= 1;
        return d.look(value);
    }

    /// Waits up to `ms` for all the queue has been given. On the thread the game presents on.
    pub fn finish(d: *Device, ms: u32) Failure!void {
        const done = try d.submit(try d.takeCommands(), &.{});
        if (!d.waitFor(done, ms)) return error.Failed;
    }

    /// Waits for all of ours, and lets go of what it used. False if the GPU's stuck.
    pub fn settle(d: *Device) bool {
        const is_done = d.waitFor(d.sent, patience);
        d.lock.lock();
        defer d.lock.unlock();
        d.sweep();
        return is_done;
    }

    /// Frees `object` once all that's been submitted is done.
    pub fn retire(d: *Device, object: Object) void {
        d.lock.lock();
        defer d.lock.unlock();
        d.sweep();
        // Never freed if there's nowhere to put it, as the GPU may be using it
        d.retired.append(d.a, .{ .object = object, .done = d.sent + @intFromBool(d.next != null) }) catch {};
    }

    fn free(d: *const Device, object: Object) void {
        switch (object) {
            // Another device's, whose lock isn't held
            .spots => |x| x.free(),
            inline else => |x| x.deinit(d),
        }
    }

    /// Open, to record in. On the thread the game presents on, as all that does.
    pub fn takeCommands(d: *Device) Failure!*Commands {
        const c = try d.freeCommands();
        errdefer d.giveCommands(c);
        var info: Vk.VkCommandBufferBeginInfo = .{ .flags = .{ .VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT = true } };
        try check(d.fns.vkBeginCommandBuffer(c.buffer, &info));
        return c;
    }

    fn freeCommands(d: *Device) Failure!*Commands {
        d.lock.lock();
        defer d.lock.unlock();
        for (d.commands.items) |c| if (!c.is_taken and c.waiting == 0 and d.look(c.done)) {
            c.is_taken = true;
            return c;
        };
        try d.commands.ensureUnusedCapacity(d.a, 1);
        const c = try d.a.create(Commands);
        errdefer d.a.destroy(c);
        c.* = .{};
        var fence: Vk.VkFenceCreateInfo = .{};
        try check(d.fns.vkCreateFence(d.device, &fence, null, &c.fence));
        errdefer d.fns.vkDestroyFence(d.device, c.fence, null);
        var info: Vk.VkCommandBufferAllocateInfo = .{ .commandPool = d.pool, .level = .VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1 };
        try check(d.fns.vkAllocateCommandBuffers(d.device, &info, &c.buffer));
        d.commands.appendAssumeCapacity(c);
        return c;
    }

    /// Without running them.
    pub fn giveCommands(d: *Device, c: *Commands) void {
        _ = d.fns.vkResetCommandBuffer(c.buffer, .{});
        d.lock.lock();
        defer d.lock.unlock();
        c.is_taken = false;
    }

    /// Runs `c` and has it back, whatever happens. After the semaphores the game's present `waits` on, which are signaled again. Gives its number.
    pub fn submit(d: *Device, c: *Commands, waits: []const u64) Failure!u64 {
        errdefer d.giveCommands(c);
        try check(d.fns.vkEndCommandBuffer(c.buffer));
        try d.stages.appendNTimes(d.a, every, waits.len -| d.stages.items.len);
        const semaphores: ?*Vk.VkSemaphore = if (waits.len > 0) @ptrCast(@constCast(waits.ptr)) else null;
        var info: Vk.VkSubmitInfo = .{
            .waitSemaphoreCount = @intCast(waits.len),
            .pWaitSemaphores = semaphores,
            .pWaitDstStageMask = if (waits.len > 0) &d.stages.items[0] else null,
            .commandBufferCount = 1,
            .pCommandBuffers = &c.buffer,
            .signalSemaphoreCount = @intCast(waits.len),
            .pSignalSemaphores = semaphores,
        };
        try check(d.fns.vkResetFences(d.device, 1, &c.fence));
        try check(d.fns.vkQueueSubmit(d.queue, 1, &info, c.fence));
        d.lock.lock();
        defer d.lock.unlock();
        d.sent += 1;
        c.done = d.sent;
        c.is_taken = false;
        return d.sent;
    }

    pub fn takeBuffer(d: *Device, kind: Buffer.Kind, size: u64) Failure!*Buffer {
        const room = std.mem.alignForward(u64, size, 1 << 16);
        d.lock.lock();
        defer d.lock.unlock();
        d.sweep();
        var best: ?*Buffer = null;
        for (d.buffers.items) |b| if (b.kind == kind and b.isFree() and b.size >= room and b.size / 4 <= room and d.look(b.done)) {
            if (best == null or b.size < best.?.size) best = b;
        };
        if (best) |b| {
            b.is_taken = true;
            return b;
        }
        try d.buffers.ensureUnusedCapacity(d.a, 1);
        const b = try d.a.create(Buffer);
        errdefer d.a.destroy(b);
        b.* = try d.makeBuffer(kind, room);
        d.buffers.appendAssumeCapacity(b);
        return b;
    }

    /// The caller's to free.
    pub fn makeBuffer(d: *const Device, kind: Buffer.Kind, size: u64) Failure!Buffer {
        var b: Buffer = .{ .kind = kind, .size = size };
        errdefer d.freeBuffer(&b);
        const usage: Vk.VkBufferUsageFlags = if (kind == .read) .{ .VK_BUFFER_USAGE_TRANSFER_DST_BIT = true, .VK_BUFFER_USAGE_TRANSFER_SRC_BIT = true } else .{ .VK_BUFFER_USAGE_TRANSFER_SRC_BIT = true, .VK_BUFFER_USAGE_VERTEX_BUFFER_BIT = true, .VK_BUFFER_USAGE_INDEX_BUFFER_BIT = true };
        var info: Vk.VkBufferCreateInfo = .{ .size = size, .usage = usage };
        try check(d.fns.vkCreateBuffer(d.device, &info, null, &b.buffer));
        var needs: Vk.VkMemoryRequirements = .{};
        d.fns.vkGetBufferMemoryRequirements(d.device, b.buffer, &needs);
        const coherent: Vk.VkMemoryPropertyFlags = .{ .VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT = true, .VK_MEMORY_PROPERTY_HOST_COHERENT_BIT = true };
        // Reading any other is very slow
        const cached: Vk.VkMemoryPropertyFlags = .{ .VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT = true, .VK_MEMORY_PROPERTY_HOST_CACHED_BIT = true };
        const at = d.memoryOf(needs.memoryTypeBits, if (kind == .read) cached else coherent) orelse d.memoryOf(needs.memoryTypeBits, coherent) orelse return error.Failed;
        var memory: Vk.VkMemoryAllocateInfo = .{ .allocationSize = needs.size, .memoryTypeIndex = at };
        try check(d.fns.vkAllocateMemory(d.device, &memory, null, &b.memory));
        try check(d.fns.vkBindBufferMemory(d.device, b.buffer, b.memory, 0));
        var out: ?*anyopaque = null;
        try check(d.fns.vkMapMemory(d.device, b.memory, 0, Vk.VK_WHOLE_SIZE, .{}, &out));
        b.bytes = @ptrCast(out.?);
        return b;
    }

    /// Submit `done` is the last to use it.
    pub fn giveBuffer(d: *Device, b: *Buffer, done: u64) void {
        d.lock.lock();
        defer d.lock.unlock();
        b.is_taken = false;
        b.done = done;
        d.sweep();
    }

    /// What the GPU wrote in `b` is there to be read.
    pub fn refresh(d: *const Device, b: *const Buffer) Failure!void {
        var range: Vk.VkMappedMemoryRange = .{ .memory = b.memory, .size = Vk.VK_WHOLE_SIZE };
        try check(d.fns.vkInvalidateMappedMemoryRanges(d.device, 1, &range));
    }

    pub fn freeBuffer(d: *const Device, b: *const Buffer) void {
        d.fns.vkDestroyBuffer(d.device, b.buffer, null);
        d.fns.vkFreeMemory(d.device, b.memory, null);
    }

    /// Lets go of what the GPU's done with, but for a few buffers. Under `lock`.
    fn sweep(d: *Device) void {
        var r: usize = 0;
        while (r < d.retired.items.len) {
            if (d.look(d.retired.items[r].done)) d.free(d.retired.swapRemove(r).object) else r += 1;
        }
        var spare: u64 = 0;
        var i: usize = 0;
        while (i < d.buffers.items.len) {
            const b = d.buffers.items[i];
            if (!b.isFree() or !d.look(b.done)) {
                i += 1;
                continue;
            }
            if (spare + b.size <= most_free) {
                spare += b.size;
                i += 1;
                continue;
            }
            d.freeBuffer(b);
            d.a.destroy(b);
            _ = d.buffers.swapRemove(i);
        }
    }

    /// The first of the kinds in `bits` with all of `want`.
    fn memoryOf(d: *const Device, bits: u32, want: Vk.VkMemoryPropertyFlags) ?u32 {
        const wanted: u32 = @bitCast(want);
        for (d.memory.memoryTypes[0..d.memory.memoryTypeCount], 0..) |t, i| {
            if ((bits >> @intCast(i)) & 1 != 0 and @as(u32, @bitCast(t.propertyFlags)) & wanted == wanted) return @intCast(i);
        }
        return null;
    }

    /// With memory of its own, and a view of all of it.
    pub fn makeImage(d: *Device, info: *const Vk.VkImageCreateInfo) Failure!Image {
        var i: Image = .{};
        errdefer i.deinit(d);
        var asked = info.*;
        try check(d.fns.vkCreateImage(d.device, &asked, null, &i.image));
        var needs: Vk.VkMemoryRequirements = .{};
        d.fns.vkGetImageMemoryRequirements(d.device, i.image, &needs);
        var memory: Vk.VkMemoryAllocateInfo = .{ .allocationSize = needs.size, .memoryTypeIndex = d.memoryOf(needs.memoryTypeBits, .{ .VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT = true }) orelse return error.Failed };
        try check(d.fns.vkAllocateMemory(d.device, &memory, null, &i.memory));
        try check(d.fns.vkBindImageMemory(d.device, i.image, i.memory, 0));
        i.view = try d.viewOf(i.image, info.format, info.mipLevels);
        return i;
    }

    /// All 0 if `is_empty`, or with anything in it.
    pub fn makeStorage(d: *const Device, size: u64, is_empty: bool) Failure!Storage {
        var s: Storage = .{};
        errdefer s.deinit(d);
        var info: Vk.VkBufferCreateInfo = .{ .size = size, .usage = .{ .VK_BUFFER_USAGE_STORAGE_BUFFER_BIT = true, .VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT = true, .VK_BUFFER_USAGE_TRANSFER_SRC_BIT = true, .VK_BUFFER_USAGE_TRANSFER_DST_BIT = true } };
        try check(d.fns.vkCreateBuffer(d.device, &info, null, &s.buffer));
        var needs: Vk.VkMemoryRequirements = .{};
        d.fns.vkGetBufferMemoryRequirements(d.device, s.buffer, &needs);
        const there: Vk.VkMemoryPropertyFlags = .{ .VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT = true };
        const mapped: Vk.VkMemoryPropertyFlags = .{ .VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT = true, .VK_MEMORY_PROPERTY_HOST_COHERENT_BIT = true };
        var best = mapped;
        best.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT = true;
        // Those written as a game records can't wait for a submit to be emptied
        const kinds: []const Vk.VkMemoryPropertyFlags = if (is_empty) &.{ best, mapped } else &.{there};
        for (kinds) |kind| {
            var memory: Vk.VkMemoryAllocateInfo = .{ .allocationSize = needs.size, .memoryTypeIndex = d.memoryOf(needs.memoryTypeBits, kind) orelse continue };
            // What's both can be little
            if (d.fns.vkAllocateMemory(d.device, &memory, null, &s.memory) == .VK_SUCCESS) break;
            s.memory = none(Vk.VkDeviceMemory);
        } else return error.OutOfMemory;
        try check(d.fns.vkBindBufferMemory(d.device, s.buffer, s.memory, 0));
        if (!is_empty) return s;
        var out: ?*anyopaque = null;
        try check(d.fns.vkMapMemory(d.device, s.memory, 0, Vk.VK_WHOLE_SIZE, .{}, &out));
        @memset(@as([*]u8, @ptrCast(out.?))[0..@intCast(size)], 0);
        d.fns.vkUnmapMemory(d.device, s.memory);
        return s;
    }

    /// All that's done before is there for all after.
    pub fn settleIn(d: *const Device, c: Vk.VkCommandBuffer) void {
        var barrier: Vk.VkMemoryBarrier = .{ .srcAccessMask = any, .dstAccessMask = any };
        d.fns.vkCmdPipelineBarrier(c, every, every, .{}, 1, &barrier, 0, null, 0, null);
    }

    /// What's been copied before is there for the CPU.
    pub fn tellHost(d: *const Device, c: Vk.VkCommandBuffer) void {
        var written: Vk.VkMemoryBarrier = .{ .srcAccessMask = .{ .VK_ACCESS_TRANSFER_WRITE_BIT = true }, .dstAccessMask = .{ .VK_ACCESS_HOST_READ_BIT = true } };
        d.fns.vkCmdPipelineBarrier(c, .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true }, .{ .VK_PIPELINE_STAGE_HOST_BIT = true }, .{}, 1, &written, 0, null, 0, null);
    }

    pub fn viewOf(d: *const Device, image: Vk.VkImage, format: Vk.VkFormat, levels: u32) Failure!Vk.VkImageView {
        var info: Vk.VkImageViewCreateInfo = .{ .image = image, .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = format, .subresourceRange = .{ .aspectMask = aspectsOf(format), .levelCount = levels, .layerCount = 1 } };
        var out: Vk.VkImageView = undefined;
        try check(d.fns.vkCreateImageView(d.device, &info, null, &out));
        return out;
    }

    /// The caller's to free, from `a`.
    pub fn imagesOf(d: *const Device, a: std.mem.Allocator, swapchain: Vk.VkSwapchainKHR) Failure![]Vk.VkImage {
        var count: u32 = 0;
        try check(d.fns.vkGetSwapchainImagesKHR(d.device, swapchain, &count, null));
        if (count == 0) return error.Failed;
        const out = try a.alloc(Vk.VkImage, count);
        errdefer a.free(out);
        try check(d.fns.vkGetSwapchainImagesKHR(d.device, swapchain, &count, &out[0]));
        return out;
    }

    /// Moves `levels` levels of `image` from `first` on from one layout to another, between all before and all after.
    pub fn move(d: *const Device, c: *const Commands, image: Vk.VkImage, first: u32, levels: u32, from: Vk.VkImageLayout, to: Vk.VkImageLayout) void {
        d.moveOf(c.buffer, image, .{ .aspectMask = color, .baseMipLevel = first, .levelCount = levels, .layerCount = 1 }, from, to);
    }

    pub fn moveOf(d: *const Device, c: Vk.VkCommandBuffer, image: Vk.VkImage, of: Vk.VkImageSubresourceRange, from: Vk.VkImageLayout, to: Vk.VkImageLayout) void {
        var barrier: Vk.VkImageMemoryBarrier = .{
            .srcAccessMask = any,
            .dstAccessMask = any,
            .oldLayout = from,
            .newLayout = to,
            .srcQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
            .image = image,
            .subresourceRange = of,
        };
        d.fns.vkCmdPipelineBarrier(c, every, every, .{}, 0, null, 0, null, 1, &barrier);
    }

    /// `picture` as a texture for the game's shaders, sRGB or not. On the thread the game presents on.
    pub fn make(d: *Device, picture: *const root.Picture) Error!Image {
        const format: Vk.VkFormat = @fromBackingInt(@intCast(picture.format.toVulkan() orelse return error.Unsupported));
        if (!d.canSample(format)) return error.Unsupported;
        const parts = try d.a.alloc(Vk.VkBufferImageCopy, picture.levels);
        defer d.a.free(parts);
        const image = try d.makeImage(&.{
            .flags = .{ .VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT = root.withSrgb(picture.format, true) != picture.format },
            .imageType = .VK_IMAGE_TYPE_2D,
            .format = format,
            .extent = .{ .width = picture.width, .height = picture.height, .depth = 1 },
            .mipLevels = picture.levels,
            .arrayLayers = 1,
            .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
            .usage = .{ .VK_IMAGE_USAGE_SAMPLED_BIT = true, .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true },
        });
        errdefer d.retire(.{ .image = image });
        const buffer = try d.takeBuffer(.write, picture.bytes.len);
        var done: u64 = 0;
        defer d.giveBuffer(buffer, done);
        @memcpy(buffer.bytes[0..picture.bytes.len], picture.bytes);
        var levels = picture.each();
        for (parts, 0..) |*p, i| {
            const at = levels.at;
            const l = levels.next().?;
            p.* = .{ .bufferOffset = at, .imageSubresource = .{ .aspectMask = color, .mipLevel = @intCast(i), .layerCount = 1 }, .imageExtent = .{ .width = l.width, .height = l.height, .depth = 1 } };
        }
        const c = try d.takeCommands();
        const target: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        d.move(c, image.image, 0, picture.levels, .VK_IMAGE_LAYOUT_UNDEFINED, target);
        d.fns.vkCmdCopyBufferToImage(c.buffer, buffer.buffer, image.image, target, @intCast(parts.len), &parts[0]);
        d.move(c, image.image, 0, picture.levels, target, .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
        done = try d.submit(c, &.{});
        return image;
    }

    fn backOf(d: *Device, on: anytype, size: [2]u32, why: *root.Unsupported) Error!root.Texture {
        if (!on.copyable) return root.unsupported(why, .not_copyable);
        const swapchain: Vk.VkSwapchainKHR = @fromBackingInt(on.swapchain);
        var count: u32 = 0;
        try check(d.fns.vkGetSwapchainImagesKHR(d.device, swapchain, &count, null));
        if (on.imageIndex >= count) return error.Failed;
        try d.images.resize(d.a, count);
        try check(d.fns.vkGetSwapchainImagesKHR(d.device, swapchain, &count, &d.images.items[0]));
        return .{
            .handle = @backingInt(d.images.items[on.imageIndex]),
            .states = .{ .all = .{ .layout = @backingInt(Vk.VkImageLayout.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR) } },
            .what = .{ .format = on.format, .width = size[0], .height = size[1], .levels = 1 },
        };
    }

    /// Whether shaders can read one of `format`.
    pub fn canSample(d: *const Device, format: Vk.VkFormat) bool {
        return d.featuresOf(format).VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT;
    }

    /// What can be done with images of `format`.
    pub fn featuresOf(d: *const Device, format: Vk.VkFormat) Vk.VkFormatFeatureFlags {
        var can: Vk.VkFormatProperties = .{};
        if (d.instance.has(.vkGetPhysicalDeviceFormatProperties)) d.instance.vkGetPhysicalDeviceFormatProperties(d.gpu, format, &can);
        return can.optimalTilingFeatures;
    }

    /// Fails if this queue can't copy it.
    pub fn canCopy(d: *const Device, what: *const root.Texture.What, why: *root.Unsupported) Error!void {
        if (what.is_sparse) return root.unsupported(why, .sparse);
        if (what.family) |f| if (f != d.family) return root.unsupported(why, .other_queue);
    }

    /// One level's layout, to go from and back to.
    pub const Move = struct {
        at: Vk.VkImageSubresourceRange,
        layout: Vk.VkImageLayout,

        pub fn of(texture: *const root.Texture, what: *const root.Texture.What, level: u32, layer: u32, aspects: Vk.VkImageAspectFlags, has_stencil: bool) Move {
            const index = level + layer * what.levels;
            const layout = layoutOf(texture, index).?;
            var at: Vk.VkImageSubresourceRange = .{ .aspectMask = aspects, .baseMipLevel = level, .levelCount = 1, .baseArrayLayer = layer, .layerCount = 1 };
            // They only move apart where the game has them apart
            if (has_stencil and layoutOf(texture, index + what.levels * what.layers) == layout) at.aspectMask.VK_IMAGE_ASPECT_STENCIL_BIT = true;
            return .{ .at = at, .layout = layout };
        }
    };

    /// Fails if there's nothing in it.
    pub fn filledLayoutOf(texture: *const root.Texture, index: u32, why: *root.Unsupported) Error!Vk.VkImageLayout {
        const layout = layoutOf(texture, index) orelse return error.Failed;
        return switch (layout) {
            .VK_IMAGE_LAYOUT_UNDEFINED, .VK_IMAGE_LAYOUT_PREINITIALIZED => root.unsupported(why, .empty),
            else => layout,
        };
    }

    pub fn layoutOf(texture: *const root.Texture, index: u32) ?Vk.VkImageLayout {
        return switch (texture.states.of(index)) {
            .layout => |x| @fromBackingInt(x),
            .access => null,
        };
    }
};

/// Tells when the GPU gets to marks in the game's command buffers. Each has its own parts, as it has to empty its marks.
pub const Clock = struct {
    /// How many marks a part has.
    const room = 4096;

    device: *Device,
    refs: os.atomic.Value(u32) = .init(1),
    families: []const Vk.VkQueueFamilyProperties,

    /// Its ticks in a second.
    rate: u64,

    /// Under `Device.open`.
    is_closed: bool = false,

    /// For what follows.
    lock: os.sync.Mutex = .{},

    parts: std.ArrayList(*Part) = .empty,

    /// How many `Times` are still to be read.
    reading: u32 = 0,

    pub const Part = struct {
        clock: *Clock,
        pool: Vk.VkQueryPool,

        /// Its place in `parts`.
        number: u32,

        family: u32,
        used: u32 = 0,
        is_taken: bool = true,

        pub fn isLow(p: *const Part) bool {
            return p.used > room / 2;
        }
    };

    pub fn create(d: *Device) Error!*Clock {
        if (!d.instance.has(.vkGetPhysicalDeviceQueueFamilyProperties) or !d.instance.has(.vkGetPhysicalDeviceProperties)) return error.Failed;
        var properties: Vk.VkPhysicalDeviceProperties = .{};
        d.instance.vkGetPhysicalDeviceProperties(d.gpu, &properties);
        const period = properties.limits.timestampPeriod;
        if (!(period > 0)) return error.Unsupported;
        var n: u32 = 0;
        d.instance.vkGetPhysicalDeviceQueueFamilyProperties(d.gpu, &n, null);
        if (n == 0) return error.Failed;
        const families = try d.a.alloc(Vk.VkQueueFamilyProperties, n);
        errdefer d.a.free(families);
        d.instance.vkGetPhysicalDeviceQueueFamilyProperties(d.gpu, &n, &families[0]);
        const c = try d.a.create(Clock);
        c.* = .{ .device = d, .families = families, .rate = @intFromFloat(@as(f64, std.time.ns_per_s) / period) };
        _ = d.refs.fetchAdd(1, .monotonic);
        return c;
    }

    /// Before its device is released. Parts the game's command buffers still have go with that.
    pub fn destroy(c: *Clock) void {
        const d = c.device;
        {
            d.open.lock();
            defer d.open.unlock();
            c.is_closed = true;
            const is_done = d.waitFor(d.sent, Device.patience);
            for (c.parts.items) |p| {
                if (is_done and !p.is_taken) d.fns.vkDestroyQueryPool(d.device, p.pool, null);
                d.a.destroy(p);
            }
            c.parts.deinit(d.a);
        }
        c.unref();
    }

    fn unref(c: *Clock) void {
        if (c.refs.fetchSub(1, .acq_rel) != 1) return;
        const d = c.device;
        d.a.free(c.families);
        d.a.destroy(c);
        d.unref();
    }

    /// Marks for `commands`, for queues of `family`, outside a render pass. Null if those can't be told. Any thread.
    pub fn take(c: *Clock, commands: Vk.VkCommandBuffer, family: u32) ?*Part {
        if (family >= c.families.len) return null;
        const f = &c.families[family];
        const can_empty = f.queueFlags.VK_QUEUE_GRAPHICS_BIT or f.queueFlags.VK_QUEUE_COMPUTE_BIT;
        if (f.timestampValidBits == 0 or !can_empty) return null;
        const p = c.free() orelse return null;
        p.family = family;
        p.used = 0;
        const d = c.device;
        d.fns.vkCmdResetQueryPool(commands, p.pool, 0, room);
        return p;
    }

    fn free(c: *Clock) ?*Part {
        const d = c.device;
        c.lock.lock();
        defer c.lock.unlock();
        if (c.reading == 0) for (c.parts.items) |p| if (!p.is_taken) {
            p.is_taken = true;
            return p;
        };
        c.parts.ensureUnusedCapacity(d.a, 1) catch return null;
        const p = d.a.create(Part) catch return null;
        p.* = .{ .clock = c, .pool = undefined, .number = @intCast(c.parts.items.len), .family = 0 };
        var info: Vk.VkQueryPoolCreateInfo = .{ .queryType = .VK_QUERY_TYPE_TIMESTAMP, .queryCount = room };
        if (d.fns.vkCreateQueryPool(d.device, &info, null, &p.pool) != .VK_SUCCESS) {
            d.a.destroy(p);
            return null;
        }
        c.parts.appendAssumeCapacity(p);
        return p;
    }

    /// Its command buffer is begun again, or freed.
    pub fn give(c: *Clock, p: *Part) void {
        c.lock.lock();
        defer c.lock.unlock();
        p.is_taken = false;
    }

    /// Marks where `commands` are now. Null if there's no more room.
    pub fn mark(c: *Clock, p: *Part, commands: Vk.VkCommandBuffer) ?u32 {
        if (p.used == room) return null;
        c.device.fns.vkCmdWriteTimestamp(commands, .{ .VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT = true }, p.pool, p.used);
        p.used += 1;
        return p.number * room + p.used - 1;
    }

    /// Reads those `marked`, in order, whose command buffers are submitted. On the thread the game presents on.
    pub fn read(c: *Clock, marked: []const u32) Error!Times {
        const d = c.device;
        const copy = try d.a.dupe(u32, marked);
        errdefer d.a.free(copy);
        const done = try d.submit(try d.takeCommands(), &.{});
        c.lock.lock();
        defer c.lock.unlock();
        c.reading += 1;
        _ = c.refs.fetchAdd(1, .monotonic);
        return .{ .clock = c, .marked = copy, .done = done };
    }
};

/// A `Clock`'s, on their way. Any thread, one at a time.
pub const Times = struct {
    clock: *Clock,
    marked: []const u32,

    /// The submit after them.
    done: u64,

    /// False if they aren't there after `ms`.
    pub fn wait(t: *const Times, ms: u32) bool {
        const d = t.clock.device;
        d.open.lockShared();
        defer d.open.unlockShared();
        return d.waitFor(t.done, ms);
    }

    /// By their numbers, in the clock's ticks, or 0 for one its queue hasn't got to, once they're there. In `a`.
    pub fn get(t: *const Times, a: std.mem.Allocator) Error![]u64 {
        const c = t.clock;
        const d = c.device;
        d.open.lockShared();
        defer d.open.unlockShared();
        if (c.is_closed or d.is_closed) return error.DeviceLost;
        const out = try a.alloc(u64, if (t.marked.len == 0) 0 else t.marked[t.marked.len - 1] + 1);
        errdefer a.free(out);
        @memset(out, 0);
        const Told = extern struct { ticks: u64, is_there: u64 };
        const told = try a.alloc(Told, Clock.room);
        defer a.free(told);
        c.lock.lock();
        defer c.lock.unlock();
        var i: usize = 0;
        while (i < t.marked.len) {
            const first = t.marked[i];
            const from = first % Clock.room;
            var n: u32 = 1;
            i += 1;
            while (i < t.marked.len and t.marked[i] == first + n and from + n != Clock.room) : (i += 1) n += 1;
            const part = c.parts.items[first / Clock.room];
            const flags: Vk.VkQueryResultFlags = .{ .VK_QUERY_RESULT_64_BIT = true, .VK_QUERY_RESULT_WITH_AVAILABILITY_BIT = true };
            try check(d.fns.vkGetQueryPoolResults(d.device, part.pool, from, n, n * @sizeOf(Told), &told[0], @sizeOf(Told), flags));
            for (told[0..n], out[first..][0..n]) |x, *to| if (x.is_there != 0) {
                to.* = x.ticks;
            };
        }
        return out;
    }

    pub fn drop(t: *const Times) void {
        const c = t.clock;
        c.device.a.free(t.marked);
        {
            c.lock.lock();
            defer c.lock.unlock();
            c.reading -= 1;
        }
        c.unref();
    }
};

/// A submit of ours. Any thread.
pub const Sent = struct {
    device: *Device,
    number: u64,

    /// False if it isn't done after `ms`.
    pub fn wait(s: Sent, ms: u32) bool {
        s.device.open.lockShared();
        defer s.device.open.unlockShared();
        return s.device.waitFor(s.number, ms);
    }

    pub fn drop(s: Sent) void {
        s.device.unref();
    }
};
