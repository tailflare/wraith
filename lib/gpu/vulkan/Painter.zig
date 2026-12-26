//! `Painter` for Vulkan, by command buffers of ours on the game's queue.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const Shaders = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders;
const root = @import("../root.zig");
const drawing = @import("../drawing.zig");
const inputs = @import("../inputs.zig");
const vulkan = @import("root.zig");

const Device = vulkan.Device;

/// Where its shaders have what they're given.
const At = root.shaders.spirv.psListAt;

const Failure = root.Failure;
const check = vulkan.check;
const none = vulkan.none;
const Painter = @This();

/// How many textures a descriptor pool has.
const pool_size = 256;

const shading: Vk.VkShaderStageFlags = .{ .VK_SHADER_STAGE_VERTEX_BIT = true, .VK_SHADER_STAGE_FRAGMENT_BIT = true };
const copied_to: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
const read: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

device: *Device,
sampler: Vk.VkSampler = none(Vk.VkSampler),
set_layout: Vk.VkDescriptorSetLayout = none(Vk.VkDescriptorSetLayout),
layout: Vk.VkPipelineLayout = none(Vk.VkPipelineLayout),

/// For images of `format`.
pipeline: vulkan.Pipeline = .{},

format: Vk.VkFormat = .VK_FORMAT_UNDEFINED,

/// For each image of `swapchain`, at `width` by `height`.
targets: std.ArrayList(Target) = .empty,

swapchain: u64 = 0,
width: u32 = 0,
height: u32 = 0,

/// By one less than their `drawing.Texture`, as in `pools`.
textures: std.ArrayList(Place) = .empty,

pools: std.ArrayList(Vk.VkDescriptorPool) = .empty,

/// Being recorded, with what it reads, until the next `send`.
commands: ?*Device.Commands = null,

filled: std.ArrayList(*Device.Buffer) = .empty,

const Target = struct { view: Vk.VkImageView = none(Vk.VkImageView), frame: Vk.VkFramebuffer = none(Vk.VkFramebuffer) };

const Place = struct {
    image: ?vulkan.Image = null,
    set: Vk.VkDescriptorSet,

    /// The submit after which it can be used again.
    free: u64 = 0,
};

/// `on` has the game's handles.
pub fn init(a: std.mem.Allocator, on: anytype) Failure!Painter {
    var p: Painter = .{ .device = try .create(a, on) };
    errdefer p.deinit();
    const d = p.device;
    var sampler: Vk.VkSamplerCreateInfo = .{ .magFilter = .VK_FILTER_LINEAR, .minFilter = .VK_FILTER_LINEAR, .mipmapMode = .VK_SAMPLER_MIPMAP_MODE_LINEAR, .addressModeU = .VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .addressModeV = .VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .addressModeW = .VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .maxLod = Vk.VK_LOD_CLAMP_NONE };
    try check(d.fns.vkCreateSampler(d.device, &sampler, null, &p.sampler));
    var bindings = [_]Vk.VkDescriptorSetLayoutBinding{
        .{ .binding = At.tex, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .descriptorCount = 1, .stageFlags = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true } },
        .{ .binding = At.smp, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLER, .descriptorCount = 1, .stageFlags = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true }, .pImmutableSamplers = &p.sampler },
    };
    var set: Vk.VkDescriptorSetLayoutCreateInfo = .{ .bindingCount = bindings.len, .pBindings = &bindings[0] };
    try check(d.fns.vkCreateDescriptorSetLayout(d.device, &set, null, &p.set_layout));
    var range: Vk.VkPushConstantRange = .{ .stageFlags = shading, .size = @sizeOf(Shaders.Frame) };
    var layout: Vk.VkPipelineLayoutCreateInfo = .{ .setLayoutCount = 1, .pSetLayouts = &p.set_layout, .pushConstantRangeCount = 1, .pPushConstantRanges = &range };
    try check(d.fns.vkCreatePipelineLayout(d.device, &layout, null, &p.layout));
    return p;
}

/// After its textures are destroyed.
pub fn deinit(p: *Painter) void {
    const d = p.device;
    p.discard();
    p.letGo();
    // The GPU may still use them otherwise
    if (d.settle()) {
        p.pipeline.deinit(d);
        for (p.pools.items) |x| d.fns.vkDestroyDescriptorPool(d.device, x, null);
        d.fns.vkDestroyPipelineLayout(d.device, p.layout, null);
        d.fns.vkDestroyDescriptorSetLayout(d.device, p.set_layout, null);
        d.fns.vkDestroySampler(d.device, p.sampler, null);
    }
    p.targets.deinit(d.a);
    p.pools.deinit(d.a);
    p.textures.deinit(d.a);
    p.filled.deinit(d.a);
    d.release();
}

/// Waits till the GPU has none of the game's images, before they're resized.
pub fn letGo(p: *Painter) void {
    const d = p.device;
    if (d.settle()) for (p.targets.items) |t| {
        d.fns.vkDestroyFramebuffer(d.device, t.frame, null);
        d.fns.vkDestroyImageView(d.device, t.view, null);
    };
    p.targets.clearRetainingCapacity();
    p.swapchain = 0;
}

// Recording

fn list(p: *Painter) Failure!*Device.Commands {
    if (p.commands == null) p.commands = try p.device.takeCommands();
    return p.commands.?;
}

/// Runs what's been recorded, after `waits`.
fn send(p: *Painter, waits: []const u64) Failure!void {
    const c = p.commands orelse return;
    p.commands = null;
    var done: u64 = 0;
    defer p.giveBack(done);
    done = try p.device.submit(c, waits);
}

fn discard(p: *Painter) void {
    if (p.commands) |c| p.device.giveCommands(c);
    p.commands = null;
    p.giveBack(0);
}

fn giveBack(p: *Painter, done: u64) void {
    for (p.filled.items) |b| p.device.giveBuffer(b, done);
    p.filled.clearRetainingCapacity();
}

/// To be written now, and read by what's recorded.
fn fill(p: *Painter, size: u64) Failure!*Device.Buffer {
    try p.filled.ensureUnusedCapacity(p.device.a, 1);
    const b = try p.device.takeBuffer(.write, size);
    p.filled.appendAssumeCapacity(b);
    return b;
}

// Textures

/// From full size on, each level half the last.
pub fn create(p: *Painter, levels: []const drawing.Pixels) Failure!drawing.Texture {
    const d = p.device;
    const at = try p.place();
    const count: u32 = @intCast(levels.len);
    const image = try d.makeImage(&.{
        .imageType = .VK_IMAGE_TYPE_2D,
        .format = .VK_FORMAT_R8G8B8A8_UNORM,
        .extent = .{ .width = levels[0].width, .height = levels[0].height, .depth = 1 },
        .mipLevels = count,
        .arrayLayers = 1,
        .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
        .usage = .{ .VK_IMAGE_USAGE_SAMPLED_BIT = true, .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true },
    });
    errdefer p.forget(image);
    d.move(try p.list(), image.image, 0, count, .VK_IMAGE_LAYOUT_UNDEFINED, copied_to);
    for (levels, 0..) |l, i| try p.upload(image.image, @intCast(i), .{ .x = 0, .y = 0, .width = l.width, .height = l.height }, l.data, l.width * 4);
    d.move(try p.list(), image.image, 0, count, copied_to, read);
    const it = &p.textures.items[at];
    var what: Vk.VkDescriptorImageInfo = .{ .imageView = image.view, .imageLayout = read };
    var write: Vk.VkWriteDescriptorSet = .{ .dstSet = it.set, .dstBinding = At.tex, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .pImageInfo = &what };
    d.fns.vkUpdateDescriptorSets(d.device, 1, &write, 0, null);
    it.image = image;
    return at + 1;
}

/// One that no frame still draws with.
fn place(p: *Painter) Failure!usize {
    const d = p.device;
    for (p.textures.items, 0..) |t, i| if (t.image == null and d.isDone(t.free)) return i;
    const at = p.textures.items.len;
    try p.textures.ensureUnusedCapacity(d.a, 1);
    if (at / pool_size == p.pools.items.len) {
        try p.pools.ensureUnusedCapacity(d.a, 1);
        var sizes = [_]Vk.VkDescriptorPoolSize{ .{ .type = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .descriptorCount = pool_size }, .{ .type = .VK_DESCRIPTOR_TYPE_SAMPLER, .descriptorCount = pool_size } };
        var info: Vk.VkDescriptorPoolCreateInfo = .{ .maxSets = pool_size, .poolSizeCount = sizes.len, .pPoolSizes = &sizes[0] };
        var pool: Vk.VkDescriptorPool = undefined;
        try check(d.fns.vkCreateDescriptorPool(d.device, &info, null, &pool));
        p.pools.appendAssumeCapacity(pool);
    }
    var info: Vk.VkDescriptorSetAllocateInfo = .{ .descriptorPool = p.pools.items[at / pool_size], .descriptorSetCount = 1, .pSetLayouts = &p.set_layout };
    var set: Vk.VkDescriptorSet = undefined;
    try check(d.fns.vkAllocateDescriptorSets(d.device, &info, &set));
    p.textures.appendAssumeCapacity(.{ .set = set });
    return at;
}

/// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
pub fn update(p: *Painter, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    const image = p.textures.items[@intCast(texture - 1)].image.?.image;
    const c = try p.list();
    p.device.move(c, image, 0, 1, read, copied_to);
    defer p.device.move(c, image, 0, 1, copied_to, read);
    try p.upload(image, 0, at, pixels, pitch);
}

fn upload(p: *Painter, image: Vk.VkImage, level: u32, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    const row = @as(usize, at.width) * 4;
    const buffer = try p.fill(row * at.height);
    for (0..at.height) |y| @memcpy(buffer.bytes[y * row ..][0..row], pixels[y * pitch ..][0..row]);
    var part: Vk.VkBufferImageCopy = .{
        .imageSubresource = .{ .aspectMask = vulkan.color, .mipLevel = level, .layerCount = 1 },
        .imageOffset = .{ .x = @intCast(at.x), .y = @intCast(at.y) },
        .imageExtent = .{ .width = at.width, .height = at.height, .depth = 1 },
    };
    p.device.fns.vkCmdCopyBufferToImage((try p.list()).buffer, buffer.buffer, image, copied_to, 1, &part);
}

pub fn destroy(p: *Painter, texture: drawing.Texture) void {
    const at = &p.textures.items[@intCast(texture - 1)];
    p.forget(at.image.?);
    at.image = null;
    at.free = p.device.sent;
}

/// Frees it once the GPU's done, with what's recorded sent first, as that can have it.
fn forget(p: *Painter, image: vulkan.Image) void {
    p.send(&.{}) catch {};
    p.device.retire(.{ .image = image });
}

// Drawing

/// Over the frame about to be shown, after what its present `waits` on.
pub fn draw(p: *Painter, on: anytype, waits: []const u64, f: drawing.Frame) Failure!void {
    const d = p.device;
    try p.setFormat(@fromBackingInt(@bitCast(on.format)));
    if (p.swapchain != on.swapchain or p.width != f.width or p.height != f.height) try p.makeTargets(on.swapchain, f.width, f.height);
    if (on.imageIndex >= p.targets.items.len) return error.Failed;
    const n = f.count();
    const vertices_size = n.vertices * @sizeOf(drawing.Vertex);
    const buffer = try p.fill(vertices_size + n.indices * @sizeOf(drawing.Index));
    f.gather(@ptrCast(@alignCast(buffer.bytes)), @ptrCast(@alignCast(buffer.bytes + vertices_size)));

    const c = (try p.list()).buffer;
    var pass: Vk.VkRenderPassBeginInfo = .{ .renderPass = p.pipeline.pass, .framebuffer = p.targets.items[on.imageIndex].frame, .renderArea = .{ .extent = .{ .width = f.width, .height = f.height } } };
    d.fns.vkCmdBeginRenderPass(c, &pass, .VK_SUBPASS_CONTENTS_INLINE);
    var view: Vk.VkViewport = .{ .width = @floatFromInt(f.width), .height = @floatFromInt(f.height), .maxDepth = 1 };
    d.fns.vkCmdSetViewport(c, 0, 1, &view);
    d.fns.vkCmdBindPipeline(c, .VK_PIPELINE_BIND_POINT_GRAPHICS, p.pipeline.pipeline);
    var start: Vk.VkDeviceSize = 0;
    d.fns.vkCmdBindVertexBuffers(c, 0, 1, &buffer.buffer, &start);
    d.fns.vkCmdBindIndexBuffer(c, buffer.buffer, vertices_size, .VK_INDEX_TYPE_UINT32);
    var constants = f.constants(switch (p.format) {
        .VK_FORMAT_R8G8B8A8_SRGB, .VK_FORMAT_B8G8R8A8_SRGB, .VK_FORMAT_A8B8G8R8_SRGB_PACK32 => true,
        else => false,
    });
    // Its clip space has y down
    constants.scale[1] *= -1;
    constants.offset[1] *= -1;
    var draws = f.draws();
    while (draws.next()) |one| {
        var cut: Vk.VkRect2D = .{ .offset = .{ .x = one.cut[0], .y = one.cut[1] }, .extent = .{ .width = @intCast(one.cut[2] - one.cut[0]), .height = @intCast(one.cut[3] - one.cut[1]) } };
        d.fns.vkCmdSetScissor(c, 0, 1, &cut);
        constants.sharp = @intFromBool(one.sharp);
        d.fns.vkCmdPushConstants(c, p.layout, shading, 0, @sizeOf(Shaders.Frame), &constants);
        d.fns.vkCmdBindDescriptorSets(c, .VK_PIPELINE_BIND_POINT_GRAPHICS, p.layout, 0, 1, &p.textures.items[@intCast(one.texture - 1)].set, 0, null);
        d.fns.vkCmdDrawIndexed(c, one.count, 1, one.first, @intCast(one.vertex), 0);
    }
    d.fns.vkCmdEndRenderPass(c);
    try p.send(waits);
}

fn makeTargets(p: *Painter, swapchain: u64, width: u32, height: u32) Failure!void {
    const d = p.device;
    p.letGo();
    errdefer p.letGo();
    const images = try d.imagesOf(d.a, @fromBackingInt(swapchain));
    defer d.a.free(images);
    try p.targets.ensureTotalCapacity(d.a, images.len);
    for (images) |image| {
        const t = p.targets.addOneAssumeCapacity();
        t.* = .{};
        t.view = try d.viewOf(image, p.format, 1);
        var info: Vk.VkFramebufferCreateInfo = .{ .renderPass = p.pipeline.pass, .attachmentCount = 1, .pAttachments = &t.view, .width = width, .height = height, .layers = 1 };
        try check(d.fns.vkCreateFramebuffer(d.device, &info, null, &t.frame));
    }
    p.swapchain = swapchain;
    p.width = width;
    p.height = height;
}

fn setFormat(p: *Painter, format: Vk.VkFormat) Failure!void {
    if (p.format == format) return;
    const x = try p.pipelineFor(format);
    // Its targets are for the old one's pass
    p.letGo();
    p.device.retire(.{ .pipeline = p.pipeline });
    p.pipeline = x;
    p.format = format;
}

fn pipelineFor(p: *Painter, format: Vk.VkFormat) Failure!vulkan.Pipeline {
    const d = p.device;
    const vs = try vulkan.shader(d, root.shaders.spirv.vsList);
    defer d.fns.vkDestroyShaderModule(d.device, vs, null);
    const ps = try vulkan.shader(d, root.shaders.spirv.psList);
    defer d.fns.vkDestroyShaderModule(d.device, ps, null);
    var binding: Vk.VkVertexInputBindingDescription = .{ .stride = @sizeOf(drawing.Vertex), .inputRate = .VK_VERTEX_INPUT_RATE_VERTEX };
    var attributes = inputs.vulkan(drawing.Vertex, &root.shaders.spirv.vsListInputs);
    return .init(d, .{
        .format = format,
        .left = .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
        .layout = p.layout,
        .vs = vs,
        .ps = ps,
        .input = .{ .vertexBindingDescriptionCount = 1, .pVertexBindingDescriptions = &binding, .vertexAttributeDescriptionCount = attributes.len, .pVertexAttributeDescriptions = &attributes[0] },
        .blend = .{
            .blendEnable = 1,
            .srcColorBlendFactor = .VK_BLEND_FACTOR_SRC_ALPHA,
            .dstColorBlendFactor = .VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .colorBlendOp = .VK_BLEND_OP_ADD,
            .srcAlphaBlendFactor = .VK_BLEND_FACTOR_ONE,
            .dstAlphaBlendFactor = .VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            .alphaBlendOp = .VK_BLEND_OP_ADD,
            .colorWriteMask = vulkan.Pipeline.all,
        },
    });
}
