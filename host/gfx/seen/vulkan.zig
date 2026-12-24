//! What a game makes and draws with in Vulkan. A shader is known by its pipeline, or for shader objects by itself.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const Heard = @import("host_hook").Heard;
const gfx = @import("../root.zig");
const Resources = @import("Resources.zig");
const Group = @import("Group.zig").Group;
const W = @import("wraith").Wraith;

const Recorder = @This();

seen: *Resources,

/// The device last looked at.
known: usize = 0,

makes: Makes = .{},
uses: Uses = .{},

/// What the game's shader modules are of, as pipelines are only given those.
modules_lock: os.sync.Mutex = .{},

modules: std.hash_map.Auto(u64, Resources.Hashed) = .empty,

const Makes = Group(*Recorder, .{
    .vkCreateImage = Of("vkCreateImage", madeImage),
    .vkDestroyImage = Of("vkDestroyImage", goneImage),
    .vkCreateShaderModule = Of("vkCreateShaderModule", madeModule),
    .vkDestroyShaderModule = Of("vkDestroyShaderModule", goneModule),
    .vkCreateGraphicsPipelines = Of("vkCreateGraphicsPipelines", madeGraphics),
    .vkCreateComputePipelines = Of("vkCreateComputePipelines", madeCompute),
    .vkCreateRayTracingPipelinesKHR = Of("vkCreateRayTracingPipelinesKHR", madeRayTracing),
    .vkDestroyPipeline = Of("vkDestroyPipeline", gonePipeline),
    .vkCreateShadersEXT = Of("vkCreateShadersEXT", madeShaders),
    .vkDestroyShaderEXT = Of("vkDestroyShaderEXT", gonePipeline),
});

const Uses = Group(*Recorder, .{
    .vkCmdBindPipeline = Of("vkCmdBindPipeline", boundPipeline),
    .vkCmdBindShadersEXT = Of("vkCmdBindShadersEXT", boundShaders),
    .vkCmdCopyBufferToImage = Of("vkCmdCopyBufferToImage", copiedToThird),
    .vkCmdCopyBufferToImage2 = Of("vkCmdCopyBufferToImage2", copied),
    .vkCmdCopyImage = Of("vkCmdCopyImage", copiedToFourth),
    .vkCmdCopyImage2 = Of("vkCmdCopyImage2", copied),
    .vkCmdBlitImage = Of("vkCmdBlitImage", copiedToFourth),
    .vkCmdBlitImage2 = Of("vkCmdBlitImage2", copied),
    .vkCmdDraw = Of("vkCmdDraw", drew),
    .vkCmdDrawIndexed = Of("vkCmdDrawIndexed", drew),
    .vkCmdDrawIndirect = Of("vkCmdDrawIndirect", drew),
    .vkCmdDrawIndexedIndirect = Of("vkCmdDrawIndexedIndirect", drew),
    .vkCmdDrawIndirectCount = Of("vkCmdDrawIndirectCount", drew),
    .vkCmdDrawIndexedIndirectCount = Of("vkCmdDrawIndexedIndirectCount", drew),
    .vkCmdDrawIndirectByteCountEXT = Of("vkCmdDrawIndirectByteCountEXT", drew),
    .vkCmdDrawMultiEXT = Of("vkCmdDrawMultiEXT", drew),
    .vkCmdDrawMultiIndexedEXT = Of("vkCmdDrawMultiIndexedEXT", drew),
    .vkCmdDrawMeshTasksEXT = Of("vkCmdDrawMeshTasksEXT", drew),
    .vkCmdDrawMeshTasksIndirectEXT = Of("vkCmdDrawMeshTasksIndirectEXT", drew),
    .vkCmdDrawMeshTasksIndirectCountEXT = Of("vkCmdDrawMeshTasksIndirectCountEXT", drew),
    .vkCmdDrawMeshTasksNV = Of("vkCmdDrawMeshTasksNV", drew),
    .vkCmdDispatch = Of("vkCmdDispatch", dispatched),
    .vkCmdDispatchIndirect = Of("vkCmdDispatchIndirect", dispatched),
    .vkCmdDispatchBase = Of("vkCmdDispatchBase", dispatched),
    .vkCmdTraceRaysKHR = Of("vkCmdTraceRaysKHR", dispatched),
    .vkCmdTraceRaysIndirectKHR = Of("vkCmdTraceRaysIndirectKHR", dispatched),
});

/// What every device has, so ours can tell where the driver's are.
pub const always = [_][:0]const u8{
    "vkCreateImage",            "vkDestroyImage",         "vkCreateShaderModule",  "vkDestroyShaderModule", "vkCreateGraphicsPipelines", "vkCreateComputePipelines", "vkDestroyPipeline",
    "vkCmdBindPipeline",        "vkCmdCopyBufferToImage", "vkCmdCopyImage",        "vkCmdBlitImage",        "vkCmdDraw",                 "vkCmdDrawIndexed",         "vkCmdDrawIndirect",
    "vkCmdDrawIndexedIndirect", "vkCmdDispatch",          "vkCmdDispatchIndirect",
};

/// What only some have, and the names it had before it was in Vulkan itself.
const sometimes = .{
    .{ "vkCreateRayTracingPipelinesKHR", .{} },
    .{ "vkCreateShadersEXT", .{} },
    .{ "vkDestroyShaderEXT", .{} },
    .{ "vkCmdBindShadersEXT", .{} },
    .{ "vkCmdCopyBufferToImage2", .{"vkCmdCopyBufferToImage2KHR"} },
    .{ "vkCmdCopyImage2", .{"vkCmdCopyImage2KHR"} },
    .{ "vkCmdBlitImage2", .{"vkCmdBlitImage2KHR"} },
    .{ "vkCmdDrawIndirectCount", .{ "vkCmdDrawIndirectCountKHR", "vkCmdDrawIndirectCountAMD" } },
    .{ "vkCmdDrawIndexedIndirectCount", .{ "vkCmdDrawIndexedIndirectCountKHR", "vkCmdDrawIndexedIndirectCountAMD" } },
    .{ "vkCmdDrawIndirectByteCountEXT", .{} },
    .{ "vkCmdDrawMultiEXT", .{} },
    .{ "vkCmdDrawMultiIndexedEXT", .{} },
    .{ "vkCmdDrawMeshTasksEXT", .{} },
    .{ "vkCmdDrawMeshTasksIndirectEXT", .{} },
    .{ "vkCmdDrawMeshTasksIndirectCountEXT", .{} },
    .{ "vkCmdDrawMeshTasksNV", .{} },
    .{ "vkCmdDispatchBase", .{"vkCmdDispatchBaseKHR"} },
    .{ "vkCmdTraceRaysKHR", .{} },
    .{ "vkCmdTraceRaysIndirectKHR", .{} },
};

fn Of(comptime name: []const u8, comptime heard: anytype) type {
    return Heard(name, *Recorder, @typeInfo(@FieldType(Vk.Device, name)).pointer.child, heard);
}

/// Where a driver's `always` are. 0 for missing ones.
pub fn watchDriver(r: *Recorder, at: *const [always.len]usize) void {
    inline for (always, at) |name, address| r.find(name, address);
    r.makes.enter(r);
}

fn find(r: *Recorder, comptime name: []const u8, address: usize) void {
    if (comptime Makes.has(name)) r.makes.find(r, name, address) else r.uses.find(r, name, address);
}

/// Records what `device`, the game's, makes from here on with what only some have. Any thread.
pub fn watch(r: *Recorder, device: Vk.VkDevice) void {
    inline for (sometimes) |one| {
        r.find(one[0], @intFromPtr(Vk.vkGetDeviceProcAddr(device, one[0])));
        inline for (one[1]) |older| r.find(one[0], @intFromPtr(Vk.vkGetDeviceProcAddr(device, older)));
    }
    r.makes.enter(r);
}

/// Each frame of `device`'s.
pub fn step(r: *Recorder, device: Vk.VkDevice) void {
    if (r.known != @backingInt(device)) r.watch(device);
    r.known = @backingInt(device);
    if (Resources.counting.load(.monotonic)) r.uses.enter(r) else _ = r.uses.leave();
}

/// False if a call never left, and then nothing's freed.
pub fn close(r: *Recorder) bool {
    const uses = r.uses.close();
    if (!r.makes.close() or !uses) return false;
    r.modules.deinit(r.seen.a);
    return true;
}

fn handleOf(object: anytype) u64 {
    return @intCast(@backingInt(object));
}

fn slice(comptime T: type, first: ?*T, count: u32) []const T {
    return if (first) |p| @as([*]const T, @ptrCast(p))[0..count] else &.{};
}

/// The one of `T`'s type in what follows a struct.
fn chained(comptime T: type, first: ?*anyopaque) ?*const T {
    const kind = (T{}).sType;
    var next: ?*const Vk.VkBaseInStructure = @ptrCast(@alignCast(first));
    while (next) |one| : (next = one.pNext) if (one.sType == kind) return @ptrCast(@alignCast(one));
    return null;
}

// Images

fn madeImage(r: *Recorder, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or Resources.isOurs()) return;
    const info = a[1].?;
    r.seen.madeTexture(.{
        .handle = handleOf(a[3].?.*),
        .shape = switch (info.imageType) {
            .VK_IMAGE_TYPE_1D => .line,
            .VK_IMAGE_TYPE_3D => .volume,
            else => if (info.flags.VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) .cube else .flat,
        },
        .size = .{ .width = info.extent.width, .height = info.extent.height },
        .depth = info.extent.depth,
        .layers = info.arrayLayers,
        .levels = info.mipLevels,
        .format = gfx.nameOf(info.format, "VK_FORMAT_"),
        .target = info.usage.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT or info.usage.VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT,
    });
}

fn goneImage(r: *Recorder, a: anytype, _: void) void {
    r.seen.goneTexture(handleOf(a[1]));
}

/// `vkCmdCopyBufferToImage`'s third is where it goes.
fn copiedToThird(r: *Recorder, a: anytype, _: void) void {
    r.seen.wroteTexture(handleOf(a[2]));
}

fn copiedToFourth(r: *Recorder, a: anytype, _: void) void {
    r.seen.wroteTexture(handleOf(a[3]));
}

fn copied(r: *Recorder, a: anytype, _: void) void {
    if (a[1]) |info| r.seen.wroteTexture(handleOf(info.dstImage));
}

// Shaders

fn codeOf(r: *Recorder, info: *const Vk.VkShaderModuleCreateInfo) Resources.Hashed {
    const start = info.pCode orelse return .{};
    return r.seen.hashed(@as([*]const u8, @ptrCast(start))[0..info.codeSize]);
}

fn madeModule(r: *Recorder, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or Resources.isOurs()) return;
    const code = r.codeOf(a[1].?);
    r.modules_lock.lock();
    defer r.modules_lock.unlock();
    r.modules.put(r.seen.a, handleOf(a[3].?.*), code) catch {};
}

fn goneModule(r: *Recorder, a: anytype, _: void) void {
    r.modules_lock.lock();
    defer r.modules_lock.unlock();
    _ = r.modules.remove(handleOf(a[1]));
}

fn stageOf(bits: Vk.VkShaderStageFlags) ?W.ShaderStage {
    if (bits.VK_SHADER_STAGE_VERTEX_BIT) return .vertex;
    if (bits.VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT) return .hull;
    if (bits.VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT) return .domain;
    if (bits.VK_SHADER_STAGE_GEOMETRY_BIT) return .geometry;
    if (bits.VK_SHADER_STAGE_FRAGMENT_BIT) return .pixel;
    if (bits.VK_SHADER_STAGE_COMPUTE_BIT) return .compute;
    if (bits.VK_SHADER_STAGE_TASK_BIT_EXT) return .amplification;
    if (bits.VK_SHADER_STAGE_MESH_BIT_EXT) return .mesh;
    return null;
}

/// A stage's module, or its code if that's given instead.
fn partOf(r: *Recorder, stage: *const Vk.VkPipelineShaderStageCreateInfo) Resources.Part {
    const handle = handleOf(stage.module);
    const code: Resources.Hashed = if (handle == 0) (if (chained(Vk.VkShaderModuleCreateInfo, stage.pNext)) |info| r.codeOf(info) else .{}) else blk: {
        r.modules_lock.lock();
        defer r.modules_lock.unlock();
        break :blk r.modules.get(handle) orelse .{};
    };
    return .{ .stage = stageOf(stage.stage), .code = code };
}

/// Every kind of stage a pipeline that draws can have.
const max_stages = 8;

fn madeGraphics(r: *Recorder, a: anytype, result: Vk.VkResult) void {
    if (@backingInt(result) < 0 or Resources.isOurs()) return;
    for (slice(Vk.VkGraphicsPipelineCreateInfo, a[3], a[2]), slice(Vk.VkPipeline, a[5], a[2])) |*info, pipeline| {
        var parts: [max_stages]Resources.Part = undefined;
        const stages = slice(Vk.VkPipelineShaderStageCreateInfo, info.pStages, info.stageCount);
        const n = @min(stages.len, parts.len);
        for (stages[0..n], parts[0..n]) |*stage, *part| part.* = r.partOf(stage);
        const handle = handleOf(pipeline);
        r.seen.madePipeline(handle, parts[0..n]);
        const linked = chained(Vk.VkPipelineLibraryCreateInfoKHR, info.pNext) orelse continue;
        for (slice(Vk.VkPipeline, linked.pLibraries, linked.libraryCount)) |library| r.seen.copyPipeline(handleOf(library), handle);
    }
}

fn madeCompute(r: *Recorder, a: anytype, result: Vk.VkResult) void {
    if (@backingInt(result) < 0 or Resources.isOurs()) return;
    for (slice(Vk.VkComputePipelineCreateInfo, a[3], a[2]), slice(Vk.VkPipeline, a[5], a[2])) |*info, pipeline| r.seen.madePipeline(handleOf(pipeline), &.{r.partOf(&info.stage)});
}

/// All its stages count as one shader.
fn madeRayTracing(r: *Recorder, a: anytype, result: Vk.VkResult) void {
    // One that's deferred isn't made yet, and is only known once it's used
    if (result != .VK_SUCCESS or Resources.isOurs()) return;
    for (slice(Vk.VkRayTracingPipelineCreateInfoKHR, a[4], a[3]), slice(Vk.VkPipeline, a[6], a[3])) |*info, pipeline| {
        var code: Resources.Hashed = .{};
        for (slice(Vk.VkPipelineShaderStageCreateInfo, info.pStages, info.stageCount)) |*stage| code = r.seen.joined(code, r.partOf(stage).code);
        r.seen.madePipeline(handleOf(pipeline), &.{.{ .stage = null, .code = code }});
    }
}

fn gonePipeline(r: *Recorder, a: anytype, _: void) void {
    r.seen.gonePipeline(handleOf(a[1]));
}

fn madeShaders(r: *Recorder, a: anytype, result: Vk.VkResult) void {
    if (@backingInt(result) < 0 or Resources.isOurs()) return;
    for (slice(Vk.VkShaderCreateInfoEXT, a[2], a[1]), slice(Vk.VkShaderEXT, a[4], a[1])) |*info, shader| {
        const code: Resources.Hashed = if (info.pCode) |start| r.seen.hashed(@as([*]const u8, @ptrCast(start))[0..info.codeSize]) else .{};
        r.seen.madePipeline(handleOf(shader), &.{.{ .stage = stageOf(info.stage), .code = code }});
    }
}

// Commands

fn boundPipeline(r: *Recorder, a: anytype, _: void) void {
    if (!Resources.isOurs()) r.seen.usedOldPipeline(handleOf(a[2]), null);
}

fn boundShaders(r: *Recorder, a: anytype, _: void) void {
    if (Resources.isOurs()) return;
    const stages = slice(Vk.VkShaderStageFlags, a[2], a[1]);
    // None unbinds them
    for (slice(Vk.VkShaderEXT, a[3], a[1]), stages) |shader, stage| if (handleOf(shader) != 0) r.seen.usedOldPipeline(handleOf(shader), stageOf(stage));
}

fn drew(r: *Recorder, _: anytype, _: void) void {
    r.seen.drew();
}

fn dispatched(r: *Recorder, _: anytype, _: void) void {
    r.seen.dispatched();
}
