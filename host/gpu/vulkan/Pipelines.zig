//! The pipelines and shader objects a game's Vulkan devices make, until they're freed.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const hook = @import("host_hook");
const root = @import("../root.zig");
const Program = @import("../Program.zig");
const Shaders = @import("../Shaders.zig");
const Twin = @import("Twin.zig");
const Vulkan = @import("Vulkan.zig");
const W = @import("wraith").Wraith;

const Counter = os.atomic.Value(u32);
const Stage = Program.Stage;
const Pipelines = @This();
const handleOf = Vulkan.handleOf;
const slice = Vulkan.slice;
const chained = Vulkan.chained;

const log = std.log.scoped(.render);

a: std.mem.Allocator,
shaders: Shaders,
makes: Makes = .{},

/// For what follows.
lock: os.sync.RwLock = .{},

all: std.hash_map.Auto(u64, *Pipeline) = .empty,

/// The code of the game's shader modules, as pipelines are only given those.
modules: std.hash_map.Auto(u64, Module) = .empty,

/// Frames shown.
frame: Counter = .init(1),

const Module = struct { device: usize, code: *Shaders.Code };

const Makes = hook.Group(*Pipelines, root.hooking, .{
    .vkCreateShaderModule = Heard("vkCreateShaderModule", madeModule),
    .vkDestroyShaderModule = Around("vkDestroyShaderModule", goneModule),
    .vkCreateGraphicsPipelines = Heard("vkCreateGraphicsPipelines", madeGraphics),
    .vkCreateComputePipelines = Heard("vkCreateComputePipelines", madeCompute),
    .vkCreateRayTracingPipelinesKHR = Heard("vkCreateRayTracingPipelinesKHR", madeRays),
    .vkDestroyPipeline = Around("vkDestroyPipeline", gonePipeline),
    .vkCreateShadersEXT = Heard("vkCreateShadersEXT", madeObjects),
    .vkDestroyShaderEXT = Around("vkDestroyShaderEXT", gonePipeline),
    .vkDestroyRenderPass = Heard("vkDestroyRenderPass", gonePass),
    .vkDestroyPipelineLayout = Heard("vkDestroyPipelineLayout", goneLayout),
});

fn Heard(comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("pipelines " ++ name, *Pipelines, Vulkan.Of(name), heard);
}

fn Around(comptime name: []const u8, comptime around: anytype) type {
    return hook.Around("pipelines " ++ name, *Pipelines, Vulkan.Of(name), around);
}

/// Every kind of stage a pipeline that draws can have.
pub const max_stages = 8;

/// Or a shader object.
pub const Pipeline = struct {
    of: *Pipelines,
    device: usize,

    /// `all`'s, and each command buffer's that has it.
    has: Counter = .init(1),

    it: Program,
    stages: [max_stages]Stage = undefined,

    /// Null if it can't be made again.
    twin: ?*Twin = null,

    pub fn drop(p: *Pipeline) void {
        if (p.has.fetchSub(1, .acq_rel) != 1) return;
        const a = p.of.a;
        if (p.twin) |t| t.destroy(a);
        p.it.dropCode();
        a.destroy(p);
    }

    /// A bit for each target its pixel shader writes. Null if that isn't known.
    pub fn outputs(p: *const Pipeline) ?u8 {
        for (p.it.stages) |s| if (s.stage == .pixel) return (s.code orelse return null).outputs;
        return 0;
    }

    /// A command buffer has it from here.
    pub fn used(p: *Pipeline) void {
        p.it.used(p.of.frame.load(.monotonic));
    }
};

pub fn enter(p: *Pipelines) void {
    p.makes.enter(p);
}

/// Until `enter`, and forgets what it knows.
pub fn leave(p: *Pipelines) void {
    _ = p.makes.leave();
    p.forget(null);
}

/// False if a call never left, and then nothing's freed. After all that has one's gone.
pub fn close(p: *Pipelines) bool {
    if (!p.makes.close()) return false;
    p.forget(null);
    p.all.deinit(p.a);
    p.modules.deinit(p.a);
    p.shaders.deinit();
    return true;
}

/// Those of `device`, which is about to go, or all.
pub fn forget(p: *Pipelines, device: ?usize) void {
    p.lock.lock();
    defer p.lock.unlock();
    var all = p.all.iterator();
    while (all.next()) |e| {
        const x = e.value_ptr.*;
        if (device) |d| if (x.device != d) continue;
        // The game can still be drawing with a flat one, unless its device goes
        if (device != null) if (x.twin) |t| t.end();
        x.drop();
        p.all.removeByPtr(e.key_ptr);
    }
    var modules = p.modules.iterator();
    while (modules.next()) |e| {
        if (device) |d| if (e.value_ptr.device != d) continue;
        e.value_ptr.code.drop();
        p.modules.removeByPtr(e.key_ptr);
    }
}

pub fn watch(p: *Pipelines, device: Vk.VkDevice) void {
    Vulkan.findOn(device, &p.makes, p);
}

/// The caller's to drop.
pub fn find(p: *Pipelines, handle: u64) ?*Pipeline {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    const x = p.all.get(handle) orelse return null;
    _ = x.has.fetchAdd(1, .monotonic);
    return x;
}

/// As `find`, noting one that was made before Wraith came.
pub fn findOld(p: *Pipelines, handle: u64, stage: ?W.ShaderStage) ?*Pipeline {
    if (handle == 0) return null;
    if (p.find(handle)) |x| return x;
    p.add(p.of().known.load(.acquire), handle, &.{.{ .stage = stage, .code = null }}, null) catch return null;
    return p.find(handle);
}

fn of(p: *Pipelines) *Vulkan {
    return @alignCast(@fieldParentPtr("pipelines", p));
}

/// The game's frame is over.
pub fn endFrame(p: *Pipelines) void {
    _ = p.frame.fetchAdd(1, .monotonic);
    if (!root.counting.load(.monotonic)) return;
    p.lock.lockShared();
    defer p.lock.unlockShared();
    Program.endFrames(&p.all);
}

/// Each stage of each, in `a`. Any thread.
pub fn list(p: *Pipelines, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    return Program.listAll(&p.all, a, p.frame.load(.monotonic));
}

/// The stages' code and `twin` are its own from here, and gone if it fails.
fn add(p: *Pipelines, device: usize, handle: u64, stages: []const Stage, twin: ?*Twin) error{OutOfMemory}!void {
    errdefer {
        for (stages) |s| if (s.code) |c| c.drop();
        if (twin) |t| t.destroy(p.a);
    }
    const x = try p.a.create(Pipeline);
    errdefer p.a.destroy(x);
    x.* = .{ .of = p, .device = device, .it = .{ .handle = handle, .state = if (twin) |t| t.stateOf() else null }, .twin = twin };
    @memcpy(x.stages[0..stages.len], stages);
    x.it.stages = x.stages[0..stages.len];
    p.lock.lock();
    defer p.lock.unlock();
    // In place of any with the same handle, whose end was missed
    if (try p.all.fetchPut(p.a, handle, x)) |old| old.value.drop();
}

// Modules

/// The caller's to drop.
fn take(p: *Pipelines, first: ?*const anyopaque, size: usize) ?*Shaders.Code {
    const start = first orelse return null;
    return p.shaders.take(@as([*]const u8, @ptrCast(start))[0..size]) catch null;
}

fn madeModule(p: *Pipelines, a: anytype, result: Vk.VkResult) void {
    if (result != .VK_SUCCESS or root.isOurs()) return;
    const info = a[1].?;
    const code = p.take(info.pCode, info.codeSize) orelse return;
    p.lock.lock();
    defer p.lock.unlock();
    const old = p.modules.fetchPut(p.a, handleOf(a[3].?.*), .{ .device = @backingInt(a[0]), .code = code }) catch return code.drop();
    if (old) |o| o.value.code.drop();
}

fn goneModule(p: *Pipelines, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        p.lock.lock();
        defer p.lock.unlock();
        if (p.modules.fetchRemove(handleOf(a[1]))) |old| old.value.code.drop();
    }
    @call(.auto, original, a);
}

// Pipelines

pub fn stageOf(bits: Vk.VkShaderStageFlags) ?W.ShaderStage {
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

/// Of its module, or what's given instead. The caller's to drop.
fn codeOf(p: *Pipelines, stage: *const Vk.VkPipelineShaderStageCreateInfo) ?*Shaders.Code {
    const handle = handleOf(stage.module);
    if (handle == 0) {
        const info = chained(Vk.VkShaderModuleCreateInfo, stage.pNext) orelse return null;
        return p.take(info.pCode, info.codeSize);
    }
    p.lock.lockShared();
    defer p.lock.unlockShared();
    return (p.modules.get(handle) orelse return null).code.hold();
}

/// Its stages, and the codes of those that have any.
const Parts = struct {
    all: [max_stages]Stage = undefined,
    codes: [max_stages]*Shaders.Code = undefined,
    len: usize = 0,
    known: usize = 0,

    fn add(x: *Parts, one: Stage) void {
        if (x.len == max_stages) {
            if (one.code) |c| c.drop();
            return;
        }
        x.all[x.len] = one;
        x.len += 1;
        if (one.code) |c| {
            x.codes[x.known] = c;
            x.known += 1;
        }
    }
};

fn madeGraphics(p: *Pipelines, a: anytype, result: Vk.VkResult) void {
    if (@backingInt(result) < 0 or root.isOurs()) return;
    for (slice(Vk.VkGraphicsPipelineCreateInfo, a[3], a[2]), slice(Vk.VkPipeline, a[5], a[2])) |*info, pipeline| {
        if (handleOf(pipeline) == 0) continue;
        var parts: Parts = .{};
        for (slice(Vk.VkPipelineShaderStageCreateInfo, info.pStages, info.stageCount)) |*stage| parts.add(.{ .stage = stageOf(stage.stage), .code = p.codeOf(stage) });
        const twin = if (parts.known == info.stageCount) Twin.create(p.a, a[0], info, parts.codes[0..parts.known]) else null;
        if (chained(Vk.VkPipelineLibraryCreateInfoKHR, info.pNext)) |linked| for (slice(Vk.VkPipeline, linked.pLibraries, linked.libraryCount)) |library| {
            const x = p.find(handleOf(library)) orelse continue;
            defer x.drop();
            for (x.it.stages) |s| parts.add(.{ .stage = s.stage, .code = if (s.code) |c| c.hold() else null });
        };
        p.add(@backingInt(a[0]), handleOf(pipeline), parts.all[0..parts.len], twin) catch log.warn("out of memory to follow a pipeline", .{});
    }
}

fn madeCompute(p: *Pipelines, a: anytype, result: Vk.VkResult) void {
    if (@backingInt(result) < 0 or root.isOurs()) return;
    for (slice(Vk.VkComputePipelineCreateInfo, a[3], a[2]), slice(Vk.VkPipeline, a[5], a[2])) |*info, pipeline| {
        if (handleOf(pipeline) == 0) continue;
        p.add(@backingInt(a[0]), handleOf(pipeline), &.{.{ .stage = .compute, .code = p.codeOf(&info.stage) }}, null) catch log.warn("out of memory to follow a pipeline", .{});
    }
}

/// All its stages count as one shader.
fn madeRays(p: *Pipelines, a: anytype, result: Vk.VkResult) void {
    // One that's deferred isn't made yet, and is only known once it's used
    if (result != .VK_SUCCESS or root.isOurs()) return;
    for (slice(Vk.VkRayTracingPipelineCreateInfoKHR, a[4], a[3]), slice(Vk.VkPipeline, a[6], a[3])) |*info, pipeline| p.addRays(a[0], info, pipeline) catch log.warn("out of memory to follow a pipeline", .{});
}

fn addRays(p: *Pipelines, device: Vk.VkDevice, info: *const Vk.VkRayTracingPipelineCreateInfoKHR, pipeline: Vk.VkPipeline) error{OutOfMemory}!void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(p.a);
    for (slice(Vk.VkPipelineShaderStageCreateInfo, info.pStages, info.stageCount)) |*stage| {
        const code = p.codeOf(stage) orelse continue;
        defer code.drop();
        try bytes.appendSlice(p.a, code.bytes);
    }
    const code = if (bytes.items.len != 0) try p.shaders.take(bytes.items) else null;
    try p.add(@backingInt(device), handleOf(pipeline), &.{.{ .stage = null, .code = code }}, null);
}

fn madeObjects(p: *Pipelines, a: anytype, result: Vk.VkResult) void {
    if (@backingInt(result) < 0 or root.isOurs()) return;
    for (slice(Vk.VkShaderCreateInfoEXT, a[2], a[1]), slice(Vk.VkShaderEXT, a[4], a[1])) |*info, shader| {
        if (handleOf(shader) == 0) continue;
        p.add(@backingInt(a[0]), handleOf(shader), &.{.{ .stage = stageOf(info.stage), .code = p.take(info.pCode, info.codeSize) }}, null) catch log.warn("out of memory to follow a shader", .{});
    }
}

/// Known as gone first, as another can have its handle right after.
fn gonePipeline(p: *Pipelines, original: anytype, a: anytype) void {
    if (!root.isOurs()) {
        const old = taken: {
            p.lock.lock();
            defer p.lock.unlock();
            break :taken p.all.fetchRemove(handleOf(a[1]));
        };
        if (old) |o| {
            if (o.value.twin) |t| t.end();
            o.value.drop();
        }
    }
    @call(.auto, original, a);
}

fn gonePass(p: *Pipelines, a: anytype, _: void) void {
    if (!root.isOurs()) p.breakAll("renderPass", "has_no_pass", handleOf(a[1]));
}

fn goneLayout(p: *Pipelines, a: anytype, _: void) void {
    if (!root.isOurs()) p.breakAll("layout", "has_no_layout", handleOf(a[1]));
}

/// Those made with it can't be made again.
fn breakAll(p: *Pipelines, comptime field: []const u8, comptime gone: []const u8, handle: u64) void {
    if (handle == 0) return;
    p.lock.lockShared();
    defer p.lock.unlockShared();
    var all = p.all.valueIterator();
    while (all.next()) |x| if (x.*.twin) |t| if (handleOf(@field(t.info, field)) == handle) @field(t, gone).store(true, .monotonic);
}
