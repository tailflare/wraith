//! Where code keeps the addresses it was given, so it asks again once they may have changed.

const std = @import("std");
const os = @import("lib_os");
const atomic = os.atomic;

const Addresses = @This();

/// What a slot has for something that isn't anywhere. 0 is asked for again.
pub const missing = 1;

a: std.mem.Allocator,

/// Taken last, and in the loader lock, so nothing else is taken with it.
lock: os.sync.Mutex = .{},

all: std.array_hash_map.Auto(*usize, From) = .empty,

const From = struct {
    /// Whose slot it is.
    user: *const anyopaque,

    /// What said where it is.
    by: *const anyopaque,
};

pub fn deinit(x: *Addresses) void {
    x.all.deinit(x.a);
}

/// Has `slot`, `user`'s, hold `at`, or that it isn't anywhere if 0.
pub fn put(x: *Addresses, slot: *usize, from: From, at: usize) void {
    x.lock.lock();
    defer x.lock.unlock();
    // Asked for again each time if there's no memory
    x.all.put(x.a, slot, from) catch return;
    atomic.store(usize, slot, @max(at, missing), .monotonic);
}

pub const Which = enum { all, missed };

/// What `by` said is asked for again.
pub fn clear(x: *Addresses, by: *const anyopaque, which: Which) void {
    x.lock.lock();
    defer x.lock.unlock();
    var i = x.all.count();
    while (i > 0) {
        i -= 1;
        const slot = x.all.keys()[i];
        if (x.all.values()[i].by != by or (which == .missed and atomic.load(usize, slot, .monotonic) != missing)) continue;
        x.reset(i);
    }
}

/// `user`'s slots are going.
pub fn forget(x: *Addresses, user: *const anyopaque) void {
    x.lock.lock();
    defer x.lock.unlock();
    var i = x.all.count();
    while (i > 0) {
        i -= 1;
        if (x.all.values()[i].user == user) x.reset(i);
    }
}

fn reset(x: *Addresses, i: usize) void {
    atomic.store(usize, x.all.keys()[i], 0, .monotonic);
    x.all.swapRemoveAt(i);
}
