//! Adds which pixels each Vulkan draw writes to its lists, in the game's own commands, by drawing it again outside its pass into a target of ours, or a copy of the depth if it writes no color.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const root = @import("../root.zig");
const vulkan = @import("root.zig");

const Commands = Vk.VkCommandBuffer;
const Device = vulkan.Device;
const Failure = root.Failure;
const Image = vulkan.Image;
const Layout = Vk.VkImageLayout;
const Lists = root.Lists;
const Added = Lists.Added;
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;
const Range = Vk.VkImageSubresourceRange;
const check = vulkan.check;
const none = vulkan.none;
const Spots = @This();

/// Where the shaders have each. Every one of `csSpots`' variants is alike.
const At = root.shaders.spirv.csSpotsDepthAt;

const computing: Vk.VkShaderStageFlags = .{ .VK_SHADER_STAGE_COMPUTE_BIT = true };

/// Of what's drawn into, which starts at 1.
const format: Vk.VkFormat = .VK_FORMAT_R8_UNORM;

const words: Vk.VkFormat = .VK_FORMAT_R32_UINT;
const drawn_into: Layout = .VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
const tested: Layout = .VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
const shown: Layout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

/// As many as any GPU has.
pub const most_targets = 8;

a: std.mem.Allocator,
refs: os.atomic.RefCount(u32) = .init(1),

/// One reference is its own.
device: *Device,

lists: *Lists,

/// The device's mark once they're empty.
cleared: u64 = 0,

/// Their texture, always in the general layout.
into: Image,

set_layout: Vk.VkDescriptorSetLayout = none(Vk.VkDescriptorSetLayout),
layout: Vk.VkPipelineLayout = none(Vk.VkPipelineLayout),

/// What the shaders are given, written before each.
how: vulkan.Storage = .{},

/// For one sample a pixel and for more, of what's drawn, then the same of depths.
packs: [4]Vk.VkPipeline = @splat(none(Vk.VkPipeline)),

/// The game's commands that use it can still run, but aren't followed any more.
is_lost: os.atomic.Value(bool) = .init(false),

/// For what follows, as a game records on any thread.
lock: os.sync.Mutex = .{},

passes: std.array_hash_map.Auto(Key, Vk.VkRenderPass) = .empty,

/// What's drawn into, one of each shape. Command buffers run one after another, and each draws it anew.
canvases: std.ArrayList(Canvas) = .empty,

depths: std.ArrayList(Depths) = .empty,

/// Those with a depth of the game's.
frames: std.array_hash_map.Auto(FrameKey, Vk.VkFramebuffer) = .empty,

pub const Shape = struct { width: u32, height: u32, samples: Vk.VkSampleCountFlags, layers: u32 };

/// What a pass of ours has, which a pipeline's made for.
pub const Key = struct {
    /// Which of a shader's outputs is drawn, null for none.
    place: ?u32,

    samples: Vk.VkSampleCountFlags,

    /// `VK_FORMAT_UNDEFINED` for none.
    depth: Vk.VkFormat,

    /// What the depth and stencil are in all along.
    layouts: [2]Layout,
};

/// `depth` is a `Depth.id`, 0 for none.
const FrameKey = struct { pass: Vk.VkRenderPass, target: Vk.VkImageView, depth: u64 };

/// A depth of the game's. `layouts` are its depth's and stencil's outside its pass, undefined for an unused stencil.
pub const Depth = struct {
    image: Vk.VkImage,
    view: Vk.VkImageView,

    /// Another view has another, even with the same handle.
    id: u64,

    format: Vk.VkFormat,
    at: Range,
    layouts: [2]Layout,
};

/// A descriptor set, in a pool of its own.
pub const Set = struct {
    pool: Vk.VkDescriptorPool = none(Vk.VkDescriptorPool),
    set: Vk.VkDescriptorSet = none(Vk.VkDescriptorSet),

    pub fn deinit(s: Set, d: *const Device) void {
        d.fns.vkDestroyDescriptorPool(d.device, s.pool, null);
    }
};

const Canvas = struct {
    shape: Shape,
    image: Image,

    /// As it's drawn into, with all its layers.
    target: Vk.VkImageView,

    view: Vk.VkImageView,
    set: Set,

    fn deinit(c: *const Canvas, d: *const Device) void {
        c.set.deinit(d);
        d.fns.vkDestroyImageView(d.device, c.view, null);
        d.fns.vkDestroyImageView(d.device, c.target, null);
        c.image.deinit(d);
    }
};

const Depths = struct {
    shape: Shape,
    format: Vk.VkFormat,

    /// One that's drawn into, and one as it was before.
    images: [2]Image,

    target: Vk.VkImageView,
    views: [2]Vk.VkImageView,
    frame: Vk.VkFramebuffer,
    set: Set,

    fn deinit(x: *const Depths, d: *const Device) void {
        x.set.deinit(d);
        d.fns.vkDestroyFramebuffer(d.device, x.frame, null);
        for (x.views) |v| d.fns.vkDestroyImageView(d.device, v, null);
        d.fns.vkDestroyImageView(d.device, x.target, null);
        for (x.images) |i| i.deinit(d);
    }
};

/// All one draws with, which lasts as long as the `Spots`.
pub const Place = struct {
    shape: Shape,
    pass: Vk.VkRenderPass,
    frame: Vk.VkFramebuffer,
    set: Vk.VkDescriptorSet,

    /// The game's.
    depth: ?Depth,

    /// What's copied from it, where that's what is drawn into.
    copies: ?[2]Vk.VkImage = null,
};

/// With its lists empty.
pub fn create(a: std.mem.Allocator, d: *Device, room: Lists.Room) root.Error!*Spots {
    const code = root.shaders.spirv;
    const lists = try Lists.create(a, room);
    const s = a.create(Spots) catch |err| {
        lists.release();
        return err;
    };
    s.* = .{ .a = a, .device = d, .lists = lists, .into = .{} };
    d.ref();
    errdefer s.free();
    const size = try room.size();
    s.into = try d.makeImage(&.{ .imageType = .VK_IMAGE_TYPE_2D, .format = words, .extent = .{ .width = size[0], .height = size[1], .depth = 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true }, .usage = .{ .VK_IMAGE_USAGE_STORAGE_BIT = true, .VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true, .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true } });
    var bindings: [4]Vk.VkDescriptorSetLayoutBinding = undefined;
    for ([_]struct { u32, Vk.VkDescriptorType }{
        .{ At.lists, .VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER },
        .{ At.drawn, .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE },
        .{ At.before, .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE },
        .{ At.into, .VK_DESCRIPTOR_TYPE_STORAGE_IMAGE },
    }, &bindings) |x, *to| to.* = .{ .binding = x[0], .descriptorType = x[1], .descriptorCount = 1, .stageFlags = computing };
    var set: Vk.VkDescriptorSetLayoutCreateInfo = .{ .bindingCount = bindings.len, .pBindings = &bindings[0] };
    try check(d.fns.vkCreateDescriptorSetLayout(d.device, &set, null, &s.set_layout));
    var layout: Vk.VkPipelineLayoutCreateInfo = .{ .setLayoutCount = 1, .pSetLayouts = &s.set_layout };
    try check(d.fns.vkCreatePipelineLayout(d.device, &layout, null, &s.layout));
    inline for (.{ code.csSpots, code.csSpotsSampled, code.csSpotsDepth, code.csSpotsDepthSampled }, &s.packs) |c, *to| to.* = try s.pipelineOf(c);
    s.how = try d.makeStorage(@sizeOf(Shaders.Lists), false);
    try s.clear();
    return s;
}

pub fn hold(s: *Spots) *Spots {
    s.refs.retain();
    return s;
}

/// Lets go of a reference, which the game's commands that use it have too. Any thread.
pub fn drop(s: *Spots) void {
    if (!s.refs.release()) return;
    const d = s.device;
    d.open.lockShared();
    // It went with the device otherwise
    const is_there = !d.is_closed and !s.is_lost.load(.monotonic);
    if (is_there) d.retire(.{ .spots = s });
    d.open.unlockShared();
    // The lists of one that's lost can still be written, so they're never freed
    if (!is_there and d.is_closed) s.forget();
}

/// Once the GPU's done with it. Under its device's lock.
pub fn free(s: *Spots) void {
    const d = s.device;
    for (s.frames.values()) |f| d.fns.vkDestroyFramebuffer(d.device, f, null);
    for (s.canvases.items) |*c| c.deinit(d);
    for (s.depths.items) |*x| x.deinit(d);
    for (s.passes.values()) |p| d.fns.vkDestroyRenderPass(d.device, p, null);
    for (s.packs) |p| d.fns.vkDestroyPipeline(d.device, p, null);
    s.how.deinit(d);
    s.into.deinit(d);
    d.fns.vkDestroyPipelineLayout(d.device, s.layout, null);
    d.fns.vkDestroyDescriptorSetLayout(d.device, s.set_layout, null);
    s.forget();
}

fn forget(s: *Spots) void {
    s.lists.release();
    s.frames.deinit(s.a);
    s.canvases.deinit(s.a);
    s.depths.deinit(s.a);
    s.passes.deinit(s.a);
    s.device.unref();
    s.a.destroy(s);
}

/// Empties its lists, for what's submitted from here. On the thread the game presents on.
pub fn clear(s: *Spots) Failure!void {
    const d = s.device;
    s.lists.clear();
    const c = try d.takeCommands();
    var range: Range = .{ .aspectMask = vulkan.color, .levelCount = 1, .layerCount = 1 };
    d.moveOf(c.buffer, s.into.image, range, .VK_IMAGE_LAYOUT_UNDEFINED, .VK_IMAGE_LAYOUT_GENERAL);
    var zero: Vk.VkClearColorValue = .{ .uint32 = @splat(0) };
    d.fns.vkCmdClearColorImage(c.buffer, s.into.image, .VK_IMAGE_LAYOUT_GENERAL, &zero, 1, &range);
    d.settleIn(c.buffer);
    s.cleared = try d.submit(c, &.{});
}

/// Waits till its lists are empty, for what runs on another queue. False if they aren't in time.
pub fn settle(s: *Spots) bool {
    return s.device.waitFor(s.cleared, Device.patience);
}

/// Has a copy of what's been added in the lists, in what the device sends next.
pub fn finish(s: *Spots) root.Error!void {
    const size = try s.lists.room.size();
    const what: root.Texture.What = .{ .format = @bitCast(@backingInt(words)), .width = size[0], .height = size[1], .levels = 1 };
    var why: root.Unsupported = undefined;
    s.lists.it = try s.device.share(null, .{ .handle = @backingInt(s.into.image), .states = .{ .all = .{ .layout = @backingInt(Layout.VK_IMAGE_LAYOUT_GENERAL) } }, .what = what }, .{}, null, &why);
}

fn pipelineOf(s: *const Spots, comptime code: []const u8) Failure!Vk.VkPipeline {
    const d = s.device;
    const module = try vulkan.shader(d, code);
    defer d.fns.vkDestroyShaderModule(d.device, module, null);
    var info: Vk.VkComputePipelineCreateInfo = .{ .stage = .{ .stage = computing, .module = module, .pName = "main" }, .layout = s.layout, .basePipelineIndex = -1 };
    var out: Vk.VkPipeline = undefined;
    try check(d.fns.vkCreateComputePipelines(d.device, none(Vk.VkPipelineCache), 1, &info, null, &out));
    return out;
}

/// To add from one or two `textures`.
pub fn setOf(s: *const Spots, textures: []const Vk.VkImageView) Failure!Set {
    const d = s.device;
    var out: Set = .{};
    errdefer out.deinit(d);
    var sizes = [_]Vk.VkDescriptorPoolSize{
        .{ .type = .VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount = 1 },
        .{ .type = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .descriptorCount = 2 },
        .{ .type = .VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, .descriptorCount = 1 },
    };
    var pool: Vk.VkDescriptorPoolCreateInfo = .{ .maxSets = 1, .poolSizeCount = sizes.len, .pPoolSizes = &sizes[0] };
    try check(d.fns.vkCreateDescriptorPool(d.device, &pool, null, &out.pool));
    var layout = s.set_layout;
    var info: Vk.VkDescriptorSetAllocateInfo = .{ .descriptorPool = out.pool, .descriptorSetCount = 1, .pSetLayouts = &layout };
    try check(d.fns.vkAllocateDescriptorSets(d.device, &info, &out.set));
    var how: Vk.VkDescriptorBufferInfo = .{ .buffer = s.how.buffer, .range = Vk.VK_WHOLE_SIZE };
    var into: Vk.VkDescriptorImageInfo = .{ .imageView = s.into.view, .imageLayout = .VK_IMAGE_LAYOUT_GENERAL };
    var images: [2]Vk.VkDescriptorImageInfo = undefined;
    var writes: [4]Vk.VkWriteDescriptorSet = undefined;
    writes[0] = .{ .dstSet = out.set, .dstBinding = At.lists, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = &how };
    writes[1] = .{ .dstSet = out.set, .dstBinding = At.into, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, .pImageInfo = &into };
    const places = [_]u32{ At.drawn, At.before };
    for (textures, places[0..textures.len], images[0..textures.len], writes[2..][0..textures.len]) |view, binding, *i, *w| {
        i.* = .{ .imageView = view, .imageLayout = shown };
        w.* = .{ .dstSet = out.set, .dstBinding = binding, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .pImageInfo = i };
    }
    d.fns.vkUpdateDescriptorSets(d.device, @intCast(2 + textures.len), &writes[0], 0, null);
    return out;
}

/// Under `lock`.
fn passOf(s: *Spots, key: Key) Failure!Vk.VkRenderPass {
    if (s.passes.get(key)) |p| return p;
    try s.passes.ensureUnusedCapacity(s.a, 1);
    // Only the newer kind has a stencil's layout apart, on devices that have that kind
    const is_apart = key.layouts[0] != key.layouts[1] and vulkan.hasStencilToo(key.depth);
    const out = try if (is_apart) makePass(s.device, key, true) else makePass(s.device, key, false);
    s.passes.putAssumeCapacity(key, out);
    return out;
}

fn makePass(d: *const Device, key: Key, comptime is_newer: bool) Failure!Vk.VkRenderPass {
    const Info = if (is_newer) Vk.VkRenderPassCreateInfo2 else Vk.VkRenderPassCreateInfo;
    const Attachment = if (is_newer) Vk.VkAttachmentDescription2 else Vk.VkAttachmentDescription;
    const Reference = if (is_newer) Vk.VkAttachmentReference2 else Vk.VkAttachmentReference;
    const Part = if (is_newer) Vk.VkSubpassDescription2 else Vk.VkSubpassDescription;
    const Dependency = if (is_newer) Vk.VkSubpassDependency2 else Vk.VkSubpassDependency;
    var attachments: [2]Attachment = undefined;
    var n: u32 = 0;
    var colors: [most_targets]Reference = @splat(.{ .attachment = Vk.VK_ATTACHMENT_UNUSED, .layout = .VK_IMAGE_LAYOUT_UNDEFINED });
    var subpass: Part = .{ .pipelineBindPoint = .VK_PIPELINE_BIND_POINT_GRAPHICS };
    if (key.place) |i| {
        attachments[n] = .{ .format = format, .samples = key.samples, .loadOp = .VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_DONT_CARE, .initialLayout = .VK_IMAGE_LAYOUT_UNDEFINED, .finalLayout = shown };
        colors[i] = .{ .attachment = n, .layout = drawn_into };
        subpass.colorAttachmentCount = i + 1;
        subpass.pColorAttachments = &colors[0];
        n += 1;
    }
    var depth: Reference = .{ .attachment = n, .layout = key.layouts[0] };
    var stencil: Vk.VkAttachmentReferenceStencilLayout = .{ .stencilLayout = key.layouts[1] };
    var stays: Vk.VkAttachmentDescriptionStencilLayout = .{ .stencilInitialLayout = key.layouts[1], .stencilFinalLayout = key.layouts[1] };
    if (key.depth != .VK_FORMAT_UNDEFINED) {
        attachments[n] = .{ .format = key.depth, .samples = key.samples, .loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_LOAD, .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_STORE, .initialLayout = key.layouts[0], .finalLayout = key.layouts[0] };
        if (is_newer) {
            attachments[n].pNext = &stays;
            depth.pNext = &stencil;
        }
        subpass.pDepthStencilAttachment = &depth;
        n += 1;
    }
    const drawing: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_ALL_GRAPHICS_BIT = true };
    var around = [_]Dependency{
        .{ .srcSubpass = Vk.VK_SUBPASS_EXTERNAL, .dstSubpass = 0, .srcStageMask = vulkan.every, .dstStageMask = drawing, .srcAccessMask = vulkan.any, .dstAccessMask = vulkan.any },
        .{ .srcSubpass = 0, .dstSubpass = Vk.VK_SUBPASS_EXTERNAL, .srcStageMask = drawing, .dstStageMask = vulkan.every, .srcAccessMask = vulkan.any, .dstAccessMask = vulkan.any },
    };
    var info: Info = .{ .attachmentCount = n, .pAttachments = &attachments[0], .subpassCount = 1, .pSubpasses = &subpass, .dependencyCount = around.len, .pDependencies = &around[0] };
    var out: Vk.VkRenderPass = undefined;
    const f = &d.fns;
    try check(if (!is_newer) f.vkCreateRenderPass(d.device, &info, null, &out) else if (f.has(.vkCreateRenderPass2)) f.vkCreateRenderPass2(d.device, &info, null, &out) else f.vkCreateRenderPass2KHR(d.device, &info, null, &out));
    return out;
}

fn frameOf(d: *const Device, pass: Vk.VkRenderPass, views: []const Vk.VkImageView, shape: Shape) Failure!Vk.VkFramebuffer {
    var info: Vk.VkFramebufferCreateInfo = .{ .renderPass = pass, .attachmentCount = @intCast(views.len), .pAttachments = @constCast(&views[0]), .width = shape.width, .height = shape.height, .layers = shape.layers };
    var out: Vk.VkFramebuffer = undefined;
    try check(d.fns.vkCreateFramebuffer(d.device, &info, null, &out));
    return out;
}

/// Shaders only see the first layer.
pub fn viewOf(d: *const Device, image: Vk.VkImage, as: Vk.VkFormat, aspects: Vk.VkImageAspectFlags, layers: u32) Failure!Vk.VkImageView {
    var info: Vk.VkImageViewCreateInfo = .{ .image = image, .viewType = .VK_IMAGE_VIEW_TYPE_2D_ARRAY, .format = as, .subresourceRange = .{ .aspectMask = aspects, .levelCount = 1, .layerCount = layers } };
    var out: Vk.VkImageView = undefined;
    try check(d.fns.vkCreateImageView(d.device, &info, null, &out));
    return out;
}

fn imageOf(d: *Device, shape: Shape, as: Vk.VkFormat, usage: Vk.VkImageUsageFlags) Failure!Image {
    return d.makeImage(&.{
        .imageType = .VK_IMAGE_TYPE_2D,
        .format = as,
        .extent = .{ .width = shape.width, .height = shape.height, .depth = 1 },
        .mipLevels = 1,
        .arrayLayers = shape.layers,
        .samples = shape.samples,
        .usage = usage,
    });
}

/// Under `lock`.
fn canvasOf(s: *Spots, shape: Shape) Failure!Canvas {
    for (s.canvases.items) |c| if (std.meta.eql(c.shape, shape)) return c;
    const d = s.device;
    try s.canvases.ensureUnusedCapacity(s.a, 1);
    var c: Canvas = .{ .shape = shape, .image = .{}, .target = none(Vk.VkImageView), .view = none(Vk.VkImageView), .set = .{} };
    errdefer c.deinit(d);
    c.image = try imageOf(d, shape, format, .{ .VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT = true, .VK_IMAGE_USAGE_SAMPLED_BIT = true });
    c.target = try viewOf(d, c.image.image, format, vulkan.color, shape.layers);
    c.view = try viewOf(d, c.image.image, format, vulkan.color, 1);
    c.set = try s.setOf(&.{c.view});
    s.canvases.appendAssumeCapacity(c);
    return c;
}

/// Under `lock`.
fn depthsOf(s: *Spots, shape: Shape, as: Vk.VkFormat, pass: Vk.VkRenderPass) Failure!Depths {
    for (s.depths.items) |x| if (std.meta.eql(x.shape, shape) and x.format == as) return x;
    const d = s.device;
    try s.depths.ensureUnusedCapacity(s.a, 1);
    var x: Depths = .{ .shape = shape, .format = as, .images = @splat(.{}), .target = none(Vk.VkImageView), .views = @splat(none(Vk.VkImageView)), .frame = none(Vk.VkFramebuffer), .set = .{} };
    errdefer x.deinit(d);
    for (&x.images, &x.views) |*i, *v| {
        i.* = try imageOf(d, shape, as, .{ .VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT = true, .VK_IMAGE_USAGE_SAMPLED_BIT = true, .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true });
        v.* = try viewOf(d, i.image, as, vulkan.aspectsOf(as), 1);
    }
    x.target = try viewOf(d, x.images[0].image, as, vulkan.allAspectsOf(as), shape.layers);
    x.frame = try frameOf(d, pass, &.{x.target}, shape);
    x.set = try s.setOf(&x.views);
    s.depths.appendAssumeCapacity(x);
    return x;
}

/// What adds draws into a target of `shape`. `place` is which of their shader's outputs is seen, null for their depth.
pub fn placeOf(s: *Spots, shape: Shape, place: ?u32, depth: ?Depth) root.Error!Place {
    const d = s.device;
    const pass_key: Key = .{ .place = place, .samples = shape.samples, .depth = if (depth) |x| x.format else .VK_FORMAT_UNDEFINED, .layouts = if (place == null or depth == null) @splat(tested) else depth.?.layouts };
    // No pass can have a stencil in a layout that isn't known
    if (depth) |x| if (place != null and x.layouts[1] == .VK_IMAGE_LAYOUT_UNDEFINED and vulkan.hasStencilToo(x.format)) return error.Unsupported;
    s.lock.lock();
    defer s.lock.unlock();
    const pass = try s.passOf(pass_key);
    if (place == null) {
        const its = depth orelse return error.Unsupported;
        if (!d.canSample(its.format)) return error.Unsupported;
        const x = try s.depthsOf(shape, its.format, pass);
        return .{ .shape = shape, .pass = pass, .frame = x.frame, .set = x.set.set, .depth = depth, .copies = .{ x.images[0].image, x.images[1].image } };
    }
    const c = try s.canvasOf(shape);
    const frame_key: FrameKey = .{ .pass = pass, .target = c.target, .depth = if (depth) |x| x.id else 0 };
    if (s.frames.get(frame_key)) |f| return .{ .shape = shape, .pass = pass, .frame = f, .set = c.set.set, .depth = depth };
    try s.frames.ensureUnusedCapacity(s.a, 1);
    const views = [_]Vk.VkImageView{ c.target, if (depth) |x| x.view else undefined };
    const frame = try frameOf(d, pass, views[0..if (depth != null) 2 else 1], shape);
    s.frames.putAssumeCapacity(frame_key, frame);
    return .{ .shape = shape, .pass = pass, .frame = frame, .set = c.set.set, .depth = depth };
}

/// Adds what the draw that `again.run()` does would write, outside a render pass. `pipeline` is the game's, but for `p`'s pass, and draws 0.
/// What's bound to draw with is put back but for the pipeline. What computing has isn't.
pub fn add(s: *Spots, c: Commands, p: *const Place, pipeline: Vk.VkPipeline, again: anytype) root.Error!Added {
    // Before anything's drawn, as there may be no room
    var it = try s.lists.add(p.shape.width, p.shape.height, @bitCast(p.shape.samples));
    const d = s.device;
    const f = &d.fns;
    d.settleIn(c);
    if (p.depth) |*x| {
        if (p.copies) |copies| copy(d, c, x, copies, p.shape);
    }
    var ones: Vk.VkClearValue = .{ .color = .{ .float32 = @splat(1) } };
    var info: Vk.VkRenderPassBeginInfo = .{ .renderPass = p.pass, .framebuffer = p.frame, .renderArea = .{ .extent = .{ .width = p.shape.width, .height = p.shape.height } }, .clearValueCount = 1, .pClearValues = &ones };
    f.vkCmdBeginRenderPass(c, &info, .VK_SUBPASS_CONTENTS_INLINE);
    f.vkCmdBindPipeline(c, .VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
    again.run();
    f.vkCmdEndRenderPass(c);
    const has_more = @as(u32, @bitCast(p.shape.samples)) > 1;
    if (p.copies) |copies| {
        d.moveOf(c, copies[0], .{ .aspectMask = vulkan.allAspectsOf(p.depth.?.format), .levelCount = 1, .layerCount = p.shape.layers }, tested, shown);
    }
    s.run(c, s.packs[@as(usize, @intFromBool(p.copies != null)) * 2 + @intFromBool(has_more)], p.set, &it);
    return it.added;
}

/// Runs `pipeline`, after all before it and before all after. Outside a render pass.
fn run(s: *const Spots, c: Commands, pipeline: Vk.VkPipeline, set: Vk.VkDescriptorSet, it: *Lists.Adding) void {
    const d = s.device;
    const f = &d.fns;
    d.settleIn(c);
    f.vkCmdUpdateBuffer(c, s.how.buffer, 0, @sizeOf(Shaders.Lists), &it.how);
    d.settleIn(c);
    var one = set;
    f.vkCmdBindPipeline(c, .VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
    f.vkCmdBindDescriptorSets(c, .VK_PIPELINE_BIND_POINT_COMPUTE, s.layout, 0, 1, &one, 0, null);
    f.vkCmdDispatch(c, it.groups[0], it.groups[1], 1);
    d.settleIn(c);
}

/// To where it's copied from, or back to the game's.
fn moveParts(d: *const Device, c: Commands, x: *const Depth, to: Layout, there: bool) void {
    var at = x.at;
    at.aspectMask = vulkan.allAspectsOf(x.format);
    // Both at once, as few devices take them apart
    if (!at.aspectMask.VK_IMAGE_ASPECT_STENCIL_BIT or x.layouts[0] == x.layouts[1]) return moveOne(d, c, x.image, at, x.layouts[0], to, there);
    at.aspectMask = .{ .VK_IMAGE_ASPECT_DEPTH_BIT = true };
    moveOne(d, c, x.image, at, x.layouts[0], to, there);
    if (x.layouts[1] == .VK_IMAGE_LAYOUT_UNDEFINED) return;
    at.aspectMask = .{ .VK_IMAGE_ASPECT_STENCIL_BIT = true };
    moveOne(d, c, x.image, at, x.layouts[1], to, there);
}

fn moveOne(d: *const Device, c: Commands, image: Vk.VkImage, at: Range, theirs: Layout, ours: Layout, there: bool) void {
    if (theirs != ours) if (there) d.moveOf(c, image, at, theirs, ours) else d.moveOf(c, image, at, ours, theirs);
}

/// Has both of ours as the game's is, the first to be drawn into.
fn copy(d: *const Device, c: Commands, x: *const Depth, copies: [2]Vk.VkImage, shape: Shape) void {
    const from: Layout = .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    const into: Layout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    const all = vulkan.allAspectsOf(x.format);
    const copied = if (x.layouts[1] == .VK_IMAGE_LAYOUT_UNDEFINED) vulkan.aspectsOf(x.format) else all;
    const ours: Range = .{ .aspectMask = all, .levelCount = 1, .layerCount = shape.layers };
    moveParts(d, c, x, from, true);
    var part: Vk.VkImageCopy = .{
        .srcSubresource = .{ .aspectMask = copied, .mipLevel = x.at.baseMipLevel, .baseArrayLayer = x.at.baseArrayLayer, .layerCount = shape.layers },
        .dstSubresource = .{ .aspectMask = copied, .layerCount = shape.layers },
        .extent = .{ .width = shape.width, .height = shape.height, .depth = 1 },
    };
    for (copies, [_]Layout{ tested, shown }) |to, left| {
        d.moveOf(c, to, ours, .VK_IMAGE_LAYOUT_UNDEFINED, into);
        d.fns.vkCmdCopyImage(c, x.image, from, to, into, 1, &part);
        d.moveOf(c, to, ours, into, left);
    }
    moveParts(d, c, x, from, false);
}
