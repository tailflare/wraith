//! Has D3D12's descriptors show ours in place of the game's textures, from when a frame's shown until it's over.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const D3D12 = @import("D3D12.zig");
const Replaced = @import("../Replaced.zig");
const Views = @import("Views.zig");

const D = os.sys.Win32.Graphics.Direct3D12;
const IDevice = D.ID3D12Device;
const Desc = D.D3D12_SHADER_RESOURCE_VIEW_DESC;
const Swaps = @This();

const log = std.log.scoped(.render);

/// Frames until no queue of the game's can be using what's been taken out.
const frames_in_flight = 8;

/// The longest waits for the game's queue in milliseconds, before its submits are held and after.
const patience = 1000;

const patience_held = 100;

/// The one whose descriptors show ours, 0 for none.
shown_on: os.atomic.Value(usize) = .init(0),

/// For what follows.
lock: os.sync.Mutex = .{},

/// Once something's been replaced.
device: ?*gpu.d3d12.Device = null,

/// A heap's been found that can have what's replaced.
is_late: os.atomic.Value(bool) = .init(false),

/// `Replaced.changes`, as of what's shown.
applied: u32 = 0,

frame: u32 = 0,

/// Ours that aren't shown any more.
leaving: std.ArrayList(Leaving) = .empty,

const Leaving = struct { texture: *D.ID3D12Resource, frame: u32 };

/// What a descriptor that shows a 2D texture was made with, to put theirs back.
pub const Made = extern struct {
    /// The low half of `Textures.numberOf`, as another can be made at its address. 0 for anything else.
    number: u32 = 0,

    least_level: f32 = 0,
    look: Look = .{},

    pub const Look = bitpack struct(u32) {
        /// A `DXGI_FORMAT`.
        format: u8 = 0,

        first: u4 = 0,

        /// `all` for all from `first` on.
        levels: u4 = 0,

        channels: u12 = 0,
        is_array: bool = false,
        plane: u1 = 0,

        /// False for one made with none, which is all of it.
        has_desc: bool = false,

        /// Ours is there.
        is_ours: bool = false,
    };

    const all = std.math.maxInt(u4);

    /// Set in every channel mapping.
    const mapped = 1 << 12;

    pub fn of(number: u64, desc: ?*const Desc) ?Made {
        const d = desc orelse return .{ .number = @truncate(number) };
        const format = std.math.cast(u8, @backingInt(d.Format)) orelse return null;
        const first, const levels, const plane, const least = switch (d.ViewDimension) {
            .D3D12_SRV_DIMENSION_TEXTURE2D => .{ d.Anonymous.Texture2D.MostDetailedMip, d.Anonymous.Texture2D.MipLevels, d.Anonymous.Texture2D.PlaneSlice, d.Anonymous.Texture2D.ResourceMinLODClamp },
            .D3D12_SRV_DIMENSION_TEXTURE2DARRAY => .{ d.Anonymous.Texture2DArray.MostDetailedMip, d.Anonymous.Texture2DArray.MipLevels, d.Anonymous.Texture2DArray.PlaneSlice, d.Anonymous.Texture2DArray.ResourceMinLODClamp },
            else => return null,
        };
        return .{ .number = @truncate(number), .least_level = least, .look = .{
            .format = format,
            .first = std.math.cast(u4, first) orelse return null,
            .levels = std.math.cast(u4, levels) orelse all,
            .channels = @truncate(d.Shader4ComponentMapping),
            .is_array = d.ViewDimension == .D3D12_SRV_DIMENSION_TEXTURE2DARRAY,
            .plane = std.math.cast(u1, plane) orelse return null,
            .has_desc = true,
        } };
    }

    /// As it was made. Null if that was with none.
    fn theirs(m: *const Made) ?Desc {
        const l = m.look;
        if (!l.has_desc) return null;
        const levels: u32 = if (l.levels == all) std.math.maxInt(u32) else l.levels;
        return m.with(@fromBackingInt(l.format), l.first, levels, l.plane, m.least_level);
    }

    /// Of `format`, the kind the game's shader takes and with its channels.
    fn ours(m: *const Made, resource: *D.ID3D12Resource, format: gpu.Format) ?Desc {
        const used: gpu.Dxgi = if (m.look.format == 0) resource.GetDesc().Format else @fromBackingInt(m.look.format);
        const srgb = if (gpu.fromDxgi(used)) |f| f.isSrgb() else false;
        return m.with(gpu.toDxgi(gpu.withSrgb(format, srgb)) orelse return null, 0, std.math.maxInt(u32), 0, 0);
    }

    fn with(m: *const Made, format: gpu.Dxgi, first: u32, levels: u32, plane: u32, least: f32) Desc {
        // Each channel in its place
        const plain = 0x688;
        var desc: Desc = .{
            .Format = format,
            .ViewDimension = if (m.look.is_array) .D3D12_SRV_DIMENSION_TEXTURE2DARRAY else .D3D12_SRV_DIMENSION_TEXTURE2D,
            .Shader4ComponentMapping = mapped | @as(u32, if (m.look.has_desc) m.look.channels else plain),
        };
        desc.Anonymous = if (m.look.is_array)
            .{ .Texture2DArray = .{ .MostDetailedMip = first, .MipLevels = levels, .ArraySize = 1, .PlaneSlice = plane, .ResourceMinLODClamp = least } }
        else
            .{ .Texture2D = .{ .MostDetailedMip = first, .MipLevels = levels, .PlaneSlice = plane, .ResourceMinLODClamp = least } };
        return desc;
    }
};

fn owner(s: *Swaps) *D3D12 {
    return @alignCast(@fieldParentPtr("swaps", s));
}

/// Each frame, on the thread that shows it.
pub fn step(s: *Swaps, device: *IDevice, queue: *D.ID3D12CommandQueue) void {
    const replaced = &s.owner().seen.replaced;
    s.lock.lock();
    defer s.lock.unlock();
    s.frame +%= 1;
    if (s.device) |on| if (on.device != device) s.letGo();
    const changes = replaced.changes.load(.acquire);
    const is_late = s.is_late.swap(false, .acq_rel);
    if ((is_late or changes != s.applied) and (s.device != null or replaced.isAny())) s.apply(device, queue, changes);
    replaced.sweep(true);
    s.free(false);
    if (replaced.isAny() or s.leaving.items.len != 0 or s.applied != replaced.changes.load(.acquire)) return;
    s.shown_on.store(0, .release);
    if (s.device) |on| on.release();
    s.device = null;
}

/// Puts the game's back, and frees ours. Until `step`.
pub fn close(s: *Swaps) void {
    s.lock.lock();
    defer s.lock.unlock();
    s.letGo();
    s.leaving.clearAndFree(s.owner().a);
}

/// Under `lock`.
fn letGo(s: *Swaps) void {
    const on = s.device orelse return;
    const d = s.owner();
    s.shown_on.store(0, .release);
    s.show(on, &.empty);
    d.seen.replaced.letGo(true);
    s.free(true);
    // Waits for the GPU
    on.release();
    s.device = null;
    s.applied = d.seen.replaced.changes.load(.acquire) -% 1;
}

/// Ours, by the game's texture each is for.
const Ready = std.hash_map.Auto(u64, Replaced.Ready);

/// Makes what isn't yet, and has each descriptor show what's newest. Under `lock`.
fn apply(s: *Swaps, device: *IDevice, queue: *D.ID3D12CommandQueue, changes: u32) void {
    const d = s.owner();
    const replaced = &d.seen.replaced;
    if (s.device == null) s.device = gpu.d3d12.Device.create(d.a, device, queue) catch |err| {
        // Said once for each change
        s.applied = changes;
        return log.warn("can't replace the game's textures: {t}", .{err});
    };
    const on = s.device.?;
    s.applied = changes;
    {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        while (replaced.nextUnmade()) |one| {
            defer one.release();
            _ = one.object(false, s, make);
        }
    }
    var ready: Ready = .empty;
    defer ready.deinit(d.a);
    replaced.listReady(d.a, &ready) catch return log.warn("out of memory to replace the game's textures", .{});
    s.shown_on.store(@intFromPtr(device), .release);
    s.show(on, &ready);
}

/// Has each descriptor show the one that's `ready` for its texture, or the texture.
fn show(s: *Swaps, on: *gpu.d3d12.Device, ready: *const Ready) void {
    const d = s.owner();
    // Before they're held, as the queue can be waiting for one
    wait(on, patience);
    d.hold();
    defer d.carryOn();
    wait(on, patience_held);
    d.views.lock.lock();
    defer d.views.lock.unlock();
    for (d.views.heaps.items) |h| {
        if (h.isGuess() or h.device != @intFromPtr(on.device)) continue;
        const all = h.madeWith() orelse continue;
        for (all, h.slots, 0..) |*m, *slot, i| {
            if (m.number == 0) continue;
            const view: Views.View = @bitCast(slot.load(.monotonic));
            const mine = ready.get(view.resource());
            if (mine != null or m.look.is_ours) s.put(on.device, h.start + i * h.step, view, m, mine);
        }
    }
}

fn wait(on: *gpu.d3d12.Device, ms: u32) void {
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    on.finish(ms);
}

/// One that's just been written. Any thread, with `Views.lock` shared.
pub fn follow(s: *Swaps, device: usize, descriptor: usize, view: Views.View, m: *Made) void {
    if (s.shown_on.load(.acquire) != device) return;
    const one = s.owner().seen.replaced.get(view.resource()) orelse return;
    defer one.release();
    // One that isn't made yet is seen to at the next frame
    const object = one.ready(false) orelse return;
    s.put(@ptrFromInt(device), descriptor, view, m, .{ .object = object, .format = one.source.picture.format });
}

/// The game's texture, where ours has just been copied. As `follow`.
pub fn putBack(s: *Swaps, device: usize, descriptor: usize, view: Views.View, m: *Made) void {
    s.put(@ptrFromInt(device), descriptor, view, m, null);
}

fn put(s: *Swaps, device: *IDevice, descriptor: usize, view: Views.View, m: *Made, mine: ?Replaced.Ready) void {
    const seen = &s.owner().seen;
    const to: D.D3D12_CPU_DESCRIPTOR_HANDLE = .{ .ptr = descriptor };
    // One that's gone isn't the game's to use, whatever's there now
    const is_same = @as(u32, @truncate(seen.numberOf(view.resource()))) == m.number;
    const held = (if (is_same) seen.hold(view.resource()) else null) orelse {
        m.* = .{};
        return;
    };
    defer held.drop();
    const texture: *D.ID3D12Resource = @ptrFromInt(view.resource());
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    if (mine) |x| {
        var desc = m.ours(texture, x.format) orelse return;
        device.CreateShaderResourceView(@ptrFromInt(@as(usize, @intCast(x.object.handle))), &desc, to);
    } else {
        var desc = m.theirs();
        device.CreateShaderResourceView(texture, if (desc) |*x| x else null, to);
    }
    m.look.is_ours = mine != null;
}

fn make(s: *Swaps, picture: *const gpu.Picture, _: bool) ?Replaced.Object {
    const texture = s.device.?.make(picture) catch |err| {
        log.warn("making a texture failed: {t}", .{err});
        return null;
    };
    return .{ .handle = @intFromPtr(texture), .bound = @intFromPtr(texture), .free = retire, .ctx = s };
}

/// Under `lock`, as only what's here frees them.
fn retire(o: Replaced.Object) void {
    const s: *Swaps = @ptrCast(@alignCast(o.ctx.?));
    // Out of memory, it stays
    s.leaving.append(s.owner().a, .{ .texture = @ptrFromInt(@as(usize, @intCast(o.handle))), .frame = s.frame }) catch {};
}

/// Those that can't be in use by now, or `all`.
fn free(s: *Swaps, all: bool) void {
    var i: usize = 0;
    while (i < s.leaving.items.len) {
        if (!all and s.frame -% s.leaving.items[i].frame < frames_in_flight) {
            i += 1;
            continue;
        }
        _ = s.leaving.swapRemove(i).texture.Release();
    }
}

const tests = struct {
    test Made {
        const testing = std.testing;
        var desc: Desc = .{ .Format = .DXGI_FORMAT_BC7_UNORM_SRGB, .ViewDimension = .D3D12_SRV_DIMENSION_TEXTURE2D, .Shader4ComponentMapping = 0x1688 };
        desc.Anonymous = .{ .Texture2D = .{ .MostDetailedMip = 2, .MipLevels = std.math.maxInt(u32), .ResourceMinLODClamp = 1.5 } };
        const flat = Made.of(0x1_0000_0007, &desc).?;
        try testing.expectEqual(7, flat.number);
        try testing.expectEqual(desc.Anonymous.Texture2D, @as(D.D3D12_TEX2D_SRV, flat.theirs().?.Anonymous.Texture2D));
        try testing.expectEqual(desc.Format, flat.theirs().?.Format);
        try testing.expectEqual(0x1688, flat.theirs().?.Shader4ComponentMapping);

        desc.ViewDimension = .D3D12_SRV_DIMENSION_TEXTURE2DARRAY;
        desc.Anonymous = .{ .Texture2DArray = .{ .MipLevels = 3, .ArraySize = 1 } };
        const array = Made.of(8, &desc).?;
        try testing.expectEqual(desc.Anonymous.Texture2DArray, array.theirs().?.Anonymous.Texture2DArray);

        try testing.expect(Made.of(9, null).?.theirs() == null);
        desc.ViewDimension = .D3D12_SRV_DIMENSION_TEXTURECUBE;
        try testing.expectEqual(null, Made.of(9, &desc));
    }
};

test {
    _ = tests;
}
