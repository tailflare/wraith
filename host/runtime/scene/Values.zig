//! One component's values by entity. Values are swapped, not changed, so views read without locks. Writers hold the scene's lock.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Stored = @import("Stored.zig");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Values = @This();

/// Shared by views as they find a slot, and taken by what adds or takes one.
lock: os.sync.RwLock = .{},
at: std.hash_map.Auto(W.EntityId, *Slot) = .empty,

/// The slots, in chunks so queries can read them in order, and the free ones.
chunks: std.ArrayList(*[chunk]Slot) = .empty,
free: std.ArrayList(*Slot) = .empty,

/// Replaced or removed values with their epochs, kept until no view can have them.
retired: std.ArrayList(Retired) = .empty,

const chunk = 256;

/// Where an entity's value is. It stays put while the entity has one.
pub const Slot = struct {
    value: os.atomic.Value(?*Stored) = .init(null),
    generation: os.atomic.Value(u64) = .init(0),
    entity: W.EntityId = @fromBackingInt(0),
};

const Retired = struct { stored: *Stored, epoch: u64 };

/// What a view finds.
pub const Found = struct { stored: *Stored, generation: u64 };

pub fn deinit(v: *Values, a: Allocator) void {
    var it = v.at.valueIterator();
    while (it.next()) |s| s.*.value.raw.?.unref();
    for (v.retired.items) |x| x.stored.unref();
    for (v.chunks.items) |c| a.destroy(c);
    v.at.deinit(a);
    v.chunks.deinit(a);
    v.free.deinit(a);
    v.retired.deinit(a);
}

/// `entity`'s value in a view, valid until that closes. Any thread.
pub fn read(v: *Values, entity: W.EntityId) ?Found {
    v.lock.lockShared();
    defer v.lock.unlockShared();
    const s = v.at.get(entity) orelse return null;
    return .{ .stored = s.value.load(.acquire).?, .generation = s.generation.load(.acquire) };
}

// What follows is under the scene's lock

pub fn get(v: *const Values, entity: W.EntityId) ?*Stored {
    return (v.at.get(entity) orelse return null).value.raw;
}

pub fn found(v: *const Values, entity: W.EntityId) ?Found {
    const s = v.at.get(entity) orelse return null;
    return .{ .stored = s.value.raw.?, .generation = s.generation.raw };
}

pub fn contains(v: *const Values, entity: W.EntityId) bool {
    return v.at.contains(entity);
}

pub fn count(v: *const Values) usize {
    return v.at.count();
}

/// Every slot with a value, in storage order.
pub fn each(v: *const Values) Each {
    return .{ .chunks = v.chunks.items };
}

pub const Each = struct {
    chunks: []const *[chunk]Slot,
    i: usize = 0,

    pub fn next(it: *Each) ?struct { W.EntityId, *Stored } {
        while (it.i < it.chunks.len * chunk) {
            const s = &it.chunks[it.i / chunk][it.i % chunk];
            it.i += 1;
            if (s.value.raw) |x| return .{ s.entity, x };
        }
        return null;
    }
};

/// Sets `entity`'s value with a new reference. The old one is retired in `epoch`. True if it had none.
pub fn put(v: *Values, a: Allocator, entity: W.EntityId, x: *Stored, generation: u64, epoch: u64) error{OutOfMemory}!bool {
    // Reserves space to retire every value, so removing can't fail
    try v.retired.ensureTotalCapacity(a, v.retired.items.len + v.at.count() + 1);
    if (v.at.get(entity)) |s| {
        x.ref();
        const was = s.value.swap(x, .acq_rel).?;
        s.generation.store(generation, .release);
        v.retire(was, epoch);
        return false;
    }
    const s = try v.slot(a);
    errdefer v.free.appendAssumeCapacity(s);
    v.lock.lock();
    defer v.lock.unlock();
    try v.at.put(a, entity, s);
    x.ref();
    s.entity = entity;
    s.generation.store(generation, .release);
    s.value.store(x, .release);
    return true;
}

/// `entity` has none. What it had is retired in `epoch`. False if it had none.
pub fn remove(v: *Values, entity: W.EntityId, epoch: u64) bool {
    const s = blk: {
        v.lock.lock();
        defer v.lock.unlock();
        break :blk (v.at.fetchRemove(entity) orelse return false).value;
    };
    const was = s.value.swap(null, .acq_rel).?;
    v.retire(was, epoch);
    // There's room, as `slot` makes it
    v.free.appendAssumeCapacity(s);
    return true;
}

fn slot(v: *Values, a: Allocator) error{OutOfMemory}!*Slot {
    if (v.free.pop()) |s| return s;
    const c = try a.create([chunk]Slot);
    errdefer a.destroy(c);
    // Room for every slot there is, so putting one back can't fail
    try v.free.ensureTotalCapacity(a, (v.chunks.items.len + 1) * chunk);
    try v.chunks.append(a, c);
    c.* = @splat(.{});
    var i: usize = chunk;
    while (i > 1) {
        i -= 1;
        v.free.appendAssumeCapacity(&c[i]);
    }
    return &c[0];
}

fn retire(v: *Values, x: *Stored, epoch: u64) void {
    // There's always room, as `put` makes it
    v.retired.appendAssumeCapacity(.{ .stored = x, .epoch = epoch });
}

/// Frees what was retired before `oldest`, the epoch of the oldest open view.
pub fn reclaim(v: *Values, oldest: u64) void {
    var i: usize = 0;
    while (i < v.retired.items.len) {
        const x = v.retired.items[i];
        if (x.epoch >= oldest) {
            i += 1;
            continue;
        }
        _ = v.retired.swapRemove(i);
        x.stored.unref();
    }
}

/// Retired values waiting for views, and the oldest and newest epochs they're in.
pub fn waiting(v: *const Values) struct { count: u32, oldest: u64, newest: u64 } {
    var oldest: u64 = 0;
    var newest: u64 = 0;
    for (v.retired.items) |x| {
        oldest = if (oldest == 0) x.epoch else @min(oldest, x.epoch);
        newest = @max(newest, x.epoch);
    }
    return .{ .count = @intCast(v.retired.items.len), .oldest = oldest, .newest = newest };
}
