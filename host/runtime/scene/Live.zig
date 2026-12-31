//! Live values of one component, stored per frame. Frames are reused once no view needs them, so nothing allocates once warm.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Component = @import("Component.zig");
const list = @import("../collections/list.zig");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Live = @This();

/// Each entity's slot in a frame. Views share the lock, changes take it.
lock: os.sync.RwLock = .{},

slots: std.hash_map.Auto(W.EntityId, Slot) = .empty,
free: std.ArrayList(u32) = .empty,
size: u32 = 0,

/// When each slot was last read, so only used ones are updated. In chunks that never move.
marks: std.ArrayList(*[chunk]os.atomic.Value(u64)) = .empty,

/// Slots whose entity had no value when last read. Under the scene's lock.
missing: std.DynamicBitSetUnmanaged = .{},

/// The number of the frame's round.
round: os.atomic.Value(u64) = .init(1),

/// How long a read keeps a value updating. Covers many frames, as readers run at their own pace.
beat: os.atomic.Value(u64) = .init(2),

/// The newest, null while nothing reads.
current: os.atomic.Value(?*Frame) = .init(null),

/// The beat any was last read in, and the one every one was last wanted in.
wanted: os.atomic.Value(u64) = .init(0),

all: os.atomic.Value(u64) = .init(0),

// Under the scene's lock

/// How many panels show each entity's. They stay updated even out of sight, so a rebuilt panel never lacks one.
shown: std.array_hash_map.Auto(W.EntityId, u32) = .empty,

spare: std.ArrayList(*Frame) = .empty,
retired: std.ArrayList(*Frame) = .empty,

/// How many readers have the entity in this slot.
const Slot = struct { at: u32, readers: u32 };

const chunk = 256;

pub const Frame = struct {
    /// The round it was written in, used as each value's generation.
    number: u64 = 0,

    entries: std.ArrayList(Entry) = .empty,
    bytes: std.array_list.Aligned(u8, .@"16") = .empty,
    stride: usize = 0,

    /// Space for its values' lists, reused.
    rooms: list.Rooms = .{},

    /// The one it was replaced in.
    epoch: u64 = 0,

    pub fn at(f: *const Frame, i: usize) ?dyn.Value {
        const e = f.entries.items[i];
        const c = e.of orelse return null;
        return .at(c.unit, c.variant, c.type, f.bytes.items.ptr + i * f.stride);
    }
};

/// Whose it is if it was read, and how its value's laid out. Null for one that has none.
pub const Entry = struct { entity: W.EntityId, of: ?*const Component };

pub const Found = struct { value: dyn.Value, generation: u64 };

pub fn deinit(l: *Live, a: Allocator) void {
    if (l.current.raw) |f| destroyFrame(a, f);
    for (l.spare.items) |f| destroyFrame(a, f);
    for (l.retired.items) |f| destroyFrame(a, f);
    for (l.marks.items) |c| a.destroy(c);
    l.marks.deinit(a);
    l.missing.deinit(a);
    l.slots.deinit(a);
    l.shown.deinit(a);
    l.free.deinit(a);
    l.spare.deinit(a);
    l.retired.deinit(a);
}

fn destroyFrame(a: Allocator, f: *Frame) void {
    f.entries.deinit(a);
    f.bytes.deinit(a);
    f.rooms.deinit(a);
    a.destroy(f);
}

/// The entity's current value, valid until the caller's view is dropped. Also keeps it updating. Any thread.
pub fn read(l: *Live, entity: W.EntityId) ?Found {
    const i = blk: {
        l.lock.lockShared();
        defer l.lock.unlockShared();
        const i = (l.slots.get(entity) orelse return null).at;
        const mark = &l.marks.items[i / chunk][i % chunk];
        l.want(mark);
        break :blk i;
    };
    l.want(&l.wanted);
    const f = l.current.load(.acquire) orelse return null;
    if (i >= f.entries.items.len or f.entries.items[i].entity != entity) return null;
    return .{ .value = f.at(i) orelse return null, .generation = f.number };
}

/// As `read`, but doesn't keep it updating.
pub fn peek(l: *Live, entity: W.EntityId) ?dyn.Value {
    const i = blk: {
        l.lock.lockShared();
        defer l.lock.unlockShared();
        break :blk (l.slots.get(entity) orelse return null).at;
    };
    const f = l.current.load(.acquire) orelse return null;
    if (i >= f.entries.items.len or f.entries.items[i].entity != entity) return null;
    return f.at(i);
}

/// Reads every one for the next frames, in turns over a few of them. Any thread.
pub fn wantAll(l: *Live) void {
    l.want(&l.all);
}

fn want(l: *const Live, mark: *os.atomic.Value(u64)) void {
    const beat = l.beat.load(.monotonic);
    if (mark.load(.monotonic) != beat) mark.store(beat, .release);
}

/// Whether `mark` is of this beat or the one before.
pub fn isWanted(l: *const Live, mark: *const os.atomic.Value(u64)) bool {
    return mark.load(.acquire) + 1 >= l.beat.load(.acquire);
}

pub fn isRead(l: *const Live, slot: u32) bool {
    return l.isWanted(&l.marks.items[slot / chunk][slot % chunk]);
}

// What follows is under the scene's lock

pub fn show(l: *Live, a: Allocator, entity: W.EntityId) error{OutOfMemory}!void {
    const n = try l.shown.getOrPutValue(a, entity, 0);
    n.value_ptr.* += 1;
}

pub fn hide(l: *Live, entity: W.EntityId) void {
    const n = l.shown.getPtr(entity).?;
    n.* -= 1;
    if (n.* == 0) _ = l.shown.swapRemove(entity);
}

/// The next beat, in which those that are shown are wanted again.
pub fn beatOn(l: *Live) void {
    _ = l.beat.fetchAdd(1, .acq_rel);
    for (l.shown.keys()) |entity| {
        const i = (l.slots.get(entity) orelse continue).at;
        l.want(&l.marks.items[i / chunk][i % chunk]);
        l.want(&l.wanted);
    }
}

/// Where a reader's to put `entity`'s.
pub fn slotOf(l: *Live, a: Allocator, entity: W.EntityId) error{OutOfMemory}!u32 {
    // Room for every slot there is, so freeing one can't fail, and a mark for each
    try l.free.ensureTotalCapacity(a, l.size + 1);
    l.lock.lock();
    defer l.lock.unlock();
    if (l.size == l.marks.items.len * chunk) {
        const c = try a.create([chunk]os.atomic.Value(u64));
        errdefer a.destroy(c);
        c.* = @splat(.init(0));
        try l.marks.append(a, c);
    }
    if (l.size == l.missing.bit_length) try l.missing.resize(a, l.size + chunk, false);
    const at = try l.slots.getOrPut(a, entity);
    if (at.found_existing) {
        at.value_ptr.readers += 1;
        return at.value_ptr.at;
    }
    const i = l.free.pop() orelse new: {
        l.size += 1;
        break :new l.size - 1;
    };
    at.value_ptr.* = .{ .at = i, .readers = 1 };
    l.missing.unset(i);
    return i;
}

/// A reader of `entity` is gone.
pub fn release(l: *Live, entity: W.EntityId) void {
    l.lock.lock();
    defer l.lock.unlock();
    const s = l.slots.getPtr(entity) orelse return;
    s.readers -= 1;
    if (s.readers > 0) return;
    l.free.appendAssumeCapacity(s.at);
    _ = l.slots.remove(entity);
}

/// Each entity that has one there, in `a`. Any thread.
pub fn those(l: *Live, a: Allocator) error{OutOfMemory}![]W.EntityId {
    l.lock.lockShared();
    defer l.lock.unlockShared();
    const out = try a.alloc(W.EntityId, l.slots.count());
    var it = l.slots.keyIterator();
    for (out) |*to| to.* = it.next().?.*;
    return out;
}

pub fn has(l: *const Live, entity: W.EntityId) bool {
    return l.slots.contains(entity);
}

/// Whether it has a value, or hasn't been read yet.
pub fn mayHave(l: *const Live, entity: W.EntityId) bool {
    return !l.missing.isSet((l.slots.get(entity) orelse return false).at);
}

/// An entity whose value's as it was in the last frame.
pub const Carried = struct { entity: W.EntityId, slot: u32 };

/// Has `f` have what the newest does of each of `all` that wasn't read into it.
pub fn carry(l: *const Live, f: *Frame, all: []const Carried) void {
    const was = l.current.raw orelse return;
    for (all) |one| {
        const i = one.slot;
        if (i >= was.entries.items.len or @backingInt(f.entries.items[i].entity) != 0) continue;
        const e = was.entries.items[i];
        // The slot was another's
        if (e.entity != one.entity) continue;
        f.entries.items[i] = e;
        if (e.of == null) continue;
        const n = @min(f.stride, was.stride);
        @memcpy(f.bytes.items[i * f.stride ..][0..n], was.bytes.items[i * was.stride ..][0..n]);
    }
}

/// Notes which of `slots`, read into `f`, have no value. True if that changed.
pub fn note(l: *Live, f: *const Frame, slots: []const u32) bool {
    var changed = false;
    for (slots) |i| {
        const e = f.entries.items[i];
        const is_missing = e.of == null;
        if (@backingInt(e.entity) == 0 or l.missing.isSet(i) == is_missing) continue;
        l.missing.setValue(i, is_missing);
        changed = true;
    }
    return changed;
}

pub fn count(l: *const Live) usize {
    return l.slots.count();
}

/// An empty frame to write to, for values up to `stride` big, with `lists` in them.
pub fn begin(l: *Live, a: Allocator, stride: usize, lists: []const list.Field) error{OutOfMemory}!*Frame {
    // Room for every frame there is in each list, so moving one between them can't fail
    const frames = l.spare.items.len + l.retired.items.len + 2;
    try l.spare.ensureTotalCapacity(a, frames);
    try l.retired.ensureTotalCapacity(a, frames);
    const f = l.spare.pop() orelse new: {
        const f = try a.create(Frame);
        f.* = .{};
        break :new f;
    };
    errdefer l.spare.appendAssumeCapacity(f);
    try f.entries.resize(a, l.size);
    @memset(f.entries.items, .{ .entity = @fromBackingInt(0), .of = null });
    f.stride = std.mem.alignForward(usize, stride, 16);
    try f.bytes.resize(a, f.stride * l.size);
    try f.rooms.fit(a, lists, l.size);
    f.number = l.round.fetchAdd(1, .acq_rel);
    return f;
}

/// `f`'s now, and the one before's retired in `epoch`.
pub fn finish(l: *Live, f: *Frame, epoch: u64) void {
    if (l.current.swap(f, .acq_rel)) |was| {
        was.epoch = epoch;
        l.retired.appendAssumeCapacity(was);
    }
}

/// There's none now, as nothing reads it.
pub fn clear(l: *Live, epoch: u64) void {
    const was = l.current.swap(null, .acq_rel) orelse return;
    was.epoch = epoch;
    l.retired.appendAssumeCapacity(was);
}

/// Frames retired before `oldest`, the epoch of the oldest view open, are used again.
pub fn reclaim(l: *Live, oldest: u64) void {
    var i: usize = 0;
    while (i < l.retired.items.len) {
        const f = l.retired.items[i];
        if (f.epoch >= oldest) {
            i += 1;
            continue;
        }
        _ = l.retired.swapRemove(i);
        l.spare.appendAssumeCapacity(f);
    }
}

/// Each that has one in the newest frame.
pub fn each(l: *const Live) Each {
    return .{ .frame = l.current.raw };
}

pub const Each = struct {
    frame: ?*const Frame,
    i: usize = 0,

    pub fn next(it: *Each) ?struct { W.EntityId, dyn.Value } {
        const f = it.frame orelse return null;
        while (it.i < f.entries.items.len) {
            const i = it.i;
            it.i += 1;
            if (f.at(i)) |v| return .{ f.entries.items[i].entity, v };
        }
        return null;
    }
};

/// Retired frames waiting for views, and the oldest and newest epochs they're in.
pub fn waiting(l: *const Live) struct { count: u32, oldest: u64, newest: u64 } {
    var oldest: u64 = 0;
    var newest: u64 = 0;
    for (l.retired.items) |f| {
        oldest = if (oldest == 0) f.epoch else @min(oldest, f.epoch);
        newest = @max(newest, f.epoch);
    }
    return .{ .count = @intCast(l.retired.items.len), .oldest = oldest, .newest = newest };
}
