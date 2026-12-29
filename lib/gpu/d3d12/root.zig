//! `Device` for D3D12, by our own command lists on the game's queue.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const Shared = @import("../Shared.zig");
const dxgi = @import("../dxgi.zig");

const sys = os.sys;
const com = os.com;
const D = sys.Win32.Graphics.Direct3D12;
const Dxgi = sys.Win32.Graphics.Dxgi;
const FORMAT = Dxgi.Common.DXGI_FORMAT;
const Threading = sys.Win32.System.Threading;
const Error = root.Error;
const Failure = root.Failure;
const Form = dxgi.Form;
const check = dxgi.check;
const Resource = D.ID3D12Resource;

const all_parts = D.D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
const common: D.D3D12_RESOURCE_STATES = .D3D12_RESOURCE_STATE_COMMON;
const copied_from: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true };
const copied_to: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_DEST = true };

pub const Painter = @import("Painter.zig");

/// What `function` makes as a `T`, which it takes the id of and a pointer for last.
pub fn made(comptime T: type, function: anytype, args: anytype) Failure!*T {
    var out: *anyopaque = undefined;
    try check(@call(.auto, function, args ++ .{ @constCast(&T.IID), &out }));
    return @ptrCast(@alignCast(out));
}

/// The frame about to be shown, which the caller releases.
pub fn backOf(chain: *Dxgi.IDXGISwapChain3) Failure!*D.ID3D12Resource {
    return made(D.ID3D12Resource, Dxgi.IDXGISwapChain3.GetBuffer, .{ chain, chain.GetCurrentBackBufferIndex() });
}

pub fn signatureOf(device: *D.ID3D12Device, desc: *D.D3D12_ROOT_SIGNATURE_DESC) Failure!*D.ID3D12RootSignature {
    const serialize = os.module.lazy("d3d12.dll", "D3D12SerializeRootSignature", D.D3D12SerializeRootSignature_fn) orelse return error.Failed;
    var blob: *sys.Win32.Graphics.Direct3D.ID3DBlob = undefined;
    try check(serialize(desc, .D3D_ROOT_SIGNATURE_VERSION_1, &blob, null));
    defer com.release(blob);
    return made(D.ID3D12RootSignature, D.ID3D12Device.CreateRootSignature, .{ device, 0, blob.GetBufferPointer().?, blob.GetBufferSize() });
}

/// Moves part `index` of `texture` from one state to another.
pub fn move(list: *D.ID3D12GraphicsCommandList, texture: *D.ID3D12Resource, index: u32, from: D.D3D12_RESOURCE_STATES, to: D.D3D12_RESOURCE_STATES) void {
    var barrier: D.D3D12_RESOURCE_BARRIER = .{ .Type = .D3D12_RESOURCE_BARRIER_TYPE_TRANSITION, .Anonymous = .{ .Transition = .{ .pResource = texture, .Subresource = index, .StateBefore = from, .StateAfter = to } } };
    list.ResourceBarrier(1, &barrier);
}

pub const Spots = @import("Spots.zig");

fn partOf(texture: *D.ID3D12Resource, index: u32) D.D3D12_TEXTURE_COPY_LOCATION {
    return .{ .pResource = texture, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = index } };
}

/// The game's, which the caller releases.
fn resourceOf(texture: root.Texture, why: *root.Unsupported) Error!*Resource {
    if (texture.handle == 0) return error.Failed;
    return com.query(Resource, @ptrFromInt(std.math.cast(usize, texture.handle) orelse return error.Failed)) orelse root.unsupported(why, .not_2d);
}

/// Both `ClearUnorderedAccessView`s. The handle's a number, as Zig passes a struct like it wrong here on x86.
pub const ClearUnordered = fn (*D.ID3D12GraphicsCommandList, u64, D.D3D12_CPU_DESCRIPTOR_HANDLE, *D.ID3D12Resource, *const anyopaque, u32, ?*sys.Win32.Foundation.RECT) callconv(.winapi) void;

pub const Device = struct {
    /// Buffers that are free are let go past this many bytes.
    const most_free = 64 << 20;

    /// The longest wait for the GPU as it's closed, in milliseconds.
    pub const patience = 2000;

    a: std.mem.Allocator,
    refs: os.atomic.Value(u32) = .init(1),
    device: *D.ID3D12Device,
    queue: *D.ID3D12CommandQueue,
    fence: *D.ID3D12Fence,

    shares: Shared.Shares(Device) = .{},

    /// What's shared since the last `send`, and the game's textures it's from. On the thread the game presents on.
    open: ?Commands = null,

    used: std.ArrayList(*anyopaque) = .empty,

    /// For what follows.
    lock: os.sync.Mutex = .{},

    /// What the fence comes to once the GPU's done with all of ours.
    sent: u64 = 0,

    commands: std.ArrayList(Commands) = .empty,
    buffers: std.ArrayList(Buffer) = .empty,
    retired: std.ArrayList(Retired) = .empty,

    /// Freed once the fence is at `done`.
    const Retired = struct {
        it: union(enum) { object: *anyopaque, shared: *Shared },
        done: u64,

        fn free(r: Retired) void {
            switch (r.it) {
                .object => |x| com.release(x),
                .shared => |x| x.release(),
            }
        }
    };

    pub const Commands = struct {
        allocator: *D.ID3D12CommandAllocator,
        list: *D.ID3D12GraphicsCommandList,
        done: u64 = 0,

        pub fn deinit(c: Commands) void {
            com.release(c.list);
            com.release(c.allocator);
        }
    };

    /// Free once the fence is at `done`.
    pub const Buffer = struct {
        kind: Kind,
        resource: *D.ID3D12Resource,
        size: u64,
        done: u64 = 0,

        /// The game's, which it can't free while it's copied from.
        source: ?*D.ID3D12Resource = null,

        /// What we do to it, or that it's only copied through.
        pub const Kind = enum { read, write, through };
    };

    /// With references of its own to both.
    pub fn create(a: std.mem.Allocator, device: *D.ID3D12Device, queue: *D.ID3D12CommandQueue) Failure!*Device {
        const d = try a.create(Device);
        errdefer a.destroy(d);
        d.* = .{ .a = a, .device = device, .queue = queue, .fence = try made(D.ID3D12Fence, D.ID3D12Device.CreateFence, .{ device, 0, D.D3D12_FENCE_FLAGS{} }) };
        com.addRef(device);
        com.addRef(queue);
        return d;
    }

    /// One for another of the game's queues.
    pub fn like(d: *const Device, queue: *D.ID3D12CommandQueue) Failure!*Device {
        return create(d.a, d.device, queue);
    }

    /// Has `sent` be what's reached once the GPU's done with all the queue's been given.
    pub fn follow(d: *Device) Failure!void {
        _ = try d.mark();
    }

    /// Whether what draws use can be copied on its queue.
    pub fn canDraw(d: *const Device) bool {
        return d.queue.GetDesc().Type == .D3D12_COMMAND_LIST_TYPE_DIRECT;
    }

    /// A `Shared` one there, whose texture's always in the common state between lists.
    pub const Held = struct {
        texture: *Resource,

        /// What it goes through where its format isn't the game's. Made as they're needed.
        buffer: ?*Resource = null,

        /// What samples are resolved into first.
        resolved: ?*Resource = null,
    };

    pub fn makeShared(d: *Device, shape: *const Shared.Shape, x: *Shared) Failure!Held {
        // Another device reads it, which doesn't share states
        const flags: D.D3D12_RESOURCE_FLAGS = .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = true, .D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_ACCESS = true };
        const texture = try d.makeTexture(shape.size, shape.format, flags, .{ .D3D12_HEAP_FLAG_SHARED = true });
        errdefer com.release(texture);
        var handle: sys.Win32.Foundation.HANDLE = undefined;
        const generic_all = 0x10000000;
        try check(d.device.CreateSharedHandle(@ptrCast(texture), null, generic_all, null, &handle));
        x.handle = @bitCast(@backingInt(handle));
        x.is_nt = true;
        return .{ .texture = texture };
    }

    pub fn makeTexture(d: *Device, size: [2]u32, format: FORMAT, flags: D.D3D12_RESOURCE_FLAGS, on: D.D3D12_HEAP_FLAGS) Failure!*Resource {
        var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
        var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = size[0], .Height = size[1], .DepthOrArraySize = 1, .MipLevels = 1, .Format = format, .SampleDesc = .{ .Count = 1 }, .Flags = flags };
        return made(Resource, D.ID3D12Device.CreateCommittedResource, .{ d.device, &heap, on, &desc, common, null });
    }

    pub fn freeShared(d: *Device, held: *Held) void {
        for (objectsIn(held)) |x| if (x) |object| d.retire(object);
    }

    /// Each has to last as long as a list that copies into it.
    fn objectsIn(held: *const Held) [3]?*anyopaque {
        return .{ held.texture, held.buffer, held.resolved };
    }

    /// As `objectsIn`, of one of its `shares`.
    pub fn objectsOf(d: *Device, x: *const Shared) [3]?*anyopaque {
        return objectsIn(&(d.shares.find(x) orelse return @splat(null)).held);
    }

    pub fn fenceOf(d: *Device) ?Shared.Fence {
        return .{ .d3d12 = d.fence };
    }

    /// What the fence comes to once the GPU's done with all it's been given. Any thread.
    pub fn mark(d: *Device) Failure!u64 {
        d.lock.lock();
        defer d.lock.unlock();
        return d.next();
    }

    pub fn reached(d: *Device) Failure!u64 {
        // The fence says all's done then too
        try check(d.device.GetDeviceRemovedReason());
        return d.fence.GetCompletedValue();
    }

    /// Runs what's been shared, and gives the mark after it.
    pub fn send(d: *Device) Failure!u64 {
        const c = d.open orelse return d.mark();
        d.open = null;
        check(c.list.Close()) catch |err| {
            c.deinit();
            d.dropUsed();
            return err;
        };
        const at = d.submit(c);
        for (d.used.items) |x| d.retire(x);
        d.used.clearRetainingCapacity();
        return at;
    }

    fn dropUsed(d: *Device) void {
        for (d.used.items) |x| com.release(x);
        d.used.clearRetainingCapacity();
    }

    fn opened(d: *Device) Failure!*D.ID3D12GraphicsCommandList {
        if (d.open == null) d.open = try d.takeCommands();
        return d.open.?.list;
    }

    /// Copies `part` of a texture in `list` of the game's, which has to hold it, or in ours till `send`. Over `into` if that's like it and from the same list.
    pub fn share(d: *Device, list: ?*D.ID3D12GraphicsCommandList, texture: root.Texture, part: Shared.Part, into: ?*Shared, why: *root.Unsupported) Error!*Shared {
        const source = try resourceOf(texture, why);
        defer com.release(source);
        if (list) |l| return d.copy(l, source, texture.states, part, into, why);
        try d.used.ensureUnusedCapacity(d.a, 1);
        const x = try d.copy(try d.opened(), source, texture.states, part, into, why);
        com.addRef(source);
        d.used.appendAssumeCapacity(source);
        return x;
    }

    /// The frame about to be shown. Not held, as the game may resize its buffers.
    pub fn shareFrame(d: *Device, chain: *Dxgi.IDXGISwapChain3, why: *root.Unsupported) Error!*Shared {
        const back = try backOf(chain);
        defer com.release(back);
        return d.copy(try d.opened(), back, .{ .all = .{ .access = 0 } }, .{}, null, why);
    }

    /// Nothing's recorded if it fails.
    fn copy(d: *Device, list: *D.ID3D12GraphicsCommandList, source: *Resource, states: root.States, part: Shared.Part, into: ?*Shared, why: *root.Unsupported) Error!*Shared {
        var desc = source.GetDesc();
        const is_deep = desc.Dimension == .D3D12_RESOURCE_DIMENSION_TEXTURE3D;
        if (!is_deep and desc.Dimension != .D3D12_RESOURCE_DIMENSION_TEXTURE2D) return root.unsupported(why, .not_2d);
        const full: [2]u32 = .{ @intCast(desc.Width), desc.Height };
        const level = part.levelOf(full, desc.MipLevels);
        var of = Shared.Of.init(desc.Format, full, desc.MipLevels, level) catch return root.unsupported(why, .{ .dxgi = desc.Format });
        const view = of.view;
        const shape = of.carry();
        const is_depth = desc.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL;
        const samples = desc.SampleDesc.Count;
        const picks = is_depth or dxgi.kindOf(view) != .color;
        if (samples > 1 and picks and !d.canPickSamples()) return root.unsupported(why, .{ .multisampled = samples });
        const index = level + if (is_deep) 0 else @min(part.layer, desc.DepthOrArraySize - 1) * desc.MipLevels;
        const way: Move = try .of(if (samples > 1) .resolve else .copy, states.of(index), why);

        const had = if (into) |x| d.shares.find(x) else null;
        const is_over = if (had) |o| std.meta.eql(o.it.shape, shape) else false;
        const to = if (is_over) had.? else try d.shares.take(d, shape, of);
        errdefer if (!is_over) to.it.release();
        const held = &to.held;
        var from = partOf(source, index);
        if (samples > 1) {
            // It has one level and no depth
            desc.SampleDesc = .{ .Count = 1 };
            desc.Alignment = 0;
            desc.DepthOrArraySize = 1;
            if (held.resolved) |x| if (x.GetDesc().Format != desc.Format) {
                com.release(x);
                held.resolved = null;
            };
            if (held.resolved == null) held.resolved = try d.makeTexture(full, desc.Format, .{ .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = !is_depth, .D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = is_depth }, .{});
            from = partOf(held.resolved.?, 0);
        }
        // The game's bits are only copied as they are between formats of one family
        const is_direct = shape.format == view;
        var through: D.D3D12_TEXTURE_COPY_LOCATION = .{ .Type = .D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .Anonymous = .{ .PlacedFootprint = .{} } };
        const print = &through.Anonymous.PlacedFootprint.Footprint;
        if (!is_direct) {
            d.device.GetCopyableFootprints(&desc, if (samples > 1) 0 else index, 1, 0, &through.Anonymous.PlacedFootprint, null, null, null);
            print.Depth = 1;
            if (held.buffer == null) held.buffer = try d.makeBuffer(.through, @as(u64, print.RowPitch) * shape.size[1]);
            through.pResource = held.buffer.?;
        }

        // Only this can fail, before it records anything
        try way.goTo(if (samples > 1) .resolve else .copy, list, source, index, true);
        if (samples > 1) {
            const one = held.resolved.?;
            move(list, one, all_parts, common, .{ .D3D12_RESOURCE_STATE_RESOLVE_DEST = true });
            if (picks) {
                const newer = com.query(D.ID3D12GraphicsCommandList1, list).?;
                defer com.release(newer);
                newer.ResolveSubresourceRegion(one, 0, 0, 0, source, index, null, view, .D3D12_RESOLVE_MODE_MIN);
            } else list.ResolveSubresource(one, 0, source, index, if (std.mem.endsWith(u8, dxgi.nameOf(desc.Format), "_TYPELESS")) view else desc.Format);
            move(list, one, all_parts, .{ .D3D12_RESOURCE_STATE_RESOLVE_DEST = true }, copied_from);
            way.goTo(.resolve, list, source, index, false) catch unreachable;
        }
        // Blocks are whole, even where a level isn't
        const slice = if (is_deep) @min(part.layer, @max(desc.DepthOrArraySize >> @intCast(level), 1) - 1) else 0;
        const whole = of.shape(view, 1).size;
        var box: D.D3D12_BOX = .{ .front = slice, .right = whole[0], .bottom = whole[1], .back = slice + 1 };
        var last = if (is_direct) from else through;
        if (!is_direct) {
            move(list, held.buffer.?, 0, common, copied_to);
            list.CopyTextureRegion(&through, 0, 0, 0, &from, if (is_deep) &box else null);
            move(list, held.buffer.?, 0, copied_to, copied_from);
            last.Anonymous.PlacedFootprint.Footprint = .{ .Format = shape.format, .Width = shape.size[0], .Height = shape.size[1], .Depth = 1, .RowPitch = print.RowPitch };
        }
        var place = partOf(held.texture, 0);
        move(list, held.texture, 0, common, copied_to);
        list.CopyTextureRegion(&place, 0, 0, 0, &last, if (is_deep and is_direct) &box else null);
        move(list, held.texture, 0, copied_to, common);
        if (!is_direct) move(list, held.buffer.?, 0, copied_from, common);
        if (samples > 1) move(list, held.resolved.?, all_parts, copied_from, common) else way.goTo(.copy, list, source, index, false) catch unreachable;
        return to.it;
    }

    /// Whether a depth or whole numbers can be had of samples.
    fn canPickSamples(d: *Device) bool {
        var told: D.D3D12_FEATURE_DATA_D3D12_OPTIONS2 = .{};
        return com.ok(d.device.CheckFeatureSupport(.D3D12_FEATURE_D3D12_OPTIONS2, &told, @sizeOf(@TypeOf(told)))) and told.ProgrammableSamplePositionsTier != .D3D12_PROGRAMMABLE_SAMPLE_POSITIONS_TIER_NOT_SUPPORTED;
    }

    /// Call once a frame, on the thread the game presents on.
    pub fn step(d: *Device) Failure!void {
        {
            d.lock.lock();
            defer d.lock.unlock();
            d.sweep();
        }
        try d.shares.step(d);
    }

    /// By whoever made it, before the game's device goes. What else has it can go on.
    pub fn release(d: *Device) void {
        if (d.open) |c| c.deinit();
        d.open = null;
        d.dropUsed();
        d.used.deinit(d.a);
        d.shares.deinit(d);
        d.drop();
    }

    /// Of a reference, as each `Spots` has.
    pub fn drop(d: *Device) void {
        if (d.refs.fetchSub(1, .acq_rel) != 1) return;
        const is_done = d.waitFor(d.sent, patience);
        // The GPU may still use the rest
        if (is_done) {
            for (d.commands.items) |c| c.deinit();
            for (d.buffers.items) |b| {
                if (b.source) |s| com.release(s);
                com.release(b.resource);
            }
            com.release(d.fence);
        }
        for (d.retired.items) |r| if (is_done or r.it == .shared) r.free();
        d.retired.deinit(d.a);
        d.commands.deinit(d.a);
        d.buffers.deinit(d.a);
        com.release(d.queue);
        com.release(d.device);
        d.a.destroy(d);
    }

    pub fn isOf(d: *const Device, device: *D.ID3D12Device, queue: *D.ID3D12CommandQueue) bool {
        return d.device == device and d.queue == queue;
    }

    pub fn isDone(d: *Device, value: u64) bool {
        return d.fence.GetCompletedValue() >= value;
    }

    pub fn waitFor(d: *Device, value: u64, ms: u32) bool {
        if (d.isDone(value)) return true;
        const event = sys.opt(Threading.CreateEventW(null, sys.of(false), sys.of(false), null)) orelse return false;
        defer _ = sys.Win32.Foundation.CloseHandle(event);
        if (com.ok(d.fence.SetEventOnCompletion(value, event))) _ = Threading.WaitForSingleObject(event, ms);
        return d.isDone(value);
    }

    /// Waits for all of ours, and lets go of what it used. False if the GPU's stuck.
    pub fn settle(d: *Device) bool {
        const is_done = d.waitFor(d.sent, patience);
        d.lock.lock();
        defer d.lock.unlock();
        d.sweep();
        return is_done;
    }

    /// Waits up to `ms` for all the queue has been given. On the thread the game presents on.
    pub fn finish(d: *Device, ms: u32) void {
        _ = d.waitFor(d.mark() catch return, ms);
    }

    /// As `mark`, under `lock`.
    fn next(d: *Device) Failure!u64 {
        d.sent += 1;
        try check(d.queue.Signal(d.fence, d.sent));
        return d.sent;
    }

    /// Releases them once all the queue's been given is done, the game's too. Any thread.
    pub fn retireAfterAll(d: *Device, objects: []const *anyopaque, copies: []const *Shared) void {
        d.lock.lock();
        defer d.lock.unlock();
        d.sweep();
        // Never freed if that can't be told
        const done = d.next() catch return;
        for (objects) |x| d.retired.append(d.a, .{ .it = .{ .object = x }, .done = done }) catch {};
        for (copies) |x| d.retired.append(d.a, .{ .it = .{ .shared = x }, .done = done }) catch {};
    }

    /// `picture` as a texture for the game's shaders, sRGB or not. On the thread the game presents on.
    pub fn make(d: *Device, picture: *const root.Picture) Error!*D.ID3D12Resource {
        var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = picture.width, .Height = picture.height, .DepthOrArraySize = 1, .MipLevels = @intCast(picture.levels), .Format = dxgi.typeless(root.toDxgi(picture.format) orelse return error.Unsupported), .SampleDesc = .{ .Count = 1 } };
        const footprints = try d.a.alloc(D.D3D12_PLACED_SUBRESOURCE_FOOTPRINT, picture.levels);
        defer d.a.free(footprints);
        var size: u64 = 0;
        d.device.GetCopyableFootprints(&desc, 0, picture.levels, 0, &footprints[0], null, null, &size);
        const copied: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_DEST = true };
        var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
        const texture = try made(D.ID3D12Resource, D.ID3D12Device.CreateCommittedResource, .{ d.device, &heap, D.D3D12_HEAP_FLAGS{}, &desc, copied, null });
        var is_sent = false;
        // It may be running even if this fails
        errdefer if (is_sent) d.retire(texture) else com.release(texture);
        var buffer = try d.takeBuffer(.write, size);
        defer d.giveBuffer(buffer);
        {
            var none: D.D3D12_RANGE = .{};
            var out: *anyopaque = undefined;
            try check(buffer.resource.Map(0, &none, &out));
            defer buffer.resource.Unmap(0, null);
            var levels = picture.each();
            for (footprints) |f| {
                const l = levels.next().?;
                const to = @as([*]u8, @ptrCast(out)) + @as(usize, @intCast(f.Offset));
                for (0..l.rows) |y| @memcpy(to[y * f.Footprint.RowPitch ..][0..l.row], l.bytes[y * l.row ..][0..l.row]);
            }
        }
        const commands = try d.takeCommands();
        {
            errdefer commands.deinit();
            for (footprints, 0..) |f, l| {
                var to: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = texture, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = @intCast(l) } };
                var from: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer.resource, .Type = .D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .Anonymous = .{ .PlacedFootprint = f } };
                commands.list.CopyTextureRegion(&to, 0, 0, 0, &from, null);
            }
            move(commands.list, texture, D.D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, copied, .{ .D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE = true, .D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE = true });
            try check(commands.list.Close());
        }
        is_sent = true;
        // It isn't used again if this fails
        buffer.done = std.math.maxInt(u64);
        buffer.done = try d.submit(commands);
        return texture;
    }

    /// Releases `object` once all that's been submitted is done.
    pub fn retire(d: *Device, object: *anyopaque) void {
        d.lock.lock();
        defer d.lock.unlock();
        d.sweep();
        // Never freed if there's nowhere to put it, as the GPU may be using it
        d.retired.append(d.a, .{ .it = .{ .object = object }, .done = d.sent }) catch {};
    }

    /// Open, to record in.
    pub fn takeCommands(d: *Device) Failure!Commands {
        {
            d.lock.lock();
            defer d.lock.unlock();
            for (d.commands.items, 0..) |c, i| if (d.isDone(c.done)) {
                _ = d.commands.swapRemove(i);
                errdefer c.deinit();
                try check(c.allocator.Reset());
                try check(c.list.Reset(c.allocator, null));
                return c;
            };
        }
        const allocator = try made(D.ID3D12CommandAllocator, D.ID3D12Device.CreateCommandAllocator, .{ d.device, .D3D12_COMMAND_LIST_TYPE_DIRECT });
        errdefer com.release(allocator);
        return .{ .allocator = allocator, .list = try made(D.ID3D12GraphicsCommandList, D.ID3D12Device.CreateCommandList, .{ d.device, 0, .D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, null }) };
    }

    /// Runs `c`, closed, and has it back once that's done. On the thread the game presents on.
    pub fn submit(d: *Device, c: Commands) Failure!u64 {
        var list: *D.ID3D12CommandList = @ptrCast(c.list);
        d.queue.ExecuteCommandLists(1, &list);
        d.lock.lock();
        defer d.lock.unlock();
        const signaled = d.next();
        var it = c;
        it.done = d.sent;
        // Never freed if there's nowhere to put it, as the GPU's using it
        d.commands.append(d.a, it) catch {};
        return signaled;
    }

    pub fn takeBuffer(d: *Device, kind: Buffer.Kind, size: u64) Failure!Buffer {
        const room = std.mem.alignForward(u64, size, 1 << 16);
        {
            d.lock.lock();
            defer d.lock.unlock();
            d.sweep();
            var best: ?usize = null;
            for (d.buffers.items, 0..) |b, i| if (b.kind == kind and b.source == null and d.isDone(b.done) and b.size >= room and b.size / 4 <= room) {
                if (best == null or b.size < d.buffers.items[best.?].size) best = i;
            };
            if (best) |i| return d.buffers.swapRemove(i);
        }
        return .{ .kind = kind, .size = room, .resource = try d.makeBuffer(kind, room) };
    }

    fn makeBuffer(d: *const Device, kind: Buffer.Kind, size: u64) Failure!*D.ID3D12Resource {
        // The states are the only ones the first two can be in
        const on: D.D3D12_HEAP_TYPE, const state: D.D3D12_RESOURCE_STATES = switch (kind) {
            .read => .{ .D3D12_HEAP_TYPE_READBACK, copied_to },
            .write => .{ .D3D12_HEAP_TYPE_UPLOAD, .D3D12_RESOURCE_STATE_GENERIC_READ },
            .through => .{ .D3D12_HEAP_TYPE_DEFAULT, common },
        };
        var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = on };
        var desc: D.D3D12_RESOURCE_DESC = .{ .Dimension = .D3D12_RESOURCE_DIMENSION_BUFFER, .Width = size, .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc = .{ .Count = 1 }, .Layout = .D3D12_TEXTURE_LAYOUT_ROW_MAJOR };
        return made(D.ID3D12Resource, D.ID3D12Device.CreateCommittedResource, .{ d.device, &heap, D.D3D12_HEAP_FLAGS{}, &desc, state, null });
    }

    pub fn giveBuffer(d: *Device, b: Buffer) void {
        d.lock.lock();
        defer d.lock.unlock();
        // Never freed if there's nowhere to put it, as the GPU may be using it
        d.buffers.append(d.a, b) catch return;
        d.sweep();
    }

    /// Lets go of what the GPU's done with, but for a few buffers. Under `lock`.
    fn sweep(d: *Device) void {
        var r: usize = 0;
        while (r < d.retired.items.len) {
            if (d.isDone(d.retired.items[r].done)) d.retired.swapRemove(r).free() else r += 1;
        }
        var free: u64 = 0;
        var i: usize = 0;
        while (i < d.buffers.items.len) {
            const b = &d.buffers.items[i];
            if (!d.isDone(b.done)) {
                i += 1;
                continue;
            }
            if (b.source) |s| com.release(s);
            b.source = null;
            free += b.size;
            if (free <= most_free) {
                i += 1;
                continue;
            }
            free -= b.size;
            com.release(d.buffers.swapRemove(i).resource);
        }
    }
};

/// Tells when the GPU gets to places in lists. The oldest are marked over if there are too many.
pub const Clock = struct {
    /// How many it has at once.
    const room = 1 << 16;

    device: *Device,
    heap: *D.ID3D12QueryHeap,

    next: os.atomic.Value(u32) = .init(0),

    pub fn create(d: *Device) Error!*Clock {
        const c = try d.a.create(Clock);
        errdefer d.a.destroy(c);
        var desc: D.D3D12_QUERY_HEAP_DESC = .{ .Type = .D3D12_QUERY_HEAP_TYPE_TIMESTAMP, .Count = room };
        c.* = .{ .device = d, .heap = try made(D.ID3D12QueryHeap, D.ID3D12Device.CreateQueryHeap, .{ d.device, &desc }) };
        _ = d.refs.fetchAdd(1, .monotonic);
        return c;
    }

    /// Once nothing that's been marked still runs.
    pub fn destroy(c: *Clock) void {
        const d = c.device;
        com.release(c.heap);
        d.a.destroy(c);
        d.drop();
    }

    /// Marks where `list`, which draws or computes, is now. Any thread.
    pub fn mark(c: *Clock, list: *D.ID3D12GraphicsCommandList) u32 {
        const i = c.next.fetchAdd(1, .monotonic) % room;
        list.EndQuery(c.heap, .D3D12_QUERY_TYPE_TIMESTAMP, i);
        return i;
    }

    /// Reads those `marked`, in order, whose lists are submitted. On the thread the game presents on.
    pub fn read(c: *Clock, marked: []const u32) Error!Times {
        const d = c.device;
        var buffer = try d.takeBuffer(.read, room * 8);
        errdefer d.giveBuffer(buffer);
        const commands = try d.takeCommands();
        {
            errdefer commands.deinit();
            var i: usize = 0;
            while (i < marked.len) {
                const first = marked[i];
                var n: u32 = 1;
                i += 1;
                while (i < marked.len and marked[i] == first + n) : (i += 1) n += 1;
                commands.list.ResolveQueryData(c.heap, .D3D12_QUERY_TYPE_TIMESTAMP, first, n, buffer.resource, @as(u64, first) * 8);
            }
            try check(commands.list.Close());
        }
        buffer.done = try d.submit(commands);
        _ = d.refs.fetchAdd(1, .monotonic);
        return .{ .device = d, .buffer = buffer };
    }
};

/// A `Clock`'s, on their way. Any thread, one at a time.
pub const Times = struct {
    device: *Device,
    buffer: Device.Buffer,

    /// False if they aren't there after `ms`.
    pub fn wait(t: *const Times, ms: u32) bool {
        return t.device.waitFor(t.buffer.done, ms);
    }

    /// By their numbers, in ticks of each one's queue, once they're there. In `a`.
    pub fn get(t: *const Times, a: std.mem.Allocator) Error![]u64 {
        try check(t.device.device.GetDeviceRemovedReason());
        const out = try a.alloc(u64, Clock.room);
        errdefer a.free(out);
        var from: *anyopaque = undefined;
        try check(t.buffer.resource.Map(0, null, &from));
        var nothing: D.D3D12_RANGE = .{};
        defer t.buffer.resource.Unmap(0, &nothing);
        @memcpy(std.mem.sliceAsBytes(out), @as([*]const u8, @ptrCast(from))[0 .. out.len * 8]);
        return out;
    }

    pub fn drop(t: *const Times) void {
        t.device.giveBuffer(t.buffer);
        t.device.drop();
    }
};

/// How a part of a texture's brought to where it can be copied or resolved from.
pub const Move = union(enum) {
    /// It can be as it is.
    none,

    access: u32,
    layout: D.D3D12_BARRIER_LAYOUT,

    pub const For = enum { copy, resolve };

    /// `goTo` has to be for the same.
    pub fn of(what: For, state: root.State, why: *root.Unsupported) error{Unsupported}!Move {
        switch (state) {
            .access => |x| {
                const theirs: D.D3D12_RESOURCE_STATES = @bitCast(x);
                const is_there = if (what == .copy) theirs.D3D12_RESOURCE_STATE_COPY_SOURCE else theirs.D3D12_RESOURCE_STATE_RESOLVE_SOURCE;
                return if (is_there) .none else .{ .access = x };
            },
            .layout => |x| {
                const l: D.D3D12_BARRIER_LAYOUT = @fromBackingInt(x);
                return switch (l) {
                    .D3D12_BARRIER_LAYOUT_UNDEFINED => root.unsupported(why, .empty),
                    .D3D12_BARRIER_LAYOUT_COMMON,
                    .D3D12_BARRIER_LAYOUT_GENERIC_READ,
                    .D3D12_BARRIER_LAYOUT_COPY_SOURCE,
                    .D3D12_BARRIER_LAYOUT_DIRECT_QUEUE_COMMON,
                    .D3D12_BARRIER_LAYOUT_DIRECT_QUEUE_GENERIC_READ,
                    .D3D12_BARRIER_LAYOUT_DIRECT_QUEUE_COPY_SOURCE,
                    => if (what == .copy) .none else if (l == .D3D12_BARRIER_LAYOUT_DIRECT_QUEUE_GENERIC_READ) .none else .{ .layout = l },
                    .D3D12_BARRIER_LAYOUT_DIRECT_QUEUE_GENERIC_READ_COMPUTE_QUEUE_ACCESSIBLE => .none,
                    .D3D12_BARRIER_LAYOUT_COMPUTE_QUEUE_COMMON,
                    .D3D12_BARRIER_LAYOUT_COMPUTE_QUEUE_GENERIC_READ,
                    .D3D12_BARRIER_LAYOUT_COMPUTE_QUEUE_UNORDERED_ACCESS,
                    .D3D12_BARRIER_LAYOUT_COMPUTE_QUEUE_SHADER_RESOURCE,
                    .D3D12_BARRIER_LAYOUT_COMPUTE_QUEUE_COPY_SOURCE,
                    .D3D12_BARRIER_LAYOUT_COMPUTE_QUEUE_COPY_DEST,
                    => root.unsupported(why, .other_queue),
                    else => .{ .layout = l },
                };
            },
        }
    }

    /// To where it's copied from, or back.
    pub fn go(m: Move, list: *D.ID3D12GraphicsCommandList, texture: *D.ID3D12Resource, index: u32, there: bool) Error!void {
        return m.goTo(.copy, list, texture, index, there);
    }

    /// To where it's copied or resolved from, or back.
    pub fn goTo(m: Move, what: For, list: *D.ID3D12GraphicsCommandList, texture: *D.ID3D12Resource, index: u32, there: bool) Error!void {
        switch (m) {
            .none => {},
            .access => |x| {
                const theirs: D.D3D12_RESOURCE_STATES = @bitCast(x);
                const ours: D.D3D12_RESOURCE_STATES = if (what == .copy) .{ .D3D12_RESOURCE_STATE_COPY_SOURCE = true } else .{ .D3D12_RESOURCE_STATE_RESOLVE_SOURCE = true };
                move(list, texture, index, if (there) theirs else ours, if (there) ours else theirs);
            },
            .layout => |x| {
                const newer = com.query(D.ID3D12GraphicsCommandList7, list) orelse return error.Failed;
                defer com.release(newer);
                const all: D.D3D12_BARRIER_SYNC = .{ .D3D12_BARRIER_SYNC_ALL = true };
                const its: D.D3D12_BARRIER_SYNC = if (what == .copy) .{ .D3D12_BARRIER_SYNC_COPY = true } else .{ .D3D12_BARRIER_SYNC_RESOLVE = true };
                const source: D.D3D12_BARRIER_ACCESS = if (what == .copy) .{ .D3D12_BARRIER_ACCESS_COPY_SOURCE = true } else .{ .D3D12_BARRIER_ACCESS_RESOLVE_SOURCE = true };
                const ours: D.D3D12_BARRIER_LAYOUT = if (what == .copy) .D3D12_BARRIER_LAYOUT_COPY_SOURCE else .D3D12_BARRIER_LAYOUT_RESOLVE_SOURCE;
                var barrier: D.D3D12_TEXTURE_BARRIER = .{
                    .SyncBefore = if (there) all else its,
                    .SyncAfter = if (there) its else all,
                    .AccessBefore = if (there) .{} else source,
                    .AccessAfter = if (there) source else .{},
                    .LayoutBefore = if (there) x else ours,
                    .LayoutAfter = if (there) ours else x,
                    .pResource = texture,
                    .Subresources = .{ .IndexOrFirstMipLevel = index },
                };
                var group: D.D3D12_BARRIER_GROUP = .{ .Type = .D3D12_BARRIER_TYPE_TEXTURE, .NumBarriers = 1, .Anonymous = .{ .pTextureBarriers = &barrier } };
                newer.Barrier(1, &group);
            },
        }
    }
};
