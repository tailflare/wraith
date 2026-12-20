//! One component's values by entity. Values are swapped, not changed, so views read without locks. Writers hold the scene's lock.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Stored = @import("Stored.zig");
const Slots = @import("Slots.zig").Slots;
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Values = @This();

/// Each entity's, swapped in its slot.
slots: Slots(Slot) = .{},

/// Replaced or removed values with their epochs, kept until no view can have them.
retired: std.ArrayList(Retired) = .empty,

const Slot = struct {
    value: os.atomic.Value(?*Stored) = .init(null),
    generation: os.atomic.Value(u64) = .init(0),
};

const Retired = struct { stored: *Stored, epoch: u64 };

/// What a view finds.
pub const Found = struct { stored: *Stored, generation: u64 };

pub fn deinit(v: *Values, a: Allocator) void {
    var it = v.slots.each();
    while (it.next()) |one| one[1].value.raw.?.unref();
    for (v.retired.items) |x| x.stored.unref();
    v.slots.deinit(a);
    v.retired.deinit(a);
}

/// `entity`'s value in a view, valid until that closes. Any thread.
pub fn read(v: *Values, entity: W.EntityId) ?Found {
    const shared = v.slots.share();
    defer shared.done();
    const s = shared.get(entity) orelse return null;
    return .{ .stored = s.value.load(.acquire).?, .generation = s.generation.load(.acquire) };
}

/// Entities that have one, in `a`. Any thread.
pub fn those(v: *Values, a: Allocator) error{OutOfMemory}![]const W.EntityId {
    const shared = v.slots.share();
    defer shared.done();
    const out = try a.alloc(W.EntityId, shared.count());
    var it = shared.each();
    for (out) |*to| to.* = it.next().?[0];
    return out;
}

// What follows is under the scene's lock

pub fn get(v: *const Values, entity: W.EntityId) ?*Stored {
    return (v.slots.get(entity) orelse return null).value.raw;
}

pub fn found(v: *const Values, entity: W.EntityId) ?Found {
    const s = v.slots.get(entity) orelse return null;
    return .{ .stored = s.value.raw.?, .generation = s.generation.raw };
}

pub fn contains(v: *const Values, entity: W.EntityId) bool {
    return v.slots.contains(entity);
}

pub fn count(v: *const Values) usize {
    return v.slots.count();
}

/// Every one, in storage order.
pub fn each(v: *const Values) Each {
    return .{ .all = v.slots.each() };
}

pub const Each = struct {
    all: Slots(Slot).Each,

    pub fn next(it: *Each) ?struct { W.EntityId, *Stored } {
        const one = it.all.next() orelse return null;
        return .{ one[0], one[1].value.raw.? };
    }
};

/// Sets `entity`'s value with a new reference. The old one is retired in `epoch`. True if it had none.
pub fn put(v: *Values, a: Allocator, entity: W.EntityId, x: *Stored, generation: u64, epoch: u64) error{OutOfMemory}!bool {
    // Reserves space to retire every value, so removing can't fail
    try v.retired.ensureTotalCapacity(a, v.retired.items.len + v.slots.count() + 1);
    if (v.slots.get(entity)) |s| {
        x.ref();
        const was = s.value.swap(x, .acq_rel).?;
        s.generation.store(generation, .release);
        v.retire(was, epoch);
        return false;
    }
    _ = try v.slots.add(a, entity, .{ .value = .init(x), .generation = .init(generation) });
    x.ref();
    return true;
}

/// `entity` has none. What it had is retired in `epoch`. False if it had none.
pub fn remove(v: *Values, entity: W.EntityId, epoch: u64) bool {
    const was = v.slots.remove(entity) orelse return false;
    v.retire(was.value.raw.?, epoch);
    return true;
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
