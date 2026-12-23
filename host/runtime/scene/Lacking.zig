//! What a plugin says not to show of a component: fields the game doesn't have, or all of it.

const std = @import("std");
const wraith = @import("wraith");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Things = @import("../Things.zig");
const Skry = wraith.Skry;
const skry = wraith.skry;

const Lacking = @This();

thing: Things.Thing,
scene: *Scene,
kind: *Scene.Kind,

/// Null for all of it.
fields: ?[]const []const u8,

pub fn create(handle: *const PluginScene.Handle, fields: ?[]const skry.String) error{ OutOfMemory, Closing }!Skry.Owned {
    const s = handle.of.scene;
    const x = try s.a.create(Lacking);
    errdefer s.a.destroy(x);
    const names = if (fields) |f| try copied(s.a, f) else null;
    errdefer if (names) |y| free(s.a, y);
    x.* = .{ .thing = .{ .things = handle.of.things, .end = end, .destroy = destroy }, .scene = s, .kind = handle.kind, .fields = names };
    s.lock.lock();
    defer s.lock.unlock();
    try x.kind.lacking.ensureUnusedCapacity(s.a, 1);
    try x.thing.things.add(&x.thing);
    x.kind.lacking.appendAssumeCapacity(x);
    s.moved();
    return .from(x);
}

fn copied(a: std.mem.Allocator, fields: []const skry.String) error{OutOfMemory}![]const []const u8 {
    const names = try a.alloc([]const u8, fields.len);
    var n: usize = 0;
    errdefer {
        for (names[0..n]) |name| a.free(name);
        a.free(names);
    }
    for (fields, names) |from, *to| {
        to.* = try a.dupe(u8, from.slice());
        n += 1;
    }
    return names;
}

fn free(a: std.mem.Allocator, names: []const []const u8) void {
    for (names) |name| a.free(name);
    a.free(names);
}

pub fn drop(x: *Lacking) void {
    x.thing.drop();
}

fn of(t: *Things.Thing) *Lacking {
    return @alignCast(@fieldParentPtr("thing", t));
}

fn end(t: *Things.Thing) void {
    const x = of(t);
    const s = x.scene;
    s.lock.lock();
    defer s.lock.unlock();
    const list = &x.kind.lacking;
    _ = list.orderedRemove(std.mem.findScalar(*Lacking, list.items, x).?);
    s.moved();
}

fn destroy(t: *Things.Thing) void {
    const x = of(t);
    const a = x.scene.a;
    if (x.fields) |names| free(a, names);
    a.destroy(x);
}
