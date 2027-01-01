//! Slots where code caches addresses, cleared when one may have changed.

const std = @import("std");
const os = @import("lib_os");
const atomic = os.atomic;

const Addresses = @This();

/// In a slot when nothing was found. 0 makes the code ask again.
pub const missing = 1;

a: std.mem.Allocator,

/// Taken last and in the loader lock, so take no other inside it.
lock: os.sync.Mutex = .{},

all: std.array_hash_map.Auto(*usize, From) = .empty,

const From = struct {
    user: *const anyopaque,

    /// What said where it is.
    by: *const anyopaque,
};

pub fn deinit(x: *Addresses) void {
    x.all.deinit(x.a);
}

/// Tracks `slot`. An `at` of 0 is stored as `missing`.
pub fn put(x: *Addresses, slot: *usize, from: From, at: usize) void {
    x.lock.lock();
    defer x.lock.unlock();
    // Out of memory, so the code asks each time
    x.all.put(x.a, slot, from) catch return;
    atomic.store(usize, slot, @max(at, missing), .monotonic);
}

pub const Which = enum { all, missed };

/// Addresses from `by` are asked for again.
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
