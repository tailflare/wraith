//! What the game made a Vulkan pipeline from, copied to make others like it.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Bindings = @import("Bindings.zig");
const Shaders = @import("../Shaders.zig");
const W = @import("wraith").Wraith;

const Twin = @This();

const log = std.log.scoped(.render);

arena: std.heap.ArenaAllocator,
device: Vk.VkDevice,
info: Vk.VkGraphicsPipelineCreateInfo,

/// Each stage's code, which the pipeline has, as modules are often gone by now.
codes: []const *Shaders.Code = &.{},

/// What's set as it's drawn with instead.
dynamic: []const Vk.VkDynamicState = &.{},

/// What it was made with is gone.
has_no_pass: os.atomic.Value(bool) = .init(false),

has_no_layout: os.atomic.Value(bool) = .init(false),

/// Held as others are made.
lock: os.sync.Mutex = .{},

tried: bool = false,
flat: ?Vk.VkPipeline = null,
bind: Of("vkCmdBindPipeline") = undefined,

/// Null for one that can't be made.
spots: std.ArrayList(struct { key: Key, it: ?Vk.VkPipeline }) = .empty,

/// What it draws into, to tell where. Its layouts don't matter.
pub const Key = struct { place: ?u32, samples: Vk.VkSampleCountFlags, depth: Vk.VkFormat };

const Stage = Vk.VkPipelineShaderStageCreateInfo;

fn none(comptime T: type) T {
    return @fromBackingInt(0);
}

fn Of(comptime name: []const u8) type {
    return @FieldType(Vk.Device, name);
}

fn call(p: *const Twin, comptime name: [:0]const u8) ?Of(name) {
    return @ptrCast(Vk.vkGetDeviceProcAddr(p.device, name));
}

/// Null for one that can't be made again. `codes` are of each of its stages. Free with `destroy`.
pub fn create(a: std.mem.Allocator, device: Vk.VkDevice, info: *const Vk.VkGraphicsPipelineCreateInfo, codes: []const *Shaders.Code) ?*Twin {
    const p = a.create(Twin) catch return null;
    p.* = .{ .arena = .init(a), .device = device, .info = info.* };
    if (p.copy(codes)) return p else |_| p.destroy(a);
    return null;
}

/// Frees those like it, once the game's is done with, as when it's destroyed.
pub fn end(p: *Twin) void {
    p.lock.lock();
    defer p.lock.unlock();
    p.tried = true;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    const free = p.call("vkDestroyPipeline") orelse return;
    if (p.flat) |x| free(p.device, x, null);
    p.flat = null;
    for (p.spots.items) |*x| {
        if (x.it) |it| free(p.device, it, null);
        x.it = null;
    }
}

/// Without `end`, the game can still be drawing with those, so they're left.
pub fn destroy(p: *Twin, a: std.mem.Allocator) void {
    p.arena.deinit();
    a.destroy(p);
}

fn copy(p: *Twin, codes: []const *Shaders.Code) !void {
    const a = p.arena.allocator();
    const i = &p.info;
    if (i.flags.VK_PIPELINE_CREATE_LIBRARY_BIT_KHR) return error.Library;
    i.flags.VK_PIPELINE_CREATE_DERIVATIVE_BIT = false;
    i.flags.VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT = false;
    i.basePipelineHandle = none(Vk.VkPipeline);
    i.basePipelineIndex = -1;
    i.pNext = try chain(a, i.pNext);
    p.codes = try a.dupe(*Shaders.Code, codes);

    const stages = try a.dupe(Stage, slice(Stage, i.pStages, i.stageCount));
    if (stages.len == 0) return error.NoStages;
    i.pStages = &stages[0];
    var has_mesh = false;
    var has_tessellation = false;
    for (stages) |*s| {
        if (s.stage.VK_SHADER_STAGE_MESH_BIT_EXT) has_mesh = true;
        if (s.stage.VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT) has_tessellation = true;
        s.pNext = try chain(a, s.pNext);
        s.pName = (try a.dupeSentinel(u8, std.mem.span(s.pName orelse return error.NoName), 0)).ptr;
        const special = try one(a, Vk.VkSpecializationInfo, s.pSpecializationInfo) orelse continue;
        special.pMapEntries = try list(a, Vk.VkSpecializationMapEntry, special.pMapEntries, special.mapEntryCount);
        special.pData = if (try list(a, u8, @ptrCast(special.pData), special.dataSize)) |data| data else null;
        s.pSpecializationInfo = special;
    }

    // What says it's ignored can point anywhere, so it goes by what's dynamic
    var dynamic: []const Vk.VkDynamicState = &.{};
    if (try state(a, &i.pDynamicState)) |x| {
        x.pDynamicStates = try list(a, Vk.VkDynamicState, x.pDynamicStates, x.dynamicStateCount);
        dynamic = slice(Vk.VkDynamicState, x.pDynamicStates, x.dynamicStateCount);
        p.dynamic = dynamic;
    }
    if (has_mesh or has(dynamic, .VK_DYNAMIC_STATE_VERTEX_INPUT_EXT)) i.pVertexInputState = null;
    if (has_mesh) i.pInputAssemblyState = null;
    if (!has_tessellation) i.pTessellationState = null;
    if (try state(a, &i.pVertexInputState)) |x| {
        x.pVertexBindingDescriptions = try list(a, Vk.VkVertexInputBindingDescription, x.pVertexBindingDescriptions, x.vertexBindingDescriptionCount);
        x.pVertexAttributeDescriptions = try list(a, Vk.VkVertexInputAttributeDescription, x.pVertexAttributeDescriptions, x.vertexAttributeDescriptionCount);
    }
    _ = try state(a, &i.pInputAssemblyState);
    _ = try state(a, &i.pTessellationState);
    if (try state(a, &i.pRasterizationState)) |x| {
        if (x.rasterizerDiscardEnable != 0 and !has(dynamic, .VK_DYNAMIC_STATE_RASTERIZER_DISCARD_ENABLE)) return error.DrawsNothing;
    }
    if (try state(a, &i.pViewportState)) |x| {
        if (has(dynamic, .VK_DYNAMIC_STATE_VIEWPORT) or has(dynamic, .VK_DYNAMIC_STATE_VIEWPORT_WITH_COUNT)) x.pViewports = null;
        if (has(dynamic, .VK_DYNAMIC_STATE_SCISSOR) or has(dynamic, .VK_DYNAMIC_STATE_SCISSOR_WITH_COUNT)) x.pScissors = null;
        x.pViewports = try list(a, Vk.VkViewport, x.pViewports, x.viewportCount);
        x.pScissors = try list(a, Vk.VkRect2D, x.pScissors, x.scissorCount);
    }
    if (try state(a, &i.pMultisampleState)) |x| {
        const samples: u32 = @bitCast(x.rasterizationSamples);
        x.pSampleMask = try list(a, Vk.VkSampleMask, x.pSampleMask, @max(samples, 1) / 33 + 1);
    }
    _ = try state(a, &i.pDepthStencilState);
    if (try state(a, &i.pColorBlendState)) |x| x.pAttachments = try list(a, Vk.VkPipelineColorBlendAttachmentState, x.pAttachments, x.attachmentCount);
}

fn has(dynamic: []const Vk.VkDynamicState, what: Vk.VkDynamicState) bool {
    return std.mem.findScalar(Vk.VkDynamicState, dynamic, what) != null;
}

fn slice(comptime E: type, first: ?*E, count: u32) []E {
    return if (first) |p| @as([*]E, @ptrCast(p))[0..count] else &.{};
}

fn one(a: std.mem.Allocator, comptime E: type, p: ?*E) !?*E {
    const it = p orelse return null;
    const out = try a.create(E);
    out.* = it.*;
    return out;
}

fn list(a: std.mem.Allocator, comptime E: type, first: ?*E, count: usize) !?*E {
    const p = first orelse return null;
    if (count == 0) return null;
    return &(try a.dupe(E, @as([*]const E, @ptrCast(p))[0..count]))[0];
}

/// A copy in place of one of a pipeline's states, with what follows it.
fn state(a: std.mem.Allocator, at: anytype) !@typeInfo(@TypeOf(at)).pointer.child {
    const E = @typeInfo(@typeInfo(@typeInfo(@TypeOf(at)).pointer.child).optional.child).pointer.child;
    const theirs = at.* orelse return null;
    if (!os.memory.isReadable(@intFromPtr(theirs), @sizeOf(E)) or theirs.sType != (E{}).sType) {
        at.* = null;
        return null;
    }
    const out = (try one(a, E, theirs)).?;
    out.pNext = try chain(a, out.pNext);
    at.* = out;
    return out;
}

/// What can follow a struct and has no pointers.
const plain = .{
    Vk.VkPipelineCreateFlags2CreateInfo,
    Vk.VkPipelineRobustnessCreateInfo,
    Vk.VkPipelineShaderStageRequiredSubgroupSizeCreateInfo,
    Vk.VkPipelineTessellationDomainOriginStateCreateInfo,
    Vk.VkPipelineRasterizationConservativeStateCreateInfoEXT,
    Vk.VkPipelineRasterizationStateStreamCreateInfoEXT,
    Vk.VkPipelineRasterizationDepthClipStateCreateInfoEXT,
    Vk.VkPipelineRasterizationLineStateCreateInfo,
    Vk.VkPipelineRasterizationProvokingVertexStateCreateInfoEXT,
    Vk.VkPipelineViewportDepthClipControlCreateInfoEXT,
    Vk.VkPipelineColorBlendAdvancedStateCreateInfoEXT,
    Vk.VkPipelineFragmentShadingRateStateCreateInfoKHR,
};

/// And what has a list, with how many and where.
const listed = .{
    .{ Vk.VkPipelineRenderingCreateInfo, "colorAttachmentCount", "pColorAttachmentFormats" },
    .{ Vk.VkPipelineVertexInputDivisorStateCreateInfo, "vertexBindingDivisorCount", "pVertexBindingDivisors" },
    .{ Vk.VkPipelineDiscardRectangleStateCreateInfoEXT, "discardRectangleCount", "pDiscardRectangles" },
    .{ Vk.VkPipelineColorWriteCreateInfoEXT, "attachmentCount", "pColorWriteEnables" },
};

/// All that follows a struct, copied. Fails on what we don't know.
fn chain(a: std.mem.Allocator, first: ?*anyopaque) error{ OutOfMemory, Unknown }!?*anyopaque {
    const it: *Vk.VkBaseInStructure = @ptrCast(@alignCast(first orelse return null));
    const rest = try chain(a, @ptrCast(@constCast(it.pNext)));
    // Its code is had already, and nothing's to be told of ours
    if (it.sType == (Vk.VkShaderModuleCreateInfo{}).sType or it.sType == (Vk.VkPipelineCreationFeedbackCreateInfo{}).sType) return rest;
    inline for (plain) |E| if (it.sType == (E{}).sType) {
        const out = (try one(a, E, @ptrCast(@alignCast(it)))).?;
        out.pNext = rest;
        if (E == Vk.VkPipelineCreateFlags2CreateInfo) {
            if (out.flags.VK_PIPELINE_CREATE_2_LIBRARY_BIT_KHR) return error.Unknown;
            out.flags.VK_PIPELINE_CREATE_2_DERIVATIVE_BIT = false;
            out.flags.VK_PIPELINE_CREATE_2_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT = false;
        }
        return out;
    };
    inline for (listed) |l| if (it.sType == (l[0]{}).sType) {
        const out = (try one(a, l[0], @ptrCast(@alignCast(it)))).?;
        const E = @typeInfo(@typeInfo(@FieldType(l[0], l[2])).optional.child).pointer.child;
        @field(out, l[2]) = try list(a, E, @field(out, l[2]), @field(out, l[1]));
        out.pNext = rest;
        return out;
    };
    return error.Unknown;
}

/// How many viewports it has, or null if that's set as it's drawn with.
pub fn viewCount(p: *const Twin) ?u32 {
    if (has(p.dynamic, .VK_DYNAMIC_STATE_VIEWPORT_WITH_COUNT)) return null;
    return (p.info.pViewportState orelse return null).viewportCount;
}

/// Its first viewport, or null if that's set as it's drawn with.
pub fn viewport(p: *const Twin) ?Vk.VkViewport {
    return ((p.info.pViewportState orelse return null).pViewports orelse return null).*;
}

/// Null if some of it's only set as it's drawn with.
pub fn stateOf(p: *const Twin) ?W.DrawState {
    for ([_]Vk.VkDynamicState{
        .VK_DYNAMIC_STATE_CULL_MODE,
        .VK_DYNAMIC_STATE_POLYGON_MODE_EXT,
        .VK_DYNAMIC_STATE_DEPTH_TEST_ENABLE,
        .VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE,
        .VK_DYNAMIC_STATE_DEPTH_COMPARE_OP,
        .VK_DYNAMIC_STATE_STENCIL_TEST_ENABLE,
        .VK_DYNAMIC_STATE_COLOR_BLEND_ENABLE_EXT,
    }) |x| if (has(p.dynamic, x)) return null;
    var out: W.DrawState = .{};
    if (p.info.pRasterizationState) |x| {
        out.cull = if (x.cullMode.VK_CULL_MODE_BACK_BIT) .back else if (x.cullMode.VK_CULL_MODE_FRONT_BIT) .front else .none;
        out.wireframe = x.polygonMode == .VK_POLYGON_MODE_LINE;
    }
    if (p.info.pDepthStencilState) |x| {
        const tests = x.depthTestEnable != 0;
        out.depth = if (tests) .from(comparison(x.depthCompareOp)) else .none;
        out.writesDepth = tests and x.depthWriteEnable != 0;
        out.stencil = x.stencilTestEnable != 0;
    }
    if (p.info.pColorBlendState) |x| for (slice(Vk.VkPipelineColorBlendAttachmentState, x.pAttachments, x.attachmentCount)) |part| {
        if (part.blendEnable != 0) out.blends = true;
    };
    return out;
}

fn comparison(f: Vk.VkCompareOp) W.Comparison {
    return switch (f) {
        .VK_COMPARE_OP_NEVER => .never,
        .VK_COMPARE_OP_LESS => .less,
        .VK_COMPARE_OP_EQUAL => .equal,
        .VK_COMPARE_OP_LESS_OR_EQUAL => .lessEqual,
        .VK_COMPARE_OP_GREATER => .greater,
        .VK_COMPARE_OP_NOT_EQUAL => .notEqual,
        .VK_COMPARE_OP_GREATER_OR_EQUAL => .greaterEqual,
        else => .always,
    };
}

/// One like it that's all magenta. Null if it can't be made.
pub fn flatOf(p: *Twin) ?Vk.VkPipeline {
    p.lock.lock();
    defer p.lock.unlock();
    if (p.tried or p.has_no_pass.load(.monotonic) or p.has_no_layout.load(.monotonic)) return p.flat;
    p.tried = true;
    p.bind = p.call("vkCmdBindPipeline") orelse return null;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    p.flat = p.with(p.info, gpu.shaders.spirv.psFlat) catch null;
    return p.flat;
}

/// One like it for `pass` of ours, which `key` tells. It draws 0 and writes no depth, unless it only draws depth.
pub fn spotOf(p: *Twin, key: Key, pass: Vk.VkRenderPass) ?Vk.VkPipeline {
    p.lock.lock();
    defer p.lock.unlock();
    for (p.spots.items) |x| if (std.meta.eql(x.key, key)) return x.it;
    if (p.has_no_layout.load(.monotonic)) return null;
    const a = p.arena.allocator();
    p.spots.ensureUnusedCapacity(a, 1) catch return null;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    const it = p.spotFor(key, pass) catch |err| none_made: {
        log.debug("can't tell where a pipeline draws: {t}", .{err});
        break :none_made null;
    };
    p.spots.appendAssumeCapacity(.{ .key = key, .it = it });
    return it;
}

fn spotFor(p: *Twin, key: Key, pass: Vk.VkRenderPass) !Vk.VkPipeline {
    const Target = Vk.VkPipelineColorBlendAttachmentState;
    var info = p.info;
    info.renderPass = pass;
    info.subpass = 0;
    var targets: [gpu.vulkan.Spots.most_targets]Target = @splat(.{
        .blendEnable = 1,
        .srcColorBlendFactor = .VK_BLEND_FACTOR_ZERO,
        .dstColorBlendFactor = .VK_BLEND_FACTOR_ZERO,
        .srcAlphaBlendFactor = .VK_BLEND_FACTOR_ZERO,
        .dstAlphaBlendFactor = .VK_BLEND_FACTOR_ZERO,
        .colorWriteMask = @bitCast(@as(u32, 15)),
    });
    var blend: Vk.VkPipelineColorBlendStateCreateInfo = .{};
    info.pColorBlendState = &blend;
    const place = key.place orelse return p.with(info, null);
    blend.attachmentCount = place + 1;
    blend.pAttachments = &targets[0];
    var tested: Vk.VkPipelineDepthStencilStateCreateInfo = if (info.pDepthStencilState) |x| x.* else .{};
    tested.depthWriteEnable = 0;
    tested.front.writeMask = 0;
    tested.back.writeMask = 0;
    info.pDepthStencilState = &tested;
    const a = p.arena.child_allocator;
    const left = try a.alloc(Vk.VkDynamicState, p.dynamic.len);
    defer a.free(left);
    var n: u32 = 0;
    for (p.dynamic) |x| if (std.mem.findScalar(Vk.VkDynamicState, &Bindings.replaced, x) == null) {
        left[n] = x;
        n += 1;
    };
    var dynamic: Vk.VkPipelineDynamicStateCreateInfo = .{ .dynamicStateCount = n, .pDynamicStates = if (n != 0) &left[0] else null };
    info.pDynamicState = &dynamic;
    return p.with(info, null);
}

/// One of `given`, with `pixel` if there's one, whose entry is `main`. The caller's.
fn with(p: *Twin, given: Vk.VkGraphicsPipelineCreateInfo, pixel: ?[]const u8) !Vk.VkPipeline {
    const make = p.call("vkCreateGraphicsPipelines") orelse return error.Missing;
    const makeModule = p.call("vkCreateShaderModule") orelse return error.Missing;
    const freeModule = p.call("vkDestroyShaderModule") orelse return error.Missing;
    const most = 8;
    var stages: [most]Stage = undefined;
    var n: usize = 0;
    defer for (stages[0..n]) |s| freeModule(p.device, s.module, null);
    var has_pixel = false;
    const theirs = slice(Stage, p.info.pStages, p.info.stageCount);
    if (theirs.len >= most) return error.TooMany;
    for (theirs, p.codes) |s, code| {
        const is_pixel = s.stage.VK_SHADER_STAGE_FRAGMENT_BIT;
        if (is_pixel) has_pixel = true;
        const ours = if (is_pixel) pixel else null;
        const module = try p.moduleOf(makeModule, ours orelse code.bytes);
        stages[n] = if (ours != null) .{ .stage = s.stage, .pName = "main" } else s;
        stages[n].module = module;
        n += 1;
    }
    if (pixel) |code| if (!has_pixel) {
        stages[n] = .{ .stage = .{ .VK_SHADER_STAGE_FRAGMENT_BIT = true }, .pName = "main", .module = try p.moduleOf(makeModule, code) };
        n += 1;
    };
    var info = given;
    info.pStages = &stages[0];
    info.stageCount = @intCast(n);
    var out: Vk.VkPipeline = undefined;
    if (make(p.device, none(Vk.VkPipelineCache), 1, &info, null, &out) != .VK_SUCCESS) return error.NotMade;
    return out;
}

fn moduleOf(p: *Twin, make: Of("vkCreateShaderModule"), code: []const u8) !Vk.VkShaderModule {
    if (code.len == 0) return error.NoCode;
    // It's read as words
    const a = p.arena.child_allocator;
    const words = try a.alignedAlloc(u8, .of(u32), code.len);
    defer a.free(words);
    @memcpy(words, code);
    var info: Vk.VkShaderModuleCreateInfo = .{ .codeSize = code.len, .pCode = @ptrCast(words.ptr) };
    var out: Vk.VkShaderModule = undefined;
    if (make(p.device, &info, null, &out) != .VK_SUCCESS) return error.NotMade;
    return out;
}
