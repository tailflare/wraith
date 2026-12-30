//! What a command buffer has set that adding spots changes, to put it back.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const gpu = @import("lib_gpu");
const Vulkan = @import("Vulkan.zig");

const Bindings = @This();
const Commands = Vk.VkCommandBuffer;
const On = Vk.VkBool32;
const Template = []const Vk.VkDescriptorUpdateTemplateEntry;
const slice = Vulkan.slice;

const most_targets = gpu.vulkan.Spots.most_targets;

/// The states our pipelines have as they're made, where the game's can have them set as it draws.
pub const replaced = [_]Vk.VkDynamicState{
    .VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE,
    .VK_DYNAMIC_STATE_STENCIL_WRITE_MASK,
    .VK_DYNAMIC_STATE_LOGIC_OP_ENABLE_EXT,
    .VK_DYNAMIC_STATE_LOGIC_OP_EXT,
    .VK_DYNAMIC_STATE_COLOR_WRITE_ENABLE_EXT,
    .VK_DYNAMIC_STATE_COLOR_BLEND_ENABLE_EXT,
    .VK_DYNAMIC_STATE_COLOR_BLEND_EQUATION_EXT,
    .VK_DYNAMIC_STATE_COLOR_WRITE_MASK_EXT,
    .VK_DYNAMIC_STATE_COLOR_BLEND_ADVANCED_EXT,
};

/// The list's arena.
a: std.mem.Allocator,

depth: ?On = null,

/// The front's, then the back's.
stencils: [2]?u32 = @splat(null),

logic: ?On = null,
operation: ?Vk.VkLogicOp = null,
writes: []On = &.{},
blends: [most_targets]?On = @splat(null),
equations: [most_targets]?Vk.VkColorBlendEquationEXT = @splat(null),
masks: [most_targets]?Vk.VkColorComponentFlags = @splat(null),
advanced: [most_targets]?Vk.VkColorBlendAdvancedEXT = @splat(null),

/// What computing's given, in order.
given: std.ArrayList(Given) = .empty,

const Given = struct {
    layout: Vk.VkPipelineLayout,
    first: u32,
    what: union(enum) {
        sets: struct { sets: []Vk.VkDescriptorSet, offsets: []u32 },
        pushed: []Vk.VkWriteDescriptorSet,
    },

    /// Whether all it gave is given again by `by`.
    fn isOver(g: *const Given, by: *const Given) bool {
        switch (by.what) {
            .sets => |x| {
                const count = if (g.what == .sets) g.what.sets.sets.len else 1;
                return g.first >= by.first and g.first + count <= by.first + x.sets.len;
            },
            .pushed => |all| {
                if (g.what != .pushed or g.first != by.first or g.what.pushed.len != all.len) return false;
                for (g.what.pushed, all) |*old, *new| if (old.dstBinding != new.dstBinding or old.dstArrayElement != new.dstArrayElement or old.descriptorCount > new.descriptorCount) return false;
                return true;
            },
        }
    }
};

pub fn setsStencils(b: *Bindings, faces: Vk.VkStencilFaceFlags, mask: u32) void {
    if (faces.VK_STENCIL_FACE_FRONT_BIT) b.stencils[0] = mask;
    if (faces.VK_STENCIL_FACE_BACK_BIT) b.stencils[1] = mask;
}

/// `field`'s, of so many targets from `first`.
pub fn setsTargets(b: *Bindings, comptime field: []const u8, first: u32, values: anytype) void {
    for (values, first..) |x, i| if (i < most_targets) {
        @field(b, field)[i] = x;
    };
}

pub fn bindsSets(b: *Bindings, layout: Vk.VkPipelineLayout, first: u32, sets: []const Vk.VkDescriptorSet, offsets: []const u32) error{OutOfMemory}!void {
    try b.give(.{ .layout = layout, .first = first, .what = .{ .sets = .{ .sets = try b.a.dupe(Vk.VkDescriptorSet, sets), .offsets = try b.a.dupe(u32, offsets) } } });
}

pub fn pushes(b: *Bindings, layout: Vk.VkPipelineLayout, set: u32, writes: []const Vk.VkWriteDescriptorSet) error{ OutOfMemory, Unknown }!void {
    const all = try b.a.dupe(Vk.VkWriteDescriptorSet, writes);
    for (all) |*w| {
        w.pImageInfo = try b.copy(w.pImageInfo, if (isImage(w.descriptorType)) w.descriptorCount else 0);
        w.pBufferInfo = try b.copy(w.pBufferInfo, if (isBuffer(w.descriptorType)) w.descriptorCount else 0);
        w.pTexelBufferView = try b.copy(w.pTexelBufferView, if (isTexels(w.descriptorType)) w.descriptorCount else 0);
        const scenes = w.pNext orelse continue;
        w.pNext = null;
        if (w.descriptorType != .VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR) continue;
        const theirs = Vulkan.chained(Vk.VkWriteDescriptorSetAccelerationStructureKHR, scenes) orelse return error.Unknown;
        const out = try b.a.create(Vk.VkWriteDescriptorSetAccelerationStructureKHR);
        out.* = .{ .accelerationStructureCount = theirs.accelerationStructureCount, .pAccelerationStructures = try b.copy(theirs.pAccelerationStructures, theirs.accelerationStructureCount) };
        w.pNext = out;
    }
    try b.give(.{ .layout = layout, .first = set, .what = .{ .pushed = all } });
}

/// As `pushes`, with what `entries` say of `data`.
pub fn pushesBy(b: *Bindings, layout: Vk.VkPipelineLayout, set: u32, entries: Template, data: [*]const u8) error{ OutOfMemory, Unknown }!void {
    const all = try b.a.alloc(Vk.VkWriteDescriptorSet, entries.len);
    for (entries, all) |*e, *w| {
        w.* = .{ .dstBinding = e.dstBinding, .dstArrayElement = e.dstArrayElement, .descriptorCount = e.descriptorCount, .descriptorType = e.descriptorType };
        if (isImage(e.descriptorType)) {
            w.pImageInfo = try b.gather(Vk.VkDescriptorImageInfo, e, data);
        } else if (isBuffer(e.descriptorType)) {
            w.pBufferInfo = try b.gather(Vk.VkDescriptorBufferInfo, e, data);
        } else if (isTexels(e.descriptorType)) {
            w.pTexelBufferView = try b.gather(Vk.VkBufferView, e, data);
        } else if (e.descriptorType == .VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR) {
            const out = try b.a.create(Vk.VkWriteDescriptorSetAccelerationStructureKHR);
            out.* = .{ .accelerationStructureCount = e.descriptorCount, .pAccelerationStructures = try b.gather(Vk.VkAccelerationStructureKHR, e, data) };
            w.pNext = out;
        } else return error.Unknown;
    }
    try b.give(.{ .layout = layout, .first = set, .what = .{ .pushed = all } });
}

fn gather(b: *Bindings, comptime T: type, e: *const Vk.VkDescriptorUpdateTemplateEntry, data: [*]const u8) error{OutOfMemory}!?*T {
    if (e.descriptorCount == 0) return null;
    const out = try b.a.alloc(T, e.descriptorCount);
    for (out, 0..) |*x, i| x.* = std.mem.bytesToValue(T, data[e.offset + i * e.stride ..][0..@sizeOf(T)]);
    return &out[0];
}

fn copy(b: *Bindings, first: anytype, count: u32) error{OutOfMemory}!@TypeOf(first) {
    const E = @typeInfo(@typeInfo(@TypeOf(first)).optional.child).pointer.child;
    const all = slice(E, first, count);
    return if (all.len != 0) &(try b.a.dupe(E, all))[0] else null;
}

fn isImage(kind: Vk.VkDescriptorType) bool {
    return switch (kind) {
        .VK_DESCRIPTOR_TYPE_SAMPLER, .VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, .VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT => true,
        else => false,
    };
}

fn isBuffer(kind: Vk.VkDescriptorType) bool {
    return switch (kind) {
        .VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC, .VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC => true,
        else => false,
    };
}

fn isTexels(kind: Vk.VkDescriptorType) bool {
    return kind == .VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER or kind == .VK_DESCRIPTOR_TYPE_STORAGE_TEXEL_BUFFER;
}

fn give(b: *Bindings, new: Given) error{OutOfMemory}!void {
    var n: usize = 0;
    for (b.given.items) |g| if (!g.isOver(&new)) {
        b.given.items[n] = g;
        n += 1;
    };
    b.given.shrinkRetainingCapacity(n);
    try b.given.append(b.a, new);
}

/// `dynamic` is what the game's pipeline, which is bound again, has set as it draws.
pub fn putBack(b: *Bindings, d: *const gpu.vulkan.Device, c: Commands, dynamic: []const Vk.VkDynamicState) void {
    const f = &d.fns;
    for (dynamic) |state| switch (state) {
        .VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE => if (b.depth) |x| {
            if (f.has(.vkCmdSetDepthWriteEnable)) f.vkCmdSetDepthWriteEnable(c, x) else f.vkCmdSetDepthWriteEnableEXT(c, x);
        },
        .VK_DYNAMIC_STATE_STENCIL_WRITE_MASK => for (b.stencils, [_]Vk.VkStencilFaceFlags{ .{ .VK_STENCIL_FACE_FRONT_BIT = true }, .{ .VK_STENCIL_FACE_BACK_BIT = true } }) |mask, face| {
            if (mask) |x| f.vkCmdSetStencilWriteMask(c, face, x);
        },
        .VK_DYNAMIC_STATE_LOGIC_OP_ENABLE_EXT => if (b.logic) |x| f.vkCmdSetLogicOpEnableEXT(c, x),
        .VK_DYNAMIC_STATE_LOGIC_OP_EXT => if (b.operation) |x| f.vkCmdSetLogicOpEXT(c, x),
        .VK_DYNAMIC_STATE_COLOR_WRITE_ENABLE_EXT => if (b.writes.len != 0) f.vkCmdSetColorWriteEnableEXT(c, @intCast(b.writes.len), &b.writes[0]),
        .VK_DYNAMIC_STATE_COLOR_BLEND_ENABLE_EXT => eachTarget(&b.blends, c, f.vkCmdSetColorBlendEnableEXT),
        .VK_DYNAMIC_STATE_COLOR_BLEND_EQUATION_EXT => eachTarget(&b.equations, c, f.vkCmdSetColorBlendEquationEXT),
        .VK_DYNAMIC_STATE_COLOR_WRITE_MASK_EXT => eachTarget(&b.masks, c, f.vkCmdSetColorWriteMaskEXT),
        .VK_DYNAMIC_STATE_COLOR_BLEND_ADVANCED_EXT => eachTarget(&b.advanced, c, f.vkCmdSetColorBlendAdvancedEXT),
        else => {},
    };
    for (b.given.items) |*g| switch (g.what) {
        .sets => |x| f.vkCmdBindDescriptorSets(c, .VK_PIPELINE_BIND_POINT_COMPUTE, g.layout, g.first, @intCast(x.sets.len), &x.sets[0], @intCast(x.offsets.len), if (x.offsets.len != 0) &x.offsets[0] else null),
        .pushed => |all| {
            const push = if (f.has(.vkCmdPushDescriptorSet)) f.vkCmdPushDescriptorSet else f.vkCmdPushDescriptorSetKHR;
            push(c, .VK_PIPELINE_BIND_POINT_COMPUTE, g.layout, g.first, @intCast(all.len), &all[0]);
        },
    };
}

fn eachTarget(all: anytype, c: Commands, set: anytype) void {
    for (all, 0..) |*one, i| if (one.*) |*x| set(c, @intCast(i), 1, x);
}

const tests = struct {
    const testing = std.testing;

    test "what's given again isn't given twice" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var b: Bindings = .{ .a = arena.allocator() };
        const layout: Vk.VkPipelineLayout = @fromBackingInt(1);
        const sets = [_]Vk.VkDescriptorSet{ @fromBackingInt(2), @fromBackingInt(3) };
        try b.bindsSets(layout, 0, &sets, &.{});
        try b.bindsSets(layout, 1, sets[0..1], &.{4});
        // The first's set 0 is still there
        try testing.expectEqual(2, b.given.items.len);
        const info: Vk.VkDescriptorBufferInfo = .{ .range = 16 };
        const write: Vk.VkWriteDescriptorSet = .{ .dstBinding = 5, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = @constCast(&info) };
        for (0..2) |_| try b.pushes(layout, 2, &.{write});
        try testing.expectEqual(3, b.given.items.len);
        try testing.expect(b.given.items[2].what.pushed[0].pBufferInfo != write.pBufferInfo);
        const entries = [_]Vk.VkDescriptorUpdateTemplateEntry{.{ .dstBinding = 5, .descriptorCount = 1, .descriptorType = .VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .offset = 0, .stride = 0 }};
        try b.pushesBy(layout, 2, &entries, std.mem.asBytes(&info));
        try testing.expectEqual(3, b.given.items.len);
        try testing.expectEqual(16, b.given.items[2].what.pushed[0].pBufferInfo.?.range);
        try b.bindsSets(layout, 0, &(sets ++ sets), &.{});
        try testing.expectEqual(1, b.given.items.len);
    }
};

test {
    _ = tests;
}
