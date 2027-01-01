//! Applies state to the game in a plugin's task. Quick changes are merged, and everything can be undone.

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

/// Any plugin's replaces it.
by_host: bool,

/// Null if the game doesn't need this applied, which only replaces earlier appliers.
heard: ?Things.Callback(Heard),

/// Held while `heard` runs, by its task or `end`.
turn: W.Lock = .{},

// Under the scene's lock

/// What's applied, or being applied, to each entity. Only changed by `run`.
known: std.array_hash_map.Auto(W.EntityId, *Stored) = .empty,

telling: bool = false,

/// It's ending, and undoes everything.
leaving: bool = false,

/// Dropped by its holder. Ends once `heard` has run.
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

/// Takes ownership of `function` on success.
pub fn create(handle: *const PluginScene.Handle, function: PluginScene.Apply) error{ OutOfMemory, Closing }!Skry.Owned {
    const things = handle.of.things;
    const s = handle.of.scene;
    const h = try s.a.create(Applier);
    errdefer s.a.destroy(h);
    // For the holder, and the kind's list
    h.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .scene = s, .kind = handle.kind, .by_one = handle.component.by_one, .by_host = isHost(things), .heard = .init(things, .{ .function = function, .handle = handle }) };
    errdefer h.heard.?.forget();
    try h.join();
    return .from(h);
}

/// Says the game doesn't need it applied, replacing earlier appliers.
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

/// Call with the scene's lock held.
fn forgetAll(h: *Applier) void {
    for (h.known.values()) |x| x.unref();
    h.known.deinit(h.scene.a);
}

const News = struct { entity: W.EntityId, now: ?*Stored };

/// Call with the lock held.
fn news(h: *const Applier) ?News {
    if (h.heard == null) return null;
    const is_its = !h.leaving and (!h.by_one or h.kind.applier() == h);
    for (h.known.keys()) |entity| if ((!is_its or !h.kind.values.contains(entity)) and !h.scene.detached.has(entity)) return .{ .entity = entity, .now = null };
    if (!is_its) return null;
    // The previous applier has to finish first
    if (h.by_one) for (h.kind.appliers.items) |x| if (x != h and x.known.count() > 0) return null;
    var all = h.kind.values.each();
    while (all.next()) |one| if (!Stored.same(h.known.get(one[0]), one[1]) and !h.scene.detached.has(one[0])) return .{ .entity = one[0], .now = one[1] };
    return null;
}

/// Starts its task if there's news. Call with the lock held.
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

/// Reports changes until there are none, after any report still running.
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

/// With a reference to its value.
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

/// Records what's applied to `entity`, with a new reference.
fn know(h: *Applier, entity: W.EntityId, now: *Stored) error{OutOfMemory}!void {
    const at = try h.known.getOrPut(h.scene.a, entity);
    now.ref();
    if (at.found_existing) at.value_ptr.*.unref();
    at.value_ptr.* = now;
}

fn forget(h: *Applier, entity: W.EntityId) void {
    const s = h.scene;
    s.lock.lock();
    defer s.lock.unlock();
    (h.known.fetchOrderedRemove(entity) orelse return).value.unref();
    // The next applier may have waited for this
    if (h.by_one and h.known.count() == 0) for (h.kind.appliers.items) |x| if (x != h) x.tell();
}

/// Call with the lock held when `entity` has a new object, with nothing applied.
pub fn renew(h: *Applier, entity: W.EntityId) void {
    if (h.known.fetchOrderedRemove(entity)) |x| x.value.unref();
    h.tell();
}

/// Removes it from the list if it's over and idle. True once.
fn isDone(h: *Applier) bool {
    h.scene.lock.lock();
    defer h.scene.lock.unlock();
    if (!h.over or h.telling) return false;
    const list = &h.kind.appliers;
    _ = list.orderedRemove(std.mem.findScalar(*Applier, list.items, h) orelse return false);
    return true;
}

/// Uses nothing of the plugin's after this.
fn finish(h: *Applier) void {
    if (h.heard) |*x| x.end();
    h.thing.unref();
}

/// Undoes what it applied, then ends `heard`. From inside `heard`, `run` does it later.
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
