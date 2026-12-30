//! Entities whose object the game freed, until they're attached to another, and what's reading or writing objects, which freeing one waits for.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Phases = @import("../graphics/Phases.zig");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Detached = @This();

lock: os.sync.Mutex = .{},

/// Every `Use` there is.
uses: ?*Use = null,

waiters: ?*Waiter = null,

/// How many of those there are, so a `Use` needn't look under the lock.
waiting: os.atomic.Value(u32) = .init(0),

all: std.array_hash_map.Auto(W.EntityId, Until) = .empty,

/// Its count.
count: os.atomic.Value(usize) = .init(0),

/// When it's removed.
const Until = struct {
    /// Null for one that waits for as long as it takes.
    pipeline: ?*const Phases.Pipeline,

    from: u64,
    rounds: u64,

    fn isOver(x: Until) bool {
        return (x.pipeline orelse return false).rounds.load(.monotonic) - x.from > x.rounds;
    }
};

const Waiter = struct {
    signal: os.sync.Signal = .{},
    next: ?*Waiter,
};

/// Calls to a plugin about entities' objects, on this thread. On its stack.
pub const Use = struct {
    of: *Detached,
    thread: u32,

    /// For what's read. Null if it can't have text or slices.
    memory: ?Allocator,

    /// 0 for none.
    entity: os.atomic.Value(u64) = .init(0),

    next: ?*Use = null,
    prev: ?*Use = null,

    pub fn begin(u: *Use, d: *Detached, memory: ?Allocator) void {
        u.* = .{ .of = d, .thread = os.thread.currentId(), .memory = memory };
        d.lock.lock();
        defer d.lock.unlock();
        u.next = d.uses;
        if (d.uses) |x| x.prev = u;
        d.uses = u;
    }

    pub fn allocator(u: *Use) Allocator {
        return u.memory.?;
    }

    pub fn end(u: *Use) void {
        const d = u.of;
        d.lock.lock();
        defer d.lock.unlock();
        if (u.next) |x| x.prev = u.prev;
        if (u.prev) |x| x.next = u.next else d.uses = u.next;
    }

    /// False if its object's gone. Its object stays till `leave`.
    pub fn enter(u: *Use, e: W.EntityId) bool {
        // Either this sees it's detached, or `waitOut` sees this
        u.entity.store(@backingInt(e), .seq_cst);
        if (u.of.count.load(.seq_cst) == 0 or !u.of.has(e)) return true;
        u.leave();
        return false;
    }

    pub fn leave(u: *Use) void {
        u.entity.store(0, .seq_cst);
        const d = u.of;
        if (d.waiting.load(.seq_cst) == 0) return;
        d.lock.lock();
        defer d.lock.unlock();
        var each = d.waiters;
        while (each) |x| : (each = x.next) x.signal.set();
    }
};

pub fn deinit(d: *Detached, a: Allocator) void {
    std.debug.assert(d.uses == null and d.waiters == null);
    d.all.deinit(a);
}

pub fn has(d: *Detached, e: W.EntityId) bool {
    if (d.count.load(.seq_cst) == 0) return false;
    d.lock.lock();
    defer d.lock.unlock();
    return d.all.contains(e);
}

pub fn add(d: *Detached, a: Allocator, e: W.EntityId, pipeline: ?*const Phases.Pipeline, rounds: u32) error{OutOfMemory}!void {
    d.lock.lock();
    defer d.lock.unlock();
    try d.all.put(a, e, .{ .pipeline = pipeline, .from = if (pipeline) |x| x.rounds.load(.monotonic) else 0, .rounds = rounds });
    d.count.store(d.all.count(), .seq_cst);
}

/// It's attached, or gone.
pub fn remove(d: *Detached, e: W.EntityId) void {
    if (d.count.load(.seq_cst) == 0) return;
    d.lock.lock();
    defer d.lock.unlock();
    _ = d.all.swapRemove(e);
    d.count.store(d.all.count(), .seq_cst);
}

/// One whose rounds are over.
pub fn late(d: *Detached) ?W.EntityId {
    if (d.count.load(.seq_cst) == 0) return null;
    d.lock.lock();
    defer d.lock.unlock();
    return for (d.all.keys(), d.all.values()) |e, x| {
        if (x.isOver()) break e;
    } else null;
}

/// Waits for other threads' calls about `e` that are under way. No lock of the scene's can be held.
pub fn waitOut(d: *Detached, e: W.EntityId) void {
    var x: Waiter = .{ .next = null };
    const thread = os.thread.currentId();
    d.lock.lock();
    defer d.lock.unlock();
    _ = d.waiting.fetchAdd(1, .seq_cst);
    x.next = d.waiters;
    d.waiters = &x;
    while (d.isUsed(e, thread)) {
        d.lock.unlock();
        _ = x.signal.wait(null);
        d.lock.lock();
    }
    var at = &d.waiters;
    while (at.*.? != &x) at = &at.*.?.next;
    at.* = x.next;
    _ = d.waiting.fetchSub(1, .seq_cst);
}

/// The newest on this thread.
pub fn here(d: *Detached) ?*Use {
    const thread = os.thread.currentId();
    d.lock.lock();
    defer d.lock.unlock();
    var each = d.uses;
    return while (each) |u| : (each = u.next) {
        if (u.thread == thread) break u;
    } else null;
}

/// Under the lock.
fn isUsed(d: *const Detached, e: W.EntityId, except: u32) bool {
    var each = d.uses;
    while (each) |u| : (each = u.next) if (u.thread != except and u.entity.load(.seq_cst) == @backingInt(e)) return true;
    return false;
}
