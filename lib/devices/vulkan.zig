//! Our own Vulkan instance, for finding functions, and our own game, for tests.

const std = @import("std");
pub const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const window = @import("lib_window");
const rows = @import("rows.zig");

const sys = os.sys;

/// What a device needs to open D3D11 textures. All but the last are part of Vulkan 1.1.
pub const sharing = [_]?[*:0]const u8{
    Vk.VK_KHR_GET_MEMORY_REQUIREMENTS_2_EXTENSION_NAME,
    Vk.VK_KHR_DEDICATED_ALLOCATION_EXTENSION_NAME,
    Vk.VK_KHR_EXTERNAL_MEMORY_EXTENSION_NAME,
    Vk.VK_KHR_EXTERNAL_MEMORY_WIN32_EXTENSION_NAME,
};

/// For drawing with no render pass, and all that needs.
pub const rendering = [_]?[*:0]const u8{
    Vk.VK_KHR_DYNAMIC_RENDERING_EXTENSION_NAME,
    Vk.VK_KHR_DEPTH_STENCIL_RESOLVE_EXTENSION_NAME,
    Vk.VK_KHR_CREATE_RENDERPASS_2_EXTENSION_NAME,
    Vk.VK_KHR_MULTIVIEW_EXTENSION_NAME,
    Vk.VK_KHR_MAINTENANCE_2_EXTENSION_NAME,
};

/// The most GPUs looked through.
pub const max_gpus = 8;

pub fn check(result: Vk.VkResult) error{VulkanFailed}!void {
    if (@backingInt(result) < 0) return error.VulkanFailed;
}

pub const Instance = struct {
    handle: Vk.VkInstance,
    fns: Vk.Instance,

    pub const Options = struct {
        /// For color spaces besides sRGB.
        color_spaces: bool = false,

        /// For naming what's in command buffers.
        names: bool = false,
    };

    /// `error.NoVulkan` without a loader or any driver.
    pub fn create(options: Options) !Instance {
        const global: Vk.Global = .load(sys.none(Vk.VkInstance));
        if (!global.has(.vkCreateInstance)) return error.NoVulkan;
        var app: Vk.VkApplicationInfo = .{ .pApplicationName = "Wraith", .apiVersion = Vk.VK_API_VERSION_1_0 };
        var extensions: [4]?[*:0]const u8 = .{ Vk.VK_KHR_SURFACE_EXTENSION_NAME, Vk.VK_KHR_WIN32_SURFACE_EXTENSION_NAME, null, null };
        var count: u32 = 2;
        for ([_]bool{ options.color_spaces, options.names }, [_][*:0]const u8{ Vk.VK_EXT_SWAPCHAIN_COLOR_SPACE_EXTENSION_NAME, Vk.VK_EXT_DEBUG_UTILS_EXTENSION_NAME }) |on, name| if (on) {
            extensions[count] = name;
            count += 1;
        };
        var info: Vk.VkInstanceCreateInfo = .{
            .pApplicationInfo = &app,
            .enabledExtensionCount = count,
            .ppEnabledExtensionNames = &extensions[0],
        };
        var handle = sys.none(Vk.VkInstance);
        check(global.vkCreateInstance(&info, null, &handle)) catch return if (options.color_spaces) error.UnsupportedColorSpace else error.NoVulkan;
        return .{ .handle = handle, .fns = .load(handle) };
    }

    pub fn destroy(i: Instance) void {
        i.fns.vkDestroyInstance(i.handle, null);
    }

    pub fn gpus(i: Instance, out: *[max_gpus]Vk.VkPhysicalDevice) []Vk.VkPhysicalDevice {
        var count: u32 = out.len;
        check(i.fns.vkEnumeratePhysicalDevices(i.handle, &count, &out[0])) catch return out[0..0];
        return out[0..count];
    }

    pub fn propertiesOf(i: Instance, gpu: Vk.VkPhysicalDevice) Vk.VkPhysicalDeviceProperties {
        var properties: Vk.VkPhysicalDeviceProperties = undefined;
        i.fns.vkGetPhysicalDeviceProperties(gpu, &properties);
        return properties;
    }

    /// Its first queue family that draws.
    pub fn graphicsFamily(i: Instance, gpu: Vk.VkPhysicalDevice) ?u32 {
        var families: [16]Vk.VkQueueFamilyProperties = undefined;
        var count: u32 = families.len;
        i.fns.vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, &families[0]);
        for (families[0..count], 0..) |f, at| if (f.queueFlags.VK_QUEUE_GRAPHICS_BIT) return @intCast(at);
        return null;
    }

    /// A device with a queue of `family`, for swapchains, with `more` extensions and those of `rendering`.
    pub fn createDevice(i: Instance, gpu: Vk.VkPhysicalDevice, family: u32, comptime more: []const ?[*:0]const u8) !Vk.VkDevice {
        var priority: f32 = 1;
        var queue: Vk.VkDeviceQueueCreateInfo = .{ .queueFamilyIndex = family, .queueCount = 1, .pQueuePriorities = &priority };
        var extensions = [_]?[*:0]const u8{Vk.VK_KHR_SWAPCHAIN_EXTENSION_NAME} ++ more[0..more.len].*;
        var info: Vk.VkDeviceCreateInfo = .{ .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue, .enabledExtensionCount = extensions.len, .ppEnabledExtensionNames = &extensions[0] };
        var dynamic: Vk.VkPhysicalDeviceDynamicRenderingFeatures = .{ .dynamicRendering = 1 };
        for (more) |name| if (std.mem.orderZ(u8, name.?, Vk.VK_KHR_DYNAMIC_RENDERING_EXTENSION_NAME) == .eq) {
            info.pNext = &dynamic;
        };
        var device: Vk.VkDevice = undefined;
        try check(i.fns.vkCreateDevice(gpu, &info, null, &device));
        return device;
    }
};

pub const Image = struct { image: Vk.VkImage, memory: Vk.VkDeviceMemory };

/// Our own game, for tests. Remakes its swapchain when it's out of date.
pub const Game = struct {
    const max_images = 8;
    const drawing: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT = true };

    pub const srgb: Vk.VkColorSpaceKHR = .VK_COLOR_SPACE_SRGB_NONLINEAR_KHR;

    window: window.Handle,
    instance: Instance,
    gpu: Vk.VkPhysicalDevice,
    surface: Vk.VkSurfaceKHR,
    device: Vk.VkDevice,
    fns: Vk.Device,
    queue: Vk.VkQueue,
    color_space: Vk.VkColorSpaceKHR,
    swapchain: Vk.VkSwapchainKHR = sys.none(Vk.VkSwapchainKHR),
    format: Vk.VkFormat = .VK_FORMAT_UNDEFINED,
    extent: Vk.VkExtent2D = .{},
    images: [max_images]Vk.VkImage = undefined,
    pool: Vk.VkCommandPool = sys.none(Vk.VkCommandPool),
    commands: Vk.VkCommandBuffer = undefined,
    acquired: Vk.VkSemaphore = sys.none(Vk.VkSemaphore),
    drawn: Vk.VkSemaphore = sys.none(Vk.VkSemaphore),
    fence: Vk.VkFence = sys.none(Vk.VkFence),
    remakes: u32 = 0,

    /// Pipelines have their viewport and scissor set as they're drawn with.
    sets_views: bool = false,

    /// The clear color.
    color: [4]f32 = @splat(0),

    /// The image being drawn, and what to wait on before showing it.
    index: u32 = 0,
    waits: Vk.VkSemaphore = sys.none(Vk.VkSemaphore),

    /// Able to open D3D11's textures if its GPU is.
    pub fn create(color_space: Vk.VkColorSpaceKHR) !Game {
        return createWith(color_space, &sharing) catch createWith(color_space, &.{});
    }

    /// With `more` extensions.
    pub fn createWith(color_space: Vk.VkColorSpaceKHR, comptime more: []const ?[*:0]const u8) !Game {
        return createOn(.{ .color_spaces = color_space != srgb }, color_space, more);
    }

    pub fn createOn(options: Instance.Options, color_space: Vk.VkColorSpaceKHR, comptime more: []const ?[*:0]const u8) !Game {
        const w = try window.createHidden();
        errdefer window.destroy(w);
        const instance: Instance = try .create(options);
        errdefer instance.destroy();
        var surface: Vk.VkSurfaceKHR = undefined;
        var surface_info: Vk.VkWin32SurfaceCreateInfoKHR = .{ .hwnd = @bitCast(@backingInt(w)) };
        try check(instance.fns.vkCreateWin32SurfaceKHR(instance.handle, &surface_info, null, &surface));
        errdefer instance.fns.vkDestroySurfaceKHR(instance.handle, surface, null);

        var buf: [max_gpus]Vk.VkPhysicalDevice = undefined;
        const gpu, const family = for (instance.gpus(&buf)) |gpu| {
            const family = instance.graphicsFamily(gpu) orelse continue;
            var supported: Vk.VkBool32 = 0;
            check(instance.fns.vkGetPhysicalDeviceSurfaceSupportKHR(gpu, family, surface, &supported)) catch continue;
            if (supported != 0) break .{ gpu, family };
        } else return error.NoVulkanDevice;
        const device = try instance.createDevice(gpu, family, more);
        const fns: Vk.Device = .load(device);
        errdefer fns.vkDestroyDevice(device, null);
        var queue: Vk.VkQueue = undefined;
        fns.vkGetDeviceQueue(device, family, 0, &queue);

        var g: Game = .{ .window = w, .instance = instance, .gpu = gpu, .surface = surface, .device = device, .fns = fns, .queue = queue, .color_space = color_space };
        errdefer g.destroyObjects();
        g.acquired = try g.createSemaphore();
        g.drawn = try g.createSemaphore();
        var fence: Vk.VkFenceCreateInfo = .{ .flags = .{ .VK_FENCE_CREATE_SIGNALED_BIT = true } };
        try check(fns.vkCreateFence(device, &fence, null, &g.fence));
        var pool: Vk.VkCommandPoolCreateInfo = .{ .flags = .{ .VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT = true }, .queueFamilyIndex = family };
        try check(fns.vkCreateCommandPool(device, &pool, null, &g.pool));
        var commands: Vk.VkCommandBufferAllocateInfo = .{ .commandPool = g.pool, .commandBufferCount = 1 };
        try check(fns.vkAllocateCommandBuffers(device, &commands, &g.commands));
        try g.makeSwapchain();
        g.remakes = 0;
        return g;
    }

    pub fn destroy(g: *Game) void {
        g.destroyObjects();
        g.fns.vkDestroyDevice(g.device, null);
        g.instance.fns.vkDestroySurfaceKHR(g.instance.handle, g.surface, null);
        g.instance.destroy();
        window.destroy(g.window);
    }

    /// Vulkan takes destroying none as nothing to do.
    fn destroyObjects(g: *Game) void {
        g.waitIdle();
        g.fns.vkDestroySwapchainKHR(g.device, g.swapchain, null);
        g.fns.vkDestroyCommandPool(g.device, g.pool, null);
        g.fns.vkDestroyFence(g.device, g.fence, null);
        g.destroySemaphore(g.drawn);
        g.destroySemaphore(g.acquired);
    }

    /// In place of the one it has.
    pub fn makeSwapchain(g: *Game) !void {
        g.waitIdle();
        var caps: Vk.VkSurfaceCapabilitiesKHR = .{};
        try check(g.instance.fns.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(g.gpu, g.surface, &caps));
        const format = try g.pickFormat();
        const old = g.swapchain;
        const least = @max(caps.minImageCount, 2);
        var info: Vk.VkSwapchainCreateInfoKHR = .{
            .surface = g.surface,
            .minImageCount = if (caps.maxImageCount == 0) least else @min(least, caps.maxImageCount),
            .imageFormat = format,
            .imageColorSpace = g.color_space,
            .imageExtent = caps.currentExtent,
            .imageArrayLayers = 1,
            .imageUsage = .{ .VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT = true, .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true, .VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true },
            .preTransform = caps.currentTransform,
            .compositeAlpha = .{ .VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR = true },
            .presentMode = .VK_PRESENT_MODE_FIFO_KHR,
            .clipped = 1,
            .oldSwapchain = old,
        };
        var made: Vk.VkSwapchainKHR = undefined;
        try check(g.fns.vkCreateSwapchainKHR(g.device, &info, null, &made));
        g.fns.vkDestroySwapchainKHR(g.device, old, null);
        g.swapchain = made;
        g.format = format;
        g.extent = info.imageExtent;
        var count: u32 = max_images;
        try check(g.fns.vkGetSwapchainImagesKHR(g.device, made, &count, &g.images[0]));
        g.remakes += 1;
    }

    fn pickFormat(g: *Game) !Vk.VkFormat {
        var formats: [64]Vk.VkSurfaceFormatKHR = undefined;
        var count: u32 = formats.len;
        try check(g.instance.fns.vkGetPhysicalDeviceSurfaceFormatsKHR(g.gpu, g.surface, &count, &formats[0]));
        for (formats[0..count]) |f| if (f.colorSpace == g.color_space) return f.format;
        return error.UnsupportedColorSpace;
    }

    /// Makes its swapchain again if it's out of date, as games do.
    pub fn present(g: *Game) !Vk.VkResult {
        const began = try g.begin();
        return if (began == .VK_ERROR_OUT_OF_DATE_KHR) began else g.show();
    }

    /// Draws its next frame, every pixel `color`.
    pub fn begin(g: *Game) !Vk.VkResult {
        const forever = std.math.maxInt(u64);
        try check(g.fns.vkWaitForFences(g.device, 1, &g.fence, 1, forever));
        const acquired = g.fns.vkAcquireNextImageKHR(g.device, g.swapchain, forever, g.acquired, sys.none(Vk.VkFence), &g.index);
        if (acquired == .VK_ERROR_OUT_OF_DATE_KHR) {
            try g.makeSwapchain();
            return acquired;
        }
        try check(acquired);
        try check(g.fns.vkResetFences(g.device, 1, &g.fence));

        var info: Vk.VkCommandBufferBeginInfo = .{ .flags = .{ .VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT = true } };
        try check(g.fns.vkBeginCommandBuffer(g.commands, &info));
        const transfer: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true };
        const image = g.images[g.index];
        g.move(g.commands, image, drawing, transfer, .VK_IMAGE_LAYOUT_UNDEFINED, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
        var color: Vk.VkClearColorValue = .{ .float32 = g.color };
        var all: Vk.VkImageSubresourceRange = .{ .aspectMask = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true }, .levelCount = 1, .layerCount = 1 };
        g.fns.vkCmdClearColorImage(g.commands, image, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &color, 1, &all);
        g.move(g.commands, image, transfer, drawing, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
        try check(g.fns.vkEndCommandBuffer(g.commands));
        var stage = drawing;
        var work: Vk.VkSubmitInfo = .{
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = &g.acquired,
            .pWaitDstStageMask = &stage,
            .commandBufferCount = 1,
            .pCommandBuffers = &g.commands,
            .signalSemaphoreCount = 1,
            .pSignalSemaphores = &g.drawn,
        };
        try check(g.fns.vkQueueSubmit(g.queue, 1, &work, g.fence));
        g.waits = g.drawn;
        return acquired;
    }

    /// Shows what `begin` drew.
    pub fn show(g: *Game) !Vk.VkResult {
        var info: Vk.VkPresentInfoKHR = .{ .waitSemaphoreCount = 1, .pWaitSemaphores = &g.waits, .swapchainCount = 1, .pSwapchains = &g.swapchain, .pImageIndices = &g.index };
        const result = g.fns.vkQueuePresentKHR(g.queue, &info);
        if (result == .VK_ERROR_OUT_OF_DATE_KHR or result == .VK_SUBOPTIMAL_KHR) try g.makeSwapchain() else try check(result);
        return result;
    }

    fn move(g: *Game, commands: Vk.VkCommandBuffer, image: Vk.VkImage, after: Vk.VkPipelineStageFlags, before: Vk.VkPipelineStageFlags, from: Vk.VkImageLayout, to: Vk.VkImageLayout) void {
        g.moveLevels(commands, image, 1, after, before, from, to);
    }

    fn moveLevels(g: *Game, commands: Vk.VkCommandBuffer, image: Vk.VkImage, levels: u32, after: Vk.VkPipelineStageFlags, before: Vk.VkPipelineStageFlags, from: Vk.VkImageLayout, to: Vk.VkImageLayout) void {
        const any: Vk.VkAccessFlags = .{ .VK_ACCESS_MEMORY_READ_BIT = true, .VK_ACCESS_MEMORY_WRITE_BIT = true };
        var barrier: Vk.VkImageMemoryBarrier = .{
            .srcAccessMask = any,
            .dstAccessMask = any,
            .oldLayout = from,
            .newLayout = to,
            .srcQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
            .image = image,
            .subresourceRange = .{ .aspectMask = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true }, .levelCount = levels, .layerCount = 1 },
        };
        g.fns.vkCmdPipelineBarrier(commands, after, before, .{}, 0, null, 0, null, 1, &barrier);
    }

    /// For `gpu.read` and `render.Painter`, between `begin` and `show`.
    pub fn handles(g: *Game) struct { device: usize, queue: usize, swapchain: u64, instance: usize, physicalDevice: usize, queueFamily: u32, format: u32, imageIndex: u32, copyable: bool } {
        return .{
            .device = @backingInt(g.device),
            .queue = @backingInt(g.queue),
            .swapchain = @backingInt(g.swapchain),
            .instance = @backingInt(g.instance.handle),
            .physicalDevice = @backingInt(g.gpu),
            .queueFamily = g.instance.graphicsFamily(g.gpu).?,
            .format = @bitCast(@backingInt(g.format)),
            .imageIndex = g.index,
            .copyable = true,
        };
    }

    /// The current frame so far, RGBA from the top left with no gaps. Only between `begin` and `show`.
    pub fn read(g: *Game, a: std.mem.Allocator) ![]u8 {
        const size = @as(usize, g.extent.width) * g.extent.height * 4;
        var buffer: Vk.VkBuffer = undefined;
        var what: Vk.VkBufferCreateInfo = .{ .size = size, .usage = .{ .VK_BUFFER_USAGE_TRANSFER_DST_BIT = true } };
        try check(g.fns.vkCreateBuffer(g.device, &what, null, &buffer));
        defer g.fns.vkDestroyBuffer(g.device, buffer, null);
        var needs: Vk.VkMemoryRequirements = .{};
        g.fns.vkGetBufferMemoryRequirements(g.device, buffer, &needs);
        var types: Vk.VkPhysicalDeviceMemoryProperties = .{};
        g.instance.fns.vkGetPhysicalDeviceMemoryProperties(g.gpu, &types);
        const kind = for (types.memoryTypes[0..types.memoryTypeCount], 0..) |t, i| {
            if ((needs.memoryTypeBits >> @intCast(i)) & 1 != 0 and t.propertyFlags.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT and t.propertyFlags.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) break i;
        } else return error.ReadFailed;
        var room: Vk.VkMemoryAllocateInfo = .{ .allocationSize = needs.size, .memoryTypeIndex = @intCast(kind) };
        var memory: Vk.VkDeviceMemory = undefined;
        try check(g.fns.vkAllocateMemory(g.device, &room, null, &memory));
        defer g.fns.vkFreeMemory(g.device, memory, null);
        try check(g.fns.vkBindBufferMemory(g.device, buffer, memory, 0));

        var get: Vk.VkCommandBufferAllocateInfo = .{ .commandPool = g.pool, .commandBufferCount = 1 };
        var commands: Vk.VkCommandBuffer = undefined;
        try check(g.fns.vkAllocateCommandBuffers(g.device, &get, &commands));
        defer g.fns.vkFreeCommandBuffers(g.device, g.pool, 1, &commands);
        var info: Vk.VkCommandBufferBeginInfo = .{};
        try check(g.fns.vkBeginCommandBuffer(commands, &info));
        const transfer: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_TRANSFER_BIT = true };
        const image = g.images[g.index];
        g.move(commands, image, drawing, transfer, .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR, .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
        var part: Vk.VkBufferImageCopy = .{ .imageSubresource = .{ .aspectMask = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true }, .layerCount = 1 }, .imageExtent = .{ .width = g.extent.width, .height = g.extent.height, .depth = 1 } };
        g.fns.vkCmdCopyImageToBuffer(commands, image, .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buffer, 1, &part);
        g.move(commands, image, transfer, drawing, .VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
        try check(g.fns.vkEndCommandBuffer(commands));
        var work: Vk.VkSubmitInfo = .{ .commandBufferCount = 1, .pCommandBuffers = &commands };
        try check(g.fns.vkQueueSubmit(g.queue, 1, &work, sys.none(Vk.VkFence)));
        g.waitIdle();

        var at: ?*anyopaque = null;
        try check(g.fns.vkMapMemory(g.device, memory, 0, size, .{}, &at));
        defer g.fns.vkUnmapMemory(g.device, memory);
        const bgra = g.format == .VK_FORMAT_B8G8R8A8_UNORM or g.format == .VK_FORMAT_B8G8R8A8_SRGB;
        return rows.copied(a, @ptrCast(at.?), @as(usize, g.extent.width) * 4, g.extent.width, g.extent.height, bgra);
    }

    /// A pass over the current frame, which keeps what's there. Free with `vkDestroyRenderPass`.
    pub fn makePass(g: *Game) !Vk.VkRenderPass {
        var target: Vk.VkAttachmentDescription = .{ .format = g.format, .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true }, .loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_DONT_CARE, .initialLayout = .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR, .finalLayout = .VK_IMAGE_LAYOUT_PRESENT_SRC_KHR };
        var at: Vk.VkAttachmentReference = .{ .attachment = 0, .layout = .VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
        var part: Vk.VkSubpassDescription = .{ .pipelineBindPoint = .VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1, .pColorAttachments = &at };
        var info: Vk.VkRenderPassCreateInfo = .{ .attachmentCount = 1, .pAttachments = &target, .subpassCount = 1, .pSubpasses = &part };
        var made: Vk.VkRenderPass = undefined;
        try check(g.fns.vkCreateRenderPass(g.device, &info, null, &made));
        return made;
    }

    /// Draws one triangle over all of the frame, from SPIR-V. No pass is for `rendering`.
    pub fn makePipeline(g: *Game, a: std.mem.Allocator, pass_: Vk.VkRenderPass, layout: Vk.VkPipelineLayout, vertex: []const u8, pixel: []const u8) !Vk.VkPipeline {
        var modules: [2]Vk.VkShaderModule = undefined;
        for ([_][]const u8{ vertex, pixel }, &modules) |code, *to| {
            const words = try a.alignedAlloc(u8, .of(u32), code.len);
            defer a.free(words);
            @memcpy(words, code);
            var info: Vk.VkShaderModuleCreateInfo = .{ .codeSize = code.len, .pCode = @ptrCast(words.ptr) };
            try check(g.fns.vkCreateShaderModule(g.device, &info, null, to));
        }
        var stages = [_]Vk.VkPipelineShaderStageCreateInfo{
            .{ .stage = .{ .VK_SHADER_STAGE_VERTEX_BIT = true }, .module = modules[0], .pName = "main" },
            .{ .stage = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true }, .module = modules[1], .pName = "main" },
        };
        var vertices: Vk.VkPipelineVertexInputStateCreateInfo = .{};
        var assembly: Vk.VkPipelineInputAssemblyStateCreateInfo = .{ .topology = .VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
        var port: Vk.VkViewport = .{ .width = @floatFromInt(g.extent.width), .height = @floatFromInt(g.extent.height), .maxDepth = 1 };
        var all: Vk.VkRect2D = .{ .extent = g.extent };
        var view: Vk.VkPipelineViewportStateCreateInfo = .{ .viewportCount = 1, .pViewports = &port, .scissorCount = 1, .pScissors = &all };
        var raster: Vk.VkPipelineRasterizationStateCreateInfo = .{ .polygonMode = .VK_POLYGON_MODE_FILL, .lineWidth = 1 };
        var samples: Vk.VkPipelineMultisampleStateCreateInfo = .{ .rasterizationSamples = .{ .VK_SAMPLE_COUNT_1_BIT = true } };
        var channel: Vk.VkPipelineColorBlendAttachmentState = .{ .colorWriteMask = @bitCast(@as(u32, 15)) };
        var blend: Vk.VkPipelineColorBlendStateCreateInfo = .{ .attachmentCount = 1, .pAttachments = &channel };
        var info: Vk.VkGraphicsPipelineCreateInfo = .{
            .stageCount = 2,
            .pStages = &stages[0],
            .pVertexInputState = &vertices,
            .pInputAssemblyState = &assembly,
            .pViewportState = &view,
            .pRasterizationState = &raster,
            .pMultisampleState = &samples,
            .pColorBlendState = &blend,
            .layout = layout,
            .renderPass = pass_,
        };
        var set = [_]Vk.VkDynamicState{ .VK_DYNAMIC_STATE_VIEWPORT, .VK_DYNAMIC_STATE_SCISSOR };
        var dynamic: Vk.VkPipelineDynamicStateCreateInfo = .{ .dynamicStateCount = set.len, .pDynamicStates = &set[0] };
        if (g.sets_views) info.pDynamicState = &dynamic;
        var onto: Vk.VkPipelineRenderingCreateInfo = .{ .colorAttachmentCount = 1, .pColorAttachmentFormats = &g.format };
        if (sys.isNull(pass_)) info.pNext = &onto;
        var pipeline: Vk.VkPipeline = undefined;
        try check(g.fns.vkCreateGraphicsPipelines(g.device, sys.none(Vk.VkPipelineCache), 1, &info, null, &pipeline));
        for (modules) |m| g.fns.vkDestroyShaderModule(g.device, m, null);
        info = undefined;
        stages = undefined;
        channel = undefined;
        return pipeline;
    }

    /// Three vertices with `pipeline` in `makePass`'s, onto the current frame. Only between `begin` and `show`.
    pub fn draw(g: *Game, pipeline: Vk.VkPipeline, pass_: Vk.VkRenderPass) !void {
        return g.drawWith(pipeline, pass_, struct {
            fn bind(_: @This(), _: Vk.VkCommandBuffer) void {}
        }{});
    }

    /// As `draw`, after `with.bind(commands)`, for what its shaders read.
    pub fn drawWith(g: *Game, pipeline: Vk.VkPipeline, pass_: Vk.VkRenderPass, with: anytype) !void {
        var look: Vk.VkImageViewCreateInfo = .{ .image = g.images[g.index], .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = g.format, .subresourceRange = .{ .aspectMask = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true }, .levelCount = 1, .layerCount = 1 } };
        var view: Vk.VkImageView = undefined;
        try check(g.fns.vkCreateImageView(g.device, &look, null, &view));
        defer g.fns.vkDestroyImageView(g.device, view, null);
        var onto: Vk.VkFramebufferCreateInfo = .{ .renderPass = pass_, .attachmentCount = 1, .pAttachments = &view, .width = g.extent.width, .height = g.extent.height, .layers = 1 };
        var target: Vk.VkFramebuffer = undefined;
        try check(g.fns.vkCreateFramebuffer(g.device, &onto, null, &target));
        defer g.fns.vkDestroyFramebuffer(g.device, target, null);
        var get: Vk.VkCommandBufferAllocateInfo = .{ .commandPool = g.pool, .commandBufferCount = 1 };
        var commands: Vk.VkCommandBuffer = undefined;
        try check(g.fns.vkAllocateCommandBuffers(g.device, &get, &commands));
        defer g.fns.vkFreeCommandBuffers(g.device, g.pool, 1, &commands);
        var info: Vk.VkCommandBufferBeginInfo = .{};
        try check(g.fns.vkBeginCommandBuffer(commands, &info));
        var begins: Vk.VkRenderPassBeginInfo = .{ .renderPass = pass_, .framebuffer = target, .renderArea = .{ .extent = g.extent } };
        g.fns.vkCmdBeginRenderPass(commands, &begins, .VK_SUBPASS_CONTENTS_INLINE);
        g.fns.vkCmdBindPipeline(commands, .VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
        with.bind(commands);
        g.fns.vkCmdDraw(commands, 3, 1, 0, 0);
        g.fns.vkCmdEndRenderPass(commands);
        try check(g.fns.vkEndCommandBuffer(commands));
        var work: Vk.VkSubmitInfo = .{ .commandBufferCount = 1, .pCommandBuffers = &commands };
        try check(g.fns.vkQueueSubmit(g.queue, 1, &work, sys.none(Vk.VkFence)));
        g.waitIdle();
    }

    /// A 2D image, for all that can be done to one of `format`. Free with `freeImage`.
    pub fn makeImage(g: *Game, format: Vk.VkFormat, width: u32, height: u32, levels: u32, target: Vk.VkImageUsageFlags) !Image {
        var usage = target;
        usage.VK_IMAGE_USAGE_SAMPLED_BIT = true;
        usage.VK_IMAGE_USAGE_TRANSFER_DST_BIT = true;
        usage.VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true;
        var info: Vk.VkImageCreateInfo = .{
            .flags = .{ .VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT = true },
            .imageType = .VK_IMAGE_TYPE_2D,
            .format = format,
            .extent = .{ .width = width, .height = height, .depth = 1 },
            .mipLevels = levels,
            .arrayLayers = 1,
            .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
            .usage = usage,
        };
        var made: Image = undefined;
        try check(g.fns.vkCreateImage(g.device, &info, null, &made.image));
        var needs: Vk.VkMemoryRequirements = .{};
        g.fns.vkGetImageMemoryRequirements(g.device, made.image, &needs);
        var room: Vk.VkMemoryAllocateInfo = .{ .allocationSize = needs.size, .memoryTypeIndex = @ctz(needs.memoryTypeBits) };
        try check(g.fns.vkAllocateMemory(g.device, &room, null, &made.memory));
        try check(g.fns.vkBindImageMemory(g.device, made.image, made.memory, 0));
        return made;
    }

    /// Every pixel of a new one `with`, and then in `layout`.
    pub fn fillImage(g: *Game, i: Image, levels: u32, with: [4]f32, layout: Vk.VkImageLayout) !void {
        var get: Vk.VkCommandBufferAllocateInfo = .{ .commandPool = g.pool, .commandBufferCount = 1 };
        var commands: Vk.VkCommandBuffer = undefined;
        try check(g.fns.vkAllocateCommandBuffers(g.device, &get, &commands));
        defer g.fns.vkFreeCommandBuffers(g.device, g.pool, 1, &commands);
        var info: Vk.VkCommandBufferBeginInfo = .{};
        try check(g.fns.vkBeginCommandBuffer(commands, &info));
        const written: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        const every: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_ALL_COMMANDS_BIT = true };
        g.moveLevels(commands, i.image, levels, every, every, .VK_IMAGE_LAYOUT_UNDEFINED, written);
        var color: Vk.VkClearColorValue = .{ .float32 = with };
        var all: Vk.VkImageSubresourceRange = .{ .aspectMask = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true }, .levelCount = levels, .layerCount = 1 };
        g.fns.vkCmdClearColorImage(commands, i.image, written, &color, 1, &all);
        g.moveLevels(commands, i.image, levels, every, every, written, layout);
        try check(g.fns.vkEndCommandBuffer(commands));
        var work: Vk.VkSubmitInfo = .{ .commandBufferCount = 1, .pCommandBuffers = &commands };
        try check(g.fns.vkQueueSubmit(g.queue, 1, &work, sys.none(Vk.VkFence)));
        g.waitIdle();
    }

    pub fn freeImage(g: *Game, i: Image) void {
        g.fns.vkDestroyImage(g.device, i.image, null);
        g.fns.vkFreeMemory(g.device, i.memory, null);
    }

    /// What the present waits on.
    pub fn waited(g: *const Game) []const u64 {
        return @as(*const [1]u64, @ptrCast(&g.waits));
    }

    pub fn waitIdle(g: *Game) void {
        _ = g.fns.vkDeviceWaitIdle(g.device);
    }

    pub fn createSemaphore(g: *Game) !Vk.VkSemaphore {
        var info: Vk.VkSemaphoreCreateInfo = .{};
        var made: Vk.VkSemaphore = undefined;
        try check(g.fns.vkCreateSemaphore(g.device, &info, null, &made));
        return made;
    }

    pub fn destroySemaphore(g: *Game, semaphore: Vk.VkSemaphore) void {
        g.fns.vkDestroySemaphore(g.device, semaphore, null);
    }

    /// Work that waits on `waits` and then signals `signal`, as a renderer's does.
    pub fn submit(g: *Game, waits: []const u64, signal: Vk.VkSemaphore) !void {
        var stages: [4]Vk.VkPipelineStageFlags = @splat(drawing);
        var signals = signal;
        var work: Vk.VkSubmitInfo = .{
            .waitSemaphoreCount = @intCast(waits.len),
            .pWaitSemaphores = @ptrCast(@constCast(waits.ptr)),
            .pWaitDstStageMask = &stages[0],
            .signalSemaphoreCount = 1,
            .pSignalSemaphores = &signals,
        };
        try check(g.fns.vkQueueSubmit(g.queue, 1, &work, sys.none(Vk.VkFence)));
    }
};

/// Skips the test without Vulkan, a GPU, or one that does `color_space`.
pub fn gameOrSkip(color_space: Vk.VkColorSpaceKHR) !Game {
    return Game.create(color_space) catch |err| switch (err) {
        error.NoVulkan, error.NoVulkanDevice, error.UnsupportedColorSpace => error.SkipZigTest,
        else => err,
    };
}

const tests = struct {
    test "presents, and makes its swapchain again" {
        var g = try gameOrSkip(Game.srgb);
        defer g.destroy();
        try std.testing.expectEqual(.VK_SUCCESS, try g.present());
        try g.makeSwapchain();
        try std.testing.expectEqual(.VK_SUCCESS, try g.present());
        try std.testing.expectEqual(1, g.remakes);
    }
};

test {
    _ = tests;
}
