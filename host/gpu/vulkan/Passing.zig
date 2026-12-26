//! A render pass of the game's, stopped before each of its draws as little can be done inside one.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Vulkan = @import("Vulkan.zig");

const Allocator = std.mem.Allocator;
const Commands = Vk.VkCommandBuffer;
const Device = gpu.vulkan.Device;
const Error = error{ OutOfMemory, Unknown };
const Layout = Vk.VkImageLayout;
const Passing = @This();
const chained = Vulkan.chained;
const slice = Vulkan.slice;

const inside: Vk.VkSubpassContents = .VK_SUBPASS_CONTENTS_INLINE;

how: How,

const How = union(enum) { pass: Pass, rendering: Rendering };

/// What the game began one with, in its list's arena.
const Pass = struct {
    made: *Made,
    first: Vk.VkRenderPass,
    middle: Vk.VkRenderPass,
    begin: Vk.VkRenderPassBeginInfo,

    /// Each attachment's.
    parts: []const Vulkan.Part,
};

/// The same, of one with no render pass.
const Rendering = struct {
    first: *Vk.VkRenderingInfo,
    middle: *Vk.VkRenderingInfo,

    /// Resolves what's to be. Null for nothing.
    last: ?*Vk.VkRenderingInfo,
};

/// A render pass as the game made it, and ours like it. Any thread.
pub const Made = struct {
    arena: std.heap.ArenaAllocator,
    device: Vk.VkDevice,
    info: Info,

    /// What each attachment's in while it's stopped, its stencil apart.
    rests: [][2]Layout = &.{},

    /// How many subpasses it has.
    parts: u32,

    lock: os.sync.Mutex = .{},
    tried: bool = false,

    /// Begins as the game's does and ends to go on, then goes on from there.
    ours: ?[2]Vk.VkRenderPass = null,

    const Info = union(enum) { one: Vk.VkRenderPassCreateInfo, two: Vk.VkRenderPassCreateInfo2 };

    /// Null for one that can't be stopped. `info` is of either kind.
    pub fn create(a: Allocator, device: Vk.VkDevice, info: anytype) ?*Made {
        const m = a.create(Made) catch return null;
        const is_newer = @TypeOf(info.*) == Vk.VkRenderPassCreateInfo2;
        m.* = .{ .arena = .init(a), .device = device, .info = if (is_newer) .{ .two = info.* } else .{ .one = info.* }, .parts = info.subpassCount };
        const result = switch (m.info) {
            inline else => |*x| m.copy(x),
        };
        if (result) return m else |_| m.destroy(a);
        return null;
    }

    /// Frees ours, once the GPU's done with the game's.
    pub fn end(m: *Made) void {
        m.lock.lock();
        defer m.lock.unlock();
        m.tried = true;
        const ours = m.ours orelse return;
        m.ours = null;
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const free: Of("vkDestroyRenderPass") = @ptrCast(Vk.vkGetDeviceProcAddr(m.device, "vkDestroyRenderPass") orelse return);
        for (ours) |x| free(m.device, x, null);
    }

    /// Without `end`, the game's commands can still have ours, so they're left.
    pub fn destroy(m: *Made, a: Allocator) void {
        m.arena.deinit();
        a.destroy(m);
    }

    fn copy(m: *Made, i: anytype) Error!void {
        const a = m.arena.allocator();
        const is_newer = @TypeOf(i.*) == Vk.VkRenderPassCreateInfo2;
        if (is_newer) {
            if (i.pNext != null) return error.Unknown;
            i.pCorrelatedViewMasks = try list(a, i.pCorrelatedViewMasks, i.correlatedViewMaskCount);
        } else i.pNext = try aspects(a, i.pNext);
        i.pDependencies = try list(a, i.pDependencies, i.dependencyCount);
        if (is_newer) for (parts(i.pDependencies, i.dependencyCount)) |*d| {
            d.pNext = try plain(a, d.pNext, .{Vk.VkMemoryBarrier2});
        };
        i.pAttachments = try list(a, i.pAttachments, i.attachmentCount);
        const all = parts(i.pAttachments, i.attachmentCount);
        m.rests = try a.alloc([2]Layout, all.len);
        for (all, m.rests) |*x, *rest| {
            // Until something uses it
            rest.* = @splat(.VK_IMAGE_LAYOUT_UNDEFINED);
            if (is_newer) x.pNext = try plain(a, x.pNext, .{Vk.VkAttachmentDescriptionStencilLayout});
        }
        i.pSubpasses = try list(a, i.pSubpasses, i.subpassCount);
        for (parts(i.pSubpasses, i.subpassCount)) |*s| {
            if (is_newer) if (s.viewMask != 0) return error.Unknown;
            // Those of the parts before would be resolved over what's been drawn since
            if (i.subpassCount > 1 and s.pResolveAttachments != null) return error.Unknown;
            s.pPreserveAttachments = try list(a, s.pPreserveAttachments, s.preserveAttachmentCount);
            s.pInputAttachments = try m.references(s.pInputAttachments, s.inputAttachmentCount);
            s.pColorAttachments = try m.references(s.pColorAttachments, s.colorAttachmentCount);
            if (s.pResolveAttachments != null) s.pResolveAttachments = try m.references(s.pResolveAttachments, s.colorAttachmentCount);
            s.pDepthStencilAttachment = try m.references(s.pDepthStencilAttachment, 1);
            if (is_newer) if (s.pNext != null) {
                s.pNext = try plain(a, s.pNext, .{Vk.VkSubpassDescriptionDepthStencilResolve});
                const resolve: *Vk.VkSubpassDescriptionDepthStencilResolve = @ptrCast(@alignCast(s.pNext.?));
                if (i.subpassCount > 1 and resolve.pDepthStencilResolveAttachment != null) return error.Unknown;
                resolve.pDepthStencilResolveAttachment = try m.references(resolve.pDepthStencilResolveAttachment, 1);
            };
        }
        for (all, m.rests) |*x, *rest| if (rest[0] == .VK_IMAGE_LAYOUT_UNDEFINED) {
            rest.* = endOf(x);
        };
    }

    /// Copied, with each attachment's layout the first time it's used.
    fn references(m: *Made, first: anytype, count: u32) Error!@TypeOf(first) {
        const a = m.arena.allocator();
        const out = try list(a, first, count);
        for (parts(out, count)) |*r| {
            const is_newer = @TypeOf(r.*) == Vk.VkAttachmentReference2;
            if (is_newer) r.pNext = try plain(a, r.pNext, .{Vk.VkAttachmentReferenceStencilLayout});
            if (r.attachment == Vk.VK_ATTACHMENT_UNUSED or r.attachment >= m.rests.len) continue;
            const rest = &m.rests[r.attachment];
            if (rest[0] != .VK_IMAGE_LAYOUT_UNDEFINED) continue;
            rest.* = @splat(r.layout);
            if (is_newer) if (chained(Vk.VkAttachmentReferenceStencilLayout, r.pNext)) |s| {
                rest[1] = s.stencilLayout;
            };
        }
        return out;
    }

    fn oursOf(m: *Made) ?[2]Vk.VkRenderPass {
        m.lock.lock();
        defer m.lock.unlock();
        if (m.tried) return m.ours;
        m.tried = true;
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const first = m.like(true) catch return null;
        const middle = m.like(false) catch {
            const free: Of("vkDestroyRenderPass") = @ptrCast(Vk.vkGetDeviceProcAddr(m.device, "vkDestroyRenderPass") orelse return null);
            free(m.device, first, null);
            return null;
        };
        m.ours = .{ first, middle };
        return m.ours;
    }

    /// One that ends to go on, and unless it's `first` begins so too.
    fn like(m: *Made, first: bool) !Vk.VkRenderPass {
        const a = m.arena.child_allocator;
        switch (m.info) {
            inline else => |theirs| {
                const T = @TypeOf(theirs);
                const is_newer = T == Vk.VkRenderPassCreateInfo2;
                const Attachment = @typeInfo(@typeInfo(@FieldType(T, "pAttachments")).optional.child).pointer.child;
                const all = try a.dupe(Attachment, parts(theirs.pAttachments, theirs.attachmentCount));
                defer a.free(all);
                const stencils = try a.alloc(Vk.VkAttachmentDescriptionStencilLayout, all.len);
                defer a.free(stencils);
                for (all, stencils, m.rests) |*x, *s, rest| {
                    x.storeOp = .VK_ATTACHMENT_STORE_OP_STORE;
                    x.stencilStoreOp = .VK_ATTACHMENT_STORE_OP_STORE;
                    if (is_newer) {
                        const its = chained(Vk.VkAttachmentDescriptionStencilLayout, x.pNext);
                        s.* = .{ .stencilInitialLayout = if (!first) rest[1] else if (its) |y| y.stencilInitialLayout else x.initialLayout, .stencilFinalLayout = rest[1] };
                        x.pNext = if (its != null or rest[0] != rest[1]) s else null;
                    }
                    x.finalLayout = rest[0];
                    if (first) continue;
                    x.initialLayout = rest[0];
                    x.loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD;
                    x.stencilLoadOp = .VK_ATTACHMENT_LOAD_OP_LOAD;
                }
                var info = theirs;
                info.pAttachments = if (all.len != 0) &all[0] else null;
                const name = if (is_newer) "vkCreateRenderPass2" else "vkCreateRenderPass";
                const at = Vk.vkGetDeviceProcAddr(m.device, name) orelse Vk.vkGetDeviceProcAddr(m.device, name ++ "KHR") orelse return error.Missing;
                const make: Of(name) = @ptrCast(at);
                var out: Vk.VkRenderPass = undefined;
                if (make(m.device, &info, null, &out) != .VK_SUCCESS) return error.NotMade;
                return out;
            },
        }
    }

    /// Whether `part`'s shaders read what it draws into, which a pass of ours doesn't have.
    fn readsOwn(m: *const Made, part: u32) bool {
        return switch (m.info) {
            inline else => |*x| parts(x.pSubpasses, x.subpassCount)[part].inputAttachmentCount != 0,
        };
    }

    /// What the game's leaves attachment `i` in.
    fn leftOf(m: *const Made, i: usize) [2]Layout {
        return switch (m.info) {
            inline else => |*x| endOf(&parts(x.pAttachments, x.attachmentCount)[i]),
        };
    }
};

fn endOf(x: anytype) [2]Layout {
    var out: [2]Layout = @splat(x.finalLayout);
    if (@TypeOf(x.*) == Vk.VkAttachmentDescription2) if (chained(Vk.VkAttachmentDescriptionStencilLayout, x.pNext)) |s| {
        out[1] = s.stencilFinalLayout;
    };
    return out;
}

fn Of(comptime name: []const u8) type {
    return @FieldType(Vk.Device, name);
}

fn parts(first: anytype, count: u32) []@typeInfo(@typeInfo(@TypeOf(first)).optional.child).pointer.child {
    const E = @typeInfo(@typeInfo(@TypeOf(first)).optional.child).pointer.child;
    return if (first) |p| @as([*]E, @ptrCast(p))[0..count] else &.{};
}

fn list(a: Allocator, first: anytype, count: u32) error{OutOfMemory}!@TypeOf(first) {
    const all = parts(first, count);
    return if (all.len != 0) &(try a.dupe(@TypeOf(all[0]), all))[0] else null;
}

/// All that follows a struct, which has to be of `known`. Pointers are left as they are.
fn plain(a: Allocator, first: ?*anyopaque, comptime known: anytype) Error!?*anyopaque {
    const it: *Vk.VkBaseInStructure = @ptrCast(@alignCast(first orelse return null));
    inline for (known) |E| if (it.sType == (E{}).sType) {
        const out = try a.create(E);
        out.* = @as(*E, @ptrCast(@alignCast(it))).*;
        out.pNext = try plain(a, @ptrCast(@constCast(it.pNext)), known);
        return out;
    };
    return error.Unknown;
}

/// Which of each input attachment's shaders read.
fn aspects(a: Allocator, first: ?*anyopaque) Error!?*anyopaque {
    const out = try plain(a, first, .{Vk.VkRenderPassInputAttachmentAspectCreateInfo}) orelse return null;
    const it: *Vk.VkRenderPassInputAttachmentAspectCreateInfo = @ptrCast(@alignCast(out));
    it.pAspectReferences = try list(a, it.pAspectReferences, it.aspectReferenceCount);
    return out;
}

/// Null if what the game's about to begin can't be stopped. `a` is its list's arena.
pub fn ofPass(a: Allocator, made: *Made, info: *const Vk.VkRenderPassBeginInfo, attached: []const Vulkan.Part) error{OutOfMemory}!?Passing {
    const ours = made.oursOf() orelse return null;
    var begin = info.*;
    begin.pNext = plain(a, info.pNext, .{Vk.VkRenderPassAttachmentBeginInfo}) catch |err| return if (err == error.Unknown) null else error.OutOfMemory;
    if (begin.pNext) |x| {
        const views: *Vk.VkRenderPassAttachmentBeginInfo = @ptrCast(@alignCast(x));
        views.pAttachments = try list(a, views.pAttachments, views.attachmentCount);
    }
    begin.pClearValues = try list(a, info.pClearValues, info.clearValueCount);
    return .{ .how = .{ .pass = .{ .made = made, .first = ours[0], .middle = ours[1], .begin = begin, .parts = attached } } };
}

/// As `ofPass`.
pub fn ofRendering(a: Allocator, info: *const Vk.VkRenderingInfo) error{OutOfMemory}!?Passing {
    if (info.viewMask != 0 or info.flags.VK_RENDERING_SUSPENDING_BIT or info.flags.VK_RENDERING_RESUMING_BIT) return null;
    const first = try copyOf(a, info) orelse return null;
    const middle = (try copyOf(a, info)).?;
    const last = (try copyOf(a, info)).?;
    var resolves = false;
    for ([_]*Vk.VkRenderingInfo{ first, middle, last }) |x| {
        const depths = [_]?*Vk.VkRenderingAttachmentInfo{ x.pDepthAttachment, x.pStencilAttachment };
        for (parts(x.pColorAttachments, x.colorAttachmentCount)) |*t| resolves = change(t, x == first, x == last) or resolves;
        for (depths) |d| if (d) |t| {
            resolves = change(t, x == first, x == last) or resolves;
        };
    }
    return .{ .how = .{ .rendering = .{ .first = first, .middle = middle, .last = if (resolves) last else null } } };
}

/// True if it's resolved.
fn change(t: *Vk.VkRenderingAttachmentInfo, is_first: bool, is_last: bool) bool {
    if (!is_first) t.loadOp = .VK_ATTACHMENT_LOAD_OP_LOAD;
    t.storeOp = .VK_ATTACHMENT_STORE_OP_STORE;
    if (!is_last) t.resolveMode = std.mem.zeroes(@TypeOf(t.resolveMode));
    return @as(u32, @bitCast(t.resolveMode)) != 0;
}

fn copyOf(a: Allocator, info: *const Vk.VkRenderingInfo) error{OutOfMemory}!?*Vk.VkRenderingInfo {
    return copyAll(a, info) catch |err| if (err == error.Unknown) null else error.OutOfMemory;
}

fn copyAll(a: Allocator, info: *const Vk.VkRenderingInfo) Error!*Vk.VkRenderingInfo {
    const out = try a.create(Vk.VkRenderingInfo);
    out.* = info.*;
    out.pNext = try plain(a, info.pNext, .{Vk.VkRenderingFragmentShadingRateAttachmentInfoKHR});
    out.pColorAttachments = try list(a, info.pColorAttachments, info.colorAttachmentCount);
    out.pDepthAttachment = try list(a, info.pDepthAttachment, 1);
    out.pStencilAttachment = try list(a, info.pStencilAttachment, 1);
    for (parts(out.pColorAttachments, out.colorAttachmentCount)) |t| if (t.pNext != null) return error.Unknown;
    for ([_]?*Vk.VkRenderingAttachmentInfo{ out.pDepthAttachment, out.pStencilAttachment }) |d| if (d) |t| if (t.pNext != null) return error.Unknown;
    return out;
}

/// Whether shaders of its `part` read what it draws into.
pub fn readsOwn(p: *const Passing, part: u32) bool {
    return p.how == .pass and part < p.how.pass.made.parts and p.how.pass.made.readsOwn(part);
}

/// What attachment `i`'s in while it's stopped.
pub fn restOf(p: *const Passing, i: usize) [2]Layout {
    return p.how.pass.made.rests[i];
}

/// In place of what the game begins.
pub fn start(p: *const Passing, d: *const Device, c: Commands) void {
    switch (p.how) {
        .pass => |*x| {
            var info = x.begin;
            info.renderPass = x.first;
            d.fns.vkCmdBeginRenderPass(c, &info, inside);
        },
        .rendering => |*x| beginRendering(d, c, x.first),
    }
}

/// `part` is the subpass it's in.
pub fn stop(p: *const Passing, d: *const Device, c: Commands, part: u32) void {
    switch (p.how) {
        .pass => |*x| {
            for (part + 1..x.made.parts) |_| d.fns.vkCmdNextSubpass(c, inside);
            d.fns.vkCmdEndRenderPass(c);
        },
        .rendering => endRendering(d, c),
    }
}

/// Back to `part`.
pub fn goOn(p: *const Passing, d: *const Device, c: Commands, part: u32) void {
    switch (p.how) {
        .pass => |*x| {
            var info = x.begin;
            info.renderPass = x.middle;
            info.clearValueCount = 0;
            info.pClearValues = null;
            d.fns.vkCmdBeginRenderPass(c, &info, inside);
            for (0..part) |_| d.fns.vkCmdNextSubpass(c, inside);
        },
        .rendering => |*x| beginRendering(d, c, x.middle),
    }
}

/// Once the game's ended it, leaves all as its own would have.
pub fn finish(p: *const Passing, d: *const Device, c: Commands) void {
    switch (p.how) {
        .pass => |*x| for (x.parts, x.made.rests, 0..) |*part, rest, i| {
            if (part.image == 0) continue;
            const ends = x.made.leftOf(i);
            const image: Vk.VkImage = @fromBackingInt(@intCast(part.image));
            const format = part.format;
            var at = part.at;
            at.aspectMask = gpu.vulkan.allAspectsOf(format);
            if (!gpu.vulkan.hasStencilToo(format) or (rest[0] == rest[1] and ends[0] == ends[1])) {
                if (rest[0] != ends[0]) d.moveOf(c, image, at, rest[0], ends[0]);
                continue;
            }
            for ([_]Vk.VkImageAspectFlags{ .{ .VK_IMAGE_ASPECT_DEPTH_BIT = true }, .{ .VK_IMAGE_ASPECT_STENCIL_BIT = true } }, rest, ends) |aspect, from, to| {
                at.aspectMask = aspect;
                if (from != to) d.moveOf(c, image, at, from, to);
            }
        },
        .rendering => |*x| if (x.last) |last| {
            d.settleIn(c);
            beginRendering(d, c, last);
            endRendering(d, c);
        },
    }
}

fn beginRendering(d: *const Device, c: Commands, info: *Vk.VkRenderingInfo) void {
    if (d.fns.has(.vkCmdBeginRendering)) d.fns.vkCmdBeginRendering(c, info) else d.fns.vkCmdBeginRenderingKHR(c, info);
}

fn endRendering(d: *const Device, c: Commands) void {
    if (d.fns.has(.vkCmdEndRendering)) d.fns.vkCmdEndRendering(c) else d.fns.vkCmdEndRenderingKHR(c);
}
