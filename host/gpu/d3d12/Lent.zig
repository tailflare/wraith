//! Copies of ours that the game's lists copy into, for as long as a list can be run.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const notices = @import("../Notice.zig");
const Notice = notices.Notice;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const IList = D.ID3D12GraphicsCommandList;
const Device = gpu.d3d12.Device;
const Lent = @This();

a: std.mem.Allocator,

/// For `all`.
lock: os.sync.Mutex = .{},

all: std.ArrayList(*To) = .empty,

/// How many notices there are.
watching: os.atomic.Value(u32) = .init(0),

clearing: notices.Clearing = .{},

/// What one list has. Only the thread that records it uses it.
pub const To = struct {
    /// On the list.
    notice: Notice,

    of: *Lent,

    /// One reference is its own.
    device: *Device,

    copies: std.ArrayList(*gpu.Shared) = .empty,

    /// All it uses, as the copies' textures go with the device otherwise.
    held: std.ArrayList(*anyopaque) = .empty,

    /// For other queues it ran on, with a reference to each.
    others: std.ArrayList(*Device) = .empty,

    pub fn ranOn(t: *To, on: *Device) error{OutOfMemory}!void {
        if (on == t.device or std.mem.findScalar(*Device, t.others.items, on) != null) return;
        try t.others.append(t.of.a, on);
        _ = on.refs.fetchAdd(1, .monotonic);
    }

    /// Once there's `room` for it.
    pub fn lend(t: *To, copy: *gpu.Shared) void {
        copy.retain();
        t.copies.appendAssumeCapacity(copy);
        for (t.device.objectsOf(copy)) |x| if (x) |object| {
            com.addRef(object);
            t.held.appendAssumeCapacity(object);
        };
    }

    /// For any object, that it may have already.
    pub fn hold(t: *To, object: *anyopaque) error{OutOfMemory}!void {
        if (std.mem.findScalar(*anyopaque, t.held.items, object) != null) return;
        try t.held.append(t.of.a, object);
        com.addRef(object);
    }
};

/// What `list` has, with room for one more. `had` is from since it was last reset.
pub fn room(l: *Lent, list: *IList, had: ?*To, device: *Device) error{ OutOfMemory, Failed }!*To {
    const t = had orelse try l.start(list, device);
    try t.copies.ensureUnusedCapacity(l.a, 1);
    try t.held.ensureUnusedCapacity(l.a, 3);
    return t;
}

fn start(l: *Lent, list: *IList, device: *Device) error{ OutOfMemory, Failed }!*To {
    const t = try l.a.create(To);
    t.* = .{ .notice = .{ .handle = @intFromPtr(list), .gone = gone }, .of = l, .device = device };
    {
        l.lock.lock();
        defer l.lock.unlock();
        l.all.append(l.a, t) catch |err| {
            l.a.destroy(t);
            return err;
        };
    }
    _ = device.refs.fetchAdd(1, .monotonic);
    _ = l.watching.fetchAdd(1, .acq_rel);
    defer _ = t.notice.Release();
    return if (t.notice.put(list)) t else error.Failed;
}

/// `list` is empty from here.
pub fn begin(l: *Lent, list: *IList) void {
    if (l.watching.load(.monotonic) == 0) return;
    {
        l.lock.lock();
        defer l.lock.unlock();
        for (l.all.items) |t| {
            if (t.notice.handle == @intFromPtr(list)) break;
        } else return;
    }
    l.clearing.clear(list);
}

/// False if some are still being let go of. What lists have stays.
pub fn close(l: *Lent) bool {
    {
        l.lock.lock();
        defer l.lock.unlock();
        l.clearing.begin();
        defer l.clearing.end();
        for (l.all.items) |t| l.clearing.clear(@as(*IList, @ptrFromInt(t.notice.handle)));
        l.all.clearRetainingCapacity();
    }
    if (!notices.waitFor(&l.watching, "lists")) return false;
    l.all.deinit(l.a);
    return true;
}

/// As the list's freed or reset, or its notice taken off.
fn gone(n: *Notice) callconv(.c) void {
    const t: *To = @alignCast(@fieldParentPtr("notice", n));
    const l = t.of;
    const is_closing = l.clearing.isHere();
    if (!is_closing) {
        l.lock.lock();
        defer l.lock.unlock();
        _ = l.all.swapRemove(std.mem.findScalar(*To, l.all.items, t).?);
    }
    // It may have been run again after they were marked
    if (!is_closing) {
        for (t.others.items) |on| {
            for (t.held.items) |x| com.addRef(x);
            for (t.copies.items) |x| x.retain();
            on.retireAfterAll(t.held.items, t.copies.items);
        }
        t.device.retireAfterAll(t.held.items, t.copies.items);
    }
    if (is_closing) for (t.copies.items) |x| x.release();
    t.held.deinit(l.a);
    t.copies.deinit(l.a);
    for (t.others.items) |on| on.drop();
    t.others.deinit(l.a);
    t.device.drop();
    l.a.destroy(t);
    _ = l.watching.fetchSub(1, .acq_rel);
}
