//! Applies state to the game in a plugin's task, one change at a time. Quick changes are merged, and everything can be undone.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Stored = @import("Stored.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Applier = @This();

thing: Things.Thing,
scene: *Scene,
kind: *Scene.Kind,
by_one: bool,

/// The host's, which any plugin's takes the place of.
by_host: bool,

/// Null for one that says the game doesn't need it, which only takes the place of those before.
heard: ?Things.Callback(Heard),

/// Held while it's told, by its task or its end, so they take turns.
turn: W.Lock = .{},

// Under the scene's lock

/// What's applied, or being applied, to each entity. Only changed by `run`.
known: std.array_hash_map.Auto(W.EntityId, *Stored) = .empty,

telling: bool = false,

/// It's to hear that all of it's gone.
leaving: bool = false,

/// Its holder dropped it, so it ends once its function has been told.
over: bool = false,

const Heard = struct {
    function: PluginScene.Apply,
    handle: *const PluginScene.Handle,

    pub fn call(h: Heard, args: struct { *const Applier, W.EntityId, ?*const Stored }) void {
        const x, const entity, const now = args;
        h.tell(x.scene, entity, now) catch |err| {
            const things = x.thing.things;
            const why = rt.explanation(things.tasks.runtime, err);
            x.scene.log.print(.err, things.id, "can't apply {s}: {s}", .{ x.kind.name, if (why.len > 0) why else @errorName(err) });
        };
    }

    fn tell(h: Heard, scene: *Scene, entity: W.EntityId, now: ?*const Stored) !void {
        const room = try scene.scratch.take();
        defer scene.scratch.give(room);
        const value: ?*const Skry.AnyValue = if (now) |s| @ptrCast((try s.as(room.arena.allocator(), &h.handle.component) orelse return).ptr) else null;
        try h.function.table.?.call(h.function.self, entity, value).check();
    }

    pub fn drop(h: Heard) void {
        h.function.drop();
    }
};

/// Owns `function` once made.
pub fn create(handle: *const PluginScene.Handle, function: PluginScene.Apply) error{ OutOfMemory, Closing }!Skry.Owned {
    const things = handle.of.things;
    const s = handle.of.scene;
    const h = try s.a.create(Applier);
    errdefer s.a.destroy(h);
    // Its holder's reference, and that of the kind's list
    h.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .scene = s, .kind = handle.kind, .by_one = handle.component.by_one, .by_host = isHost(things), .heard = .init(things, .{ .function = function, .handle = handle }) };
    errdefer h.heard.?.forget();
    try h.join();
    return .from(h);
}

/// Says the game doesn't need it, as the newest.
pub fn unneeded(handle: *const PluginScene.Handle) error{ OutOfMemory, Closing }!Skry.Owned {
    const s = handle.of.scene;
    const h = try s.a.create(Applier);
    errdefer s.a.destroy(h);
    h.* = .{ .thing = .{ .things = handle.of.things, .end = end, .destroy = destroy, .refs = .init(2) }, .scene = s, .kind = handle.kind, .by_one = handle.component.by_one, .by_host = isHost(handle.of.things), .heard = null };
    try h.join();
    return .from(h);
}

/// The host's plugin has no id.
fn isHost(things: *const Things) bool {
    return things.id.len == 0;
}

fn join(h: *Applier) error{ OutOfMemory, Closing }!void {
    const s = h.scene;
    s.lock.lock();
    defer s.lock.unlock();
    try h.kind.appliers.ensureUnusedCapacity(s.a, 1);
    try h.thing.things.addProviding(&h.thing, .{ .kind = .applies, .name = h.kind.name, .is_none = h.heard == null });
    h.kind.appliers.insertAssumeCapacity(h.thing.things.placeIn(h.kind.appliers.items), h);
    s.moved();
    h.kind.tell();
}

pub fn drop(h: *Applier) void {
    h.thing.drop();
}

/// Under the scene's lock.
fn forgetAll(h: *Applier) void {
    for (h.known.values()) |x| x.unref();
    h.known.deinit(h.scene.a);
}

const News = struct { entity: W.EntityId, now: ?*Stored };

/// The next change to report. Call with the lock held.
fn news(h: *const Applier) ?News {
    if (h.heard == null) return null;
    const is_its = !h.leaving and (!h.by_one or h.kind.applier() == h);
    for (h.known.keys()) |entity| if ((!is_its or !h.kind.values.contains(entity)) and !h.scene.detached.has(entity)) return .{ .entity = entity, .now = null };
    if (!is_its) return null;
    // The previous one has to finish first
    if (h.by_one) for (h.kind.appliers.items) |x| if (x != h and x.known.count() > 0) return null;
    var all = h.kind.values.each();
    while (all.next()) |one| if (!Stored.same(h.known.get(one[0]), one[1]) and !h.scene.detached.has(one[0])) return .{ .entity = one[0], .now = one[1] };
    return null;
}

/// Has it hear what there is, under the lock.
pub fn tell(h: *Applier) void {
    if (h.telling or h.news() == null) return;
    h.thing.ref();
    h.telling = h.thing.things.tasks.serve(h, run);
    if (!h.telling) h.thing.unref();
}

fn run(h: *Applier) void {
    defer h.thing.unref();
    h.tellAll();
    if (h.isDone()) h.finish();
}

/// Tells it each change till there's none, after any telling that's under way.
fn tellAll(h: *Applier) void {
    const tasks = h.thing.things.tasks;
    _ = tasks.lock(&h.turn, false);
    defer tasks.unlock(&h.turn);
    while (h.next()) |x| {
        defer if (x.now) |now| now.unref();
        h.heard.?.call(.{ h, x.entity, x.now });
        if (x.now == null) h.forget(x.entity);
    }
}

/// The next change, its value with a reference.
fn next(h: *Applier) ?News {
    const s = h.scene;
    s.lock.lock();
    defer s.lock.unlock();
    if (h.news()) |x| {
        const now = x.now orelse return x;
        if (h.know(x.entity, now)) {
            now.ref();
            return x;
        } else |_| {
            s.log.print(.err, h.thing.things.id, "out of memory to apply {s}", .{h.kind.name});
        }
    }
    h.telling = false;
    return null;
}

/// `now` is the state's, which it has from here too.
fn know(h: *Applier, entity: W.EntityId, now: *Stored) error{OutOfMemory}!void {
    const at = try h.known.getOrPut(h.scene.a, entity);
    now.ref();
    if (at.found_existing) at.value_ptr.*.unref();
    at.value_ptr.* = now;
}

/// It's heard that `entity`'s is gone.
fn forget(h: *Applier, entity: W.EntityId) void {
    const s = h.scene;
    s.lock.lock();
    defer s.lock.unlock();
    (h.known.fetchOrderedRemove(entity) orelse return).value.unref();
    // Whoever's next may have waited for that
    if (h.by_one and h.known.count() == 0) for (h.kind.appliers.items) |x| if (x != h) x.tell();
}

/// `entity` is another object now, which has none of it on. Under the lock.
pub fn renew(h: *Applier, entity: W.EntityId) void {
    if (h.known.fetchOrderedRemove(entity)) |x| x.value.unref();
    h.tell();
}

/// Takes it out of the list if it's over and isn't hearing anything. True once.
fn isDone(h: *Applier) bool {
    h.scene.lock.lock();
    defer h.scene.lock.unlock();
    if (!h.over or h.telling) return false;
    const list = &h.kind.appliers;
    _ = list.orderedRemove(std.mem.findScalar(*Applier, list.items, h) orelse return false);
    return true;
}

/// Nothing of the plugin's is touched after.
fn finish(h: *Applier) void {
    if (h.heard) |*x| x.end();
    h.thing.unref();
}

/// Undoes what it applied, here, then ends its function. From inside that, its run does as it returns.
fn end(t: *Things.Thing) void {
    const h = t.as(Applier);
    const s = h.scene;
    {
        s.lock.lock();
        defer s.lock.unlock();
        h.over = true;
        h.leaving = true;
        s.moved();
        h.kind.tell();
    }
    if (h.heard) |*c| {
        if (c.isInside()) return;
        h.tellAll();
        c.end();
    }
    if (h.isDone()) h.finish();
}

fn destroy(t: *Things.Thing) void {
    const h = t.as(Applier);
    const s = h.scene;
    {
        s.lock.lock();
        defer s.lock.unlock();
        h.forgetAll();
    }
    s.a.destroy(h);
}
