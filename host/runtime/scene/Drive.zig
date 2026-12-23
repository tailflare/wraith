//! A plugin's temporary change to an entity's value, until dropped. Guarded by the scene's lock.

const std = @import("std");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Stored = @import("Stored.zig");
const Things = @import("../Things.zig");
const W = @import("wraith").Wraith;

const Drive = @This();

thing: Things.Thing,
handle: *const PluginScene.Handle,
entity: W.EntityId,

/// What it's for.
title: []const u8,

/// Null is as if it weren't there.
value: ?*Stored = null,

/// Its entity is gone.
gone: bool = false,

pub fn create(handle: *const PluginScene.Handle, entity: W.EntityId, title: []const u8) error{ OutOfMemory, Closing }!*Drive {
    const s = handle.of.scene;
    const things = handle.of.things;
    const d = try s.a.create(Drive);
    errdefer s.a.destroy(d);
    const copy = try s.a.dupe(u8, title);
    errdefer s.a.free(copy);
    // Its holder's reference, and the scene's
    d.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .handle = handle, .entity = entity, .title = copy };
    s.lock.lock();
    defer s.lock.unlock();
    try s.reserveDrive(handle.kind, entity);
    errdefer s.unreserveDrive(handle.kind, entity);
    try things.add(&d.thing);
    s.addDrive(handle.kind, d);
    return d;
}

/// With null it's as if this weren't there.
pub fn set(d: *Drive, to: ?*const anyopaque) error{ OutOfMemory, Invalid }!void {
    const s = d.handle.of.scene;
    const made = if (to) |x| try d.handle.kind.hold(&d.handle.component, d.handle.at(x)) else null;
    s.lock.lock();
    defer s.lock.unlock();
    if (d.gone) {
        if (made) |x| x.unref();
        return;
    }
    if (d.value) |x| x.unref();
    d.value = made;
    try s.settleDriven(d.handle.kind, d.entity);
}

pub fn drop(d: *Drive) void {
    d.thing.drop();
}

fn end(t: *Things.Thing) void {
    const d: *Drive = @alignCast(@fieldParentPtr("thing", t));
    const s = d.handle.of.scene;
    {
        s.lock.lock();
        defer s.lock.unlock();
        // The scene released it with its entity
        if (d.gone) return;
        s.endDrive(d.handle.kind, d);
    }
    t.unref();
}

fn destroy(t: *Things.Thing) void {
    const d: *Drive = @alignCast(@fieldParentPtr("thing", t));
    const a = d.handle.of.scene.a;
    a.free(d.title);
    a.destroy(d);
}
