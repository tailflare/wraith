//! Where a plugin says the scene is read, until dropped. The newest counts.

const std = @import("std");
const wraith = @import("wraith");
const Applying = @import("Applying.zig");
const Scene = @import("Scene.zig");
const Things = @import("../Things.zig");
const Skry = wraith.Skry;

const ReadIn = @This();

thing: Things.Thing,
scene: *Scene,
at: Applying.Point,

pub fn create(things: *Things, s: *Scene, at: Applying.Point) error{ OutOfMemory, Closing }!Skry.Owned {
    const x = try s.a.create(ReadIn);
    errdefer s.a.destroy(x);
    x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .scene = s, .at = at };
    s.lock.lock();
    defer s.lock.unlock();
    try s.reads_in.ensureUnusedCapacity(s.a, 1);
    try things.add(&x.thing);
    s.reads_in.insertAssumeCapacity(things.placeIn(s.reads_in.items), x);
    s.settleReading();
    return .from(x);
}

pub fn drop(x: *ReadIn) void {
    x.thing.drop();
}

fn of(t: *Things.Thing) *ReadIn {
    return @alignCast(@fieldParentPtr("thing", t));
}

fn end(t: *Things.Thing) void {
    const x = of(t);
    const s = x.scene;
    s.lock.lock();
    defer s.lock.unlock();
    _ = s.reads_in.orderedRemove(std.mem.findScalar(*ReadIn, s.reads_in.items, x).?);
    s.settleReading();
}

fn destroy(t: *Things.Thing) void {
    const x = of(t);
    x.scene.a.destroy(x);
}
