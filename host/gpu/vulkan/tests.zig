//! What's recorded of our own Vulkan device, as if it were a game's.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const V = @import("lib_devices").vulkan;
const root = @import("../root.zig");
const left = @import("../left.zig").left;
const readShared = @import("../left.zig").read;
const expectSpots = @import("../left.zig").expectSpots;
const Vulkan = @import("Vulkan.zig");
const Observer = root.Observer;
const Replaced = root.Replaced;
const W = @import("wraith").Wraith;

const testing = std.testing;
const Layout = Vk.VkImageLayout;

const color: Vk.VkImageAspectFlags = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true };
const depth: Vk.VkImageAspectFlags = .{ .VK_IMAGE_ASPECT_DEPTH_BIT = true };
const both: Vk.VkImageAspectFlags = .{ .VK_IMAGE_ASPECT_DEPTH_BIT = true, .VK_IMAGE_ASPECT_STENCIL_BIT = true };

fn handlesOf(g: *V.Game) W.VulkanDevice {
    const from = g.handles();
    var out: W.VulkanDevice = undefined;
    inline for (@typeInfo(W.VulkanDevice).@"struct".field_names) |name| {
        if (comptime @hasField(@TypeOf(from), name)) @field(out, name) = @field(from, name);
    }
    return out;
}

/// One that's running before it's recorded.
const Game = struct {
    game: V.Game,
    observer: *Observer,
    device: *gpu.vulkan.Device,

    fn init(g: *Game) !void {
        return g.initOn(try V.gameOrSkip(V.Game.srgb));
    }

    /// Its command buffers can have names in them.
    fn initNamed(g: *Game) !void {
        return g.initOn(V.Game.createOn(.{ .names = true }, V.Game.srgb, &V.sharing) catch return error.SkipZigTest);
    }

    fn initOn(g: *Game, game: V.Game) !void {
        g.game = game;
        g.observer = try .create(testing.allocator);
        g.observer.vulkan.step(handlesOf(&g.game));
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        g.device = try .create(testing.allocator, g.game.handles());
    }

    fn deinit(g: *Game) void {
        g.device.release();
        if (!g.observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
        g.game.destroy();
    }

    fn layout(g: *Game, i: V.Image, index: u32) ?Layout {
        return g.observer.vulkan.layoutOf(Vulkan.handleOf(i.image), index);
    }

    fn start(g: *Game, i: V.Image, which: gpu.Reading.Which) !?gpu.Reading {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const v = &g.observer.vulkan;
        var why: gpu.Unsupported = .not_2d;
        errdefer std.debug.print("it can't be read, as {f}\n", .{why});
        v.hold();
        defer v.carryOn();
        const handle = Vulkan.handleOf(i.image);
        const b = try v.borrow(testing.allocator, @backingInt(g.device.device), handle) orelse return null;
        defer b.drop();
        const reading: gpu.Reading = try .start(testing.allocator, .{ .vulkan = g.device }, b.texture, which, &why);
        errdefer reading.drop();
        v.readBy(handle, g.device.sending().?);
        reading.sent(.{ .vulkan = g.device }, try g.device.send(&.{}));
        return reading;
    }

    fn read(g: *Game, i: V.Image, which: gpu.Reading.Which) !gpu.Read {
        const reading = (try g.start(i, which)).?;
        defer reading.drop();
        return reading.settled(testing.allocator, .{ .vulkan = g.device });
    }
};

/// A command buffer of the game's, recorded in when it likes and run when it likes.
const Work = struct {
    game: *V.Game,
    commands: Vk.VkCommandBuffer,

    fn init(g: *V.Game) !Work {
        return as(g, .VK_COMMAND_BUFFER_LEVEL_PRIMARY);
    }

    fn as(g: *V.Game, level: Vk.VkCommandBufferLevel) !Work {
        var info: Vk.VkCommandBufferAllocateInfo = .{ .commandPool = g.pool, .level = level, .commandBufferCount = 1 };
        var w: Work = .{ .game = g, .commands = undefined };
        try V.check(g.fns.vkAllocateCommandBuffers(g.device, &info, &w.commands));
        try w.begin();
        return w;
    }

    /// For others to run in `pass`.
    fn within(g: *V.Game, pass: Vk.VkRenderPass) !Work {
        const w: Work = try .as(g, .VK_COMMAND_BUFFER_LEVEL_SECONDARY);
        try w.end();
        var from: Vk.VkCommandBufferInheritanceInfo = .{ .renderPass = pass };
        var info: Vk.VkCommandBufferBeginInfo = .{ .flags = .{ .VK_COMMAND_BUFFER_USAGE_RENDER_PASS_CONTINUE_BIT = true }, .pInheritanceInfo = &from };
        try V.check(g.fns.vkBeginCommandBuffer(w.commands, &info));
        return w;
    }

    fn begin(w: Work) !void {
        var from: Vk.VkCommandBufferInheritanceInfo = .{};
        var info: Vk.VkCommandBufferBeginInfo = .{ .pInheritanceInfo = &from };
        try V.check(w.game.fns.vkBeginCommandBuffer(w.commands, &info));
    }

    fn deinit(w: Work) void {
        var one = w.commands;
        w.game.fns.vkFreeCommandBuffers(w.game.device, w.game.pool, 1, &one);
    }

    fn move(w: Work, image: Vk.VkImage, aspects: Vk.VkImageAspectFlags, first: u32, levels: u32, from: Layout, to: Layout) void {
        const any: Vk.VkAccessFlags = .{ .VK_ACCESS_MEMORY_READ_BIT = true, .VK_ACCESS_MEMORY_WRITE_BIT = true };
        const every: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_ALL_COMMANDS_BIT = true };
        var b: Vk.VkImageMemoryBarrier = .{
            .srcAccessMask = any,
            .dstAccessMask = any,
            .oldLayout = from,
            .newLayout = to,
            .srcQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = Vk.VK_QUEUE_FAMILY_IGNORED,
            .image = image,
            .subresourceRange = .{ .aspectMask = aspects, .baseMipLevel = first, .levelCount = levels, .layerCount = Vk.VK_REMAINING_ARRAY_LAYERS },
        };
        w.game.fns.vkCmdPipelineBarrier(w.commands, every, every, .{}, 0, null, 0, null, 1, &b);
    }

    fn clear(w: Work, image: Vk.VkImage, level: u32, layout: Layout, to: [4]f32) void {
        var value: Vk.VkClearColorValue = .{ .float32 = to };
        var at: Vk.VkImageSubresourceRange = .{ .aspectMask = color, .baseMipLevel = level, .levelCount = 1, .layerCount = 1 };
        w.game.fns.vkCmdClearColorImage(w.commands, image, layout, &value, 1, &at);
    }

    fn end(w: Work) !void {
        try V.check(w.game.fns.vkEndCommandBuffer(w.commands));
    }

    fn run(w: Work) !void {
        try w.end();
        try w.submit();
    }

    fn submit(w: Work) !void {
        var one = w.commands;
        var info: Vk.VkSubmitInfo = .{ .commandBufferCount = 1, .pCommandBuffers = &one };
        try V.check(w.game.fns.vkQueueSubmit(w.game.queue, 1, &info, @fromBackingInt(0)));
        w.game.waitIdle();
    }
};

const unknown: Layout = .VK_IMAGE_LAYOUT_UNDEFINED;
const general: Layout = .VK_IMAGE_LAYOUT_GENERAL;
const written: Layout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
const shown: Layout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

test "an image's layout is what the last command buffer run left it in, whichever was recorded last" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const t = try g.game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 3, .{});
    const seen = &g.observer.vulkan.seen;
    const what, _ = seen.describe(Vulkan.handleOf(t.image)).?;
    try testing.expectEqual(3, what.levels);
    try testing.expectEqualStrings("R8G8B8A8_UNORM", what.format.slice());
    try testing.expectEqual(unknown, g.layout(t, 0));
    const first: Work = try .init(&g.game);
    defer first.deinit();
    const second: Work = try .init(&g.game);
    defer second.deinit();
    // Recorded the other way round
    second.move(t.image, color, 1, Vk.VK_REMAINING_MIP_LEVELS, written, shown);
    first.move(t.image, color, 0, 3, unknown, written);
    try testing.expectEqual(unknown, g.layout(t, 1));
    try first.run();
    for (0..3) |i| try testing.expectEqual(written, g.layout(t, @intCast(i)));
    try second.run();
    try testing.expectEqual(written, g.layout(t, 0));
    try testing.expectEqual(shown, g.layout(t, 1));
    try testing.expectEqual(shown, g.layout(t, 2));

    // It has nothing in it once it's begun again, but for what others do in it
    const inner: Work = try .as(&g.game, .VK_COMMAND_BUFFER_LEVEL_SECONDARY);
    defer inner.deinit();
    inner.move(t.image, color, 0, 1, written, general);
    try inner.end();
    try second.begin();
    var one = inner.commands;
    g.game.fns.vkCmdExecuteCommands(second.commands, 1, &one);
    try second.run();
    try testing.expectEqual(general, g.layout(t, 0));
    try testing.expectEqual(shown, g.layout(t, 1));
    g.game.freeImage(t);
    try testing.expectEqual(null, g.layout(t, 0));
    try testing.expect(!seen.knows(Vulkan.handleOf(t.image)));
}

test "an image's read in whatever layout each level's in, and is as it was after" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const t = try g.game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 2, .{});
    defer g.game.freeImage(t);
    const w: Work = try .init(&g.game);
    defer w.deinit();
    w.move(t.image, color, 0, 2, unknown, written);
    w.clear(t.image, 0, written, .{ 1, 0, 0, 1 });
    w.clear(t.image, 1, written, .{ 0, 0, 1, 1 });
    w.move(t.image, color, 1, 1, written, shown);
    try w.run();
    // Twice, as the second uses the first's memory again
    for (0..2) |_| {
        const x = try g.read(t, .{});
        defer testing.allocator.free(x.pixels);
        try testing.expectEqual([3]u32{ 8, 8, 2 }, [3]u32{ x.width, x.height, x.levels });
        try testing.expectEqual((64 + 16) * 4, x.pixels.len);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, x.pixels[0..4]);
        try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, x.pixels[64 * 4 ..][0..4]);
    }
    const small = try g.read(t, .{ .largest = 4 });
    defer testing.allocator.free(small.pixels);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, small.pixels[0..4]);
    // Its last use here says so to a driver that checks
    try w.begin();
    w.clear(t.image, 0, written, .{ 0, 1, 0, 1 });
    w.move(t.image, color, 1, 1, shown, general);
    try w.run();
    const x = try g.read(t, .{});
    defer testing.allocator.free(x.pixels);
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, x.pixels[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, x.pixels[64 * 4 ..][0..4]);
}

test "a depth image is read as its depth, with its stencil in any layout" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    for ([_]struct { Vk.VkFormat, bool }{
        .{ .VK_FORMAT_D16_UNORM, false },
        .{ .VK_FORMAT_D32_SFLOAT, false },
        .{ .VK_FORMAT_D32_SFLOAT_S8_UINT, true },
        .{ .VK_FORMAT_D24_UNORM_S8_UINT, true },
    }) |f| {
        errdefer std.debug.print("{t}\n", .{f[0]});
        var can: Vk.VkFormatProperties = .{};
        g.game.instance.fns.vkGetPhysicalDeviceFormatProperties(g.game.gpu, f[0], &can);
        if (!can.optimalTilingFeatures.VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT) continue;
        const t = try g.game.makeImage(f[0], 8, 8, 1, .{ .VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT = true });
        defer g.game.freeImage(t);
        const aspects = if (f[1]) both else depth;
        const w: Work = try .init(&g.game);
        defer w.deinit();
        w.move(t.image, aspects, 0, 1, unknown, written);
        var value: Vk.VkClearDepthStencilValue = .{ .depth = 0.25, .stencil = 7 };
        var at: Vk.VkImageSubresourceRange = .{ .aspectMask = aspects, .levelCount = 1, .layerCount = 1 };
        g.game.fns.vkCmdClearDepthStencilImage(w.commands, t.image, written, &value, 1, &at);
        w.move(t.image, aspects, 0, 1, written, .VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL);
        try w.run();
        if (f[1]) try testing.expectEqual(.VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL, g.layout(t, 1).?);
        const x = try g.read(t, .{});
        defer testing.allocator.free(x.pixels);
        if (x.format == .r16_unorm) {
            try testing.expectApproxEqAbs(0.25, @as(f32, @floatFromInt(std.mem.readInt(u16, x.pixels[0..2], .little))) / 0xFFFF, 0.0001);
        } else {
            try testing.expectEqual(.r32_sfloat, x.format);
            try testing.expectApproxEqAbs(0.25, @as(f32, @bitCast(std.mem.readInt(u32, x.pixels[0..4], .little))), 0.0001);
        }
    }
}

test "a render pass leaves what it draws on as it says" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const fns = &g.game.fns;
    const device = g.game.device;
    const formats = [_]Vk.VkFormat{ .VK_FORMAT_R8G8B8A8_UNORM, .VK_FORMAT_D32_SFLOAT_S8_UINT };
    const ends = [_]Layout{ shown, .VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL };
    const images = [_]V.Image{
        try g.game.makeImage(formats[0], 8, 8, 2, .{ .VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT = true }),
        try g.game.makeImage(formats[1], 8, 8, 1, .{ .VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT = true }),
    };
    defer for (images) |i| g.game.freeImage(i);
    var parts: [2]Vk.VkAttachmentDescription = undefined;
    var views: [2]Vk.VkImageView = undefined;
    for (&parts, &views, formats, ends, images, [_]Vk.VkImageAspectFlags{ color, both }) |*part, *view, format, end, image, aspects| {
        part.* = .{ .format = format, .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true }, .loadOp = .VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_CLEAR, .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_STORE, .finalLayout = end };
        var info: Vk.VkImageViewCreateInfo = .{ .image = image.image, .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = format, .subresourceRange = .{ .aspectMask = aspects, .levelCount = 1, .layerCount = Vk.VK_REMAINING_ARRAY_LAYERS } };
        try V.check(fns.vkCreateImageView(device, &info, null, view));
    }
    var first: Vk.VkAttachmentReference = .{ .attachment = 0, .layout = .VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
    var second: Vk.VkAttachmentReference = .{ .attachment = 1, .layout = .VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL };
    var step: Vk.VkSubpassDescription = .{ .pipelineBindPoint = .VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1, .pColorAttachments = &first, .pDepthStencilAttachment = &second };
    var info: Vk.VkRenderPassCreateInfo = .{ .attachmentCount = parts.len, .pAttachments = &parts[0], .subpassCount = 1, .pSubpasses = &step };
    var pass: Vk.VkRenderPass = undefined;
    try V.check(fns.vkCreateRenderPass(device, &info, null, &pass));
    var onto: Vk.VkFramebufferCreateInfo = .{ .renderPass = pass, .attachmentCount = views.len, .pAttachments = &views[0], .width = 8, .height = 8, .layers = 1 };
    var framebuffer: Vk.VkFramebuffer = undefined;
    try V.check(fns.vkCreateFramebuffer(device, &onto, null, &framebuffer));
    const w: Work = try .init(&g.game);
    defer w.deinit();
    var clears = [_]Vk.VkClearValue{ .{ .color = .{ .float32 = .{ 0, 0, 1, 1 } } }, .{ .depthStencil = .{ .depth = 0.5 } } };
    var begins: Vk.VkRenderPassBeginInfo = .{ .renderPass = pass, .framebuffer = framebuffer, .renderArea = .{ .extent = .{ .width = 8, .height = 8 } }, .clearValueCount = clears.len, .pClearValues = &clears[0] };
    fns.vkCmdBeginRenderPass(w.commands, &begins, .VK_SUBPASS_CONTENTS_INLINE);
    fns.vkCmdEndRenderPass(w.commands);
    try w.run();
    fns.vkDestroyFramebuffer(device, framebuffer, null);
    fns.vkDestroyRenderPass(device, pass, null);
    for (views) |view| fns.vkDestroyImageView(device, view, null);
    try testing.expectEqual(0, g.observer.vulkan.passes.count() + g.observer.vulkan.framebuffers.count());

    try testing.expectEqual(ends[0], g.layout(images[0], 0));
    try testing.expectEqual(unknown, g.layout(images[0], 1));
    try testing.expectEqual(ends[1], g.layout(images[1], 0));
    try testing.expectEqual(ends[1], g.layout(images[1], 1));
    const x = try g.read(images[0], .{ .is_one = true });
    defer testing.allocator.free(x.pixels);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, x.pixels[0..4]);
}

test "an image, or its memory, can be freed while it's read, and can't be read after" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const fns = &g.game.fns;
    for ([_]bool{ false, true }) |is_memory| {
        const t = try g.game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 1024, 1024, 1, .{});
        const w: Work = try .init(&g.game);
        defer w.deinit();
        w.move(t.image, color, 0, 1, unknown, written);
        w.clear(t.image, 0, written, .{ 1, 0, 0, 1 });
        try w.run();
        const reading = (try g.start(t, .{})).?;
        defer reading.drop();
        if (is_memory) fns.vkFreeMemory(g.game.device, t.memory, null) else fns.vkDestroyImage(g.game.device, t.image, null);
        // Its end waited for that
        try g.device.step();
        try testing.expect(reading.isDone());
        const x = try reading.settled(testing.allocator, .{ .vulkan = g.device });
        defer testing.allocator.free(x.pixels);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, x.pixels[x.pixels.len - 4 ..]);
        try testing.expectEqual(null, try g.start(t, .{}));
        if (is_memory) fns.vkDestroyImage(g.game.device, t.image, null) else fns.vkFreeMemory(g.game.device, t.memory, null);
    }
    try testing.expectEqual(0, g.observer.vulkan.memories.count());
}

test "nothing's recorded while it's off" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const before = try g.game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 1, .{});
    defer g.game.freeImage(before);
    Observer.setOn(false);
    try testing.expectEqual(null, g.layout(before, 0));
    const during = try g.game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 1, .{});
    defer g.game.freeImage(during);
    Observer.setOn(true);
    try testing.expectEqual(null, g.layout(during, 0));
    const after = try g.game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 1, .{});
    defer g.game.freeImage(after);
    try testing.expectEqual(unknown, g.layout(after, 0));
}

fn replace(seen: *root.Textures, one: *?*Replaced.One, on: bool, handle: u64) !void {
    if (on == (one.* != null)) return;
    if (one.*) |x| seen.replaced.remove(x);
    one.* = null;
    if (!on) return;
    try testing.expectEqual(.yes, seen.canReplace(handle));
    const source: *Replaced.Source = try .create(testing.allocator, .{ .format = .r8g8b8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = try testing.allocator.dupe(u8, &.{ 255, 0, 0, 255 }) });
    defer source.release();
    one.* = try seen.replaced.add(handle, source);
}

/// Has a shader read `view` through what the game can give it by.
const Given = struct {
    game: *V.Game,
    layout: Vk.VkPipelineLayout,
    sampler: Vk.VkSampler,
    view: Vk.VkImageView,

    /// None pushes them instead.
    set: ?Vk.VkDescriptorSet,

    template: ?Vk.VkDescriptorUpdateTemplate = null,

    pub fn bind(x: Given, commands: Vk.VkCommandBuffer) void {
        const fns = &x.game.fns;
        var frame: [48]u8 = @splat(0);
        fns.vkCmdPushConstants(commands, x.layout, .{ .VK_SHADER_STAGE_VERTEX_BIT = true, .VK_SHADER_STAGE_FRAGMENT_BIT = true }, 0, frame.len, &frame);
        var infos = x.infosOf();
        if (x.set) |set| {
            var one = set;
            fns.vkCmdBindDescriptorSets(commands, .VK_PIPELINE_BIND_POINT_GRAPHICS, x.layout, 0, 1, &one, 0, null);
        } else if (x.template) |t| fns.vkCmdPushDescriptorSetWithTemplateKHR(commands, t, x.layout, 0, &infos) else {
            var writes = writesOf(&infos, undefined);
            fns.vkCmdPushDescriptorSetKHR(commands, .VK_PIPELINE_BIND_POINT_GRAPHICS, x.layout, 0, writes.len, &writes[0]);
        }
    }

    fn infosOf(x: Given) [2]Vk.VkDescriptorImageInfo {
        return .{ .{ .imageView = x.view, .imageLayout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL }, .{ .sampler = x.sampler } };
    }

    fn writesOf(infos: *[2]Vk.VkDescriptorImageInfo, set: Vk.VkDescriptorSet) [2]Vk.VkWriteDescriptorSet {
        return .{
            .{ .dstSet = set, .dstBinding = 1, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .pImageInfo = &infos[0] },
            .{ .dstSet = set, .dstBinding = 2, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLER, .pImageInfo = &infos[1] },
        };
    }

    fn write(x: Given, set: Vk.VkDescriptorSet) void {
        var infos = x.infosOf();
        var writes = writesOf(&infos, set);
        x.game.fns.vkUpdateDescriptorSets(x.game.device, writes.len, &writes[0], 0, null);
    }

    fn copy(x: Given, from: Vk.VkDescriptorSet, to: Vk.VkDescriptorSet) void {
        var copies: [2]Vk.VkCopyDescriptorSet = undefined;
        for (&copies, 1..) |*c, i| c.* = .{ .srcSet = from, .srcBinding = @intCast(i), .dstSet = to, .dstBinding = @intCast(i), .descriptorCount = 1 };
        x.game.fns.vkUpdateDescriptorSets(x.game.device, 0, null, copies.len, &copies[0]);
    }
};

test "a texture is replaced in the sets it's put in, and in what's pushed" {
    // What sets are written by besides Vulkan 1.0's
    var game = V.Game.createWith(V.Game.srgb, &.{ Vk.VK_KHR_DESCRIPTOR_UPDATE_TEMPLATE_EXTENSION_NAME, Vk.VK_KHR_PUSH_DESCRIPTOR_EXTENSION_NAME }) catch return error.SkipZigTest;
    var is_there = true;
    defer if (is_there) game.destroy();
    const observer: *Observer = try .create(testing.allocator);
    defer if (!observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
    const v = &observer.vulkan;
    var one: ?*Replaced.One = null;
    defer if (one) |x| v.seen.replaced.remove(x);
    try replaceIn(v, &game, &one);

    // Ours goes with its device
    try testing.expect(one != null and one.?.ready(false) != null);
    game.destroy();
    is_there = false;
    try testing.expectEqual(null, one.?.ready(false));
    try testing.expectEqual(0, v.views.device.load(.monotonic));
    try testing.expectEqual(0, v.views.leaving.items.len);
}

/// Ends with `one` in place of a texture.
fn replaceIn(v: *Vulkan, game: *V.Game, one: *?*Replaced.One) !void {
    const device = game.device;
    const fns = &game.fns;
    game.color = .{ 0, 1, 0, 1 };
    v.step(handlesOf(game));
    const views = &v.views;

    const texture = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 64, 32, 1, .{});
    const image = Vulkan.handleOf(texture.image);
    try game.fillImage(texture, 1, .{ 0, 0, 1, 1 }, shown);
    var given: Given = .{ .game = game, .layout = undefined, .sampler = undefined, .view = undefined, .set = null };
    var look: Vk.VkImageViewCreateInfo = .{ .image = texture.image, .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = .VK_FORMAT_R8G8B8A8_SRGB, .subresourceRange = .{ .aspectMask = .{ .VK_IMAGE_ASPECT_COLOR_BIT = true }, .levelCount = 1, .layerCount = 1 } };
    // Known from the first view on, with no frame yet
    try V.check(fns.vkCreateImageView(device, &look, null, &given.view));
    defer fns.vkDestroyImageView(device, given.view, null);
    try testing.expectEqual(1, views.views.count());
    var sampling: Vk.VkSamplerCreateInfo = .{};
    try V.check(fns.vkCreateSampler(device, &sampling, null, &given.sampler));
    defer fns.vkDestroySampler(device, given.sampler, null);

    const pass = try game.makePass();
    defer fns.vkDestroyRenderPass(device, pass, null);
    var bindings = [_]Vk.VkDescriptorSetLayoutBinding{
        .{ .binding = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .descriptorCount = 1, .stageFlags = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true } },
        .{ .binding = 2, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLER, .descriptorCount = 1, .stageFlags = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true } },
    };
    // The second is for what's pushed
    var set_layouts: [2]Vk.VkDescriptorSetLayout = undefined;
    var layouts: [2]Vk.VkPipelineLayout = undefined;
    var pipelines: [2]Vk.VkPipeline = undefined;
    for (&set_layouts, &layouts, &pipelines, [_]bool{ false, true }) |*set_layout, *layout, *pipeline, is_pushed| {
        var set_info: Vk.VkDescriptorSetLayoutCreateInfo = .{ .flags = .{ .VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT = is_pushed }, .bindingCount = bindings.len, .pBindings = &bindings[0] };
        try V.check(fns.vkCreateDescriptorSetLayout(device, &set_info, null, set_layout));
        var range: Vk.VkPushConstantRange = .{ .stageFlags = .{ .VK_SHADER_STAGE_VERTEX_BIT = true, .VK_SHADER_STAGE_FRAGMENT_BIT = true }, .size = 48 };
        var info: Vk.VkPipelineLayoutCreateInfo = .{ .setLayoutCount = 1, .pSetLayouts = set_layout, .pushConstantRangeCount = 1, .pPushConstantRanges = &range };
        try V.check(fns.vkCreatePipelineLayout(device, &info, null, layout));
        pipeline.* = try game.makePipeline(testing.allocator, pass, layout.*, gpu.shaders.spirv.vsWhole, gpu.shaders.spirv.psList);
    }
    defer for (set_layouts, layouts, pipelines) |set_layout, layout, pipeline| {
        fns.vkDestroyPipeline(device, pipeline, null);
        fns.vkDestroyPipelineLayout(device, layout, null);
        fns.vkDestroyDescriptorSetLayout(device, set_layout, null);
    };

    const Info = Vk.VkDescriptorImageInfo;
    var entries = [_]Vk.VkDescriptorUpdateTemplateEntry{
        .{ .dstBinding = 1, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .offset = 0, .stride = @sizeOf(Info) },
        .{ .dstBinding = 2, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_SAMPLER, .offset = @sizeOf(Info), .stride = @sizeOf(Info) },
    };
    var templates: [2]Vk.VkDescriptorUpdateTemplate = undefined;
    for (&templates, [_]bool{ false, true }) |*t, is_pushed| {
        var info: Vk.VkDescriptorUpdateTemplateCreateInfo = .{
            .descriptorUpdateEntryCount = entries.len,
            .pDescriptorUpdateEntries = &entries[0],
            .templateType = if (is_pushed) .VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_PUSH_DESCRIPTORS else .VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_DESCRIPTOR_SET,
            .descriptorSetLayout = set_layouts[0],
            .pipelineBindPoint = .VK_PIPELINE_BIND_POINT_GRAPHICS,
            .pipelineLayout = layouts[1],
        };
        try V.check(fns.vkCreateDescriptorUpdateTemplateKHR(device, &info, null, t));
    }
    defer for (templates) |t| fns.vkDestroyDescriptorUpdateTemplateKHR(device, t, null);
    try testing.expectEqual(2, views.templates.count());

    var sizes = [_]Vk.VkDescriptorPoolSize{ .{ .type = .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .descriptorCount = 2 }, .{ .type = .VK_DESCRIPTOR_TYPE_SAMPLER, .descriptorCount = 2 } };
    var pool_info: Vk.VkDescriptorPoolCreateInfo = .{ .maxSets = 2, .poolSizeCount = sizes.len, .pPoolSizes = &sizes[0] };
    var pool: Vk.VkDescriptorPool = undefined;
    try V.check(fns.vkCreateDescriptorPool(device, &pool_info, null, &pool));
    var sets: [2]Vk.VkDescriptorSet = undefined;

    // All but `no` and what's pushed are to new sets
    const How = enum { no, write, copy, template, push, push_template };
    const Turn = struct { is_replaced: bool = false, how: How = .no, wants_ours: bool = false };
    for ([_]Turn{
        .{ .how = .write },
        // It's in the set already
        .{ .is_replaced = true, .wants_ours = true },
        .{ .is_replaced = true, .how = .write, .wants_ours = true },
        .{},
        .{ .is_replaced = true, .how = .copy, .wants_ours = true },
        .{ .how = .copy },
        .{ .how = .template },
        .{ .is_replaced = true, .wants_ours = true },
        .{ .is_replaced = true, .how = .template, .wants_ours = true },
        .{},
        .{ .is_replaced = true, .how = .push, .wants_ours = true },
        .{ .how = .push },
        .{ .is_replaced = true, .how = .push_template, .wants_ours = true },
        .{ .how = .push_template },
        .{ .how = .write },
        .{ .is_replaced = true, .wants_ours = true },
    }, 0..) |x, i| {
        errdefer std.debug.print("turn {d}: {any}\n", .{ i, x });
        try replace(&v.seen, one, x.is_replaced, image);
        v.step(handlesOf(game));
        const is_pushed = x.how == .push or x.how == .push_template;
        given.layout = layouts[@intFromBool(is_pushed)];
        given.set = if (is_pushed) null else sets[1];
        given.template = if (x.how == .push_template) templates[1] else null;
        if (x.how != .no and !is_pushed) {
            game.waitIdle();
            try V.check(fns.vkResetDescriptorPool(device, pool, .{}));
            var asked = [_]Vk.VkDescriptorSetLayout{ set_layouts[0], set_layouts[0] };
            var info: Vk.VkDescriptorSetAllocateInfo = .{ .descriptorPool = pool, .descriptorSetCount = 2, .pSetLayouts = &asked[0] };
            try V.check(fns.vkAllocateDescriptorSets(device, &info, &sets[0]));
            given.set = sets[1];
            switch (x.how) {
                .copy => {
                    given.write(sets[0]);
                    given.copy(sets[0], sets[1]);
                },
                .template => {
                    var infos = given.infosOf();
                    fns.vkUpdateDescriptorSetWithTemplateKHR(device, sets[1], templates[0], &infos);
                },
                else => given.write(sets[1]),
            }
        }
        _ = try game.begin();
        try game.drawWith(pipelines[@intFromBool(is_pushed)], pass, given);
        const shot = try game.read(testing.allocator);
        defer testing.allocator.free(shot);
        try testing.expectEqual(if (x.wants_ours) [3]u8{ 255, 0, 0 } else [3]u8{ 0, 0, 255 }, shot[4..7].*);
        _ = try game.show();
    }
    try testing.expectEqual(2, views.sets.count());
    try useIn(v, game, pass, &pipelines, &layouts, &given, image);
    game.waitIdle();
    fns.vkDestroyDescriptorPool(device, pool, null);
    try testing.expectEqual(0, views.sets.count());
    try testing.expectEqual(0, views.pools.count());
}

/// Marks, counts and takes draws that read `image`, by a set and then by what's pushed.
fn useIn(v: *Vulkan, game: *V.Game, pass: Vk.VkRenderPass, pipelines: *const [2]Vk.VkPipeline, layouts: *const [2]Vk.VkPipelineLayout, given: *Given, image: u64) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer root.mark(null);
    defer root.counting.store(false, .monotonic);
    root.counting.store(true, .monotonic);
    const set = given.set;
    for (pipelines, layouts, [_]bool{ false, true }) |pipeline, layout, is_pushed| {
        given.layout = layout;
        given.set = if (is_pushed) null else set;
        for ([_]?W.Mark{ null, .highlight, .hide, null }) |how| {
            errdefer std.debug.print("pushed: {}, marked as {any}\n", .{ is_pushed, how });
            root.mark(if (how) |x| .{ .what = .texture, .handle = image, .how = x } else null);
            v.step(handlesOf(game));
            _ = try game.begin();
            try game.drawWith(pipeline, pass, given.*);
            const shot = try game.read(testing.allocator);
            defer testing.allocator.free(shot);
            try testing.expectEqual(if (how) |x| (if (x == .hide) [3]u8{ 0, 255, 0 } else [3]u8{ 255, 0, 255 }) else [3]u8{ 255, 0, 0 }, shot[4..7].*);
            _ = try game.show();
        }
    }
    given.set = set;
    given.layout = layouts[0];
    v.step(handlesOf(game));
    try testing.expectEqual(1, v.uses.last_draws.load(.monotonic));
    const counted = for (try v.seen.list(a)) |t| {
        if (t.handle == image) break t;
    } else return error.NotSeen;
    try testing.expectEqual(1, counted.draws.get());

    try testing.expect(try v.uses.take(null, null, .{}));
    _ = try game.begin();
    try game.drawWith(pipelines[0], pass, given.*);
    _ = try game.show();
    v.step(handlesOf(game));
    const f = v.uses.taking.taken().?;
    defer f.destroy();
    try testing.expectEqual(0, f.missed);
    const last = f.commands.items[f.commands.items.len - 1];
    try testing.expectEqualStrings("vkCmdDraw", last.it.name.slice());
    try testing.expect(!last.it.picks);
    try testing.expectEqual(1, last.textures.count);
    const read = f.textures.items[last.textures.first];
    try testing.expectEqual(image, read.handle);
    try testing.expectEqual(1, read.register);
    try testing.expectEqual(.pixel, read.stage.get());
}

fn shaderOf(v: *Vulkan, a: std.mem.Allocator, handle: u64, stage: W.ShaderStage) !W.SeenShader {
    for (try v.pipelines.list(a)) |s| if (s.handle == handle and std.meta.eql(s.stage.get(), stage)) return s;
    return error.NotSeen;
}

/// Over what's in an RGBA8 image that's `shown`.
fn passOver(game: *V.Game) !Vk.VkRenderPass {
    var target: Vk.VkAttachmentDescription = .{ .format = .VK_FORMAT_R8G8B8A8_UNORM, .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true }, .loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = .VK_ATTACHMENT_STORE_OP_DONT_CARE, .initialLayout = shown, .finalLayout = shown };
    var at: Vk.VkAttachmentReference = .{ .attachment = 0, .layout = .VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
    var part: Vk.VkSubpassDescription = .{ .pipelineBindPoint = .VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1, .pColorAttachments = &at };
    var info: Vk.VkRenderPassCreateInfo = .{ .attachmentCount = 1, .pAttachments = &target, .subpassCount = 1, .pSubpasses = &part };
    var pass: Vk.VkRenderPass = undefined;
    try V.check(game.fns.vkCreateRenderPass(game.device, &info, null, &pass));
    return pass;
}

/// A layout for shaders that read nothing.
fn emptyLayout(game: *V.Game) !Vk.VkPipelineLayout {
    var info: Vk.VkPipelineLayoutCreateInfo = .{};
    var layout: Vk.VkPipelineLayout = undefined;
    try V.check(game.fns.vkCreatePipelineLayout(game.device, &info, null, &layout));
    return layout;
}

test "a compute pipeline's shader, till it's destroyed" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const v = &g.observer.vulkan;
    const device = g.game.device;
    const fns = &g.game.fns;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // main() {}, as a compute shader
    var words = [_]u32{
        0x07230203, 0x00010000, 0,          5,          0,
        0x00020011, 1,          0x0003000E, 0,          1,
        0x0005000F, 5,          3,          0x6E69616D, 0,
        0x00060010, 3,          17,         1,          1,
        1,          0x00020013, 1,          0x00030021, 2,
        1,          0x00050036, 1,          3,          0,
        2,          0x000200F8, 4,          0x000100FD, 0x00010038,
    };
    var module: Vk.VkShaderModule = undefined;
    var module_info: Vk.VkShaderModuleCreateInfo = .{ .codeSize = @sizeOf(@TypeOf(words)), .pCode = &words[0] };
    try V.check(fns.vkCreateShaderModule(device, &module_info, null, &module));
    const layout = try emptyLayout(&g.game);
    defer fns.vkDestroyPipelineLayout(device, layout, null);
    var info: Vk.VkComputePipelineCreateInfo = .{ .stage = .{ .stage = .{ .VK_SHADER_STAGE_COMPUTE_BIT = true }, .module = module, .pName = "main" }, .layout = layout };
    var pipeline: Vk.VkPipeline = undefined;
    try V.check(fns.vkCreateComputePipelines(device, @fromBackingInt(0), 1, &info, null, &pipeline));
    fns.vkDestroyShaderModule(device, module, null);
    const handle = Vulkan.handleOf(pipeline);
    const shader = try shaderOf(v, arena.allocator(), handle, .compute);
    const code = v.pipelines.shaders.find(shader.hash).?;
    defer code.drop();
    try testing.expectEqualSlices(u8, std.mem.asBytes(&words), code.bytes);
    fns.vkDestroyPipeline(device, pipeline, null);
    try testing.expectError(error.NotSeen, shaderOf(v, arena.allocator(), handle, .compute));
}

test "a marked Vulkan pipeline is drawn flat, or not at all" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const v = &g.observer.vulkan;
    const game = &g.game;
    const fns = &game.fns;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    defer root.mark(null);
    defer root.counting.store(false, .monotonic);
    root.counting.store(true, .monotonic);
    game.color = .{ 0, 1, 0, 1 };
    const pass = try game.makePass();
    defer fns.vkDestroyRenderPass(game.device, pass, null);
    const layout = try emptyLayout(game);
    defer fns.vkDestroyPipelineLayout(game.device, layout, null);

    // The game's own is `psFlat` with its ones as quarters
    var pixel: [gpu.shaders.spirv.psFlat.len]u8 align(4) = undefined;
    @memcpy(&pixel, gpu.shaders.spirv.psFlat);
    for (std.mem.bytesAsSlice(u32, &pixel)) |*word| if (word.* == 0x3F800000) {
        word.* = 0x3E800000;
    };
    const pipeline = try game.makePipeline(testing.allocator, pass, layout, gpu.shaders.spirv.vsWhole, &pixel);
    defer fns.vkDestroyPipeline(game.device, pipeline, null);
    const handle = Vulkan.handleOf(pipeline);
    var plain: ?[3]u8 = null;
    for ([_]?W.Mark{ null, .highlight, .hide, null }) |how| {
        errdefer std.debug.print("marked as {any}\n", .{how});
        root.mark(if (how) |x| .{ .handle = handle, .how = x } else null);
        v.step(handlesOf(game));
        _ = try game.begin();
        try game.draw(pipeline, pass);
        const shot = try game.read(testing.allocator);
        defer testing.allocator.free(shot);
        const rgb = shot[4..7].*;
        if (how) |x| {
            try testing.expectEqual(if (x == .highlight) [3]u8{ 255, 0, 255 } else [3]u8{ 0, 255, 0 }, rgb);
        } else {
            // An sRGB target has it lighter
            try testing.expect(rgb[0] > 0x30 and rgb[0] < 0xA0 and rgb[1] == 0 and rgb[2] == rgb[0]);
            if (plain) |first| try testing.expectEqual(first, rgb);
            plain = rgb;
        }
        _ = try game.show();
        v.step(handlesOf(game));
        try testing.expectEqual(1, (try shaderOf(v, arena.allocator(), handle, .pixel)).draws.get());
    }
}

/// A clear of `into`'s second level and two passes that draw into it, one by others.
fn recordNamed(game: *V.Game, pass: Vk.VkRenderPass, pipeline: Vk.VkPipeline, target: Vk.VkFramebuffer, into: V.Image) !void {
    const fns = &game.fns;
    var port: Vk.VkViewport = .{ .width = 32, .height = 16, .maxDepth = 1 };
    var all: Vk.VkRect2D = .{ .extent = .{ .width = 32, .height = 16 } };
    const other: Work = try .within(game, pass);
    defer other.deinit();
    fns.vkCmdSetViewport(other.commands, 0, 1, &port);
    fns.vkCmdSetScissor(other.commands, 0, 1, &all);
    fns.vkCmdBindPipeline(other.commands, .VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
    fns.vkCmdDraw(other.commands, 3, 1, 0, 0);
    try other.end();

    const w: Work = try .init(game);
    defer w.deinit();
    var name: Vk.VkDebugUtilsLabelEXT = .{ .pLabelName = "Sky" };
    fns.vkCmdBeginDebugUtilsLabelEXT(w.commands, &name);
    w.move(into.image, color, 0, 2, shown, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
    w.clear(into.image, 1, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, .{ 0, 1, 0, 1 });
    w.move(into.image, color, 0, 2, .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, shown);
    var begins: Vk.VkRenderPassBeginInfo = .{ .renderPass = pass, .framebuffer = target, .renderArea = .{ .extent = .{ .width = 32, .height = 16 } } };
    fns.vkCmdBeginRenderPass(w.commands, &begins, .VK_SUBPASS_CONTENTS_SECONDARY_COMMAND_BUFFERS);
    var run = other.commands;
    fns.vkCmdExecuteCommands(w.commands, 1, &run);
    fns.vkCmdEndRenderPass(w.commands);
    fns.vkCmdBeginRenderPass(w.commands, &begins, .VK_SUBPASS_CONTENTS_INLINE);
    fns.vkCmdSetViewport(w.commands, 0, 1, &port);
    fns.vkCmdSetScissor(w.commands, 0, 1, &all);
    fns.vkCmdBindPipeline(w.commands, .VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
    fns.vkCmdDraw(w.commands, 3, 2, 0, 0);
    fns.vkCmdEndRenderPass(w.commands);
    fns.vkCmdEndDebugUtilsLabelEXT(w.commands);
    try w.run();
}

test "a frame's commands, with those of command buffers that others run, and how long they took" {
    var g: Game = undefined;
    try g.initNamed();
    defer g.deinit();
    const v = &g.observer.vulkan;
    const game = &g.game;
    game.sets_views = true;
    const fns = &game.fns;
    const into = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 64, 32, 2, .{ .VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT = true });
    defer game.freeImage(into);
    try game.fillImage(into, 2, .{ 0, 0, 0, 1 }, shown);
    const pass = try passOver(game);
    defer fns.vkDestroyRenderPass(game.device, pass, null);
    var look: Vk.VkImageViewCreateInfo = .{ .image = into.image, .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = .VK_FORMAT_R8G8B8A8_UNORM, .subresourceRange = .{ .aspectMask = color, .baseMipLevel = 1, .levelCount = 1, .layerCount = 1 } };
    var view: Vk.VkImageView = undefined;
    try V.check(fns.vkCreateImageView(game.device, &look, null, &view));
    defer fns.vkDestroyImageView(game.device, view, null);
    var onto: Vk.VkFramebufferCreateInfo = .{ .renderPass = pass, .attachmentCount = 1, .pAttachments = &view, .width = 32, .height = 16, .layers = 1 };
    var target: Vk.VkFramebuffer = undefined;
    try V.check(fns.vkCreateFramebuffer(game.device, &onto, null, &target));
    defer fns.vkDestroyFramebuffer(game.device, target, null);
    const layout = try emptyLayout(game);
    defer fns.vkDestroyPipelineLayout(game.device, layout, null);
    const pipeline = try game.makePipeline(testing.allocator, pass, layout, gpu.shaders.spirv.vsWhole, gpu.shaders.spirv.psFlat);
    defer fns.vkDestroyPipeline(game.device, pipeline, null);

    _ = root.ours.enter();
    const clock: *gpu.vulkan.Clock = try .create(g.device);
    _ = root.ours.leave();
    defer clock.destroy();
    // Which queues a pool's for is only known from when it's made
    const older = game.pool;
    var info: Vk.VkCommandPoolCreateInfo = .{ .flags = .{ .VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT = true }, .queueFamilyIndex = handlesOf(game).queueFamily };
    try V.check(fns.vkCreateCommandPool(game.device, &info, null, &game.pool));
    defer {
        fns.vkDestroyCommandPool(game.device, game.pool, null);
        game.pool = older;
    }

    // Begun before it's asked for, so the first frame isn't whole
    const early: Work = try .init(game);
    defer early.deinit();
    try testing.expect(try v.uses.take(clock, g.device, .{}));
    try testing.expect(!try v.uses.take(clock, null, .{}));
    try early.run();
    v.step(handlesOf(game));
    try testing.expectEqual(null, v.uses.taking.taken());

    try recordNamed(game, pass, pipeline, target, into);
    v.step(handlesOf(game));
    const f = v.uses.taking.taken().?;
    defer f.destroy();
    try testing.expectEqual(0, f.missed);
    const marks = try f.marks(testing.allocator);
    defer testing.allocator.free(marks);
    {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const times = try clock.read(marks);
        defer times.drop();
        try testing.expect(times.wait(5000));
        const told = try times.get(testing.allocator);
        defer testing.allocator.free(told);
        try f.finish(told);
    }
    try testing.expectEqual(1, f.passes.len);
    const one = f.passes[0];
    try testing.expectEqualStrings("Sky", one.name.slice());
    try testing.expectEqual(3, one.count);
    try testing.expect(one.nanos.get() != null);
    const drawn = one.targets.slice()[0];
    try testing.expectEqual(Vulkan.handleOf(into.image), drawn.handle);
    try testing.expectEqual(1, drawn.level);
    try testing.expectEqual([2]u32{ 32, 16 }, [2]u32{ drawn.size.width, drawn.size.height });
    try testing.expectEqualStrings("R8G8B8A8_UNORM", drawn.format.slice());
    try testing.expectEqual(.clear, f.given[0].kind);
    for (f.given[1..], 1..) |c, instances| {
        try testing.expectEqualStrings("vkCmdDraw", c.name.slice());
        try testing.expectEqual([2]u32{ 3, @intCast(instances) }, [2]u32{ c.count, c.instances });
        try testing.expectEqual(Vulkan.handleOf(pipeline), c.pipeline);
        try testing.expect(!c.picks and c.nanos.get() != null);
    }
    // One another command buffer has can't be told, and this device only says whether there's any
    const with = f.commands.items[2];
    try testing.expectEqual(2, f.programs.items[with.program].shaders.len);
    try testing.expect(with.state != null);

    // By others or not
    var copies = try v.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    try testing.expectEqual(0xFF00FF, try left(g.device, &copies, f, 0, Vulkan.handleOf(into.image)) & 0xFFFFFF);
}

test "what a Vulkan image has as each pass that draws into it ends" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const v = &g.observer.vulkan;
    const game = &g.game;
    const into = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 2, .{});
    defer game.freeImage(into);
    const Draws = struct {
        /// The other level's cleared in its own pass, between the first's.
        fn go(on: *V.Game, i: V.Image) !void {
            const w: Work = try .init(on);
            defer w.deinit();
            w.move(i.image, color, 0, 2, unknown, written);
            w.clear(i.image, 1, written, .{ 1, 0, 0, 1 });
            w.clear(i.image, 0, written, .{ 0, 1, 0, 1 });
            w.clear(i.image, 1, written, .{ 0, 0, 1, 1 });
            try w.run();
            // It can still be run
            try w.submit();
        }
    };
    try testing.expect(try v.uses.take(null, g.device, .{}));
    try Draws.go(game, into);
    v.step(handlesOf(game));
    const f = v.uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    // The first run's last is one with the second's first
    try testing.expectEqual(5, f.passes.len);
    var copies = try v.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 1, 2, 4 }, [_]u32{ 0x00FF00, 0x0000FF, 0xFF0000 }) |pass, x| {
        try testing.expectEqual(x, try left(g.device, &copies, f, pass, Vulkan.handleOf(into.image)) & 0xFFFFFF);
    }
}

test "what a Vulkan image has as each pass that copies into it ends" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const v = &g.observer.vulkan;
    const game = &g.game;
    const from = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 1, .{});
    defer game.freeImage(from);
    const into = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 1, .{});
    defer game.freeImage(into);
    const shader: Layout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    try testing.expect(try v.uses.take(null, g.device, .{}));
    {
        const w: Work = try .init(game);
        defer w.deinit();
        w.move(from.image, color, 0, 1, unknown, general);
        w.move(into.image, color, 0, 1, unknown, written);
        for ([_][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 } }, 0..) |given, i| {
            w.clear(from.image, 0, general, given);
            w.move(from.image, color, 0, 1, general, general);
            var region: Vk.VkImageCopy = .{ .srcSubresource = .{ .aspectMask = color, .layerCount = 1 }, .dstSubresource = .{ .aspectMask = color, .layerCount = 1 }, .extent = .{ .width = 8, .height = 8, .depth = 1 } };
            game.fns.vkCmdCopyImage(w.commands, from.image, general, into.image, written, 1, &region);
            // The first's moved on, and the last ends with the commands
            if (i == 0) {
                w.move(into.image, color, 0, 1, written, shader);
                w.move(into.image, color, 0, 1, shader, written);
            }
        }
        try w.run();
    }
    v.step(handlesOf(game));
    const f = v.uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(4, f.passes.len);
    var copies = try v.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 1, 3 }, [_]u32{ 0x0000FF, 0x00FF00 }) |pass, x| {
        try testing.expectEqual(x, try left(g.device, &copies, f, pass, Vulkan.handleOf(into.image)) & 0xFFFFFF);
    }
}

test "what a Vulkan frame reads is copied as each submit finds it" {
    var g: Game = undefined;
    try g.init();
    defer g.deinit();
    const v = &g.observer.vulkan;
    const game = &g.game;
    const from = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 1, .{});
    defer game.freeImage(from);
    const into = try game.makeImage(.VK_FORMAT_R8G8B8A8_UNORM, 8, 8, 1, .{});
    defer game.freeImage(into);
    // Filled before the frame, read by two submits, then changed
    for (0..4) |i| {
        if (i == 1) try testing.expect(try v.uses.take(null, g.device, .{}));
        const w: Work = try .init(game);
        defer w.deinit();
        if (i == 0) {
            w.move(from.image, color, 0, 1, unknown, general);
            w.move(into.image, color, 0, 1, unknown, written);
        }
        if (i % 3 == 0) w.clear(from.image, 0, general, if (i == 0) .{ 1, 0, 0, 1 } else .{ 0, 1, 0, 1 });
        w.move(from.image, color, 0, 1, general, general);
        var region: Vk.VkImageCopy = .{ .srcSubresource = .{ .aspectMask = color, .layerCount = 1 }, .dstSubresource = .{ .aspectMask = color, .layerCount = 1 }, .extent = .{ .width = 8, .height = 8, .depth = 1 } };
        if (i != 0) game.fns.vkCmdCopyImage(w.commands, from.image, general, into.image, written, 1, &region);
        try w.run();
    }
    v.step(handlesOf(game));
    const f = v.uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(3, f.passes.len);
    for ([_]usize{ 1, 0, 0, 0 }, f.commands.items) |count, *x| try testing.expectEqual(count, x.before.len);
    var copies = try v.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]usize{ 0, 2 }, [_]u32{ 0x0000FF, 0x00FF00 }) |pass, x| try testing.expectEqual(x, try left(g.device, &copies, f, pass, Vulkan.handleOf(from.image)) & 0xFFFFFF);
}

fn drawNoPass(game: *V.Game, view: Vk.VkImageView, pipeline: Vk.VkPipeline, into: V.Image) !void {
    const fns = &game.fns;
    const drawing: Layout = .VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    try game.fillImage(into, 1, .{ 0, 1, 0, 1 }, drawing);
    const w: Work = try .init(game);
    defer w.deinit();
    var target: Vk.VkRenderingAttachmentInfo = .{ .imageView = view, .imageLayout = drawing, .loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE };
    var info: Vk.VkRenderingInfo = .{ .renderArea = .{ .extent = game.extent }, .layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &target };
    fns.vkCmdBeginRenderingKHR(w.commands, &info);
    fns.vkCmdBindPipeline(w.commands, .VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
    fns.vkCmdDraw(w.commands, 3, 1, 0, 0);
    fns.vkCmdEndRenderingKHR(w.commands);
    try w.run();
}

test "what's drawn with no render pass is marked and taken too" {
    var g: Game = undefined;
    try g.initOn(V.Game.createWith(V.Game.srgb, &V.rendering) catch return error.SkipZigTest);
    defer g.deinit();
    const v = &g.observer.vulkan;
    const game = &g.game;
    const fns = &game.fns;
    if (!fns.has(.vkCmdBeginRenderingKHR)) return error.SkipZigTest;
    const into = try game.makeImage(game.format, game.extent.width, game.extent.height, 1, .{ .VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT = true });
    defer game.freeImage(into);
    var look: Vk.VkImageViewCreateInfo = .{ .image = into.image, .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = game.format, .subresourceRange = .{ .aspectMask = color, .levelCount = 1, .layerCount = 1 } };
    var view: Vk.VkImageView = undefined;
    try V.check(fns.vkCreateImageView(game.device, &look, null, &view));
    defer fns.vkDestroyImageView(game.device, view, null);
    const layout = try emptyLayout(game);
    defer fns.vkDestroyPipelineLayout(game.device, layout, null);
    var pixel: [gpu.shaders.spirv.psFlat.len]u8 align(4) = undefined;
    @memcpy(&pixel, gpu.shaders.spirv.psFlat);
    for (std.mem.bytesAsSlice(u32, &pixel)) |*word| if (word.* == 0x3F800000) {
        word.* = 0;
    };
    const pipeline = try game.makePipeline(testing.allocator, @fromBackingInt(0), layout, gpu.shaders.spirv.vsWhole, &pixel);
    defer fns.vkDestroyPipeline(game.device, pipeline, null);
    defer root.mark(null);
    for ([_]?W.Mark{ .highlight, .hide, null }) |how| {
        errdefer std.debug.print("marked as {any}\n", .{how});
        root.mark(if (how) |x| .{ .handle = Vulkan.handleOf(pipeline), .how = x } else null);
        v.step(handlesOf(game));
        if (how == null) try testing.expect(try v.uses.take(null, g.device, .{}));
        try drawNoPass(game, view, pipeline, into);
        const shot = try g.read(into, .{});
        defer testing.allocator.free(shot.pixels);
        const wanted: [3]u8 = if (how) |x| (if (x == .hide) .{ 0, 255, 0 } else .{ 255, 0, 255 }) else .{ 0, 0, 0 };
        try testing.expectEqual(wanted, shot.pixels[0..3].*);
    }
    v.step(handlesOf(game));
    const f = v.uses.taking.taken().?;
    defer f.destroy();
    try testing.expectEqual(0, f.missed);
    const last = f.commands.items[f.commands.items.len - 1];
    try testing.expectEqual(1, last.it.instances);
    try testing.expectEqual(Vulkan.handleOf(into.image), f.targets.items[last.targets][0].handle);
    try f.finish(&.{});
    var copies = try v.uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    try testing.expectEqual(0, try left(g.device, &copies, f, f.passes.len - 1, Vulkan.handleOf(into.image)) & 0xFFFFFF);
}

const Way = enum { pass, parts, rendering };

/// A game with a depth, and what draws into it.
const Layers = struct {
    const depth_format: Vk.VkFormat = .VK_FORMAT_D32_SFLOAT_S8_UINT;
    const size: Vk.VkExtent2D = .{ .width = 70, .height = 6 };
    const drawing: Layout = .VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    const testing_depth: Layout = .VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
    const only_read: Layout = .VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL;

    game: *V.Game,
    way: Way,
    samples: Vk.VkSampleCountFlags,
    pass: Vk.VkRenderPass = @fromBackingInt(0),
    layout: Vk.VkPipelineLayout,
    pipelines: [4]Vk.VkPipeline = undefined,

    /// What's drawn into, its depth, and what it's resolved into.
    images: [3]V.Image = undefined,

    views: [3]Vk.VkImageView = undefined,
    frame: Vk.VkFramebuffer = @fromBackingInt(0),

    fn init(game: *V.Game, way: Way, count: u32) !Layers {
        var l: Layers = .{ .game = game, .way = way, .samples = @bitCast(count), .layout = try emptyLayout(game) };
        const fns = &game.fns;
        for ([_]Vk.VkFormat{ .VK_FORMAT_R8G8B8A8_UNORM, depth_format, .VK_FORMAT_R8G8B8A8_UNORM }, &l.images, &l.views, 0..) |format, *image, *view, i| {
            var info: Vk.VkImageCreateInfo = .{
                .imageType = .VK_IMAGE_TYPE_2D,
                .format = format,
                .extent = .{ .width = size.width, .height = size.height, .depth = 1 },
                .mipLevels = 1,
                .arrayLayers = 1,
                .samples = if (i == 2) .{ .VK_SAMPLE_COUNT_1_BIT = true } else l.samples,
                .usage = .{ .VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true, .VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT = i != 1, .VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT = i == 1 },
            };
            try V.check(fns.vkCreateImage(game.device, &info, null, &image.image));
            var needs: Vk.VkMemoryRequirements = .{};
            fns.vkGetImageMemoryRequirements(game.device, image.image, &needs);
            var room: Vk.VkMemoryAllocateInfo = .{ .allocationSize = needs.size, .memoryTypeIndex = @ctz(needs.memoryTypeBits) };
            try V.check(fns.vkAllocateMemory(game.device, &room, null, &image.memory));
            try V.check(fns.vkBindImageMemory(game.device, image.image, image.memory, 0));
            var look: Vk.VkImageViewCreateInfo = .{ .image = image.image, .viewType = .VK_IMAGE_VIEW_TYPE_2D, .format = format, .subresourceRange = .{ .aspectMask = if (i == 1) both else color, .levelCount = 1, .layerCount = 1 } };
            try V.check(fns.vkCreateImageView(game.device, &look, null, view));
        }
        if (way != .rendering) try l.makePass();
        // The depth of the top two rows. Then behind those with a stencil of 8 where it was 7, all in front, and as near
        for (&l.pipelines, [_]bool{ false, true, false, true }, [_]Vk.VkCompareOp{ .VK_COMPARE_OP_ALWAYS, .VK_COMPARE_OP_EQUAL, .VK_COMPARE_OP_EQUAL, .VK_COMPARE_OP_EQUAL }, [_]Vk.VkStencilOp{ .VK_STENCIL_OP_KEEP, .VK_STENCIL_OP_INCREMENT_AND_CLAMP, .VK_STENCIL_OP_KEEP, .VK_STENCIL_OP_KEEP }, 0..) |*to, has_pixel, compare, op, i| {
            to.* = try l.makePipeline(has_pixel, compare, op, if (way == .parts and i >= 2) 1 else 0);
        }
        return l;
    }

    fn makePass(l: *Layers) !void {
        const fns = &l.game.fns;
        const clear: Vk.VkAttachmentLoadOp = .VK_ATTACHMENT_LOAD_OP_CLEAR;
        const store: Vk.VkAttachmentStoreOp = .VK_ATTACHMENT_STORE_OP_STORE;
        var all = [_]Vk.VkAttachmentDescription{
            .{ .format = .VK_FORMAT_R8G8B8A8_UNORM, .samples = l.samples, .loadOp = clear, .storeOp = store, .initialLayout = unknown, .finalLayout = shown },
            .{ .format = depth_format, .samples = l.samples, .loadOp = clear, .storeOp = store, .stencilLoadOp = clear, .stencilStoreOp = store, .initialLayout = unknown, .finalLayout = only_read },
            .{ .format = .VK_FORMAT_R8G8B8A8_UNORM, .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true }, .loadOp = .VK_ATTACHMENT_LOAD_OP_DONT_CARE, .storeOp = store, .initialLayout = unknown, .finalLayout = shown },
        };
        var into: Vk.VkAttachmentReference = .{ .attachment = 0, .layout = drawing };
        var tested: Vk.VkAttachmentReference = .{ .attachment = 1, .layout = testing_depth };
        var resolved: Vk.VkAttachmentReference = .{ .attachment = 2, .layout = drawing };
        const is_many = l.isMany();
        var parts: [2]Vk.VkSubpassDescription = @splat(.{ .pipelineBindPoint = .VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1, .pColorAttachments = &into, .pResolveAttachments = if (is_many) &resolved else null, .pDepthStencilAttachment = &tested });
        const every: Vk.VkPipelineStageFlags = .{ .VK_PIPELINE_STAGE_ALL_GRAPHICS_BIT = true };
        const any: Vk.VkAccessFlags = .{ .VK_ACCESS_MEMORY_READ_BIT = true, .VK_ACCESS_MEMORY_WRITE_BIT = true };
        var between: Vk.VkSubpassDependency = .{ .srcSubpass = 0, .dstSubpass = 1, .srcStageMask = every, .dstStageMask = every, .srcAccessMask = any, .dstAccessMask = any };
        const has_two = l.way == .parts;
        var info: Vk.VkRenderPassCreateInfo = .{ .attachmentCount = if (is_many) 3 else 2, .pAttachments = &all[0], .subpassCount = if (has_two) 2 else 1, .pSubpasses = &parts[0], .dependencyCount = @intFromBool(has_two), .pDependencies = &between };
        try V.check(fns.vkCreateRenderPass(l.game.device, &info, null, &l.pass));
        var onto: Vk.VkFramebufferCreateInfo = .{ .renderPass = l.pass, .attachmentCount = info.attachmentCount, .pAttachments = &l.views[0], .width = size.width, .height = size.height, .layers = 1 };
        try V.check(fns.vkCreateFramebuffer(l.game.device, &onto, null, &l.frame));
    }

    fn isMany(l: *const Layers) bool {
        return @as(u32, @bitCast(l.samples)) > 1;
    }

    fn makePipeline(l: *Layers, has_pixel: bool, compare: Vk.VkCompareOp, op: Vk.VkStencilOp, part: u32) !Vk.VkPipeline {
        const fns = &l.game.fns;
        var stages: [2]Vk.VkPipelineShaderStageCreateInfo = undefined;
        const shaders = gpu.shaders.spirv;
        const vertex: [shaders.vsWhole.len]u8 align(4) = shaders.vsWhole[0..].*;
        const pixel: [shaders.psFlat.len]u8 align(4) = shaders.psFlat[0..].*;
        for (&stages, [_][]align(4) const u8{ &vertex, &pixel }, [_]Vk.VkShaderStageFlags{ .{ .VK_SHADER_STAGE_VERTEX_BIT = true }, .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true } }) |*s, code, stage| {
            s.* = .{ .stage = stage, .pName = "main" };
            var info: Vk.VkShaderModuleCreateInfo = .{ .codeSize = code.len, .pCode = @ptrCast(@constCast(code.ptr)) };
            try V.check(fns.vkCreateShaderModule(l.game.device, &info, null, &s.module));
        }
        defer for (stages) |s| fns.vkDestroyShaderModule(l.game.device, s.module, null);
        var vertices: Vk.VkPipelineVertexInputStateCreateInfo = .{};
        var assembly: Vk.VkPipelineInputAssemblyStateCreateInfo = .{ .topology = .VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
        var view: Vk.VkPipelineViewportStateCreateInfo = .{ .viewportCount = 1, .scissorCount = 1 };
        var raster: Vk.VkPipelineRasterizationStateCreateInfo = .{ .polygonMode = .VK_POLYGON_MODE_FILL, .lineWidth = 1 };
        var samples: Vk.VkPipelineMultisampleStateCreateInfo = .{ .rasterizationSamples = l.samples };
        const face: Vk.VkStencilOpState = .{ .failOp = .VK_STENCIL_OP_KEEP, .passOp = op, .depthFailOp = .VK_STENCIL_OP_KEEP, .compareOp = compare, .compareMask = 0xFF, .writeMask = 0, .reference = 7 };
        var tested: Vk.VkPipelineDepthStencilStateCreateInfo = .{ .depthTestEnable = 1, .depthWriteEnable = 1, .depthCompareOp = .VK_COMPARE_OP_LESS, .stencilTestEnable = 1, .front = face, .back = face };
        var channel: Vk.VkPipelineColorBlendAttachmentState = .{ .colorWriteMask = @bitCast(@as(u32, 15)) };
        var blend: Vk.VkPipelineColorBlendStateCreateInfo = .{ .attachmentCount = 1, .pAttachments = &channel };
        var set = [_]Vk.VkDynamicState{ .VK_DYNAMIC_STATE_VIEWPORT, .VK_DYNAMIC_STATE_SCISSOR, .VK_DYNAMIC_STATE_STENCIL_WRITE_MASK };
        var dynamic: Vk.VkPipelineDynamicStateCreateInfo = .{ .dynamicStateCount = set.len, .pDynamicStates = &set[0] };
        var format: Vk.VkFormat = .VK_FORMAT_R8G8B8A8_UNORM;
        var onto: Vk.VkPipelineRenderingCreateInfo = .{ .colorAttachmentCount = 1, .pColorAttachmentFormats = &format, .depthAttachmentFormat = depth_format, .stencilAttachmentFormat = depth_format };
        var info: Vk.VkGraphicsPipelineCreateInfo = .{
            .pNext = if (l.way == .rendering) &onto else null,
            .stageCount = if (has_pixel) 2 else 1,
            .pStages = &stages[0],
            .pVertexInputState = &vertices,
            .pInputAssemblyState = &assembly,
            .pViewportState = &view,
            .pRasterizationState = &raster,
            .pMultisampleState = &samples,
            .pDepthStencilState = &tested,
            .pColorBlendState = &blend,
            .pDynamicState = &dynamic,
            .layout = l.layout,
            .renderPass = l.pass,
            .subpass = part,
        };
        var out: Vk.VkPipeline = undefined;
        try V.check(fns.vkCreateGraphicsPipelines(l.game.device, @fromBackingInt(0), 1, &info, null, &out));
        return out;
    }

    fn deinit(l: *Layers) void {
        const fns = &l.game.fns;
        for (l.pipelines) |p| fns.vkDestroyPipeline(l.game.device, p, null);
        fns.vkDestroyFramebuffer(l.game.device, l.frame, null);
        fns.vkDestroyRenderPass(l.game.device, l.pass, null);
        for (l.views) |v| fns.vkDestroyImageView(l.game.device, v, null);
        for (l.images) |i| l.game.freeImage(i);
        fns.vkDestroyPipelineLayout(l.game.device, l.layout, null);
    }

    fn draw(l: *Layers, w: Work) void {
        const fns = &l.game.fns;
        const c = w.commands;
        const area: Vk.VkRect2D = .{ .extent = size };
        var clears = [_]Vk.VkClearValue{ .{ .color = .{ .float32 = .{ 0, 1, 0, 1 } } }, .{ .depthStencil = .{ .depth = 1, .stencil = 7 } }, undefined };
        if (l.way == .rendering) {
            w.move(l.images[0].image, color, 0, 1, unknown, drawing);
            w.move(l.images[1].image, both, 0, 1, unknown, testing_depth);
            w.move(l.images[2].image, color, 0, 1, unknown, drawing);
            var into: Vk.VkRenderingAttachmentInfo = .{ .imageView = l.views[0], .imageLayout = drawing, .loadOp = .VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .clearValue = clears[0] };
            if (l.isMany()) {
                into.resolveMode = .{ .VK_RESOLVE_MODE_AVERAGE_BIT = true };
                into.resolveImageView = l.views[2];
                into.resolveImageLayout = drawing;
            }
            var tested: Vk.VkRenderingAttachmentInfo = .{ .imageView = l.views[1], .imageLayout = testing_depth, .loadOp = .VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .clearValue = clears[1] };
            var info: Vk.VkRenderingInfo = .{ .renderArea = area, .layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &into, .pDepthAttachment = &tested, .pStencilAttachment = &tested };
            fns.vkCmdBeginRenderingKHR(c, &info);
        } else {
            var begins: Vk.VkRenderPassBeginInfo = .{ .renderPass = l.pass, .framebuffer = l.frame, .renderArea = area, .clearValueCount = clears.len, .pClearValues = &clears[0] };
            fns.vkCmdBeginRenderPass(c, &begins, .VK_SUBPASS_CONTENTS_INLINE);
        }
        fns.vkCmdSetStencilWriteMask(c, @bitCast(@as(u32, 3)), 0xFF);
        for (l.pipelines, [_]f32{ 0.5, 0.75, 0.25, 0.25 }, [_][2]u32{ .{ 70, 2 }, .{ 40, 6 }, .{ 70, 6 }, .{ 70, 6 } }, 0..) |pipeline, near, extent, i| {
            if (i == 2 and l.way == .parts) fns.vkCmdNextSubpass(c, .VK_SUBPASS_CONTENTS_INLINE);
            var port: Vk.VkViewport = .{ .width = size.width, .height = size.height, .minDepth = near, .maxDepth = near };
            var cut: Vk.VkRect2D = .{ .extent = .{ .width = extent[0], .height = extent[1] } };
            fns.vkCmdSetViewport(c, 0, 1, &port);
            fns.vkCmdSetScissor(c, 0, 1, &cut);
            fns.vkCmdBindPipeline(c, .VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
            fns.vkCmdDraw(c, 3, 1, 0, 0);
        }
        if (l.way != .rendering) return fns.vkCmdEndRenderPass(c);
        fns.vkCmdEndRenderingKHR(c);
        w.move(l.images[0].image, color, 0, 1, drawing, shown);
        w.move(l.images[1].image, both, 0, 1, testing_depth, only_read);
        w.move(l.images[2].image, color, 0, 1, drawing, shown);
    }
};

test "which of a Vulkan frame's draws wrote each pixel, with all else as it would be" {
    var g: Game = undefined;
    try g.initOn(V.Game.createWith(V.Game.srgb, &V.rendering) catch return error.SkipZigTest);
    defer g.deinit();
    const v = &g.observer.vulkan;
    const game = &g.game;
    const fns = &game.fns;
    for ([_]struct { Way, u32 }{ .{ .pass, 1 }, .{ .pass, 4 }, .{ .parts, 1 }, .{ .rendering, 1 }, .{ .rendering, 4 } }) |case| {
        errdefer std.debug.print("by {t}, with {d} samples\n", case);
        if (case[0] == .rendering and !fns.has(.vkCmdBeginRenderingKHR)) continue;
        var l: Layers = try .init(game, case[0], case[1]);
        defer l.deinit();
        // The game computes too, with a set and pipeline from before it draws
        const Spots = gpu.vulkan.Spots;
        const black = try game.makeImage(.VK_FORMAT_R8_UNORM, 8, 8, 1, .{});
        defer game.freeImage(black);
        const theirs: struct { spots: *Spots, set: Spots.Set, view: Vk.VkImageView } = theirs: {
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            const spots: *Spots = try .create(testing.allocator, g.device, .{ .heads = 200, .entries = 64 });
            const view = try Spots.viewOf(g.device, black.image, .VK_FORMAT_R8_UNORM, color, 1);
            break :theirs .{ .spots = spots, .view = view, .set = try spots.setOf(&.{view}) };
        };
        defer {
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            theirs.set.deinit(g.device);
            fns.vkDestroyImageView(game.device, theirs.view, null);
            theirs.spots.drop();
        }

        try testing.expect(try v.uses.take(null, g.device, .{ .pictures = false, .spots = true }));
        while (v.uses.taking.isOn()) {
            const w: Work = try .init(game);
            defer w.deinit();
            const c = w.commands;
            const cleared: Vk.VkImageSubresourceRange = .{ .aspectMask = color, .levelCount = 1, .layerCount = 1 };
            const zero: Vk.VkClearColorValue = .{ .float32 = @splat(0) };
            w.move(black.image, color, 0, 1, unknown, general);
            fns.vkCmdClearColorImage(c, black.image, general, @constCast(&zero), 1, @constCast(&cleared));
            w.move(black.image, color, 0, 1, general, .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
            var how = (try theirs.spots.lists.add(8, 8, 1)).how;
            fns.vkCmdUpdateBuffer(c, theirs.spots.how.buffer, 0, @sizeOf(@TypeOf(how)), &how);
            g.device.settleIn(c);
            fns.vkCmdBindPipeline(c, .VK_PIPELINE_BIND_POINT_COMPUTE, theirs.spots.packs[0]);
            var set = theirs.set.set;
            fns.vkCmdBindDescriptorSets(c, .VK_PIPELINE_BIND_POINT_COMPUTE, theirs.spots.layout, 0, 1, &set, 0, null);
            l.draw(w);
            fns.vkCmdDispatch(c, 1, 1, 1);
            try w.run();
            v.step(handlesOf(game));
        }
        const f = v.uses.taking.taken().?;
        defer f.destroy();
        try f.finish(&.{});
        const lists = v.uses.taking.takeLists().?;
        defer lists.release();

        // The game's own came out as they would have
        try theirs.spots.finish();
        const ran = try readShared(g.device, theirs.spots.lists.it.?);
        defer testing.allocator.free(ran.pixels);
        try testing.expectEqual(theirs.spots.lists.draws, std.mem.readInt(u32, ran.pixels[0..4], .little));
        const pixels = try g.read(l.images[if (l.isMany()) 2 else 0], .{});
        defer testing.allocator.free(pixels.pixels);
        for ([_]usize{ 39, 2 * 70 + 39, 2 * 70 + 41, 5 * 70 }, [_]bool{ false, true, false, true }) |at, is_drawn| {
            const wanted: [4]u8 = if (is_drawn) .{ 255, 0, 255, 255 } else .{ 0, 255, 0, 255 };
            try testing.expectEqual(wanted, pixels.pixels[at * 4 ..][0..4].*);
        }
        try testing.expectEqual(Layers.only_read, g.layout(l.images[1], 0).?);

        // Blocks of the first two, then blocks of one tile and all of another
        try expectSpots(g.device, lists, f, .{ 70, 6 }, &.{ .{ 0, 0 }, .{ 39, 1 }, .{ 39, 2 }, .{ 40, 5 }, .{ 69, 5 }, .{ 70, 0 }, .{ 0, 6 } }, &.{
            &.{ true, true, false, false, false, false, false },
            &.{ false, false, true, false, false, false, false },
            &.{ true, true, false, true, true, false, false },
            &.{ false, false, false, false, false, false, false },
        }, 9 + 10 + 11 + 1);
    }
}
