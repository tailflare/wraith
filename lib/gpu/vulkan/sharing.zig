//! Copies parts of a Vulkan game's images into D3D11 textures of ours that its device has too, or into memory.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const vulkan = @import("root.zig");
const Shared = @import("../Shared.zig");
const On = @import("../d3d11/drawing.zig").On;
const Unpack = @import("wraith_gpu_shaders").Wraith.Gpu.Shaders.Unpack;

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D11;
const Dxgi = sys.Win32.Graphics.Dxgi;
const HANDLE = sys.Win32.Foundation.HANDLE;
const Device = vulkan.Device;
const Error = root.Error;
const Failure = root.Failure;
const check = vulkan.check;
const none = vulkan.none;

const log = std.log.scoped(.graphics);

const unknown: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_UNDEFINED;
const general: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_GENERAL;
const source: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
const target: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
const single: Vk.VkSampleCountFlags = .{ .VK_SAMPLE_COUNT_1_BIT = true };

/// A `Shared` one on the game's device.
pub const Held = struct {
    image: vulkan.Image = .{},
    memory: ?Device.Buffer = null,
    through: Through = .{},

    /// Commands of the game's copy into it.
    is_lent: bool = false,

    pub fn init(d: *Device, shape: *const Shared.Shape, x: *Shared) Failure!Held {
        // Only there if the game's device was made to share
        if (d.fns.has(.vkGetMemoryWin32HandlePropertiesKHR)) {
            if (shared(d, shape, x)) |h| return h else |err| if (err != error.Failed) return err;
            log.debug("a {t} texture can't be shared, so it goes through memory", .{shape.format});
        }
        return .{ .memory = try d.makeBuffer(.read, @as(u64, rowOf(shape)) * shape.size[1]) };
    }

    fn shared(d: *Device, shape: *const Shared.Shape, x: *Shared) Failure!Held {
        if (d.sharer == null) d.sharer = try deviceOn(d);
        const made = try (On{ .device = d.sharer.?, .context = undefined }).shareable(shape.size, shape.format, .{ .D3D11_BIND_SHADER_RESOURCE = true });
        // The handle has it from here
        com.release(made.texture);
        const handle = made.handle;
        errdefer _ = sys.Win32.Foundation.CloseHandle(handle);
        var h: Held = .{};
        errdefer h.deinit(d);
        const as: Vk.VkExternalMemoryHandleTypeFlags = .{ .VK_EXTERNAL_MEMORY_HANDLE_TYPE_D3D11_TEXTURE_BIT = true };
        var external: Vk.VkExternalMemoryImageCreateInfo = .{ .handleTypes = as };
        var info = infoOf(vulkanOf(root.fromDxgi(shape.format).?), shape.size, .{ .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true, .VK_IMAGE_USAGE_SAMPLED_BIT = true });
        info.pNext = &external;
        try check(d.fns.vkCreateImage(d.device, &info, null, &h.image.image));
        var needs: Vk.VkMemoryRequirements = .{};
        d.fns.vkGetImageMemoryRequirements(d.device, h.image.image, &needs);
        const given: Vk.HANDLE = @bitCast(@backingInt(handle));
        var can_be: Vk.VkMemoryWin32HandlePropertiesKHR = .{};
        try check(d.fns.vkGetMemoryWin32HandlePropertiesKHR(d.device, as, given, &can_be));
        const kinds = needs.memoryTypeBits & can_be.memoryTypeBits;
        // It's on another GPU
        if (kinds == 0) return error.Failed;
        var only: Vk.VkMemoryDedicatedAllocateInfo = .{ .image = h.image.image };
        var from: Vk.VkImportMemoryWin32HandleInfoKHR = .{ .pNext = &only, .handleType = as, .handle = given };
        var memory: Vk.VkMemoryAllocateInfo = .{ .pNext = &from, .allocationSize = needs.size, .memoryTypeIndex = @ctz(kinds) };
        try check(d.fns.vkAllocateMemory(d.device, &memory, null, &h.image.memory));
        try check(d.fns.vkBindImageMemory(d.device, h.image.image, h.image.memory, 0));
        x.handle = @bitCast(@backingInt(handle));
        x.is_nt = true;
        return h;
    }

    pub fn deinit(h: *Held, d: *const Device) void {
        h.through.deinit(d);
        h.image.deinit(d);
        if (h.memory) |*m| d.freeBuffer(m);
        h.* = .{};
    }

    /// All of it's there, for ours to read if it's in memory.
    pub fn arrived(h: *const Held, d: *const Device, x: *Shared) Failure!void {
        const m = if (h.memory) |*m| m else return;
        try d.refresh(m);
        x.lock.lock();
        defer x.lock.unlock();
        x.memory = .{ .bytes = m.bytes, .row = rowOf(&x.shape) };
    }
};

/// What one's copied through on the way.
const Through = struct {
    by: ?By = null,

    /// Without its samples.
    plain: vulkan.Image = .{},

    wide: vulkan.Image = .{},
    buffer: vulkan.Storage = .{},

    // Only a render pass takes a depth's samples away
    view: Vk.VkImageView = none(Vk.VkImageView),
    pass: Vk.VkRenderPass = none(Vk.VkRenderPass),
    frame: Vk.VkFramebuffer = none(Vk.VkFramebuffer),

    const By = struct {
        format: Vk.VkFormat,
        size: [2]u32,
        samples: u32,

        /// What it's converted to, where Direct3D has none like it.
        wide: ?Vk.VkFormat,

        /// Images can't be copied into those of another kind.
        in_buffer: bool,

        /// The game's, for a depth with samples.
        depth: ?struct { image: Vk.VkImage, layer: u32 },
    };

    fn init(d: *Device, by: *const By, bytes: ?u64) Failure!Through {
        var t: Through = .{ .by = by.* };
        errdefer t.deinit(d);
        const passed: Vk.VkImageUsageFlags = .{ .VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true, .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true, .VK_IMAGE_USAGE_SAMPLED_BIT = true };
        if (by.samples > 1) t.plain = try d.makeImage(&infoOf(by.format, by.size, if (by.depth == null) passed else .{ .VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true, .VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT = true }));
        if (by.wide) |f| t.wide = try d.makeImage(&infoOf(f, by.size, passed));
        if (bytes) |n| t.buffer = try d.makeStorage(n, false);
        const its = by.depth orelse return t;
        var look: Vk.VkImageViewCreateInfo = .{ .image = its.image, .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = by.format, .subresourceRange = .{ .aspectMask = vulkan.aspectsOf(by.format), .levelCount = 1, .baseArrayLayer = its.layer, .layerCount = 1 } };
        try check(d.fns.vkCreateImageView(d.device, &look, null, &t.view));
        t.pass = try passOf(d, by);
        var views = [_]Vk.VkImageView{ t.view, t.plain.view };
        var frame: Vk.VkFramebufferCreateInfo = .{ .renderPass = t.pass, .attachmentCount = views.len, .pAttachments = &views[0], .width = by.size[0], .height = by.size[1], .layers = 1 };
        try check(d.fns.vkCreateFramebuffer(d.device, &frame, null, &t.frame));
        return t;
    }

    fn deinit(t: *Through, d: *const Device) void {
        d.fns.vkDestroyFramebuffer(d.device, t.frame, null);
        d.fns.vkDestroyRenderPass(d.device, t.pass, null);
        d.fns.vkDestroyImageView(d.device, t.view, null);
        t.buffer.deinit(d);
        t.wide.deinit(d);
        t.plain.deinit(d);
        t.* = .{};
    }

    /// Leaves the first of each pixel's samples, as a depth's average is of nothing.
    fn passOf(d: *const Device, by: *const By) Failure!Vk.VkRenderPass {
        var both = [_]Vk.VkAttachmentDescription2{
            .{ .format = by.format, .samples = @bitCast(by.samples), .loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_LOAD, .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_STORE, .initialLayout = general, .finalLayout = general },
            .{ .format = by.format, .samples = single, .loadOp = .VK_ATTACHMENT_LOAD_OP_DONT_CARE, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_STORE, .initialLayout = unknown, .finalLayout = source },
        };
        var from: Vk.VkAttachmentReference2 = .{ .attachment = 0, .layout = general };
        var into: Vk.VkAttachmentReference2 = .{ .attachment = 1, .layout = general };
        var resolve: Vk.VkSubpassDescriptionDepthStencilResolve = .{ .depthResolveMode = .{ .VK_RESOLVE_MODE_SAMPLE_ZERO_BIT = true }, .stencilResolveMode = .{ .VK_RESOLVE_MODE_SAMPLE_ZERO_BIT = true }, .pDepthStencilResolveAttachment = &into };
        var subpass: Vk.VkSubpassDescription2 = .{ .pNext = &resolve, .pipelineBindPoint = .VK_PIPELINE_BIND_POINT_GRAPHICS, .pDepthStencilAttachment = &from };
        var around = [_]Vk.VkSubpassDependency2{
            .{ .srcSubpass = Vk.VK_SUBPASS_EXTERNAL, .dstSubpass = 0, .srcStageMask = vulkan.every, .dstStageMask = vulkan.every, .srcAccessMask = vulkan.any, .dstAccessMask = vulkan.any },
            .{ .srcSubpass = 0, .dstSubpass = Vk.VK_SUBPASS_EXTERNAL, .srcStageMask = vulkan.every, .dstStageMask = vulkan.every, .srcAccessMask = vulkan.any, .dstAccessMask = vulkan.any },
        };
        var info: Vk.VkRenderPassCreateInfo2 = .{ .attachmentCount = both.len, .pAttachments = &both[0], .subpassCount = 1, .pSubpasses = &subpass, .dependencyCount = around.len, .pDependencies = &around[0] };
        var out: Vk.VkRenderPass = undefined;
        try check(if (d.fns.has(.vkCreateRenderPass2)) d.fns.vkCreateRenderPass2(d.device, &info, null, &out) else d.fns.vkCreateRenderPass2KHR(d.device, &info, null, &out));
        return out;
    }
};

/// How part of an image is copied.
pub const Way = struct {
    of: Shared.Of,
    shape: Shared.Shape,
    by: Through.By,

    image: Vk.VkImage,
    at: Vk.VkImageSubresourceLayers,

    /// Which slice of a 3D one.
    z: i32,

    /// To where it's copied from, and back.
    moves: [2]?Device.Move,

    pub fn init(d: *const Device, texture: *const root.Texture, part: Shared.Part, why: *root.Unsupported) Error!Way {
        const what = if (texture.what) |*x| x else return error.Failed;
        if (texture.handle == 0) return error.Failed;
        try d.canCopy(what, why);
        const theirs: Vk.VkFormat = @fromBackingInt(@bitCast(what.format));
        const level = part.levelOf(.{ what.width, what.height }, what.levels);
        const layer = @min(part.layer, what.layers -| 1);
        const index = level + layer * what.levels;
        const layout = try Device.filledLayoutOf(texture, index, why);

        const depth = vulkan.Depth.of(theirs);
        const format = if (depth) |x| x.format else vulkan.formatOf(theirs) orelse return root.unsupported(why, .{ .vulkan = what.format });
        // Without a plain one it has to be converted
        const plain = root.toDxgi(format) orelse root.toDxgi(root.withSrgb(format, false));
        const wide = if (plain == null or format.block().?.bytes == 12) widerOf(format) else null;
        if (wide != null and !d.featuresOf(theirs).VK_FORMAT_FEATURE_BLIT_SRC_BIT) return root.unsupported(why, .{ .vulkan = what.format });
        const as = if (depth) |x| x.dxgi() else if (wide) |f| root.toDxgi(f).? else plain.?;
        var of = Shared.Of.init(as, .{ what.width, what.height }, what.levels, level) catch return root.unsupported(why, .{ .vulkan = what.format });
        of.format = format;
        const block: u32 = if (dxgi.isBlocks(of.view)) 4 else 1;
        var shape: Shared.Shape = .{ .size = .{ (of.size[0] + block - 1) / block, (of.size[1] + block - 1) / block }, .format = of.view };
        if (carrierOf(of.view)) |x| {
            shape.format, of.unpack = x;
            if (of.unpack != .none) of.view = shape.format;
        }

        const aspects = vulkan.aspectsOf(theirs);
        const is_color = aspects == vulkan.color;
        const has_samples = what.samples > 1;
        if (has_samples and !is_color and !d.fns.has(.vkCreateRenderPass2) and !d.fns.has(.vkCmdBeginRenderingKHR)) return root.unsupported(why, .{ .multisampled = what.samples });
        var moves: [2]?Device.Move = .{ .of(texture, what, level, layer, aspects, vulkan.hasStencilToo(theirs)), null };
        // A pass has both, wherever the game has them
        if (has_samples and vulkan.hasStencilToo(theirs)) if (Device.layoutOf(texture, index + what.levels * what.layers)) |stencil| if (stencil != layout and stencil != unknown) {
            moves[1] = moves[0];
            moves[1].?.at.aspectMask = .{ .VK_IMAGE_ASPECT_STENCIL_BIT = true };
            moves[1].?.layout = stencil;
        };
        const image: Vk.VkImage = @fromBackingInt(texture.handle);
        return .{
            .of = of,
            .shape = shape,
            .by = .{
                .format = theirs,
                .size = of.size,
                .samples = what.samples,
                .wide = if (wide) |f| vulkanOf(f) else null,
                .in_buffer = wide == null and (!is_color or !what.is_2d),
                .depth = if (has_samples and !is_color) .{ .image = image, .layer = layer } else null,
            },
            .image = image,
            .at = .{ .aspectMask = aspects, .mipLevel = level, .baseArrayLayer = layer, .layerCount = 1 },
            .z = @intCast(@min(part.layer, @max(what.depth >> @intCast(level), 1) - 1)),
            .moves = moves,
        };
    }

    /// Whether `x`, which has been copied into, can be again by the same commands.
    pub fn fits(w: *const Way, x: *const Shared, h: *const Held) bool {
        return std.meta.eql(w.shape, x.shape) and std.meta.eql(h.through.by, w.by);
    }

    /// Makes what it goes through. All that can fail is done here.
    pub fn prepare(w: *const Way, d: *Device, h: *Held) Failure!void {
        // Another image can have the last one's handle by now
        if (w.by.depth == null and std.meta.eql(h.through.by, w.by)) return;
        h.through.deinit(d);
        h.through = try .init(d, &w.by, if (w.by.in_buffer and h.memory == null) @as(u64, rowOf(&w.shape)) * w.shape.size[1] else null);
    }

    pub fn record(w: *const Way, d: *const Device, c: Vk.VkCommandBuffer, h: *const Held) void {
        const f = &d.fns;
        const t = &h.through;
        const extent: Vk.VkExtent3D = .{ .width = w.of.size[0], .height = w.of.size[1], .depth = 1 };
        const from = if (w.by.depth == null) source else general;
        for (w.moves) |move| if (move) |m| d.moveOf(c, w.image, m.at, m.layout, from);
        var image = w.image;
        var at = w.at;
        var offset: Vk.VkOffset3D = .{ .z = w.z };
        const all: Vk.VkImageSubresourceRange = .{ .aspectMask = w.at.aspectMask, .levelCount = 1, .layerCount = 1 };
        const one: Vk.VkImageSubresourceLayers = .{ .aspectMask = w.at.aspectMask, .layerCount = 1 };
        if (w.by.depth != null) {
            var info: Vk.VkRenderPassBeginInfo = .{ .renderPass = t.pass, .framebuffer = t.frame, .renderArea = .{ .extent = .{ .width = extent.width, .height = extent.height } } };
            f.vkCmdBeginRenderPass(c, &info, .VK_SUBPASS_CONTENTS_INLINE);
            f.vkCmdEndRenderPass(c);
        } else if (w.by.samples > 1) {
            d.moveOf(c, t.plain.image, all, unknown, target);
            var part: Vk.VkImageResolve = .{ .srcSubresource = at, .dstSubresource = one, .extent = extent };
            f.vkCmdResolveImage(c, image, source, t.plain.image, target, 1, &part);
            d.moveOf(c, t.plain.image, all, target, source);
        }
        if (w.by.samples > 1) {
            image = t.plain.image;
            at = one;
        }
        if (w.by.wide != null) {
            d.moveOf(c, t.wide.image, all, unknown, target);
            const x: i32 = @intCast(extent.width);
            const y: i32 = @intCast(extent.height);
            var part: Vk.VkImageBlit = .{ .srcSubresource = at, .srcOffsets = .{ offset, .{ .x = x, .y = y, .z = offset.z + 1 } }, .dstSubresource = one, .dstOffsets = .{ .{}, .{ .x = x, .y = y, .z = 1 } } };
            f.vkCmdBlitImage(c, image, source, t.wide.image, target, 1, &part, .VK_FILTER_NEAREST);
            d.moveOf(c, t.wide.image, all, target, source);
            image = t.wide.image;
            at = one;
            offset = .{};
        }
        const into: Vk.VkImageSubresourceLayers = .{ .aspectMask = vulkan.color, .layerCount = 1 };
        const whole: Vk.VkImageSubresourceRange = .{ .aspectMask = vulkan.color, .levelCount = 1, .layerCount = 1 };
        // Its old contents aren't needed, so there's no need to take it back from the reader
        if (h.memory == null) d.moveOf(c, h.image.image, whole, unknown, target);
        if (h.memory != null or w.by.in_buffer) {
            const buffer = if (h.memory) |m| m.buffer else t.buffer.buffer;
            var part: Vk.VkBufferImageCopy = .{ .imageSubresource = at, .imageOffset = offset, .imageExtent = extent };
            f.vkCmdCopyImageToBuffer(c, image, source, buffer, 1, &part);
            if (h.memory != null) d.tellHost(c) else {
                d.settleIn(c);
                part = .{ .imageSubresource = into, .imageExtent = .{ .width = w.shape.size[0], .height = w.shape.size[1], .depth = 1 } };
                f.vkCmdCopyBufferToImage(c, buffer, h.image.image, target, 1, &part);
            }
        } else {
            var part: Vk.VkImageCopy = .{ .srcSubresource = at, .srcOffset = offset, .dstSubresource = into, .extent = extent };
            f.vkCmdCopyImage(c, image, source, h.image.image, target, 1, &part);
        }
        for (w.moves) |move| if (move) |m| d.moveOf(c, w.image, m.at, from, m.layout);
        if (h.memory != null) return;
        // Gives it to D3D11
        var barrier: Vk.VkImageMemoryBarrier = .{ .srcAccessMask = .{ .VK_ACCESS_TRANSFER_WRITE_BIT = true }, .oldLayout = target, .newLayout = general, .srcQueueFamilyIndex = d.family, .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_EXTERNAL, .image = h.image.image, .subresourceRange = whole };
        f.vkCmdPipelineBarrier(c, .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true }, .{ .VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT = true }, .{}, 0, null, 0, null, 1, &barrier);
    }
};

/// What holds all of a format Direct3D doesn't have or share.
fn widerOf(format: root.Format) root.Format {
    if (format == .a2r10g10b10_unorm) return .a2b10g10r10_unorm;
    return switch (format.info().?.numeric) {
        .unorm => .r8g8b8a8_unorm,
        .srgb => .r8g8b8a8_srgb,
        .uint => .r32g32b32a32_uint,
        .sint => .r32g32b32a32_sint,
        .snorm, .sfloat, .ufloat => if (format == .r32g32b32_sfloat) .r32g32b32a32_sfloat else .r16g16b16a16_sfloat,
    };
}

/// Whole numbers as big as a format that can't be shared, and what makes them its colors. None if ours can copy them into one like it.
fn carrierOf(view: root.Dxgi) ?struct { root.Dxgi, Unpack } {
    return switch (view) {
        .DXGI_FORMAT_R24_UNORM_X8_TYPELESS => .{ .DXGI_FORMAT_R32_UINT, .depth24 },
        .DXGI_FORMAT_R32G32_FLOAT => .{ .DXGI_FORMAT_R16G16B16A16_UINT, .rg32Float },
        .DXGI_FORMAT_R32G32_UINT => .{ .DXGI_FORMAT_R16G16B16A16_UINT, .rg32Uint },
        .DXGI_FORMAT_R32G32_SINT => .{ .DXGI_FORMAT_R16G16B16A16_UINT, .rg32Sint },
        .DXGI_FORMAT_B5G6R5_UNORM => .{ .DXGI_FORMAT_R16_UINT, .b5g6r5 },
        .DXGI_FORMAT_B5G5R5A1_UNORM => .{ .DXGI_FORMAT_R16_UINT, .b5g5r5a1 },
        .DXGI_FORMAT_B4G4R4A4_UNORM => .{ .DXGI_FORMAT_R16_UINT, .b4g4r4a4 },
        .DXGI_FORMAT_R9G9B9E5_SHAREDEXP => .{ .DXGI_FORMAT_R32_UINT, .none },
        else => if (!dxgi.isBlocks(view)) null else .{ if (root.fromDxgi(view).?.block().?.bytes == 8) .DXGI_FORMAT_R16G16B16A16_UINT else .DXGI_FORMAT_R32G32B32A32_UINT, .none },
    };
}

fn vulkanOf(format: root.Format) Vk.VkFormat {
    return @fromBackingInt(@bitCast(format.toVulkan().?));
}

/// In bytes.
fn rowOf(shape: *const Shared.Shape) u32 {
    return shape.size[0] * root.fromDxgi(shape.format).?.block().?.bytes;
}

fn infoOf(format: Vk.VkFormat, size: [2]u32, usage: Vk.VkImageUsageFlags) Vk.VkImageCreateInfo {
    return .{ .imageType = .VK_IMAGE_TYPE_2D, .format = format, .extent = .{ .width = size[0], .height = size[1], .depth = 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = single, .usage = usage };
}

/// One of ours on the game's GPU.
fn deviceOn(d: *const Device) Failure!*D.ID3D11Device {
    const make = os.module.lazy("d3d11.dll", "D3D11CreateDevice", D.D3D11CreateDevice_fn) orelse return error.Failed;
    const adapter = adapterOf(d);
    defer if (adapter) |x| com.release(x);
    var out: *D.ID3D11Device = undefined;
    const flags: D.D3D11_CREATE_DEVICE_FLAG = .{ .D3D11_CREATE_DEVICE_PREVENT_INTERNAL_THREADING_OPTIMIZATIONS = true };
    try dxgi.check(make(adapter, if (adapter != null) .D3D_DRIVER_TYPE_UNKNOWN else .D3D_DRIVER_TYPE_HARDWARE, sys.none(sys.Win32.Foundation.HMODULE), flags, null, 0, D.D3D11_SDK_VERSION, &out, null, null));
    return out;
}

/// Null if the game's Vulkan is too old to say, for the usual one.
fn adapterOf(d: *const Device) ?*Dxgi.IDXGIAdapter {
    const i = &d.instance;
    var its: Vk.VkPhysicalDeviceIDProperties = .{};
    var all: Vk.VkPhysicalDeviceProperties2 = .{ .pNext = &its };
    if (i.has(.vkGetPhysicalDeviceProperties2)) i.vkGetPhysicalDeviceProperties2(d.gpu, &all) else if (i.has(.vkGetPhysicalDeviceProperties2KHR)) i.vkGetPhysicalDeviceProperties2KHR(d.gpu, &all);
    if (its.deviceLUIDValid == 0) return null;
    const make = os.module.lazy("dxgi.dll", "CreateDXGIFactory1", Dxgi.CreateDXGIFactory1_fn) orelse return null;
    var out: *anyopaque = undefined;
    if (!com.ok(make(@constCast(&Dxgi.IDXGIFactory4.IID), &out))) return null;
    const factory: *Dxgi.IDXGIFactory4 = @ptrCast(@alignCast(out));
    defer com.release(factory);
    return if (com.ok(factory.EnumAdapterByLuid(@as(*align(1) const sys.Win32.Foundation.LUID, @ptrCast(&its.deviceLUID)).*, @constCast(&Dxgi.IDXGIAdapter.IID), &out))) @ptrCast(@alignCast(out)) else null;
}
