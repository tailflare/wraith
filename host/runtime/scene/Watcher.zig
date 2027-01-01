//! Tells a plugin, in its task and in order, when entities get or lose a component, or come and go.

const std = @import("std");
const wraith = @import("wraith");
const Scene = @import("Scene.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Watcher = @This();

thing: Things.Thing,
scene: *Scene,

/// A copy. Empty for entities themselves.
component: []const u8,

heard: Things.Callback(Heard),

// Under the scene's lock

/// What happened since it was last told, and what it's being told now. They swap.
pending: std.ArrayList(Event) = .empty,

telling_now: std.ArrayList(Event) = .empty,
telling: bool = false,

/// Dropped, or its plugin is stopping.
over: bool = false,

const Event = struct { entity: W.EntityId, added: bool };

pub const Function = @typeInfo(@TypeOf(W.Scene.watchNamed)).@"fn".param_types[2].?;

const Heard = struct {
    added: Function,
    removed: Function,

    pub fn call(h: Heard, args: struct { Event }) void {
        const e = args[0];
        const f = if (e.added) h.added else h.removed;
        f.table.?.call(f.self, e.entity);
    }

    pub fn drop(h: Heard) void {
        h.added.drop();
        h.removed.drop();
    }
};

/// Takes ownership of `added` and `removed` on success.
pub fn create(scene: *Scene, things: *Things, component: []const u8, added: Function, removed: Function) error{ OutOfMemory, Closing }!Skry.Owned {
    const x = try scene.a.create(Watcher);
    errdefer scene.a.destroy(x);
    const name = try scene.a.dupe(u8, component);
    errdefer scene.a.free(name);
    // For the holder, and the scene's list
    x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .scene = scene, .component = name, .heard = .init(things, .{ .added = added, .removed = removed }) };
    errdefer x.heard.forget();
    scene.lock.lock();
    defer scene.lock.unlock();
    try scene.watchers.ensureUnusedCapacity(scene.a, 1);
    try things.add(&x.thing);
    scene.watchers.appendAssumeCapacity(x);
    return .from(x);
}

pub fn drop(x: *Watcher) void {
    x.thing.drop();
}

/// Call when `entity` got or lost it, with the scene's lock held.
pub fn hear(x: *Watcher, entity: W.EntityId, added: bool) void {
    if (x.over) return;
    x.pending.append(x.scene.a, .{ .entity = entity, .added = added }) catch {
        x.scene.log.print(.err, x.thing.things.id, "out of memory to say {s} changed", .{if (x.component.len > 0) x.component else "an entity"});
        return;
    };
    if (x.telling) return;
    x.thing.ref();
    x.telling = x.thing.things.tasks.serve(x, run);
    if (!x.telling) x.thing.unref();
}

fn run(x: *Watcher) void {
    defer x.thing.unref();
    while (x.next()) |events| for (events) |e| x.heard.call(.{e});
    if (x.isDone()) x.finish();
}

/// Valid until the next call. Null once there's nothing new.
fn next(x: *Watcher) ?[]const Event {
    const s = x.scene;
    s.lock.lock();
    defer s.lock.unlock();
    x.telling_now.clearRetainingCapacity();
    if (x.pending.items.len == 0 or x.over) {
        x.telling = false;
        return null;
    }
    std.mem.swap(std.ArrayList(Event), &x.pending, &x.telling_now);
    return x.telling_now.items;
}

/// Removes it from the list if it's over and idle. True once.
fn isDone(x: *Watcher) bool {
    const s = x.scene;
    s.lock.lock();
    defer s.lock.unlock();
    if (!x.over or x.telling) return false;
    const list = &s.watchers;
    _ = list.orderedRemove(std.mem.findScalar(*Watcher, list.items, x) orelse return false);
    return true;
}

/// Uses nothing of the plugin's after this.
fn finish(x: *Watcher) void {
    x.heard.end();
    x.thing.unref();
}

/// Waits for a running call, and stops any more.
fn end(t: *Things.Thing) void {
    const x = t.as(Watcher);
    {
        x.scene.lock.lock();
        defer x.scene.lock.unlock();
        x.over = true;
    }
    x.heard.end();
    if (x.isDone()) x.finish();
}

fn destroy(t: *Things.Thing) void {
    const x = t.as(Watcher);
    const s = x.scene;
    x.pending.deinit(s.a);
    x.telling_now.deinit(s.a);
    s.a.free(x.component);
    s.a.destroy(x);
}
