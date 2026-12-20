//! Tells a plugin, in its task and in order, as entities get or lose a component, or come and go.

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

/// What's happened since it was last told, and what it's being told now, which swap.
pending: std.ArrayList(Event) = .empty,

telling_now: std.ArrayList(Event) = .empty,
telling: bool = false,

/// Its holder dropped it, or its plugin's stopping.
over: bool = false,

const Event = struct { entity: W.EntityId, added: bool };

/// What `Scene.watch` takes, either of them.
pub const Function = @typeInfo(@TypeOf(W.Scene.watch)).@"fn".param_types[2].?;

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

/// Owns `added` and `removed` once made.
pub fn create(scene: *Scene, things: *Things, component: []const u8, added: Function, removed: Function) error{ OutOfMemory, Closing }!Skry.Owned {
    const x = try scene.a.create(Watcher);
    errdefer scene.a.destroy(x);
    const name = try scene.a.dupe(u8, component);
    errdefer scene.a.free(name);
    // Its holder's reference, and that of the scene's list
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

/// `entity` got it, or lost it. Under the scene's lock.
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

/// What's happened since, valid until the next call. Null once there's nothing.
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

/// Takes it out of the list if it's over and isn't telling. True once.
fn isDone(x: *Watcher) bool {
    const s = x.scene;
    s.lock.lock();
    defer s.lock.unlock();
    if (!x.over or x.telling) return false;
    const list = &s.watchers;
    _ = list.orderedRemove(std.mem.findScalar(*Watcher, list.items, x) orelse return false);
    return true;
}

/// Nothing of the plugin's is touched after.
fn finish(x: *Watcher) void {
    x.heard.end();
    x.thing.unref();
}

fn of(t: *Things.Thing) *Watcher {
    return @alignCast(@fieldParentPtr("thing", t));
}

/// Waits out a running call, and a run that's on calls nothing more.
fn end(t: *Things.Thing) void {
    const x = of(t);
    {
        x.scene.lock.lock();
        defer x.scene.lock.unlock();
        x.over = true;
    }
    x.heard.end();
    if (x.isDone()) x.finish();
}

fn destroy(t: *Things.Thing) void {
    const x = of(t);
    const s = x.scene;
    x.pending.deinit(s.a);
    x.telling_now.deinit(s.a);
    s.a.free(x.component);
    s.a.destroy(x);
}
