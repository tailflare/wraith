//! What a game's Vulkan command buffers do, while it's counted, marked or taken.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Bindings = @import("Bindings.zig");
const Frame = @import("../Frame.zig");
const Listed = @import("../Listed.zig");
const Passing = @import("Passing.zig");
const Pipelines = @import("Pipelines.zig");
const Point = @import("../Point.zig");
const Program = @import("../Program.zig");
const Taking = @import("../Taking.zig").Taking(Clock, gpu.vulkan.Device, gpu.vulkan.Spots);
const Views = @import("Views.zig");
const With = @import("../Taking.zig").With;
const Vulkan = @import("Vulkan.zig");
const W = @import("wraith").Wraith;

const log = std.log.scoped(.render);

const Clock = gpu.vulkan.Clock;
const Counter = os.atomic.Value(u32);
const Pipeline = Pipelines.Pipeline;
const Place = Views.Place;
const Spots = gpu.vulkan.Spots;
const Uses = @This();
const handleOf = Vulkan.handleOf;
const slice = Vulkan.slice;
const none = Frame.none;

/// A binding of more textures than this is a table that shaders pick from.
const most_listed = 256;

a: std.mem.Allocator,
calls: Calls = .{},

/// In only while there are `spots`.
sets: Sets = .{},

/// Whether they're in.
is_following: os.atomic.Value(bool) = .init(false),

/// Command buffers can have what was noted while they were.
is_noted: os.atomic.Value(bool) = .init(false),

/// Shared by calls that are always heard, so what they note isn't emptied under them.
settling: os.sync.RwLock = .{},

/// This frame's, then the last one's.
draws: Counter = .init(0),

dispatches: Counter = .init(0),
last_draws: Counter = .init(0),
last_dispatches: Counter = .init(0),

taking: Taking,

/// What one command buffer has set, and does.
pub const List = struct {
    /// For what follows, until it begins again.
    arena: std.heap.ArenaAllocator,

    /// By `Kind`.
    bound: [3]Bound = @splat(.{}),

    /// The taking it began in, 0 if none.
    taken_in: u32 = 0,

    /// What's drawn into, as each was set.
    targets: std.ArrayList([]const Target) = .empty,

    /// The one that's set, or `none`.
    into: u32 = none,

    /// The render pass it's in, 0 for none, and the part of it.
    pass: u64 = 0,

    part: u32 = 0,

    /// The pass's attachments.
    attached: []const Vulkan.Part = &.{},

    /// This pass can only run other command buffers, so there are no marks in it.
    is_by_others: bool = false,

    commands: std.ArrayList(Noted) = .empty,
    textures: std.ArrayList(Read) = .empty,

    /// The images the last draw read, while `reads_of` says whose `bound` it was by.
    reads: std.ArrayList(u64) = .empty,

    reads_of: ?Kind = null,

    /// The game's names for what it's in, the innermost last.
    names: std.ArrayList([]const u8) = .empty,

    clock: ?*Clock = null,

    /// The clock's parts it has marks in, the last for the next ones. Not in `arena`.
    marking: std.ArrayList(*Clock.Part) = .empty,

    /// The first of those like the last, whose time's being told, or `none`.
    run: u32 = none,

    /// A mark for the next one, made before its pass, or `none`.
    start: u32 = none,

    /// What its passes leave is copied.
    is_saving: bool = false,

    /// The last command of the pass it's in, or `none`.
    last: u32 = none,

    /// The last that drew into all of what's still to be copied, or `none`.
    due: u32 = none,

    /// Made since that pass began.
    copies: std.ArrayList(Frame.Copy) = .empty,

    /// What that pass wrote besides what it drew into, while that's still to be copied.
    wrote: std.ArrayList(Target) = .empty,

    /// What the render pass it's in resolves into.
    resolves: std.ArrayList(Read) = .empty,

    /// The queue family it's for. Null if it isn't known.
    family: ?u32 = null,

    /// The render pass it's in goes on in another command buffer.
    is_suspending: bool = false,

    /// What it copies into. Not in `arena`.
    lent: std.ArrayList(*gpu.Shared) = .empty,

    /// Where its draws write is added to it. There for as long as its commands can run.
    spots: ?*Spots = null,

    /// All it has set, while where it draws is told.
    bindings: ?Bindings = null,

    /// The pass it's in, where that's ours.
    passing: ?Passing = null,

    /// Null for what can't be told of.
    onto: ?Onto = null,

    /// The game's draws may not be done.
    is_conditional: bool = false,

    /// The first that's set, and how many are.
    view: Point.Viewport = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

    views: u32 = 0,

    /// The game's counting what it draws, or filling buffers with it.
    is_counting: bool = false,

    pub fn init(a: std.mem.Allocator) List {
        return .{ .arena = .init(a) };
    }

    pub fn deinit(l: *List) void {
        l.letGo();
        l.takeBack(false);
        l.lent.deinit(l.arena.child_allocator);
        l.marking.deinit(l.arena.child_allocator);
        l.arena.deinit();
    }

    fn letGo(l: *List) void {
        for (&l.bound) |*b| b.unbind();
        l.reads_of = null;
    }

    /// `is_over` if its commands can't run any more.
    fn takeBack(l: *List, is_over: bool) void {
        // The gpu's device is gone before those whose commands aren't over
        for (l.lent.items) |x| x.release();
        l.lent.clearRetainingCapacity();
        const s = l.spots orelse return;
        l.spots = null;
        l.bindings = null;
        if (!is_over) s.is_lost.store(true, .monotonic);
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        s.drop();
    }

    /// As new, but for what it has marks in and copies into.
    fn empty(l: *List) void {
        l.letGo();
        _ = l.arena.reset(.retain_capacity);
        l.* = .{ .arena = l.arena, .marking = l.marking, .lent = l.lent, .spots = l.spots };
    }

    fn isInPass(l: *const List) bool {
        return l.pass != 0 or l.into != none;
    }

    pub fn mark(l: *List, commands: Vk.VkCommandBuffer) u32 {
        const c = l.clock orelse return none;
        return c.mark(l.marking.getLastOrNull() orelse return none, commands) orelse none;
    }

    pub fn canMark(l: *const List) bool {
        return l.clock != null and !l.is_by_others;
    }
};

/// What a pipeline's bound for.
const Kind = enum(u2) {
    draws,
    computing,
    rays,

    fn of(point: Vk.VkPipelineBindPoint) ?Kind {
        return switch (point) {
            .VK_PIPELINE_BIND_POINT_GRAPHICS => .draws,
            .VK_PIPELINE_BIND_POINT_COMPUTE => .computing,
            .VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR => .rays,
            else => null,
        };
    }
};

const Bound = struct {
    /// A pipeline and no more, or shader objects by stage.
    parts: [Pipelines.max_stages]?*Pipeline = @splat(null),

    has_objects: bool = false,

    /// `parts` as they're noted, till they change. In the list's arena.
    program: ?[]const *const Program = null,

    /// By number.
    sets: std.ArrayList(Set) = .empty,

    fn unbind(b: *Bound) void {
        for (&b.parts) |*p| {
            if (p.*) |x| x.drop();
            p.* = null;
        }
        b.program = null;
    }

    /// `p` is its own from here.
    fn put(b: *Bound, i: usize, p: ?*Pipeline) void {
        if (b.parts[i]) |old| old.drop();
        b.parts[i] = p;
        b.program = null;
        if (p) |x| x.used();
    }

    fn getProgram(b: *Bound, arena: std.mem.Allocator) ![]const *const Program {
        if (b.program) |x| return x;
        var out: std.ArrayList(*const Program) = .empty;
        for (b.parts) |p| if (p) |x| try out.append(arena, &x.it);
        b.program = out.items;
        return out.items;
    }

    fn setAt(b: *Bound, arena: std.mem.Allocator, i: u32) !*Set {
        while (b.sets.items.len <= i) try b.sets.append(arena, .none);
        return &b.sets.items[i];
    }
};

const Set = union(enum) {
    none,
    set: u64,

    /// What it was given with no set, in the list's arena.
    pushed: std.ArrayList(Pushed),

    const Pushed = struct { place: Place, view: u64 };
};

const Target = struct {
    handle: u64,
    level: u32,
    layer: u32,
    is_depth: bool,

    /// What it's in once it's drawn, its stencil apart.
    left: [2]Vulkan.Layout,
};

/// What the part of a pass it's in draws into, as large as the smallest.
const Onto = struct { shape: Spots.Shape, depth: ?Spots.Depth, has_color: bool };

/// A texture something reads, by its descriptor, which can be filled until the list's submitted.
const Read = struct {
    at: At,
    it: W.DrawnTexture = .{ .handle = 0 },

    /// Of an image that's written.
    layer: u32 = 0,
    layout: Vulkan.Layout = .VK_IMAGE_LAYOUT_GENERAL,

    const At = union(enum) { image: u64, view: u64, place: struct { set: u64, place: Place } };
};

const Noted = Listed.Noted;
const lose = Listed.lose;

const Calls = hook.Group(*Uses, root.hooking, .{
    .vkCmdBindPipeline = Heard("vkCmdBindPipeline", boundPipeline),
    .vkCmdBindShadersEXT = Heard("vkCmdBindShadersEXT", boundObjects),
    .vkCmdBindDescriptorSets = Heard("vkCmdBindDescriptorSets", boundSets),
    .vkCmdBindDescriptorSets2 = Heard("vkCmdBindDescriptorSets2", boundSets2),
    .vkCmdBeginRenderPass = Begins("vkCmdBeginRenderPass", beginsPass),
    .vkCmdBeginRenderPass2 = Begins("vkCmdBeginRenderPass2", beginsPass),
    .vkCmdPipelineBarrier = Before("vkCmdPipelineBarrier", moves(8, 9)),
    .vkCmdPipelineBarrier2 = Before("vkCmdPipelineBarrier2", moves2(null, 1)),
    .vkCmdWaitEvents = Before("vkCmdWaitEvents", moves(9, 10)),
    .vkCmdWaitEvents2 = Before("vkCmdWaitEvents2", moves2(1, 3)),
    .vkCmdNextSubpass = Before("vkCmdNextSubpass", nextPart),
    .vkCmdNextSubpass2 = Before("vkCmdNextSubpass2", nextPart),
    .vkCmdEndRenderPass = Heard("vkCmdEndRenderPass", endedPass),
    .vkCmdEndRenderPass2 = Heard("vkCmdEndRenderPass2", endedPass),
    .vkCmdBeginRendering = Begins("vkCmdBeginRendering", beginsRendering),
    .vkCmdEndRendering = Heard("vkCmdEndRendering", endedPass),
    .vkCmdEndRendering2EXT = Heard("vkCmdEndRendering2EXT", endedPass),
    .vkCmdEndRendering2KHR = Heard("vkCmdEndRendering2KHR", endedPass),
    .vkCmdSetViewport = Heard("vkCmdSetViewport", setsViews(1, 2, 3)),
    .vkCmdSetViewportWithCount = Heard("vkCmdSetViewportWithCount", setsViews(null, 1, 2)),
    .vkCmdBeginQuery = Heard("vkCmdBeginQuery", counts(true)),
    .vkCmdEndQuery = Heard("vkCmdEndQuery", counts(false)),
    .vkCmdBeginQueryIndexedEXT = Heard("vkCmdBeginQueryIndexedEXT", counts(true)),
    .vkCmdEndQueryIndexedEXT = Heard("vkCmdEndQueryIndexedEXT", counts(false)),
    .vkCmdBeginTransformFeedbackEXT = Heard("vkCmdBeginTransformFeedbackEXT", counts(true)),
    .vkCmdEndTransformFeedbackEXT = Heard("vkCmdEndTransformFeedbackEXT", counts(false)),
    .vkCmdExecuteCommands = Before("vkCmdExecuteCommands", runsOthers),
    .vkCmdBeginDebugUtilsLabelEXT = Heard("vkCmdBeginDebugUtilsLabelEXT", beganName("pLabelName")),
    .vkCmdEndDebugUtilsLabelEXT = Heard("vkCmdEndDebugUtilsLabelEXT", endedName),
    .vkCmdDebugMarkerBeginEXT = Heard("vkCmdDebugMarkerBeginEXT", beganName("pMarkerName")),
    .vkCmdDebugMarkerEndEXT = Heard("vkCmdDebugMarkerEndEXT", endedName),
    .vkEndCommandBuffer = hook.Around("uses vkEndCommandBuffer", *Uses, Vulkan.Of("vkEndCommandBuffer"), ending),
    .vkCmdClearColorImage = hook.Around("uses vkCmdClearColorImage", *Uses, Vulkan.Of("vkCmdClearColorImage"), clears("vkCmdClearColorImage", false)),
    .vkCmdClearDepthStencilImage = hook.Around("uses vkCmdClearDepthStencilImage", *Uses, Vulkan.Of("vkCmdClearDepthStencilImage"), clears("vkCmdClearDepthStencilImage", true)),
    .vkCmdClearAttachments = Before("vkCmdClearAttachments", clearsTargets),
    .vkCmdCopyImage = Moves("vkCmdCopyImage", .copy, 1, 3),
    .vkCmdCopyImage2 = Moves("vkCmdCopyImage2", .copy, "srcImage", "dstImage"),
    .vkCmdBlitImage = Moves("vkCmdBlitImage", .copy, 1, 3),
    .vkCmdBlitImage2 = Moves("vkCmdBlitImage2", .copy, "srcImage", "dstImage"),
    .vkCmdCopyBufferToImage = Moves("vkCmdCopyBufferToImage", .copy, null, 2),
    .vkCmdCopyBufferToImage2 = Moves("vkCmdCopyBufferToImage2", .copy, null, "dstImage"),
    .vkCmdCopyImageToBuffer = Moves("vkCmdCopyImageToBuffer", .copy, 1, null),
    .vkCmdCopyImageToBuffer2 = Moves("vkCmdCopyImageToBuffer2", .copy, "srcImage", null),
    .vkCmdCopyBuffer = Moves("vkCmdCopyBuffer", .copy, null, null),
    .vkCmdCopyBuffer2 = Moves("vkCmdCopyBuffer2", .copy, null, null),
    .vkCmdUpdateBuffer = Moves("vkCmdUpdateBuffer", .copy, null, null),
    .vkCmdFillBuffer = Moves("vkCmdFillBuffer", .clear, null, null),
    .vkCmdResolveImage = Moves("vkCmdResolveImage", .resolve, 1, 3),
    .vkCmdResolveImage2 = Moves("vkCmdResolveImage2", .resolve, "srcImage", "dstImage"),
    .vkCmdDraw = Drawn("vkCmdDraw", .draw, asGiven),
    .vkCmdDrawIndexed = Drawn("vkCmdDrawIndexed", .draw, asGiven),
    .vkCmdDrawIndirect = Drawn("vkCmdDrawIndirect", .draw, untold),
    .vkCmdDrawIndexedIndirect = Drawn("vkCmdDrawIndexedIndirect", .draw, untold),
    .vkCmdDrawIndirectCount = Drawn("vkCmdDrawIndirectCount", .draw, untold),
    .vkCmdDrawIndexedIndirectCount = Drawn("vkCmdDrawIndexedIndirectCount", .draw, untold),
    .vkCmdDrawIndirectByteCountEXT = Drawn("vkCmdDrawIndirectByteCountEXT", .draw, untold),
    .vkCmdDrawMultiEXT = Drawn("vkCmdDrawMultiEXT", .draw, several),
    .vkCmdDrawMultiIndexedEXT = Drawn("vkCmdDrawMultiIndexedEXT", .draw, several),
    .vkCmdDrawMeshTasksEXT = Drawn("vkCmdDrawMeshTasksEXT", .draw, groups(1)),
    .vkCmdDrawMeshTasksIndirectEXT = Drawn("vkCmdDrawMeshTasksIndirectEXT", .draw, untold),
    .vkCmdDrawMeshTasksIndirectCountEXT = Drawn("vkCmdDrawMeshTasksIndirectCountEXT", .draw, untold),
    .vkCmdDrawMeshTasksNV = Drawn("vkCmdDrawMeshTasksNV", .draw, untold),
    .vkCmdDispatch = Drawn("vkCmdDispatch", .dispatch, groups(1)),
    .vkCmdDispatchBase = Drawn("vkCmdDispatchBase", .dispatch, groups(4)),
    .vkCmdDispatchIndirect = Drawn("vkCmdDispatchIndirect", .dispatch, untold),
    .vkCmdTraceRaysKHR = Drawn("vkCmdTraceRaysKHR", .rays, groups(5)),
    .vkCmdTraceRaysIndirectKHR = Drawn("vkCmdTraceRaysIndirectKHR", .rays, untold),
    .vkCmdTraceRaysIndirect2KHR = Drawn("vkCmdTraceRaysIndirect2KHR", .rays, untold),
});

/// What our own draws have another of.
const Sets = hook.Group(*Uses, root.hooking, .{
    .vkCmdSetDepthWriteEnable = Heard("vkCmdSetDepthWriteEnable", setsOne("depth")),
    .vkCmdSetStencilWriteMask = Heard("vkCmdSetStencilWriteMask", setsStencils),
    .vkCmdSetLogicOpEnableEXT = Heard("vkCmdSetLogicOpEnableEXT", setsOne("logic")),
    .vkCmdSetLogicOpEXT = Heard("vkCmdSetLogicOpEXT", setsOne("operation")),
    .vkCmdSetColorWriteEnableEXT = Heard("vkCmdSetColorWriteEnableEXT", setsWrites),
    .vkCmdSetColorBlendEnableEXT = Heard("vkCmdSetColorBlendEnableEXT", setsTargets("blends")),
    .vkCmdSetColorBlendEquationEXT = Heard("vkCmdSetColorBlendEquationEXT", setsTargets("equations")),
    .vkCmdSetColorWriteMaskEXT = Heard("vkCmdSetColorWriteMaskEXT", setsTargets("masks")),
    .vkCmdSetColorBlendAdvancedEXT = Heard("vkCmdSetColorBlendAdvancedEXT", setsTargets("advanced")),
    .vkCmdBeginConditionalRenderingEXT = Heard("vkCmdBeginConditionalRenderingEXT", conditions(true)),
    .vkCmdEndConditionalRenderingEXT = Heard("vkCmdEndConditionalRenderingEXT", conditions(false)),
    .vkCmdBindDescriptorBuffersEXT = Heard("vkCmdBindDescriptorBuffersEXT", bindsBuffers),
});

/// Hears of the game's calls, after each.
fn Heard(comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("uses " ++ name, *Uses, Vulkan.Of(name), struct {
        fn call(u: *Uses, a: anytype, _: void) void {
            if (!root.isOurs()) heard(u, a);
        }
    }.call);
}

/// As `Heard`, before each.
fn Before(comptime name: []const u8, comptime heard: anytype) type {
    return hook.Around("uses " ++ name, *Uses, Vulkan.Of(name), struct {
        fn call(u: *Uses, original: anytype, a: anytype) void {
            if (!root.isOurs()) heard(u, a);
            @call(.auto, original, a);
        }
    }.call);
}

/// As `Before`, with ours begun in place of the game's if `heard` says so.
fn Begins(comptime name: []const u8, comptime heard: anytype) type {
    return hook.Around("uses " ++ name, *Uses, Vulkan.Of(name), struct {
        fn call(u: *Uses, original: anytype, a: anytype) void {
            if (root.isOurs() or !heard(u, a)) @call(.auto, original, a);
        }
    }.call);
}

/// `from` and `to` are the images: which argument each is, or its name in what's pointed to.
fn Moves(comptime name: []const u8, comptime kind: W.DrawnKind, comptime from: anytype, comptime to: anytype) type {
    return Before(name, struct {
        fn heard(u: *Uses, a: anytype) void {
            const l = u.whole(a[0]) orelse return;
            var all: [2]Read = undefined;
            var n: usize = 0;
            inline for (.{ from, to }, .{ false, true }) |at, is_written| if (@TypeOf(at) != @TypeOf(null)) {
                const image = if (@TypeOf(at) == comptime_int) a[at] else @field(a[1].?, at);
                all[n] = .{ .at = .{ .image = handleOf(image) }, .it = .{ .handle = 0, .written = is_written } };
                if (is_written) if (@TypeOf(at) == comptime_int) placeIn(&all[n], a[at + 1], slice(std.meta.Child(@typeInfo(@TypeOf(a[at + 3])).optional.child), a[at + 3], a[at + 2])) else placeIn(&all[n], a[1].?.dstImageLayout, slice(std.meta.Child(@typeInfo(@TypeOf(a[1].?.pRegions)).optional.child), a[1].?.pRegions, a[1].?.regionCount));
                n += 1;
            };
            u.note(a[0], l, .{ .it = .{ .kind = kind, .name = .from(name) } }, all[0..n]);
        }
    }.heard);
}

/// Where a copy goes in an image, the biggest level first.
fn placeIn(r: *Read, layout: Vulkan.Layout, regions: anytype) void {
    r.layout = layout;
    for (regions, 0..) |*x, i| {
        const at = if (@hasField(@TypeOf(x.*), "imageSubresource")) &x.imageSubresource else &x.dstSubresource;
        if (i != 0 and at.mipLevel >= r.it.level) continue;
        r.it.level = at.mipLevel;
        r.layer = at.baseArrayLayer;
    }
}

/// Copies what's wanted before it's moved to another layout.
fn moves(comptime count: usize, comptime at: usize) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            u.movesAll(a[0], slice(Vk.VkImageMemoryBarrier, a[at], a[count]));
        }
    }.heard;
}

fn moves2(comptime count: ?usize, comptime at: usize) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            for (slice(Vk.VkDependencyInfo, a[at], if (count) |c| a[c] else 1)) |*info| u.movesAll(a[0], slice(Vk.VkImageMemoryBarrier2, info.pImageMemoryBarriers, info.imageMemoryBarrierCount));
        }
    }.heard;
}

fn movesAll(u: *Uses, commands: Vk.VkCommandBuffer, barriers: anytype) void {
    if (barriers.len == 0) return;
    const l = u.whole(commands) orelse return;
    // A pass is copied as it ends
    if (l.isInPass()) return;
    for (barriers) |*b| if (Listed.isDue(l, handleOf(b.image))) return Listed.copyDue(u, commands, l);
}

/// `sizeOf` says how many of what, and how many times.
fn Drawn(comptime name: []const u8, comptime kind: W.DrawnKind, comptime sizeOf: anytype) type {
    return hook.Around("uses " ++ name, *Uses, Vulkan.Of(name), struct {
        fn call(u: *Uses, original: anytype, a: anytype) void {
            if (root.isOurs()) return @call(.auto, original, a);
            u.drawn(original, a, kind, name, sizeOf);
        }
    }.call);
}

fn asGiven(a: anytype) [2]u32 {
    return .{ a[1], a[2] };
}

fn untold(_: anytype) [2]u32 {
    return .{ 0, 0 };
}

fn groups(comptime first: usize) fn (anytype) [2]u32 {
    return struct {
        fn of(a: anytype) [2]u32 {
            return .{ a[first] *| a[first + 1] *| a[first + 2], 0 };
        }
    }.of;
}

/// Each draw's count is its second number, whichever kind it is.
fn several(a: anytype) [2]u32 {
    var total: u32 = 0;
    const bytes: [*]const u8 = @ptrCast(a[2] orelse return .{ 0, a[3] });
    for (0..a[1]) |i| total +|= std.mem.readInt(u32, bytes[i * a[5] + 4 ..][0..4], .little);
    return .{ total, a[3] };
}

pub fn of(u: *Uses) *Vulkan {
    return @alignCast(@fieldParentPtr("uses", u));
}

pub fn isFollowing(u: *const Uses) bool {
    return u.is_following.load(.monotonic);
}

pub fn watch(u: *Uses, device: Vk.VkDevice) void {
    Vulkan.findOn(device, &u.calls, u);
    Vulkan.findOn(device, &u.sets, u);
}

/// False if a call never left.
pub fn close(u: *Uses) bool {
    const is_clear = u.sets.close();
    if (!u.calls.close() or !is_clear) return false;
    u.dropClock();
    return true;
}

/// Each frame, on the thread that shows it.
pub fn step(u: *Uses) void {
    u.last_draws.store(u.draws.swap(0, .monotonic), .monotonic);
    u.last_dispatches.store(u.dispatches.swap(0, .monotonic), .monotonic);
    {
        // What's being submitted is with its queue by then
        const waits = u.taking.isOn();
        if (waits) u.of().hold();
        defer if (waits) u.of().carryOn();
        u.taking.endFrame();
    }
    if (root.counting.load(.monotonic) or root.getMarked() != null or u.taking.isOn()) u.enter(u.taking.spots != null) else u.leave();
}

fn enter(u: *Uses, sets: bool) void {
    u.is_noted.store(true, .monotonic);
    u.is_following.store(true, .monotonic);
    u.calls.enter(u);
    if (sets) u.sets.enter(u) else _ = u.sets.leave();
}

/// Out until the next `step` that needs it. What command buffers have isn't known from here.
fn leave(u: *Uses) void {
    if (!u.is_noted.load(.monotonic)) return;
    _ = u.sets.leave();
    u.is_following.store(false, .monotonic);
    if (!u.calls.leave()) return;
    u.is_noted.store(false, .monotonic);
    u.settling.lock();
    defer u.settling.unlock();
    u.eachList(List.empty);
}

fn eachList(u: *Uses, call: fn (*List) void) void {
    for (&u.of().shards) |*s| {
        s.lock.lock();
        defer s.lock.unlock();
        var it = s.lists.valueIterator();
        while (it.next()) |l| call(&l.*.uses);
    }
}

/// As `Taking.start`.
pub fn take(u: *Uses, clock: ?*Clock, device: ?*gpu.vulkan.Device, with: With) error{ OutOfMemory, DeviceLost, Failed }!bool {
    if (u.taking.isAny()) return false;
    // Before it starts, so all that a list in it sets is known
    u.enter(with.spots);
    return u.taking.start(clock, device, with);
}

/// Nothing marks with the clock from here, though what's recorded still has it.
pub fn dropClock(u: *Uses) void {
    u.taking.stop();
    u.leave();
    u.settling.lock();
    defer u.settling.unlock();
    u.eachList(struct {
        fn call(l: *List) void {
            l.marking.clearRetainingCapacity();
            l.clock = null;
        }
    }.call);
}

// Command buffers

/// Null for one begun before Wraith came.
fn listOf(u: *Uses, commands: Vk.VkCommandBuffer) ?*List {
    return &(u.of().listOf(@backingInt(commands)) orelse return null).uses;
}

/// All it does is written down.
pub fn isWhole(u: *Uses, l: *const List) bool {
    return u.taking.isOn() and l.taken_in == u.taking.number.load(.monotonic);
}

/// Null for one whose commands aren't written down.
fn whole(u: *Uses, commands: Vk.VkCommandBuffer) ?*List {
    if (!u.taking.isOn()) return null;
    const l = u.listOf(commands) orelse return null;
    return if (u.isWhole(l)) l else null;
}

/// It has nothing in it from here.
pub fn begin(u: *Uses, given: *Vulkan.List, commands: Vk.VkCommandBuffer) void {
    const l = &given.uses;
    u.settling.lockShared();
    defer u.settling.unlockShared();
    giveMarks(l);
    l.takeBack(true);
    if (!u.isFollowing()) return;
    l.empty();
    l.taken_in = u.taking.current();
    // Another's can't be emptied in a render pass
    if (l.taken_in == 0 or given.is_secondary) return;
    l.is_saving = u.taking.isSaving();
    l.spots = u.taking.holdSpots();
    if (l.spots != null) l.bindings = .{ .a = l.arena.allocator() };
    l.family = given.family;
    const family = given.family orelse return;
    l.clock = u.taking.getClock();
    u.getMarks(l, commands, family);
}

/// It's freed. Under its shard's lock, so the clock's still there.
pub fn gone(given: *Vulkan.List) void {
    giveMarks(&given.uses);
    given.uses.takeBack(true);
}

fn giveMarks(l: *List) void {
    for (l.marking.items) |p| p.clock.give(p);
    l.marking.clearRetainingCapacity();
}

/// Room for more marks, outside a render pass.
fn getMarks(u: *Uses, l: *List, commands: Vk.VkCommandBuffer, family: u32) void {
    const c = l.clock orelse return;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    l.marking.ensureUnusedCapacity(u.a, 1) catch return;
    l.marking.appendAssumeCapacity(c.take(commands, family) orelse return);
}

fn note(u: *Uses, commands: Vk.VkCommandBuffer, l: *List, it: Noted, textures: []const Read) void {
    const goes_on = Listed.goesOn(l, &it);
    if (!goes_on and !l.isInPass()) Listed.copyDue(u, commands, l);
    Listed.note(l, commands, it, textures) catch return lose(l);
    if (l.is_by_others and l.start != none) {
        l.run = @intCast(l.commands.items.len - 1);
        l.commands.items[l.run].begin = l.start;
        l.start = none;
    }
    if (!l.is_saving) return;
    const i: u32 = @intCast(l.commands.items.len - 1);
    l.last = i;
    if (!goes_on) {
        // Cleared in the render pass, which ends with all it draws into
        if (l.due != none and it.it.kind == .clear and Listed.intoOf(l, &l.commands.items[l.due]).len > Listed.intoOf(l, &it).len) return;
        l.copies = .empty;
        l.wrote = .empty;
    }
    l.due = i;
    for (textures) |*r| if (u.writtenBy(r)) |t| Listed.addWrote(l, t) catch return lose(l);
}

/// Null for what isn't to be copied.
fn writtenBy(u: *Uses, r: *const Read) ?Target {
    if (!r.it.written) return null;
    const it = u.readNow(r) orelse return null;
    if (!Frame.isLeft(&it)) return null;
    const layer = if (r.at == .image) r.layer else (u.viewOf(r.at) orelse return null).range.baseArrayLayer;
    return .{ .handle = it.handle, .level = 0, .layer = layer, .is_depth = false, .left = @splat(r.layout) };
}

/// Over `had`, if that can still be.
pub fn copyOf(u: *Uses, commands: Vk.VkCommandBuffer, l: *List, s: *Taking.Saving, t: *const Target, had: ?*gpu.Shared, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
    if (l.family) |x| if (x != s.device.family) return gpu.unsupported(why, .other_queue);
    const what = u.of().whatOf(t.handle) orelse return gpu.unsupported(why, .not_copyable);
    const other: gpu.States.Other = .{ .index = t.level + (t.layer + what.layers) * what.levels, .state = .{ .layout = @backingInt(t.left[1]) } };
    const it: gpu.Texture = .{ .handle = t.handle, .states = .{ .all = .{ .layout = @backingInt(t.left[0]) }, .others = &.{other} }, .what = what };
    try l.lent.ensureUnusedCapacity(u.a, 1);
    const x = try s.device.share(commands, it, .{ .level = .{ .at = t.level }, .layer = t.layer }, had, why);
    if (x != had) {
        x.retain();
        l.lent.appendAssumeCapacity(x);
    }
    return x;
}

fn ending(u: *Uses, original: anytype, a: anytype) Vk.VkResult {
    if (!root.isOurs()) if (u.listOf(a[0])) |l| {
        if (!l.isInPass()) Listed.copyDue(u, a[0], l);
        Listed.endRun(l, a[0]);
    };
    return @call(.auto, original, a);
}

/// What others do is done here, in what this draws into.
fn runsOthers(u: *Uses, a: anytype) void {
    const l = u.whole(a[0]) orelse return;
    for (slice(Vk.VkCommandBuffer, a[2], a[1])) |one| {
        const other = u.whole(one) orelse {
            u.note(a[0], l, .{ .it = .{ .kind = .unknown, .name = .from("vkCmdExecuteCommands") }, .targets = l.into }, &.{});
            continue;
        };
        for (other.commands.items) |*c| {
            var n = c.*;
            n.targets = if (c.targets != none) Listed.addInto(l, other.targets.items[c.targets]) catch return lose(l) else if (c.it.kind == .draw or c.it.kind == .clear) l.into else none;
            u.note(a[0], l, n, other.textures.items[c.textures.first..][0..c.textures.count]);
        }
    }
    // They aren't done till after this
    if (!l.isInPass()) l.due = none;
}

fn beganName(comptime field: []const u8) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            const l = u.whole(a[0]) orelse return;
            const arena = l.arena.allocator();
            const name = if (@field(a[1].?, field)) |x| arena.dupe(u8, std.mem.span(x)) catch return lose(l) else "";
            l.names.append(arena, name) catch lose(l);
        }
    }.heard;
}

fn endedName(u: *Uses, a: anytype) void {
    if (u.whole(a[0])) |l| _ = l.names.pop();
}

// What's bound

fn boundPipeline(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    const kind = Kind.of(a[1]) orelse return;
    const b = &l.bound[@backingInt(kind)];
    const handle = handleOf(a[2]);
    if (!b.has_objects) if (b.parts[0]) |p| if (p.it.handle == handle) return p.used();
    b.unbind();
    b.has_objects = false;
    b.put(0, u.of().pipelines.findOld(handle, null));
    l.reads_of = null;
}

fn boundObjects(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    const shaders = slice(Vk.VkShaderEXT, a[3], a[1]);
    l.reads_of = null;
    for (slice(Vk.VkShaderStageFlags, a[2], a[1]), 0..) |bits, i| {
        const stage = Pipelines.stageOf(bits) orelse continue;
        const b = &l.bound[@backingInt(if (stage == .compute) Kind.computing else Kind.draws)];
        if (!b.has_objects) b.unbind();
        b.has_objects = true;
        // None unbinds them
        const handle = if (i < shaders.len) handleOf(shaders[i]) else 0;
        b.put(@intCast(@backingInt(stage)), u.of().pipelines.findOld(handle, stage));
    }
}

fn boundSets(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    if (a[1] == .VK_PIPELINE_BIND_POINT_COMPUTE) gaveSets(l, a[2], a[3], slice(Vk.VkDescriptorSet, a[5], a[4]), slice(u32, a[7], a[6]));
    u.bindSets(l, Kind.of(a[1]) orelse return, a[3], slice(Vk.VkDescriptorSet, a[5], a[4]));
}

fn boundSets2(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    const info = a[1].?;
    if (info.stageFlags.VK_SHADER_STAGE_COMPUTE_BIT) gaveSets(l, info.layout, info.firstSet, slice(Vk.VkDescriptorSet, info.pDescriptorSets, info.descriptorSetCount), slice(u32, info.pDynamicOffsets, info.dynamicOffsetCount));
    for ([_]Vk.VkPipelineBindPoint{ .VK_PIPELINE_BIND_POINT_GRAPHICS, .VK_PIPELINE_BIND_POINT_COMPUTE, .VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR }) |point| {
        if (Views.isFor(info.stageFlags, point)) u.bindSets(l, Kind.of(point).?, info.firstSet, slice(Vk.VkDescriptorSet, info.pDescriptorSets, info.descriptorSetCount));
    }
}

fn bindSets(_: *Uses, l: *List, kind: Kind, first: u32, sets: []const Vk.VkDescriptorSet) void {
    const b = &l.bound[@backingInt(kind)];
    l.reads_of = null;
    for (sets, first..) |set, i| {
        const to = b.setAt(l.arena.allocator(), @intCast(i)) catch return lose(l);
        to.* = if (handleOf(set) == 0) .none else .{ .set = handleOf(set) };
    }
}

fn gaveSets(l: *List, layout: Vk.VkPipelineLayout, first: u32, all: []const Vk.VkDescriptorSet, offsets: []const u32) void {
    if (all.len == 0) return;
    const b = if (l.bindings) |*x| x else return;
    b.bindsSets(layout, first, all, offsets) catch lose(l);
}

/// Descriptors a command buffer's given with no set.
pub fn gave(u: *Uses, commands: Vk.VkCommandBuffer, point: Vk.VkPipelineBindPoint, layout: Vk.VkPipelineLayout, set: u32, writes: []const Vk.VkWriteDescriptorSet) void {
    if (point != .VK_PIPELINE_BIND_POINT_COMPUTE or writes.len == 0 or !u.isFollowing()) return;
    const l = u.listOf(commands) orelse return;
    const b = if (l.bindings) |*x| x else return;
    b.pushes(layout, set, writes) catch lose(l);
}

/// As `gave`, by a template.
pub fn gaveBy(u: *Uses, commands: Vk.VkCommandBuffer, point: Vk.VkPipelineBindPoint, layout: Vk.VkPipelineLayout, set: u32, entries: []const Vk.VkDescriptorUpdateTemplateEntry, data: [*]const u8) void {
    if (point != .VK_PIPELINE_BIND_POINT_COMPUTE or entries.len == 0 or !u.isFollowing()) return;
    const l = u.listOf(commands) orelse return;
    const b = if (l.bindings) |*x| x else return;
    b.pushesBy(layout, set, entries, data) catch lose(l);
}

fn setsOne(comptime field: []const u8) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            const l = u.listOf(a[0]) orelse return;
            if (l.bindings) |*b| @field(b, field) = a[1];
        }
    }.heard;
}

fn setsStencils(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    if (l.bindings) |*b| b.setsStencils(a[1], a[2]);
}

fn setsWrites(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    if (l.bindings) |*b| b.writes = l.arena.allocator().dupe(Vk.VkBool32, slice(Vk.VkBool32, a[2], a[1])) catch return lose(l);
}

fn setsTargets(comptime field: []const u8) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            const l = u.listOf(a[0]) orelse return;
            if (l.bindings) |*b| b.setsTargets(field, a[1], slice(@typeInfo(@typeInfo(@TypeOf(a[3])).optional.child).pointer.child, a[3], a[2]));
        }
    }.heard;
}

fn conditions(comptime is_on: bool) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            if (u.listOf(a[0])) |l| l.is_conditional = is_on;
        }
    }.heard;
}

/// Sets of ours would take these out, so nothing more's told.
fn bindsBuffers(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    if (l.bindings == null) return;
    l.bindings = null;
    log.debug("can't tell where a command buffer's draws write, as it has descriptor buffers", .{});
}

/// What's in one place of those given with no set. 0 for no view.
pub fn pushed(u: *Uses, commands: Vk.VkCommandBuffer, point: Vk.VkPipelineBindPoint, set: u32, place: Place, view: u64) void {
    const l = u.listOf(commands) orelse return;
    u.settling.lockShared();
    defer u.settling.unlockShared();
    if (!u.isFollowing()) return;
    const arena = l.arena.allocator();
    const to = l.bound[@backingInt(Kind.of(point) orelse return)].setAt(arena, set) catch return lose(l);
    l.reads_of = null;
    if (to.* != .pushed) to.* = .{ .pushed = .empty };
    for (to.pushed.items) |*x| if (std.meta.eql(x.place, place)) {
        x.view = view;
        return;
    };
    to.pushed.append(arena, .{ .place = place, .view = view }) catch lose(l);
}

// Where it's drawn to

fn setsViews(comptime first: ?usize, comptime count: usize, comptime at: usize) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            const l = u.listOf(a[0]) orelse return;
            const from = if (first) |i| a[i] else 0;
            l.views = if (first == null) a[count] else @max(l.views, from + a[count]);
            const v = a[at] orelse return;
            if (from == 0 and a[count] != 0) l.view = .{ .x = v.x, .y = v.y, .width = v.width, .height = v.height };
        }
    }.heard;
}

fn counts(comptime is_on: bool) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            if (u.listOf(a[0])) |l| l.is_counting = is_on;
        }
    }.heard;
}

// What's drawn into

/// `is_by_others` is for what's in the pass.
fn getReady(u: *Uses, commands: Vk.VkCommandBuffer, l: *List, is_by_others: bool) void {
    l.is_by_others = is_by_others;
    if (l.clock == null) return;
    if (l.marking.getLastOrNull()) |p| if (p.isLow()) u.getMarks(l, commands, p.family);
    if (!is_by_others) return;
    Listed.endRun(l, commands);
    l.start = l.mark(commands);
}

/// From either kind of call.
fn isByOthers(contents: anytype) bool {
    const how = if (@TypeOf(contents) == Vk.VkSubpassContents) contents else contents.?.contents;
    return how == .VK_SUBPASS_CONTENTS_SECONDARY_COMMAND_BUFFERS;
}

/// True if ours is begun in its place.
fn beginsPass(u: *Uses, a: anytype) bool {
    const l = u.listOf(a[0]) orelse return false;
    Listed.copyDue(u, a[0], l);
    u.getReady(a[0], l, isByOthers(a[2]));
    u.intoPass(l, a[1].?) catch lose(l);
    const p = if (l.passing) |*x| x else return false;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    p.start(l.spots.?.device, a[0]);
    u.of().begins(a[0], a[1].?);
    return true;
}

fn intoPass(u: *Uses, l: *List, info: *const Vk.VkRenderPassBeginInfo) !void {
    const v = u.of();
    l.pass = handleOf(info.renderPass);
    l.part = 0;
    l.attached = &.{};
    l.passing = null;
    l.onto = null;
    const made = made: {
        v.lock.lock();
        defer v.lock.unlock();
        const pass = v.passes.get(l.pass) orelse return;
        const attached: Vulkan.Attached = .of(v, info);
        const all = try l.arena.allocator().alloc(Vulkan.Part, pass.ends.len);
        for (all, 0..) |*to, i| to.* = attached.at(i);
        l.attached = all;
        break :made pass.made;
    };
    if (l.bindings != null and !l.is_by_others) if (made) |m| {
        l.passing = try .ofPass(l.arena.allocator(), m, info, l.attached);
    };
    try u.intoPart(l);
}

fn intoPart(u: *Uses, l: *List) !void {
    const v = u.of();
    var all: std.ArrayList(Target) = .empty;
    var color: ?*const Vulkan.Part = null;
    var depth: ?*const Vulkan.Part = null;
    var layouts: [2]Vulkan.Layout = undefined;
    {
        v.lock.lock();
        defer v.lock.unlock();
        const pass = v.passes.get(l.pass) orelse return;
        for (pass.targets) |t| if (t.part == l.part and t.attachment < l.attached.len) {
            const end = pass.ends[t.attachment];
            const part = &l.attached[t.attachment];
            if (t.is_resolved) {
                try addResolve(l, part, end.all);
                continue;
            }
            if (t.is_depth) depth = part else if (color == null) color = part;
            if (t.is_depth) if (l.passing) |*p| {
                layouts = p.restOf(t.attachment);
            };
            try u.addTarget(l, &all, part.*, t.is_depth, .{ end.all, end.stencil });
        };
    }
    l.into = try Listed.addInto(l, all.items);
    l.onto = null;
    if (l.passing) |*p| if (!p.readsOwn(l.part)) {
        l.onto = u.ontoOf(color, depth, layouts);
    };
}

/// `layouts` are the depth's outside the pass.
fn ontoOf(u: *Uses, color: ?*const Vulkan.Part, depth: ?*const Vulkan.Part, layouts: [2]Vulkan.Layout) ?Onto {
    const v = u.of();
    v.lock.lock();
    defer v.lock.unlock();
    var out: Onto = .{ .shape = undefined, .depth = null, .has_color = color != null };
    var is_first = true;
    for ([_]?*const Vulkan.Part{ color, depth }) |one| {
        const part = one orelse continue;
        const what = v.knownAs(part.image) orelse return null;
        if (!what.is_2d) return null;
        const level: u5 = @intCast(@min(part.at.baseMipLevel, 31));
        const shape: Spots.Shape = .{
            .width = @max(what.width >> level, 1),
            .height = @max(what.height >> level, 1),
            .samples = @bitCast(what.samples),
            .layers = @min(part.at.layerCount, what.layers -| part.at.baseArrayLayer),
        };
        if (is_first) out.shape = shape;
        is_first = false;
        // Ours can't have them mixed
        if (out.shape.samples != shape.samples) return null;
        out.shape.width = @min(out.shape.width, shape.width);
        out.shape.height = @min(out.shape.height, shape.height);
        out.shape.layers = @min(out.shape.layers, shape.layers);
    }
    if (is_first or out.shape.layers == 0) return null;
    if (depth) |part| out.depth = .{
        .image = @fromBackingInt(@intCast(part.image)),
        .view = @fromBackingInt(@intCast(part.view)),
        .id = part.id,
        .format = part.format,
        .at = part.at,
        .layouts = layouts,
    };
    return out;
}

/// `layout` is what it's left in.
fn addResolve(l: *List, part: *const Vulkan.Part, layout: Vulkan.Layout) !void {
    if (part.image == 0) return;
    try l.resolves.append(l.arena.allocator(), .{ .at = .{ .image = part.image }, .it = .{ .handle = 0, .level = part.at.baseMipLevel, .written = true }, .layer = part.at.baseArrayLayer, .layout = layout });
}

fn addTarget(u: *Uses, l: *List, all: *std.ArrayList(Target), part: Vulkan.Part, is_depth: bool, left: [2]Vulkan.Layout) !void {
    if (part.image == 0) return;
    if (root.counting.load(.monotonic)) _ = u.of().seen.used(part.image);
    try all.append(l.arena.allocator(), .{ .handle = part.image, .level = part.at.baseMipLevel, .layer = part.at.baseArrayLayer, .is_depth = is_depth, .left = left });
}

fn nextPart(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    l.is_by_others = isByOthers(a[1]);
    l.part += 1;
    l.into = none;
    u.intoPart(l) catch lose(l);
}

fn beginsRendering(u: *Uses, a: anytype) bool {
    const l = u.listOf(a[0]) orelse return false;
    const info = a[1].?;
    const flags = info.flags;
    if (!flags.VK_RENDERING_RESUMING_BIT) Listed.copyDue(u, a[0], l);
    u.getReady(a[0], l, flags.VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT);
    u.intoRendering(l, info) catch lose(l);
    const p = if (l.passing) |*x| x else return false;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    p.start(l.spots.?.device, a[0]);
    return true;
}

fn intoRendering(u: *Uses, l: *List, info: *const Vk.VkRenderingInfo) !void {
    const v = u.of();
    var all: std.ArrayList(Target) = .empty;
    l.is_suspending = info.flags.VK_RENDERING_SUSPENDING_BIT;
    l.passing = null;
    l.onto = null;
    l.part = 0;
    if (l.bindings != null and !l.is_by_others) l.passing = try .ofRendering(l.arena.allocator(), info);
    var color: ?Vulkan.Part = null;
    for (slice(Vk.VkRenderingAttachmentInfo, info.pColorAttachments, info.colorAttachmentCount)) |*t| {
        const part = v.partOf(t.imageView);
        if (color == null and part.image != 0) color = part;
        try u.addTarget(l, &all, part, false, @splat(t.imageLayout));
        try addResolve(l, &v.partOf(t.resolveImageView), t.resolveImageLayout);
    }
    const depth: Vulkan.Part = if (info.pDepthAttachment) |t| v.partOf(t.imageView) else .{};
    const left: Vulkan.Layout = if (info.pDepthAttachment) |t| t.imageLayout else .VK_IMAGE_LAYOUT_UNDEFINED;
    // Any other has them both in it
    const is_apart = left == .VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL or left == .VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL;
    try u.addTarget(l, &all, depth, true, .{ left, if (is_apart) .VK_IMAGE_LAYOUT_UNDEFINED else left });
    const stencil: Vulkan.Part = if (info.pStencilAttachment) |t| v.partOf(t.imageView) else .{};
    if (stencil.image != depth.image) try u.addTarget(l, &all, stencil, true, @splat(info.pStencilAttachment.?.imageLayout));
    l.into = try Listed.addInto(l, all.items);
    if (l.passing == null) return;
    const tested = if (depth.image != 0) depth else stencil;
    const layouts: [2]Vulkan.Layout = .{
        if (depth.image != 0) left else if (stencil.image != 0) info.pStencilAttachment.?.imageLayout else .VK_IMAGE_LAYOUT_UNDEFINED,
        if (stencil.image != 0) info.pStencilAttachment.?.imageLayout else if (is_apart) .VK_IMAGE_LAYOUT_UNDEFINED else left,
    };
    l.onto = u.ontoOf(if (color) |*x| x else null, if (tested.image != 0) &tested else null, layouts);
}

fn endedPass(u: *Uses, a: anytype) void {
    const l = u.listOf(a[0]) orelse return;
    if (l.passing) |*p| {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        p.finish(l.spots.?.device, a[0]);
        l.passing = null;
        l.onto = null;
    }
    l.into = none;
    l.pass = 0;
    l.start = none;
    if (l.is_suspending) l.due = none else {
        Listed.copyDue(u, a[0], l);
        if (u.isWhole(l)) for (l.resolves.items) |r| u.note(a[0], l, .{ .it = .{ .kind = .resolve, .name = .from("vkCmdEndRenderPass") } }, &.{r});
    }
    l.resolves = .empty;
    l.is_suspending = false;
    if (!l.is_by_others) return;
    l.is_by_others = false;
    Listed.endRun(l, a[0]);
}

fn clears(comptime name: []const u8, comptime is_depth: bool) fn (*Uses, anytype, anytype) void {
    return struct {
        fn around(u: *Uses, original: anytype, a: anytype) void {
            if (!root.isOurs()) if (u.whole(a[0])) |l| {
                noteIt(u, l, a);
                @call(.auto, original, a);
                return Listed.copyDue(u, a[0], l);
            };
            @call(.auto, original, a);
        }

        fn noteIt(u: *Uses, l: *List, a: anytype) void {
            const ranges = slice(Vk.VkImageSubresourceRange, a[5], a[4]);
            const one = l.arena.allocator().dupe(Target, &.{.{ .handle = handleOf(a[1]), .level = if (ranges.len != 0) ranges[0].baseMipLevel else 0, .layer = if (ranges.len != 0) ranges[0].baseArrayLayer else 0, .is_depth = is_depth, .left = @splat(a[2]) }}) catch return lose(l);
            const into = Listed.addInto(l, one) catch return lose(l);
            u.note(a[0], l, .{ .it = .{ .kind = .clear, .name = .from(name) }, .targets = into }, &.{});
        }
    }.around;
}

fn clearsTargets(u: *Uses, a: anytype) void {
    const l = u.whole(a[0]) orelse return;
    u.note(a[0], l, .{ .it = .{ .kind = .clear, .name = .from("vkCmdClearAttachments") }, .targets = l.into }, &.{});
}

// Which pixels a draw writes

/// None for what can't be told, as it's drawn in several places, counted, or in a pass that can't be stopped.
fn spotsOf(u: *Uses, commands: Vk.VkCommandBuffer, l: *List, original: anytype, a: anytype) Frame.Spots {
    if (l.bindings == null or l.is_counting or l.is_conditional) return .{};
    const b = &l.bound[@backingInt(Kind.draws)];
    const passing = if (l.passing) |*x| x else return .{};
    const onto = if (l.onto) |*x| x else return .{};
    const p = if (b.has_objects) return .{} else b.parts[0] orelse return .{};
    const twin = p.twin orelse return .{};
    if ((twin.viewCount() orelse l.views) != 1) return .{};
    const view: Point.Viewport = if (twin.viewport()) |x| .{ .x = x.x, .y = x.y, .width = x.width, .height = x.height } else l.view;
    const it = u.addSpots(commands, l, passing, onto, p, original, a) catch |err| {
        if (err != error.Unsupported) log.debug("can't tell where a draw writes: {t}", .{err});
        return .{};
    };
    return .{ .draw = it.draw, .size = .{ it.width, it.height }, .view = view };
}

fn addSpots(u: *Uses, commands: Vk.VkCommandBuffer, l: *List, passing: *const Passing, onto: *const Onto, p: *Pipeline, original: anytype, a: anytype) gpu.Error!gpu.Lists.Added {
    const s = l.spots.?;
    const twin = p.twin.?;
    const outputs = p.outputs();
    const place: ?u32 = if (outputs == 0 or !onto.has_color) null else @ctz(outputs orelse 1);
    if (place == null and (onto.depth == null or (p.it.state != null and !p.it.state.?.writesDepth))) return s.lists.next(onto.shape.width, onto.shape.height);
    const Again = struct {
        original: @TypeOf(original),
        a: @TypeOf(a),

        pub fn run(x: @This()) void {
            @call(.auto, x.original, x.a);
        }
    };
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    const at = try s.placeOf(onto.shape, place, onto.depth);
    const ours = twin.spotOf(.{ .place = place, .samples = onto.shape.samples, .depth = if (onto.depth) |x| x.format else .VK_FORMAT_UNDEFINED }, at.pass) orelse return error.Unsupported;
    const d = s.device;
    // So it isn't in what the draws before it take
    Listed.endRun(l, commands);
    passing.stop(d, commands, l.part);
    defer passing.goOn(d, commands, l.part);
    const added = try s.add(commands, &at, ours, Again{ .original = original, .a = a });
    d.fns.vkCmdBindPipeline(commands, .VK_PIPELINE_BIND_POINT_GRAPHICS, @fromBackingInt(@intCast(p.it.handle)));
    const computes = &l.bound[@backingInt(Kind.computing)];
    if (computes.has_objects) {
        var stage: Vk.VkShaderStageFlags = .{ .VK_SHADER_STAGE_COMPUTE_BIT = true };
        for (computes.parts) |part| if (part) |x| {
            var shader: Vk.VkShaderEXT = @fromBackingInt(@intCast(x.it.handle));
            d.fns.vkCmdBindShadersEXT(commands, 1, &stage, &shader);
        };
    } else if (computes.parts[0]) |x| d.fns.vkCmdBindPipeline(commands, .VK_PIPELINE_BIND_POINT_COMPUTE, @fromBackingInt(@intCast(x.it.handle)));
    l.bindings.?.putBack(d, commands, twin.dynamic);
    if (l.marking.getLastOrNull()) |part| if (part.isLow()) u.getMarks(l, commands, part.family);
    return added;
}

// What's drawn

fn drawn(u: *Uses, original: anytype, a: anytype, comptime what: W.DrawnKind, comptime name: []const u8, comptime sizeOf: anytype) void {
    const kind: Kind = switch (what) {
        .dispatch => .computing,
        .rays => .rays,
        else => .draws,
    };
    _ = (if (kind == .draws) &u.draws else &u.dispatches).fetchAdd(1, .monotonic);
    const l = u.listOf(a[0]) orelse return @call(.auto, original, a);
    const b = &l.bound[@backingInt(kind)];
    for (b.parts) |p| if (p) |x| {
        _ = x.it.draws.fetchAdd(1, .monotonic);
    };
    if (u.isWhole(l)) {
        const count, const instances = sizeOf(a);
        const spots: Frame.Spots = if (kind == .draws) u.spotsOf(a[0], l, original, a) else .{};
        if (u.noteDrawn(a[0], l, .{ .kind = what, .name = .from(name), .count = count, .instances = instances }, kind)) {
            l.commands.items[l.commands.items.len - 1].spots = spots;
        } else |_| lose(l);
    }
    const marked = root.getMarked();
    const reads: []const u64 = if (root.counting.load(.monotonic) or (marked != null and marked.?.what == .texture)) u.readsOf(l, kind) else &.{};
    if (reads.len != 0) u.of().seen.drewWith(reads);
    const m = marked orelse return @call(.auto, original, a);
    const is_there = switch (m.what) {
        .pipeline => for (b.parts) |p| {
            if (p != null and p.?.it.handle == m.handle) break true;
        } else false,
        .texture => std.mem.findScalar(u64, reads, m.handle) != null,
    };
    if (!is_there) return @call(.auto, original, a);
    if (m.how == .hide) return;
    if (kind != .draws or b.has_objects) return @call(.auto, original, a);
    const p = b.parts[0] orelse return @call(.auto, original, a);
    const twin = p.twin orelse return @call(.auto, original, a);
    const flat = twin.flatOf() orelse return @call(.auto, original, a);
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    twin.bind(a[0], .VK_PIPELINE_BIND_POINT_GRAPHICS, flat);
    defer twin.bind(a[0], .VK_PIPELINE_BIND_POINT_GRAPHICS, @fromBackingInt(@intCast(p.it.handle)));
    @call(.auto, original, a);
}

/// The images a draw reads, as its descriptors are now. One can be there twice.
fn readsOf(u: *Uses, l: *List, kind: Kind) []const u64 {
    if (l.reads_of == kind) return l.reads.items;
    l.reads.clearRetainingCapacity();
    _ = eachRead(&l.bound[@backingInt(kind)], Reading{ .u = u, .l = l }) catch return &.{};
    l.reads_of = kind;
    return l.reads.items;
}

const Reading = struct {
    u: *Uses,
    l: *List,

    fn add(r: Reading, one: Read) !void {
        const view = r.u.viewOf(one.at) orelse return;
        try r.l.reads.append(r.l.arena.allocator(), view.image);
    }
};

const Noting = struct {
    l: *List,
    all: *std.ArrayList(Read),

    fn add(n: Noting, one: Read) !void {
        try n.all.append(n.l.arena.allocator(), one);
    }
};

/// Null for an image by itself.
fn viewOf(u: *Uses, where: Read.At) ?Views.View {
    const views = &u.of().views;
    return switch (where) {
        .image => null,
        .view => |handle| views.viewAt(handle),
        .place => |p| views.viewIn(p.set, p.place),
    };
}

fn noteDrawn(u: *Uses, commands: Vk.VkCommandBuffer, l: *List, given: W.DrawnCommand, kind: Kind) !void {
    const b = &l.bound[@backingInt(kind)];
    var n: Noted = .{ .it = given, .targets = if (kind == .draws) l.into else none, .program = try b.getProgram(l.arena.allocator()) };
    if (n.program.len != 0) n.it.pipeline = n.program[0].handle;
    var all: std.ArrayList(Read) = .empty;
    n.it.picks = try eachRead(b, Noting{ .l = l, .all = &all });
    u.note(commands, l, n, all.items);
}

/// Gives `to` each descriptor that what's bound reads. True if its shaders may pick others.
fn eachRead(b: *const Bound, to: anytype) !bool {
    var picks = false;
    for (b.parts) |part| for ((part orelse continue).it.stages) |s| {
        const bindings = if (s.stage != null) (if (s.code) |c| c.bindings else null) else null;
        for (bindings orelse {
            picks = true;
            continue;
        }) |x| {
            if (x.kind != .shader and x.kind != .unordered) continue;
            if (x.count >= most_listed) {
                picks = true;
                continue;
            }
            if (x.space >= b.sets.items.len) continue;
            const it: W.DrawnTexture = .{ .handle = 0, .stage = .from(s.stage), .register = x.first, .space = x.space, .written = x.kind == .unordered };
            switch (b.sets.items[x.space]) {
                .none => {},
                .set => |set| for (0..x.count) |i| try to.add(.{ .at = .{ .place = .{ .set = set, .place = .{ .binding = x.first, .element = @intCast(i) } } }, .it = it }),
                .pushed => |all| for (all.items) |p| if (p.place.binding == x.first and p.place.element < x.count) try to.add(.{ .at = .{ .view = p.view }, .it = it }),
            }
        }
    };
    return picks;
}

// Giving them to the frame

/// `given` is about to be submitted. Null for one begun before Wraith came.
pub fn ran(u: *Uses, queue: Vk.VkQueue, given: ?*Vulkan.List) void {
    if (!u.taking.isOn()) return;
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    const f = u.taking.frame orelse return;
    if (!u.taking.isOn()) return;
    const l: ?*List = if (given) |x| &x.uses else null;
    Listed.ran(u, f, queue, l, "vkQueueSubmit", if (l) |x| if (x.clock) |c| c.rate else 0 else 0);
}

/// What a submit waits for on other queues can only be waited for by it.
pub const waits_first = false;

/// An image as it is before what's being submitted, in what `sendReads` submits.
pub fn copyRead(u: *Uses, on: *gpu.vulkan.Device, handle: u64, level: u32, layer: u32, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
    const v = u.of();
    const held = try v.borrow(u.a, @backingInt(on.device), handle) orelse return error.Failed;
    defer held.drop();
    const x = try on.share(null, held.texture, .{ .level = .{ .at = level }, .layer = layer }, null, why);
    // It has to last till the copy's done
    if (on.sending()) |sent| v.readBy(handle, sent);
    return x;
}

pub fn sendReads(_: *Uses, on: *gpu.vulkan.Device) void {
    if (on.next == null) return;
    _ = on.send(&.{}) catch |err| log.debug("can't copy what a command buffer reads: {t}", .{err});
}

/// What `l` copied is let go of as its others are.
pub fn ranOn(_: *Uses, _: *List, _: *gpu.vulkan.Device) error{OutOfMemory}!void {}

/// What something reads now. Under the textures' lock.
pub fn readNow(u: *Uses, r: *const Read) ?W.DrawnTexture {
    var it = r.it;
    it.handle = if (r.at == .image) r.at.image else viewed: {
        const view = u.viewOf(r.at) orelse return null;
        it.level = view.range.baseMipLevel;
        break :viewed view.image;
    };
    return it;
}

/// Under the textures' lock.
pub fn aboutTarget(u: *Uses, image: u64) ?Listed.About {
    const what = u.of().knownAs(image) orelse return null;
    return .{ .width = what.width, .height = what.height, .format = Vulkan.nameOf(@fromBackingInt(@bitCast(what.format))) };
}
