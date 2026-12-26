//! Tests what a Vulkan game's `Views` show of its textures.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const devices = @import("lib_devices");
const root = @import("../root.zig");
const vulkan = @import("root.zig");
const Viewing = @import("../viewing.zig");
const Shared = root.Shared;
const Image = vulkan.Image;

const testing = std.testing;
const a = testing.allocator;
const colors = Viewing.colors;
const ends = Viewing.ends;
const greys = Viewing.greys;
const shown: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
const target: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;

const Game = devices.Game;
const V = devices.vulkan;

fn gameWith(comptime more: []const ?[*:0]const u8) !Game {
    return .{ .on = .{ .vulkan = V.Game.createWith(V.Game.srgb, more) catch return error.SkipZigTest } };
}

/// Its images are made on a device like the one that's looked at.
const Made = struct {
    game: *Game,
    d: *vulkan.Device,
    v: Viewing,

    fn init(game: *Game) !Made {
        const device = try root.Device.create(a, game.handles());
        errdefer device.release();
        var v: Viewing = try .init(game);
        v.device = device;
        return .{ .game = game, .d = device.vulkan, .v = v };
    }

    fn deinit(m: *Made) void {
        m.v.deinit();
    }

    fn free(m: *Made, i: Image) void {
        m.game.on.vulkan.waitIdle();
        i.deinit(m.d);
    }

    /// Checks what `i` shows, which is left for `shown` to be read.
    fn look(m: *Made, i: Image, what: root.Texture.What, c: Viewing.Case) !void {
        m.v.texture = textureOf(i, what);
        var case = c;
        case.source = @backingInt(i.image);
        try m.v.check(case);
    }

    /// A part of `i` as it's read, once the copy of it's there.
    fn read(m: *Made, i: Image, what: root.Texture.What, part: Shared.Part, is_shared: bool) !root.Read {
        const x = try m.copied(i, what, part, is_shared);
        defer x.release();
        return m.v.views.read(a, x);
    }

    /// As `read`, for its caller to release.
    fn copied(m: *Made, i: Image, what: root.Texture.What, part: Shared.Part, is_shared: bool) !*Shared {
        var why: root.Unsupported = .empty;
        const x = m.d.share(null, textureOf(i, what), part, null, &why) catch |err| {
            std.debug.print("{t}, as {f}\n", .{ err, why });
            return err;
        };
        errdefer x.release();
        const sent = m.d.sending().?;
        defer sent.drop();
        m.d.shares.sent(x, try m.d.send(&.{}));
        try testing.expect(sent.wait(60_000));
        try testing.expectEqual(null, m.d.sending());
        try m.d.step();
        try testing.expect(x.isReady());
        try testing.expectEqual(is_shared, x.handle != 0);
        return x;
    }

    /// One with `bytes` in every level, layer and slice, the first of each first.
    fn image(m: *Made, format: Vk.VkFormat, what: root.Texture.What, bytes: []const u8, parts: []Vk.VkBufferImageCopy) !Image {
        const all = vulkan.allAspectsOf(format);
        const i = try m.d.makeImage(&.{
            // Its view is 2D
            .flags = .{ .VK_IMAGE_CREATE_2D_ARRAY_COMPATIBLE_BIT = !what.is_2d },
            .imageType = if (what.is_2d) .VK_IMAGE_TYPE_2D else .VK_IMAGE_TYPE_3D,
            .format = format,
            .extent = .{ .width = what.width, .height = what.height, .depth = what.depth },
            .mipLevels = what.levels,
            .arrayLayers = what.layers,
            .samples = .{ .VK_SAMPLE_COUNT_1_BIT = true },
            .usage = .{ .VK_IMAGE_USAGE_SAMPLED_BIT = true, .VK_IMAGE_USAGE_TRANSFER_DST_BIT = true, .VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true },
        });
        errdefer i.deinit(m.d);
        const buffer = try m.d.takeBuffer(.write, bytes.len);
        @memcpy(buffer.bytes[0..bytes.len], bytes);
        const c = try m.d.takeCommands();
        const range: Vk.VkImageSubresourceRange = .{ .aspectMask = all, .levelCount = what.levels, .layerCount = what.layers };
        m.d.moveOf(c.buffer, i.image, range, .VK_IMAGE_LAYOUT_UNDEFINED, target);
        for (parts) |*p| p.imageSubresource.aspectMask = vulkan.aspectsOf(format);
        m.d.fns.vkCmdCopyBufferToImage(c.buffer, buffer.buffer, i.image, target, @intCast(parts.len), &parts[0]);
        m.d.moveOf(c.buffer, i.image, range, target, shown);
        m.d.giveBuffer(buffer, try m.d.submit(c, &.{}));
        return i;
    }
};

fn textureOf(i: Image, what: root.Texture.What) root.Texture {
    return .{ .handle = @backingInt(i.image), .states = .{ .all = .{ .layout = @backingInt(shown) } }, .what = what };
}

fn whatOf(format: root.Format) root.Texture.What {
    return .{ .format = format.toVulkan().?, .width = 256, .height = 128, .levels = 1 };
}

/// `values` are of blocks, in halves the other way round in the upper part.
fn halvesOf(format: root.Format, values: [2][]const u8) ![]u8 {
    const block = format.block().?;
    const wide = 256 / @as(usize, block.width);
    const high = 128 / @as(usize, block.height);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (0..high) |y| for (0..wide) |x| try out.appendSlice(a, values[@intFromBool((x >= wide / 2) != (y < high / 2))]);
    return out.toOwnedSlice(a);
}

fn bytesOf(comptime value: anytype) *const [@sizeOf(@TypeOf(value))]u8 {
    return @ptrCast(&value);
}

/// One color in all of a BC7 block.
fn bc7(comptime c: [4]u8) *const [16]u8 {
    return bytesOf(comptime made: {
        var x: u128 = 1 << 6;
        for (c, 0..) |v, i| for (0..2) |end| {
            x |= @as(u128, v >> 1) << (7 + i * 14 + end * 7);
        };
        // Its lowest bit, which all four have
        break :made x | (@as(u128, @as(u2, c[3] & 1) * 3) << 63);
    });
}

const Case = struct { root.Format, [2][]const u8, Viewing.Halves };

const cases = [_]Case{
    .{ .r8g8b8a8_unorm, .{ &.{ 255, 0, 0, 255 }, &.{ 0, 128, 64, 64 } }, colors },
    .{ .r8g8b8a8_srgb, .{ &.{ 255, 0, 0, 255 }, &.{ 0, 128, 64, 64 } }, colors },
    .{ .b8g8r8a8_unorm, .{ &.{ 0, 0, 255, 255 }, &.{ 64, 128, 0, 255 } }, colors },
    .{ .a2b10g10r10_unorm, .{ bytesOf(@as(u32, 0xC00003FF)), bytesOf(@as(u32, 0xC0000000 | (257 << 20) | (514 << 10))) }, colors },
    .{ .a2r10g10b10_unorm, .{ bytesOf(@as(u32, 0xFFF00000)), bytesOf(@as(u32, 0xC0000000 | (514 << 10) | 257)) }, colors },
    .{ .r5g6b5_unorm, .{ bytesOf(@as(u16, 0xF800)), bytesOf(@as(u16, 0x07E0)) }, .{ colors[0], .{ 0, 255, 0, 255 } } },
    .{ .b5g6r5_unorm, .{ bytesOf(@as(u16, 0x001F)), bytesOf(@as(u16, 0x07E0)) }, .{ colors[0], .{ 0, 255, 0, 255 } } },
    .{ .a1r5g5b5_unorm, .{ bytesOf(@as(u16, 0xFC00)), bytesOf(@as(u16, 0x83E0)) }, .{ colors[0], .{ 0, 255, 0, 255 } } },
    .{ .r5g5b5a1_unorm, .{ bytesOf(@as(u16, 0xF801)), bytesOf(@as(u16, 0x07C1)) }, .{ colors[0], .{ 0, 255, 0, 255 } } },
    .{ .r4g4b4a4_unorm, .{ bytesOf(@as(u16, 0xF00F)), bytesOf(@as(u16, 0x0F0F)) }, .{ colors[0], .{ 0, 255, 0, 255 } } },
    .{ .r8_unorm, .{ &.{0x40}, &.{0xC0} }, greys },
    .{ .r8_srgb, .{ &.{0x40}, &.{0xC0} }, greys },
    .{ .bc1_rgba_unorm, .{ &.{ 0, 0xF8, 0, 0xF8, 0, 0, 0, 0 }, &.{ 0xE0, 7, 0xE0, 7, 0, 0, 0, 0 } }, .{ colors[0], .{ 0, 255, 0, 255 } } },
    .{ .bc3_srgb, .{ &.{ 255, 255, 0, 0, 0, 0, 0, 0, 0, 0xF8, 0, 0xF8, 0, 0, 0, 0 }, &.{ 255, 255, 0, 0, 0, 0, 0, 0, 0xE0, 7, 0xE0, 7, 0, 0, 0, 0 } }, .{ colors[0], .{ 0, 255, 0, 255 } } },
    .{ .bc4_unorm, .{ &.{ 0x40, 0x40, 0, 0, 0, 0, 0, 0 }, &.{ 0xC0, 0xC0, 0, 0, 0, 0, 0, 0 } }, greys },
    .{ .bc7_unorm, .{ bc7(.{ 255, 1, 1, 255 }), bc7(.{ 1, 129, 65, 255 }) }, colors },
    .{ .r32_sfloat, .{ bytesOf(@as(f32, 0.25)), bytesOf(@as(f32, 0.5)) }, ends },
    .{ .r32_uint, .{ bytesOf(@as(u32, 7)), bytesOf(@as(u32, 70000)) }, ends },
    .{ .d16_unorm, .{ bytesOf(@as(u16, 0x1000)), bytesOf(@as(u16, 0x1800)) }, ends },
    .{ .d32_sfloat, .{ bytesOf(@as(f32, 0.25)), bytesOf(@as(f32, 0.5)) }, ends },
};

fn lookAt(m: *Made, c: *const Case) !void {
    const format, const values, const want = c.*;
    errdefer std.debug.print("{t}\n", .{format});
    const theirs: Vk.VkFormat = @fromBackingInt(@bitCast(format.toVulkan().?));
    if (!m.d.canSample(theirs)) return;
    const pixels = try halvesOf(format, values);
    defer a.free(pixels);
    var part: [1]Vk.VkBufferImageCopy = .{.{ .imageSubresource = .{ .layerCount = 1 }, .imageExtent = .{ .width = 256, .height = 128, .depth = 1 } }};
    const i = try m.image(theirs, whatOf(format), pixels, &part);
    defer m.free(i);
    try m.look(i, whatOf(format), .{ .source = 0, .want = want, .is_data = std.meta.eql(want, ends) });
}

test "a Vulkan game's textures, solid, with depths and whole numbers stretched" {
    var game: Game = try .createOrSkip(.vulkan);
    defer game.destroy();
    var m: Made = try .init(&game);
    defer m.deinit();
    for (&cases) |*c| try lookAt(&m, c);
}

test "a Vulkan game's textures of every format, shared, with the bytes they had" {
    var game: Game = try .createOrSkip(.vulkan);
    defer game.destroy();
    var m: Made = try .init(&game);
    defer m.deinit();
    for (std.enums.values(root.Format)) |format| {
        const number = format.toVulkan() orelse continue;
        const theirs: Vk.VkFormat = @fromBackingInt(@bitCast(number));
        if (!m.d.canSample(theirs)) continue;
        errdefer std.debug.print("{t}\n", .{format});
        const what: root.Texture.What = .{ .format = number, .width = 20, .height = 12, .levels = 1 };
        const bytes = try a.alloc(u8, root.Rows.of(format, 20, 12, 0).bytes());
        defer a.free(bytes);
        // No float of these is one a copy could change
        for (bytes, 0..) |*b, i| b.* = @intCast((i * 7) % 61);
        var part: [1]Vk.VkBufferImageCopy = .{.{ .imageSubresource = .{ .layerCount = 1 }, .imageExtent = .{ .width = 20, .height = 12, .depth = 1 } }};
        const i = try m.image(theirs, what, bytes, &part);
        defer m.free(i);
        const got = try m.read(i, what, .{}, true);
        defer a.free(got.pixels);
        try testing.expectEqual([2]u32{ 20, 12 }, [2]u32{ got.width, got.height });
        // Direct3D only has it with red and blue the other way round
        if (format == .a2r10g10b10_unorm) for (std.mem.bytesAsSlice(u32, bytes)) |*x| {
            x.* = (x.* & 0xC00FFC00) | ((x.* >> 20) & 0x3FF) | ((x.* & 0x3FF) << 20);
        };
        // Its bytes are others if it's converted to a bigger one
        if (got.format.block().?.bytes == format.block().?.bytes) try testing.expectEqualSlices(u8, bytes, got.pixels);
    }
}

test "a Vulkan game's texture that's too long for D3D11 shows smaller" {
    var game: Game = try .createOrSkip(.vulkan);
    defer game.destroy();
    var m: Made = try .init(&game);
    defer m.deinit();
    const wide = 20480;
    const high = 1024;
    const bytes = try a.alloc([16]u8, wide / 4 * high / 4);
    defer a.free(bytes);
    // Its halves meet inside a tile
    for (bytes, 0..) |*to, n| to.* = if (n % (wide / 4) < wide / 8) bc7(colors[0]).* else bc7(colors[1]).*;
    const format: Vk.VkFormat = .VK_FORMAT_BC7_UNORM_BLOCK;
    const what: root.Texture.What = .{ .format = root.Format.bc7_unorm.toVulkan().?, .width = wide, .height = high, .levels = 1 };
    var parts = [_]Vk.VkBufferImageCopy{.{ .imageSubresource = .{ .layerCount = 1 }, .imageExtent = .{ .width = wide, .height = high, .depth = 1 } }};
    const i = try m.image(format, what, std.mem.sliceAsBytes(bytes), &parts);
    defer m.free(i);
    const whole = try m.copied(i, what, .{}, true);
    defer whole.release();
    var one = [_]*Shared{whole};
    try m.v.views.reader.shrink(a, &one, 512);
    try testing.expect(one[0] != whole);
    defer one[0].release();
    const got = try m.v.views.read(a, one[0]);
    defer a.free(got.pixels);
    try testing.expectEqual([2]u32{ 512, 25 }, [2]u32{ got.width, got.height });
    for (0..25) |y| for (0..512) |x| if (x != 255 and x != 256) {
        errdefer std.debug.print("at {d}, {d}\n", .{ x, y });
        try Viewing.close(colors[@intFromBool(x > 256)], got.pixels[(y * 512 + x) * 4 ..][0..4].*);
    };
}

test "a level, a layer and a slice of a Vulkan game's textures" {
    var game: Game = try .createOrSkip(.vulkan);
    defer game.destroy();
    var m: Made = try .init(&game);
    defer m.deinit();
    const format: Vk.VkFormat = .VK_FORMAT_R8G8B8A8_UNORM;
    const number = root.Format.r8g8b8a8_unorm.toVulkan().?;
    var bytes: [8 * 8 * 4 * 6]u8 = undefined;
    for (std.mem.bytesAsSlice(u32, &bytes), 0..) |*x, i| x.* = @intCast(i);

    const flat: root.Texture.What = .{ .format = number, .width = 8, .height = 8, .levels = 2, .layers = 2 };
    var parts: [4]Vk.VkBufferImageCopy = undefined;
    for (&parts, 0..) |*p, i| {
        const level: u32 = @intCast(i / 2);
        const side = @as(u32, 8) >> @intCast(level);
        p.* = .{ .bufferOffset = i * 8 * 8 * 4, .imageSubresource = .{ .mipLevel = level, .baseArrayLayer = @intCast(i % 2), .layerCount = 1 }, .imageExtent = .{ .width = side, .height = side, .depth = 1 } };
    }
    const layered = try m.image(format, flat, &bytes, &parts);
    defer m.free(layered);
    for (0..4) |i| {
        const got = try m.read(layered, flat, .{ .level = .{ .at = @intCast(i / 2) }, .layer = @intCast(i % 2) }, true);
        defer a.free(got.pixels);
        try testing.expectEqual(@as(usize, if (i < 2) 256 else 64), got.pixels.len);
        try testing.expectEqualSlices(u8, bytes[i * 256 ..][0..got.pixels.len], got.pixels);
    }

    const deep: root.Texture.What = .{ .format = number, .width = 8, .height = 8, .levels = 1, .depth = 3, .is_2d = false };
    var whole: [1]Vk.VkBufferImageCopy = .{.{ .imageSubresource = .{ .layerCount = 1 }, .imageExtent = .{ .width = 8, .height = 8, .depth = 3 } }};
    const solid = try m.image(format, deep, &bytes, &whole);
    defer m.free(solid);
    for (0..4) |z| {
        const got = try m.read(solid, deep, .{ .layer = @intCast(z) }, true);
        defer a.free(got.pixels);
        // The last's the nearest to one past it
        try testing.expectEqualSlices(u8, bytes[(if (z < 3) z else 2) * 256 ..][0..256], got.pixels);
    }
}

/// Four samples a pixel, with `values` in its left and right halves.
fn sampled(m: *Made, format: Vk.VkFormat, values: [2]Vk.VkClearValue) !Image {
    const d = m.d;
    const is_color = vulkan.aspectsOf(format) == vulkan.color;
    const i = try d.makeImage(&.{
        .imageType = .VK_IMAGE_TYPE_2D,
        .format = format,
        .extent = .{ .width = 256, .height = 128, .depth = 1 },
        .mipLevels = 1,
        .arrayLayers = 1,
        .samples = .{ .VK_SAMPLE_COUNT_4_BIT = true },
        .usage = .{ .VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT = is_color, .VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT = !is_color, .VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true },
    });
    errdefer i.deinit(d);
    const c = try d.takeCommands();
    const general: Vk.VkImageLayout = .VK_IMAGE_LAYOUT_GENERAL;
    const range: Vk.VkImageSubresourceRange = .{ .aspectMask = vulkan.allAspectsOf(format), .levelCount = 1, .layerCount = 1 };
    d.moveOf(c.buffer, i.image, range, .VK_IMAGE_LAYOUT_UNDEFINED, general);
    for (values, 0..) |value, half| {
        var into: Vk.VkRenderingAttachmentInfo = .{ .imageView = i.view, .imageLayout = general, .loadOp = .VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = .VK_ATTACHMENT_STORE_OP_STORE, .clearValue = value };
        var info: Vk.VkRenderingInfo = .{ .renderArea = .{ .offset = .{ .x = @intCast(half * 128) }, .extent = .{ .width = 128, .height = 128 } }, .layerCount = 1 };
        if (is_color) {
            info.colorAttachmentCount = 1;
            info.pColorAttachments = &into;
        } else info.pDepthAttachment = &into;
        d.fns.vkCmdBeginRenderingKHR(c.buffer, &info);
        d.fns.vkCmdEndRenderingKHR(c.buffer);
        d.settleIn(c.buffer);
    }
    d.moveOf(c.buffer, i.image, range, general, shown);
    _ = try d.submit(c, &.{});
    return i;
}

test "a Vulkan game's multisampled textures, and depths" {
    var game = try gameWith(&(V.sharing ++ V.rendering));
    defer game.destroy();
    var m: Made = try .init(&game);
    defer m.deinit();
    if (!m.d.fns.has(.vkCmdBeginRenderingKHR)) return error.SkipZigTest;
    const painted = [2]Vk.VkClearValue{ .{ .color = .{ .float32 = .{ 1, 0, 0, 1 } } }, .{ .color = .{ .float32 = .{ 0, 128.0 / 255.0, 64.0 / 255.0, 1 } } } };
    const depths = [2]Vk.VkClearValue{ .{ .depthStencil = .{ .depth = 0.25 } }, .{ .depthStencil = .{ .depth = 0.5 } } };
    for ([_]struct { Vk.VkFormat, [2]Vk.VkClearValue, Viewing.Halves, ?[2][]const u8 }{
        .{ .VK_FORMAT_R8G8B8A8_UNORM, painted, colors, null },
        // Resolved, then converted
        .{ .VK_FORMAT_A2R10G10B10_UNORM_PACK32, painted, colors, null },
        .{ .VK_FORMAT_D32_SFLOAT, depths, ends, .{ bytesOf(@as(f32, 0.25)), bytesOf(@as(f32, 0.5)) } },
        .{ .VK_FORMAT_D32_SFLOAT_S8_UINT, depths, ends, .{ bytesOf(@as(f32, 0.25)), bytesOf(@as(f32, 0.5)) } },
        .{ .VK_FORMAT_D24_UNORM_S8_UINT, depths, ends, null },
        .{ .VK_FORMAT_D16_UNORM, depths, ends, null },
    }) |c| {
        errdefer std.debug.print("{t}\n", .{c[0]});
        const can = m.d.featuresOf(c[0]);
        if (!can.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT and !can.VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT) continue;
        const i = try sampled(&m, c[0], c[1]);
        defer m.free(i);
        const what: root.Texture.What = .{ .format = @bitCast(@backingInt(c[0])), .width = 256, .height = 128, .levels = 1, .samples = 4 };
        try m.look(i, what, .{ .source = 0, .want = c[2], .is_data = std.meta.eql(c[2], ends), .exact = c[3] });
    }
}

test "a Vulkan game that was there before us has its frames and textures go through memory" {
    var game = try gameWith(&.{});
    defer game.destroy();
    var m: Made = try .init(&game);
    defer m.deinit();
    for (&cases) |*c| try lookAt(&m, c);
    var bytes: [8 * 8 * 4]u8 = @splat(5);
    const what: root.Texture.What = .{ .format = root.Format.r8g8b8a8_unorm.toVulkan().?, .width = 8, .height = 8, .levels = 1 };
    var part: [1]Vk.VkBufferImageCopy = .{.{ .imageSubresource = .{ .layerCount = 1 }, .imageExtent = .{ .width = 8, .height = 8, .depth = 1 } }};
    const i = try m.image(.VK_FORMAT_R8G8B8A8_UNORM, what, &bytes, &part);
    defer m.free(i);
    const got = try m.read(i, what, .{}, false);
    defer a.free(got.pixels);
    try testing.expectEqualSlices(u8, &bytes, got.pixels);

    const x = try m.v.views.view(.frame, 0);
    defer x.release();
    var last: ?u32 = null;
    for ([_][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 } }) |color| {
        m.v.color = color;
        for (0..8) |_| {
            const s = try m.v.next(x, last);
            last = s.number;
            s.release();
        }
        const s = try m.v.next(x, last);
        defer s.release();
        try testing.expectEqual(0, s.handle);
        for (try m.v.shown(x, s, .{})) |is| try Viewing.close(.{ @intFromFloat(color[0] * 255), @intFromFloat(color[1] * 255), 0, 255 }, is);
    }
}

test "what a Vulkan game's commands copy into isn't used again till they're over" {
    var game: Game = try .createOrSkip(.vulkan);
    defer game.destroy();
    var m: Made = try .init(&game);
    defer m.deinit();
    const d = m.d;
    var bytes: [8 * 8 * 4]u8 = @splat(9);
    const what: root.Texture.What = .{ .format = root.Format.r8g8b8a8_unorm.toVulkan().?, .width = 8, .height = 8, .levels = 1 };
    var part: [1]Vk.VkBufferImageCopy = .{.{ .imageSubresource = .{ .layerCount = 1 }, .imageExtent = .{ .width = 8, .height = 8, .depth = 1 } }};
    const i = try m.image(.VK_FORMAT_R8G8B8A8_UNORM, what, &bytes, &part);
    defer m.free(i);
    var why: root.Unsupported = .empty;
    const c = try d.takeCommands();
    const x = try d.share(c.buffer, textureOf(i, what), .{}, null, &why);
    // Over the same one, which its list has too
    try testing.expectEqual(x, try d.share(c.buffer, textureOf(i, what), .{}, x, &why));
    x.retain();
    _ = try d.submit(c, &.{});
    d.shares.sent(x, try d.send(&.{}));
    try testing.expect(d.settle());
    try d.step();
    try testing.expect(x.isReady());
    x.release();
    const other = try d.share(null, textureOf(i, what), .{}, null, &why);
    try testing.expect(other != x);
    d.shares.sent(other, try d.send(&.{}));
    try testing.expect(d.settle());
    try d.step();
    x.release();
    const again = try d.share(null, textureOf(i, what), .{}, null, &why);
    try testing.expectEqual(x, again);
    again.release();
    other.release();
    // It's never sent, so it isn't waited for
    try testing.expectEqual(d.sent + 1, try d.mark());
}
