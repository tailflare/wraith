//! `Wraith.Overlay.hide`: hides everything over the game until dropped or the player opens the bar.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Skry = wraith.Skry;

const Hides = @This();

a: std.mem.Allocator,
lock: os.sync.Mutex = .{},
all: std.ArrayList(*Hide) = .empty,

/// How many there are, to look at every frame.
count: os.atomic.Value(usize) = .init(0),

const Hide = struct {
    thing: Things.Thing,
    host: *Hides,
    ended: Things.Callback(Tasks.Work),

    pub fn drop(x: *Hide) void {
        x.thing.drop();
    }

    fn of(t: *Things.Thing) *Hide {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const x = of(t);
        const h = x.host;
        {
            h.lock.lock();
            defer h.lock.unlock();
            if (std.mem.findScalar(*Hide, h.all.items, x)) |i| _ = h.all.orderedRemove(i);
            h.count.store(h.all.items.len, .release);
        }
        x.ended.end();
    }

    fn destroy(t: *Things.Thing) void {
        const x = of(t);
        x.host.a.destroy(x);
    }

    /// A task of its plugin's, with a reference.
    fn tell(x: *Hide) void {
        x.ended.call(.{});
        x.thing.expire();
        x.thing.unref();
    }
};

/// Once no plugin's left.
pub fn deinit(h: *Hides) void {
    h.all.deinit(h.a);
}

pub fn add(things: *Things, ended: Tasks.Work) Skry.Owned {
    return .from(create(things, ended) catch {
        ended.drop();
        return .none;
    });
}

/// `ended` is still the caller's on an error.
fn create(things: *Things, ended: Tasks.Work) error{ OutOfMemory, Closing }!*Hide {
    const h = &things.display.overlay.hides;
    const x = try h.a.create(Hide);
    errdefer h.a.destroy(x);
    x.* = .{ .thing = .{ .things = things, .end = Hide.end, .destroy = Hide.destroy }, .host = h, .ended = .init(things, ended) };
    errdefer x.ended.forget();
    h.lock.lock();
    defer h.lock.unlock();
    try h.all.ensureUnusedCapacity(h.a, 1);
    try things.add(&x.thing);
    h.all.appendAssumeCapacity(x);
    h.count.store(h.all.items.len, .release);
    return x;
}

pub fn any(h: *const Hides) bool {
    return h.count.load(.acquire) > 0;
}

/// Ends them all, and has their plugins told. False if there were none.
pub fn end(h: *Hides) bool {
    h.lock.lock();
    defer h.lock.unlock();
    if (h.all.items.len == 0) return false;
    for (h.all.items) |x| {
        x.thing.ref();
        // Unloading, which ends it too
        if (!x.thing.things.tasks.serve(x, Hide.tell)) x.thing.unref();
    }
    h.all.clearRetainingCapacity();
    h.count.store(0, .release);
    return true;
}
