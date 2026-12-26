//! What the passes of a taken frame left, on the GPU. Only read back for whoever asks.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const lib_gpu = @import("lib_gpu");
const Reads = @import("Reads.zig");
const Shared = lib_gpu.Shared;
const Lists = lib_gpu.Lists;

const Saved = @This();
const gpa = usage.heap.named("render");

/// `why` is for `error.Unsupported`.
pub const One = struct {
    it: lib_gpu.Error!*Shared,
    why: Reads.Unsupported,

    /// The game's own texture, while that's still what was copied.
    live: ?Live = null,
};

pub const Live = struct { handle: u64, version: lib_gpu.Views.Version };

/// Every one there is, whose copies go with the game's device.
pub const List = struct {
    lock: os.sync.Mutex = .{},
    all: std.DoublyLinkedList = .{},

    /// Of the last one.
    last: u32 = 0,

    /// Before the game's device goes.
    pub fn letGo(l: *List) void {
        l.lock.lock();
        defer l.lock.unlock();
        var at = l.all.first;
        while (at) |node| : (at = node.next) @as(*Saved, @fieldParentPtr("node", node)).dropAll();
    }

    pub fn isAny(l: *List) bool {
        l.lock.lock();
        defer l.lock.unlock();
        return l.all.first != null;
    }

    /// Any thread.
    pub fn liveOf(l: *List, id: u32, number: u32) ?Live {
        l.lock.lock();
        defer l.lock.unlock();
        var at = l.all.first;
        while (at) |node| : (at = node.next) {
            const s: *Saved = @fieldParentPtr("node", node);
            if (s.id == id) return (s.all.getPtr(number) orelse return null).live;
        }
        return null;
    }

    /// A step's copy, for its caller to `release`. Any thread.
    pub fn get(l: *List, id: u32, number: u32) lib_gpu.Failure!*Shared {
        l.lock.lock();
        defer l.lock.unlock();
        var at = l.all.first;
        while (at) |node| : (at = node.next) {
            const s: *Saved = @fieldParentPtr("node", node);
            if (s.id != id) continue;
            const x = (s.all.getPtr(number) orelse return error.Failed).it catch |err| return if (err == error.Unsupported) error.Failed else @errorCast(err);
            x.retain();
            return x;
        }
        return error.Failed;
    }
};

/// The number of the finished frame's copy.
pub const finished = @import("host_gpu").Frame.none - 1;

list: *List,

/// No other has had it.
id: u32 = 0,

node: std.DoublyLinkedList.Node = .{},

// Under the list's lock

/// By their numbers in the frame's commands.
all: std.hash_map.Auto(u32, One) = .empty,

/// Which draws wrote each pixel, if it was taken with them. They stay as the device goes.
spots: ?*Lists = null,

is_gone: bool = false,

/// With room for so many copies. `spots` are its own unless it fails.
pub fn create(list: *List, copies: u32, spots: ?*Lists) error{OutOfMemory}!*Saved {
    const s = try gpa.create(Saved);
    errdefer gpa.destroy(s);
    s.* = .{ .list = list, .spots = spots };
    try s.all.ensureTotalCapacity(gpa, copies);
    errdefer s.all.deinit(gpa);
    list.lock.lock();
    defer list.lock.unlock();
    list.last += 1;
    s.id = list.last;
    list.all.append(&s.node);
    return s;
}

/// Under the list's lock.
fn dropAll(s: *Saved) void {
    var it = s.all.valueIterator();
    while (it.next()) |x| if (x.it) |copied| copied.release() else |_| {};
    s.all.clearRetainingCapacity();
    s.is_gone = true;
}

/// Whether there's one with this number, even if it couldn't be copied. Any thread.
pub fn has(s: *Saved, number: u32) bool {
    s.list.lock.lock();
    defer s.list.lock.unlock();
    return s.all.contains(number);
}

/// How much memory they take.
pub fn bytes(s: *Saved) u64 {
    s.list.lock.lock();
    defer s.list.lock.unlock();
    var sum: u64 = 0;
    var it = s.all.valueIterator();
    while (it.next()) |one| sum += (one.it catch continue).shape.bytes();
    return sum;
}

/// Leaves no step's with a side longer than `side`, where that can be. Waits for the GPU.
pub fn shrink(s: *Saved, reader: *lib_gpu.d3d11.Viewer.Reader, side: u32) lib_gpu.Failure!void {
    var numbers: std.ArrayList(u32) = .empty;
    defer numbers.deinit(gpa);
    var whole: std.ArrayList(*Shared) = .empty;
    defer {
        for (whole.items) |x| x.release();
        whole.deinit(gpa);
    }
    {
        s.list.lock.lock();
        defer s.list.lock.unlock();
        try numbers.ensureTotalCapacity(gpa, s.all.count());
        try whole.ensureTotalCapacity(gpa, s.all.count());
        var it = s.all.iterator();
        while (it.next()) |e| {
            const x = e.value_ptr.it catch continue;
            if (e.key_ptr.* == finished or @max(x.of.size[0], x.of.size[1]) <= side) continue;
            x.retain();
            whole.appendAssumeCapacity(x);
            numbers.appendAssumeCapacity(e.key_ptr.*);
        }
    }
    const small = try gpa.dupe(*Shared, whole.items);
    defer gpa.free(small);
    const result = reader.shrink(gpa, small, side);
    s.list.lock.lock();
    defer s.list.lock.unlock();
    for (numbers.items, whole.items, small) |n, was, now| {
        if (now == was) continue;
        // They went with the game's device
        const one = s.all.getPtr(n) orelse {
            now.release();
            continue;
        };
        was.release();
        one.it = now;
    }
    return result;
}

/// Any thread.
pub fn destroy(s: *Saved) void {
    {
        s.list.lock.lock();
        defer s.list.lock.unlock();
        s.list.all.remove(&s.node);
        s.dropAll();
    }
    if (s.spots) |x| x.release();
    s.all.deinit(gpa);
    gpa.destroy(s);
}

/// One of them, for its caller to `release`. Any thread.
pub fn get(s: *Saved, number: u32, why: *Reads.Unsupported) lib_gpu.Error!*Shared {
    s.list.lock.lock();
    defer s.list.lock.unlock();
    if (s.is_gone) return error.DeviceLost;
    const one = s.all.getPtr(number) orelse return error.Failed;
    why.* = one.why;
    const x = try one.it;
    x.retain();
    return x;
}
