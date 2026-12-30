//! Vulkan. A swapchain made before our hooks is unknown, so the game is told it's out of date and makes a new one.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const hook = @import("host_hook");
const window = @import("lib_window");
const os = @import("lib_os");
const math = @import("lib_math");
const StringPool = @import("lib_memory").StringPool;
const root = @import("../root.zig");
const presents = @import("../presents/root.zig");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const handed = @import("../presents/handed.zig");
const devices = @import("lib_devices").vulkan;
const Tracker = @import("../presents/tracker.zig").Tracker;

const log = std.log.scoped(.presents);
const sys = os.sys;
const F = sys.Win32.Foundation;

/// How often to tell the game a swapchain is out of date before giving up.
const max_requests = 3;

/// Calls nested on a thread, so a layer's going into the driver is reported once.
var presenting: os.thread.Count = .{};

const CreateDevice = hook.Method(Path.onCreateDevice);
const QueuePresent = hook.Method(Path.onPresent);
const CreateSwapchain = hook.Method(Path.onCreateSwapchain);
const DestroySwapchain = hook.Method(Path.onDestroySwapchain);
const SurfaceCaps = hook.Method(Path.onSurfaceCaps);
const SurfaceCaps2 = hook.Method(Path.onSurfaceCaps2);

const methods = .{ .CreateDevice = CreateDevice, .QueuePresent = QueuePresent, .CreateSwapchain = CreateSwapchain, .DestroySwapchain = DestroySwapchain, .SurfaceCaps = SurfaceCaps, .SurfaceCaps2 = SurfaceCaps2 };

fn Of(comptime Table: type, comptime name: []const u8) type {
    return @FieldType(Table, name);
}

/// Our own instance and its GPUs, which keeps the drivers loaded while they're hooked.
const Probe = struct {
    instance: devices.Instance,
    gpus: [devices.max_gpus]Gpu = undefined,
    len: usize = 0,

    const Gpu = struct {
        handle: Vk.VkPhysicalDevice,
        discrete: bool,
        vendor: u32,
        device: u32,
        family: u32,

        /// Where its driver's functions are, which a device of the game's is known by.
        signature: [signed.len]usize,

        hooked: [hooked.len]usize,
    };

    /// Layers rarely take these, so they're the driver's.
    const signed = [_][:0]const u8{ "vkCreateSampler", "vkCreateImageView", "vkCreateBuffer", "vkCmdDraw" };

    const hooked = [_][:0]const u8{ "vkQueuePresentKHR", "vkCreateSwapchainKHR", "vkDestroySwapchainKHR" };

    fn create() !Probe {
        var p: Probe = .{ .instance = try .create(.{}) };
        errdefer p.destroy();
        var buf: [devices.max_gpus]Vk.VkPhysicalDevice = undefined;
        for (p.instance.gpus(&buf)) |gpu| {
            p.gpus[p.len] = p.look(gpu) catch |err| {
                log.debug("can't look at a Vulkan GPU: {t}", .{err});
                continue;
            };
            p.len += 1;
        }
        return if (p.len == 0) error.NoVulkanDevice else p;
    }

    fn destroy(p: *const Probe) void {
        p.instance.destroy();
    }

    fn look(p: *const Probe, gpu: Vk.VkPhysicalDevice) !Gpu {
        const family = p.instance.graphicsFamily(gpu) orelse return error.NoGraphicsQueue;
        const properties = p.instance.propertiesOf(gpu);
        const device = try p.instance.createDevice(gpu, family, &.{});
        const destroyDevice: Of(Vk.Device, "vkDestroyDevice") = @ptrCast(Vk.vkGetDeviceProcAddr(device, "vkDestroyDevice").?);
        defer destroyDevice(device, null);
        const g: Gpu = .{
            .handle = gpu,
            .discrete = properties.deviceType == .VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU,
            .vendor = properties.vendorID,
            .device = properties.deviceID,
            .family = family,
            .signature = addressesOf(device, signed),
            .hooked = addressesOf(device, hooked),
        };
        if (std.mem.indexOfScalar(usize, &g.hooked, 0) != null) return error.NoSwapchains;
        return g;
    }

    /// 0 for missing ones.
    fn addressesOf(device: Vk.VkDevice, names: anytype) [names.len]usize {
        var out: [names.len]usize = undefined;
        for (names, &out) |name, *at| at.* = @intFromPtr(Vk.vkGetDeviceProcAddr(device, name));
        return out;
    }

    /// Our handle for the GPU that `device` is on: the one with the same driver functions, or else a discrete one.
    fn gpuOf(p: *const Probe, device: Vk.VkDevice) *const Gpu {
        const signature = addressesOf(device, signed);
        var best: *const Gpu = &p.gpus[0];
        var most: u32 = 0;
        for (p.gpus[0..p.len]) |*g| {
            var score: u32 = @intFromBool(g.discrete);
            for (signature, g.signature) |a, b| {
                if (a != 0 and a == b) score += 2;
            }
            if (score > most) {
                best = g;
                most = score;
            }
        }
        return best;
    }
};

/// What the loader keeps at a handle, from its loader_common.h.
const loader = struct {
    const instance_magic = 0x10ADED010110ADED;
    const gpu_magic = 0x10ADED020210ADED;
    const OfInstance = extern struct { dispatch: usize, magic: u64 };
    const OfGpu = extern struct { dispatch: usize, instance: Vk.VkInstance, magic: u64 };

    /// The instance that `gpu` came from, if its memory looks as expected.
    fn instanceOf(gpu: Vk.VkPhysicalDevice) ?Vk.VkInstance {
        const g = at(OfGpu, @backingInt(gpu)) orelse return null;
        if (g.magic != gpu_magic) return null;
        const i = at(OfInstance, @backingInt(g.instance)) orelse return null;
        return if (i.magic == instance_magic) g.instance else null;
    }

    fn at(comptime T: type, address: usize) ?*const T {
        return if (address == 0 or address % @alignOf(T) != 0) null else @ptrFromInt(address);
    }
};

/// The semaphores a present waits on, passed through whatever draws on its frame.
const Chain = struct {
    waits: []const u64,

    /// What was given last, and the one before, which its taker's still reading.
    given: [2]u64 = undefined,

    next: u1 = 0,
    changed: bool = false,

    /// What to wait on before signaling `signal`, which the next caller waits on. Valid until the next call.
    fn pass(c: *Chain, signal: u64) []const u64 {
        const waits = c.waits;
        if (signal == 0) return waits;
        c.given[c.next] = signal;
        c.waits = (&c.given[c.next])[0..1];
        c.next +%= 1;
        c.changed = true;
        return waits;
    }
};

/// One of the game's.
const Swapchain = struct {
    handle: Vk.VkSwapchainKHR,

    /// Made while hooked, so the rest is filled in.
    known: bool = false,

    /// Times the game's been told it's out of date.
    requests: u8 = 0,

    device: Vk.VkDevice = sys.none(Vk.VkDevice),
    format: Vk.VkFormat = .VK_FORMAT_UNDEFINED,
    color_space: Vk.VkColorSpaceKHR = .VK_COLOR_SPACE_SRGB_NONLINEAR_KHR,
    extent: Vk.VkExtent2D = .{},
    images: u32 = 0,
    mode: Vk.VkPresentModeKHR = .VK_PRESENT_MODE_FIFO_KHR,
    window: ?window.Handle = null,

    /// The game's instance, or ours if unknown. None until its first present.
    instance: Vk.VkInstance = sys.none(Vk.VkInstance),

    gpu: Vk.VkPhysicalDevice = sys.none(Vk.VkPhysicalDevice),
    family: u32 = 0,
    copyable: bool = false,

    /// The image being presented.
    image: u32 = 0,
};

/// One at a time, as what `hook.Method` keeps is static.
pub const Path = struct {
    gpa: std.mem.Allocator,
    probe: Probe,
    tracker: Tracker(Source),

    /// For all that follows but `chain`, as games make and ask about these on several threads.
    lock: os.sync.RwLock = .{},

    swapchains: std.hash_map.Auto(Vk.VkSwapchainKHR, *Swapchain) = .empty,

    /// The game's instance and its GPUs, as far as `learn` has seen.
    instance: Vk.VkInstance = sys.none(Vk.VkInstance),

    gpus: [devices.max_gpus]Vk.VkPhysicalDevice = undefined,
    gpu_count: usize = 0,

    /// The loader's, for which extensions a GPU has.
    enumerate: ?Of(Vk.Instance, "vkEnumerateDeviceExtensionProperties") = null,

    /// What the last surfaces asked about let their images be used for.
    surfaces: [8]Surface = @splat(.{}),

    next_surface: usize = 0,

    /// The present under way's, while its frame is drawn on.
    chain: ?*Chain = null,

    const Surface = struct {
        handle: Vk.VkSurfaceKHR = sys.none(Vk.VkSurfaceKHR),
        usage: Vk.VkImageUsageFlags = .{},
    };

    /// The game's instance and its GPUs, for the next runtime.
    const Learnt = struct { instance: Vk.VkInstance, gpus: [devices.max_gpus]Vk.VkPhysicalDevice, count: usize };

    /// Reports nothing until `enable`. `error.NotInUse` if the game hasn't loaded Vulkan.
    pub fn create(gpa: std.mem.Allocator, listener: presents.Listener) !*Path {
        return make(gpa, listener, null);
    }

    /// As `create`, knowing the swapchains the runtime before us did, so the game keeps them.
    pub fn createFrom(gpa: std.mem.Allocator, listener: presents.Listener, from: Reader) !*Path {
        return make(gpa, listener, from);
    }

    /// Leaves the next runtime the swapchains we know, and what the game asked about.
    pub fn handOver(p: *Path, out: *Writer) error{OutOfMemory}!void {
        p.lock.lockShared();
        defer p.lock.unlockShared();
        var known: std.ArrayList(Swapchain) = .empty;
        defer known.deinit(out.gpa);
        var it = p.swapchains.valueIterator();
        while (it.next()) |s| if (s.*.known) try known.append(out.gpa, s.*.*);
        try out.put(Swapchain, "vulkan.swapchains", known.items);
        try out.put(Surface, "vulkan.surfaces", &p.surfaces);
        var learnt: Learnt = .{ .instance = p.instance, .gpus = @splat(sys.none(Vk.VkPhysicalDevice)), .count = p.gpu_count };
        @memcpy(learnt.gpus[0..p.gpu_count], p.gpus[0..p.gpu_count]);
        try out.put(Learnt, "vulkan.learnt", &.{learnt});
    }

    /// Before any hook's in.
    fn take(p: *Path, from: Reader) void {
        if (from.one(Learnt, "vulkan.learnt")) |l| {
            p.instance = l.instance;
            p.gpus = l.gpus;
            p.gpu_count = @min(l.count, l.gpus.len);
        }
        for (from.get(Surface, "vulkan.surfaces") orelse &.{}, 0..) |s, i| {
            if (i < p.surfaces.len) p.surfaces[i] = s;
        }
        for (from.get(Swapchain, "vulkan.swapchains") orelse &.{}) |was| {
            const s = p.record(was.handle) orelse continue;
            s.* = was;
            // Our objects from then are gone
            s.instance = sys.none(Vk.VkInstance);
            s.gpu = sys.none(Vk.VkPhysicalDevice);
        }
    }

    /// Finds which GPU `s` is on, from its device. Only call while it's presenting.
    fn placeOn(p: *Path, s: *Swapchain) void {
        const gpu = p.probe.gpuOf(s.device);
        s.instance, s.gpu = p.gameGpu(gpu) orelse .{ p.probe.instance.handle, gpu.handle };
        s.family = gpu.family;
    }

    fn make(gpa: std.mem.Allocator, listener: presents.Listener, from: ?Reader) !*Path {
        const dll = os.module.findBase("vulkan-1.dll") orelse return error.NotInUse;
        const p = try gpa.create(Path);
        p.* = .{ .gpa = gpa, .probe = undefined, .tracker = .{ .names = .init(gpa), .listener = listener, .source = .{} } };
        {
            errdefer if (unhook()) p.free();
            if (from) |f| p.take(f);
            // Before the probe, which is slow enough for the game to make its device first
            if (os.module.findExport(dll, "vkEnumerateDeviceExtensionProperties")) |at| p.enumerate = @ptrFromInt(at);
            if (os.module.findExport(dll, "vkCreateDevice")) |at| _ = try CreateDevice.add(p, at, root.hooking);
            // Its devices aren't the game's
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            p.probe = try .create();
        }
        errdefer _ = p.destroy();
        // Hooks presents last, so any new swapchain is known by its first one
        inline for (.{ DestroySwapchain, CreateSwapchain, QueuePresent }, .{ 2, 1, 0 }) |M, i| {
            for (p.probe.gpus[0..p.probe.len]) |gpu| _ = try M.add(p, gpu.hooked[i], root.hooking);
        }
        // The loader's own, as the GPU the game passes it is the loader's
        inline for (.{ SurfaceCaps, SurfaceCaps2 }, .{ "vkGetPhysicalDeviceSurfaceCapabilitiesKHR", "vkGetPhysicalDeviceSurfaceCapabilities2KHR" }) |M, name| {
            if (os.module.findExport(dll, name)) |at| _ = try M.add(p, at, root.hooking);
        }
        return p;
    }

    pub fn enable(p: *Path) void {
        p.tracker.enable();
    }

    /// Unhooks, waiting for calls in flight. False if one never left, and then it's left there.
    pub fn destroy(p: *Path) bool {
        if (!unhook()) return false;
        p.probe.destroy();
        p.free();
        return true;
    }

    fn unhook() bool {
        return handed.remove(methods);
    }

    /// All but the probe.
    fn free(p: *Path) void {
        p.tracker.deinit();
        var it = p.swapchains.valueIterator();
        while (it.next()) |s| p.gpa.destroy(s.*);
        p.swapchains.deinit(p.gpa);
        p.gpa.destroy(p);
    }

    /// Adds our work to the current frame. Returns what to wait on before signaling `signal`. 0 only asks. Null outside a frame.
    pub fn chainOn(p: *Path, signal: u64) ?[]const u64 {
        return (p.chain orelse return null).pass(signal);
    }

    /// The record for `handle`, made if new. Null only if out of memory.
    fn record(p: *Path, handle: Vk.VkSwapchainKHR) ?*Swapchain {
        {
            p.lock.lockShared();
            defer p.lock.unlockShared();
            if (p.swapchains.get(handle)) |s| return s;
        }
        p.lock.lock();
        defer p.lock.unlock();
        const entry = p.swapchains.getOrPut(p.gpa, handle) catch return null;
        if (entry.found_existing) return entry.value_ptr.*;
        const s = p.gpa.create(Swapchain) catch {
            p.swapchains.removeByPtr(entry.key_ptr);
            return null;
        };
        s.* = .{ .handle = handle };
        entry.value_ptr.* = s;
        return s;
    }

    fn onCreateDevice(p: *Path, original: Of(Vk.Instance, "vkCreateDevice"), gpu: Vk.VkPhysicalDevice, info: ?*Vk.VkDeviceCreateInfo, allocator: ?*Vk.VkAllocationCallbacks, out: ?*Vk.VkDevice) Vk.VkResult {
        return p.createDevice(original, gpu, info, allocator, out);
    }

    /// Adds what's needed to open D3D11 textures, for copying its frames to our windows.
    fn createDevice(p: *Path, original: Of(Vk.Instance, "vkCreateDevice"), gpu: Vk.VkPhysicalDevice, info: ?*Vk.VkDeviceCreateInfo, allocator: ?*Vk.VkAllocationCallbacks, out: ?*Vk.VkDevice) Vk.VkResult {
        const given = info orelse return original(gpu, info, allocator, out);
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const names = (p.withSharing(arena.allocator(), gpu, given) catch null) orelse return original(gpu, info, allocator, out);
        var asked = given.*;
        asked.enabledExtensionCount = @intCast(names.len);
        asked.ppEnabledExtensionNames = &names[0];
        const result = original(gpu, &asked, allocator, out);
        if (result == .VK_SUCCESS) return result;
        log.warn("can't make the game's Vulkan device share frames, so it's unchanged: {d}", .{@backingInt(result)});
        return original(gpu, info, allocator, out);
    }

    /// The extensions in `given` plus the ones needed for sharing. Null if the GPU can't share, or they're all there.
    fn withSharing(p: *Path, a: std.mem.Allocator, gpu: Vk.VkPhysicalDevice, given: *const Vk.VkDeviceCreateInfo) error{OutOfMemory}!?[]?[*:0]const u8 {
        const enumerate = p.enumerate orelse return null;
        var count: u32 = 0;
        if (enumerate(gpu, null, &count, null) != .VK_SUCCESS or count == 0) return null;
        const all = try a.alloc(Vk.VkExtensionProperties, count);
        if (@backingInt(enumerate(gpu, null, &count, &all[0])) < 0) return null;
        const asked: []const ?[*:0]const u8 = if (given.ppEnabledExtensionNames) |names| @as([*]const ?[*:0]const u8, @ptrCast(names))[0..given.enabledExtensionCount] else &.{};
        var names: std.ArrayList(?[*:0]const u8) = .empty;
        try names.appendSlice(a, asked);
        for (devices.sharing, 1..) |name, i| {
            const there = for (all[0..count]) |*one| {
                if (std.mem.eql(u8, std.mem.sliceTo(&one.extensionName, 0), std.mem.span(name.?))) break true;
            } else false;
            if (!there) {
                // The last is the one that does it
                if (i == devices.sharing.len) return null;
                continue;
            }
            for (asked) |one| {
                if (std.mem.orderZ(u8, one orelse continue, name.?) == .eq) break;
            } else try names.append(a, name);
        }
        return if (names.items.len == asked.len) null else names.items;
    }

    fn onCreateSwapchain(p: *Path, original: Of(Vk.Device, "vkCreateSwapchainKHR"), device: Vk.VkDevice, info: ?*Vk.VkSwapchainCreateInfoKHR, allocator: ?*Vk.VkAllocationCallbacks, out: ?*Vk.VkSwapchainKHR) Vk.VkResult {
        const given = info orelse return original(device, info, allocator, out);
        var asked = given.*;
        // For captures, which copy out of them
        if (p.usageOf(asked.surface).VK_IMAGE_USAGE_TRANSFER_SRC_BIT) asked.imageUsage.VK_IMAGE_USAGE_TRANSFER_SRC_BIT = true;
        const result = original(device, &asked, allocator, out);
        const size = asked.imageExtent;
        if (result != .VK_SUCCESS) {
            log.warn("can't make the game's {d}x{d} Vulkan swapchain: {d}", .{ size.width, size.height, @backingInt(result) });
            return result;
        }
        const s = p.record(out.?.*) orelse return result;
        s.* = .{
            .handle = s.handle,
            .known = true,
            .device = device,
            .format = asked.imageFormat,
            .color_space = asked.imageColorSpace,
            .extent = size,
            .images = asked.minImageCount,
            .mode = asked.presentMode,
            .window = windowOfSize(size),
            .copyable = asked.imageUsage.VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
        };
        return result;
    }

    fn onDestroySwapchain(p: *Path, original: Of(Vk.Device, "vkDestroySwapchainKHR"), device: Vk.VkDevice, handle: Vk.VkSwapchainKHR, allocator: ?*Vk.VkAllocationCallbacks) void {
        p.lock.lock();
        const gone = p.swapchains.fetchRemove(handle);
        p.lock.unlock();
        if (gone) |entry| {
            // Before its images are freed, so our objects using them are freed first
            p.tracker.remove(entry.value);
            p.gpa.destroy(entry.value);
        }
        original(device, handle, allocator);
    }

    fn onPresent(p: *Path, original: Of(Vk.Device, "vkQueuePresentKHR"), queue: Vk.VkQueue, info: ?*Vk.VkPresentInfoKHR) Vk.VkResult {
        const outer = presenting.enter() == 1;
        defer _ = presenting.leave();
        const given = info orelse return original(queue, info);
        if (!outer or given.swapchainCount == 0) return original(queue, info);

        var asked = given.*;
        var chain: Chain = .{ .waits = &.{} };
        if (asked.waitSemaphoreCount != 0) chain.waits = @as([*]const u64, @ptrCast(asked.pWaitSemaphores.?))[0..asked.waitSemaphoreCount];
        const handles: [*]const Vk.VkSwapchainKHR = @ptrCast(asked.pSwapchains.?);
        const images: [*]const u32 = @ptrCast(asked.pImageIndices.?);
        var remake = false;
        var reported = false;
        p.tracker.source.queue = queue;
        for (handles[0..asked.swapchainCount], images) |handle, image| {
            const s = p.record(handle) orelse continue;
            if (!s.known) {
                if (requestRemake(s)) remake = true;
                continue;
            }
            s.image = image;
            if (s.gpu == sys.none(Vk.VkPhysicalDevice)) p.placeOn(s);
            p.chain = &chain;
            if (p.tracker.present(s)) reported = true;
            p.chain = null;
        }
        if (chain.changed) {
            asked.waitSemaphoreCount = @intCast(chain.waits.len);
            asked.pWaitSemaphores = @ptrCast(@constCast(chain.waits.ptr));
        }
        const result = original(queue, &asked);
        if (reported) p.tracker.shown();
        // It did go out, which the game needn't know
        return if (remake and @backingInt(result) >= 0) .VK_ERROR_OUT_OF_DATE_KHR else result;
    }

    fn requestRemake(s: *Swapchain) bool {
        if (s.requests > max_requests) return false;
        s.requests += 1;
        if (s.requests == 1) log.info("the game's Vulkan swapchain is older than Wraith, so reporting it out of date to get a new one", .{});
        if (s.requests <= max_requests) return true;
        log.warn("the game never made a new Vulkan swapchain, so Wraith can't draw on it", .{});
        return false;
    }

    // The game's instance, GPUs and surfaces, learned from its calls

    fn onSurfaceCaps(p: *Path, original: Of(Vk.Instance, "vkGetPhysicalDeviceSurfaceCapabilitiesKHR"), gpu: Vk.VkPhysicalDevice, surface: Vk.VkSurfaceKHR, caps: ?*Vk.VkSurfaceCapabilitiesKHR) Vk.VkResult {
        const result = original(gpu, surface, caps);
        if (result == .VK_SUCCESS) p.learn(gpu, surface, caps.?.supportedUsageFlags);
        return result;
    }

    fn onSurfaceCaps2(p: *Path, original: Of(Vk.Instance, "vkGetPhysicalDeviceSurfaceCapabilities2KHR"), gpu: Vk.VkPhysicalDevice, info: ?*Vk.VkPhysicalDeviceSurfaceInfo2KHR, caps: ?*Vk.VkSurfaceCapabilities2KHR) Vk.VkResult {
        const result = original(gpu, info, caps);
        if (result == .VK_SUCCESS) p.learn(gpu, info.?.surface, caps.?.surfaceCapabilities.supportedUsageFlags);
        return result;
    }

    fn learn(p: *Path, gpu: Vk.VkPhysicalDevice, surface: Vk.VkSurfaceKHR, usage: Vk.VkImageUsageFlags) void {
        p.lock.lock();
        defer p.lock.unlock();
        const known = for (&p.surfaces) |*s| {
            if (s.handle == surface) break s;
        } else null;
        if (known) |s| s.usage = usage else {
            p.surfaces[p.next_surface] = .{ .handle = surface, .usage = usage };
            p.next_surface = (p.next_surface + 1) % p.surfaces.len;
        }

        const instance = loader.instanceOf(gpu) orelse return;
        if (p.instance != instance) {
            p.instance = instance;
            p.gpu_count = 0;
        }
        if (std.mem.indexOfScalar(Vk.VkPhysicalDevice, p.gpus[0..p.gpu_count], gpu) != null or p.gpu_count == p.gpus.len) return;
        p.gpus[p.gpu_count] = gpu;
        p.gpu_count += 1;
    }

    /// Nothing if the game never asked.
    fn usageOf(p: *Path, surface: Vk.VkSurfaceKHR) Vk.VkImageUsageFlags {
        p.lock.lockShared();
        defer p.lock.unlockShared();
        return for (p.surfaces) |s| {
            if (s.handle == surface) break s.usage;
        } else .{};
    }

    /// The game's own handles for `ours`.
    fn gameGpu(p: *Path, ours: *const Probe.Gpu) ?struct { Vk.VkInstance, Vk.VkPhysicalDevice } {
        p.lock.lockShared();
        defer p.lock.unlockShared();
        if (p.gpu_count == 0) return null;
        const read: Of(Vk.Instance, "vkGetPhysicalDeviceProperties") = @ptrCast(Vk.vkGetInstanceProcAddr(p.instance, "vkGetPhysicalDeviceProperties") orelse return null);
        for (p.gpus[0..p.gpu_count]) |gpu| {
            var properties: Vk.VkPhysicalDeviceProperties = undefined;
            read(gpu, &properties);
            if (properties.vendorID == ours.vendor and properties.deviceID == ours.device) return .{ p.instance, gpu };
        }
        return null;
    }

    const Source = struct {
        pub const Key = *Swapchain;
        pub const noun = "swapchain";

        /// The one being presented on.
        queue: Vk.VkQueue = sys.none(Vk.VkQueue),

        pub fn windowOf(_: Source, s: Key) ?window.Handle {
            return s.window;
        }

        pub fn attach(_: Source, s: Key) !presents.Frame {
            const w = s.window orelse return error.NoWindow;
            return .{
                .device = .of(.{ .vulkan = .{
                    .device = @backingInt(s.device),
                    .swapchain = @backingInt(s.handle),
                    .instance = @backingInt(s.instance),
                    .physicalDevice = @backingInt(s.gpu),
                    .queueFamily = s.family,
                    .format = @bitCast(@backingInt(s.format)),
                    .copyable = s.copyable,
                } }),
                .window = @bitCast(@backingInt(w)),
                .colorSpace = switch (s.color_space) {
                    .VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT => .scrgb,
                    .VK_COLOR_SPACE_HDR10_ST2084_EXT => .hdr10,
                    else => .srgb,
                },
                .size = .{ .width = s.extent.width, .height = s.extent.height },
                .format = presents.nameOf(s.format, "VK_FORMAT_"),
                .buffers = s.images,
                .presents = presents.nameOf(s.mode, "VK_PRESENT_MODE_"),
                .interval = .from(@intFromBool(s.mode != .VK_PRESENT_MODE_IMMEDIATE_KHR and s.mode != .VK_PRESENT_MODE_MAILBOX_KHR)),
                .samples = 1,
            };
        }

        pub fn describe(_: Source, s: Key, f: *presents.Frame, names: *StringPool) !void {
            const read: Of(Vk.Instance, "vkGetPhysicalDeviceProperties") = @ptrCast(Vk.vkGetInstanceProcAddr(s.instance, "vkGetPhysicalDeviceProperties") orelse return error.NoGpu);
            var properties: Vk.VkPhysicalDeviceProperties = undefined;
            read(s.gpu, &properties);
            const text: *const [properties.deviceName.len]u8 = @ptrCast(&properties.deviceName);
            f.gpu = .from(try names.intern(std.mem.sliceTo(text, 0)));
        }

        pub fn measure(source: Source, s: Key, f: *presents.Frame) void {
            const v = &f.device.payload.vulkan;
            v.queue = @backingInt(source.queue);
            v.imageIndex = s.image;
        }

        /// Its handles aren't counted.
        pub fn release(_: *const presents.Frame) void {}
    };
};

/// The game's window with a client area of `size`, preferring visible ones, as a surface doesn't name its window.
fn windowOfSize(size: Vk.VkExtent2D) ?window.Handle {
    const W = sys.Win32.UI.WindowsAndMessaging;
    const Search = struct {
        size: math.Size,
        pid: u32,
        hidden: ?window.Handle = null,
        shown: ?window.Handle = null,

        fn each(w: window.Handle, context: F.LPARAM) callconv(.winapi) F.BOOL {
            const s: *@This() = @ptrFromInt(@as(usize, @bitCast(@backingInt(context))));
            var pid: u32 = 0;
            _ = W.GetWindowThreadProcessId(w, &pid);
            if (pid != s.pid or presents.our_windows.contains(w) or !std.meta.eql(window.clientSize(w), s.size)) return sys.of(true);
            if (sys.ok(W.IsWindowVisible(w))) s.shown = w else if (s.hidden == null) s.hidden = w;
            return sys.of(s.shown == null);
        }
    };
    var s: Search = .{ .size = .{ .width = size.width, .height = size.height }, .pid = sys.Win32.System.Threading.GetCurrentProcessId() };
    _ = W.EnumWindows(Search.each, window.lparam(@bitCast(@intFromPtr(&s))));
    return s.shown orelse s.hidden;
}

const tests = struct {
    const testing = std.testing;

    /// Counts reports, and draws on frames like two renderers would.
    const Drawing = struct {
        counts: presents.Recorder = .{},
        path: *Path = undefined,
        game: ?*devices.Game = null,
        semaphores: [2]Vk.VkSemaphore = undefined,

        /// What each waited on.
        waits: [2]usize = @splat(0),

        second_after_first: bool = false,

        /// Draws on the next frame only, as a semaphore can't be signalled twice without a wait.
        fn draws(d: *Drawing, game: *devices.Game) !void {
            for (&d.semaphores) |*s| s.* = try game.createSemaphore();
            d.game = game;
        }

        fn deinit(d: *Drawing) void {
            const game = d.game orelse return;
            game.waitIdle();
            for (d.semaphores) |s| game.destroySemaphore(s);
        }

        pub fn onAttach(d: *Drawing, f: *const presents.Frame) void {
            d.counts.onAttach(f);
        }

        pub fn onFrame(d: *Drawing, f: *const presents.Frame) void {
            d.counts.onFrame(f);
            const game = d.game orelse return;
            if (d.waits[0] != 0) return;
            for (d.semaphores, &d.waits, 0..) |s, *count, i| {
                const waits = d.path.chainOn(@backingInt(s)).?;
                count.* = waits.len;
                if (i == 1) d.second_after_first = waits[0] == @backingInt(d.semaphores[0]);
                game.submit(waits, s) catch {};
            }
        }

        pub fn onShown(d: *Drawing, f: *const presents.Frame) void {
            d.counts.onShown(f);
        }

        pub fn onResize(d: *Drawing, f: *const presents.Frame) void {
            d.counts.onResize(f);
        }

        pub fn onDetach(d: *Drawing, f: *const presents.Frame) void {
            d.counts.onDetach(f);
        }
    };

    const Harness = struct {
        drawing: Drawing,

        /// Vulkan loaded first, as a game's would be.
        fn init(h: *Harness) !void {
            const instance = devices.Instance.create(.{}) catch return error.SkipZigTest;
            defer instance.destroy();
            h.drawing = .{};
            h.drawing.path = Path.create(testing.allocator, .of(Drawing, &h.drawing)) catch |err| switch (err) {
                error.NoVulkan, error.NoVulkanDevice => return error.SkipZigTest,
                else => return err,
            };
            h.drawing.path.enable();
        }

        fn deinit(h: *Harness) void {
            h.drawing.deinit();
            if (!h.drawing.path.destroy() or !hook.deinit()) @panic("a call never left a hook");
        }
    };

    test "our GPU and functions are the game's" {
        var game = try devices.gameOrSkip(devices.Game.srgb);
        defer game.destroy();
        const probe: Probe = try .create();
        defer probe.destroy();
        const gpu = probe.gpuOf(game.device);
        const properties = game.instance.propertiesOf(game.gpu);
        try testing.expectEqual(properties.vendorID, gpu.vendor);
        try testing.expectEqual(properties.deviceID, gpu.device);
        try testing.expectEqual(@intFromPtr(game.fns.vkQueuePresentKHR), gpu.hooked[0]);
        try testing.expectEqual(@intFromPtr(game.fns.vkCreateSwapchainKHR), gpu.hooked[1]);
    }

    test "a GPU's handle names its instance" {
        var game = try devices.gameOrSkip(devices.Game.srgb);
        defer game.destroy();
        try testing.expectEqual(game.instance.handle, loader.instanceOf(game.gpu).?);
        var other: [4]u64 = @splat(0);
        try testing.expectEqual(null, loader.instanceOf(@fromBackingInt(@intFromPtr(&other))));
    }

    test "a swapchain from before us is made again, then reported and drawn on" {
        var game = try devices.gameOrSkip(devices.Game.srgb);
        defer game.destroy();
        try testing.expectEqual(.VK_SUCCESS, try game.present());
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        const d = &h.drawing;
        try testing.expectEqual(.VK_ERROR_OUT_OF_DATE_KHR, try game.present());
        try testing.expectEqual(1, game.remakes);
        try testing.expectEqual(0, d.counts.attaches);

        try d.draws(&game);
        try testing.expectEqual(.VK_SUCCESS, try game.present());
        try testing.expectEqual(.VK_SUCCESS, try game.present());
        try testing.expectEqual(1, d.counts.attaches);
        try testing.expectEqual(2, d.counts.frames);
        try testing.expect(d.counts.in_order and d.counts.shown == 2);
        try testing.expectEqual([2]usize{ 1, 1 }, d.waits);
        try testing.expect(d.second_after_first);
        try testing.expectEqual(null, d.path.chainOn(0));

        const f = d.counts.last.?;
        const v = f.device.get().?.vulkan;
        try testing.expectEqual(game.window, presents.windowOf(&f));
        try testing.expectEqual(@backingInt(game.device), v.device);
        try testing.expectEqual(@backingInt(game.queue), v.queue);
        try testing.expectEqual(game.extent.width, f.size.width);
        try testing.expectEqual(.srgb, f.colorSpace);
        try testing.expect(f.gpu.len > 0 and f.format.len > 0 and f.presents.len > 0 and f.buffers > 0);
        try testing.expectEqual(@backingInt(game.swapchain), v.swapchain);
        try testing.expectEqual(@as(u32, @bitCast(@backingInt(game.format))), v.format);
        // Found when it remade its swapchain
        try testing.expectEqual(@backingInt(game.instance.handle), v.instance);
        try testing.expectEqual(@backingInt(game.gpu), v.physicalDevice);
    }

    test "a swapchain is still known to the next runtime, so it isn't made again" {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        var game = try devices.gameOrSkip(devices.Game.srgb);
        defer game.destroy();
        const counts = &h.drawing.counts;
        try testing.expectEqual(.VK_SUCCESS, try game.present());
        const before = counts.last.?.device.get().?.vulkan;
        h.drawing.path = try handed.reloaded(h.drawing.path, h.drawing.path.tracker.listener);
        h.drawing.path.enable();
        try testing.expectEqual(.VK_SUCCESS, try game.present());
        try testing.expectEqual(0, game.remakes);
        try testing.expectEqual(2, counts.attaches);
        try testing.expectEqual(game.extent.width, counts.last.?.size.width);
        try testing.expectEqual(before, counts.last.?.device.get().?.vulkan);
    }

    test "a swapchain the game replaces is let go of, and the next reported" {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        var game = try devices.gameOrSkip(devices.Game.srgb);
        defer game.destroy();
        const counts = &h.drawing.counts;
        try testing.expectEqual(.VK_SUCCESS, try game.present());
        try testing.expectEqual(1, counts.frames);
        try testing.expectEqual(0, game.remakes);
        try game.makeSwapchain();
        try testing.expectEqual(1, counts.detaches);
        try testing.expectEqual(.VK_SUCCESS, try game.present());
        try testing.expectEqual(2, counts.attaches);
        try testing.expectEqual(@backingInt(game.swapchain), counts.last.?.device.get().?.vulkan.swapchain);
    }

    test "a game's device can open D3D11's textures, which it never asked for" {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        const instance: devices.Instance = try .create(.{});
        defer instance.destroy();
        var buf: [devices.max_gpus]Vk.VkPhysicalDevice = undefined;
        const gpu = instance.gpus(&buf)[0];
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        if (try h.drawing.path.withSharing(arena.allocator(), gpu, &.{}) == null) return error.SkipZigTest;
        const device = try instance.createDevice(gpu, instance.graphicsFamily(gpu).?, &.{});
        const fns: Vk.Device = .load(device);
        defer fns.vkDestroyDevice(device, null);
        try testing.expect(fns.has(.vkGetMemoryWin32HandlePropertiesKHR));
    }

    test "a swapchain in HDR says so" {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        var game = try devices.gameOrSkip(.VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT);
        defer game.destroy();
        try testing.expectEqual(.VK_SUCCESS, try game.present());
        try testing.expectEqual(.scrgb, h.drawing.counts.last.?.colorSpace);
    }

    test "semaphores pass from each who draws to the next" {
        const game = [_]u64{ 10, 11 };
        var c: Chain = .{ .waits = &game };
        try testing.expectEqualSlices(u64, &game, c.pass(0));
        try testing.expect(!c.changed);
        try testing.expectEqualSlices(u64, &game, c.pass(5));
        const second = c.pass(6);
        try testing.expectEqualSlices(u64, &.{5}, second);
        try testing.expectEqualSlices(u64, &.{6}, c.pass(7));
        try testing.expect(c.changed);
        try testing.expectEqualSlices(u64, &.{7}, c.waits);
    }
};

test {
    _ = tests;
}
