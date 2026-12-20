//! Converts between the game's world and Wraith's: Y up, +Z forward, left-handed, in meters.

const std = @import("std");
const math = @import("lib_math");
const W = @import("wraith").Wraith;
const Mat4d = math.Mat4d;
const Vec3d = math.Vec3d;

/// The rows are Wraith's axes in `world`, so a Wraith direction times this is the world's.
fn axesOf(world: W.World) Mat4d {
    const up = axis(world.up);
    var ahead = axis(world.forward);
    // Ahead can't be along up, so it's the next axis round
    if (@abs(up.dot(ahead)) > 0.5) ahead = .init(up.z, up.x, up.y);
    const right = if (world.leftHanded) up.cross(ahead) else ahead.cross(up);
    return .fromRows(right.withW(0), up.withW(0), ahead.withW(0), .{ .w = 1 });
}

fn axis(a: W.Axis) Vec3d {
    return switch (a) {
        .x => .init(1, 0, 0),
        .y => .init(0, 1, 0),
        .z => .init(0, 0, 1),
        .minusX => .init(-1, 0, 0),
        .minusY => .init(0, -1, 0),
        .minusZ => .init(0, 0, -1),
        else => .init(0, 1, 0),
    };
}

pub fn metre(world: W.World) f64 {
    return if (world.unitsPerMetre > 0) world.unitsPerMetre else 1;
}

pub fn toWraith(world: W.World, place: W.Transform) W.Transform {
    const b = axesOf(world);
    const back = b.transpose();
    return .{
        .position = back.transformDir(place.position).scale(1 / metre(world)),
        .rotation = b.mul(place.rotation.toMat4()).mul(back).rotation(),
        .scale = sizes(back, place.scale),
    };
}

pub fn fromWraith(world: W.World, place: W.Transform) W.Transform {
    const b = axesOf(world);
    const back = b.transpose();
    return .{
        .position = b.transformDir(place.position.scale(metre(world))),
        .rotation = back.mul(place.rotation.toMat4()).mul(b).rotation(),
        .scale = sizes(b, place.scale),
    };
}

/// Sizes follow their axes, whichever way those point.
fn sizes(m: Mat4d, s: Vec3d) Vec3d {
    const turned = m.transformDir(s);
    return .init(@abs(turned.x), @abs(turned.y), @abs(turned.z));
}

const testing = std.testing;

test "Granblue's world, right-handed and looking down -Z, is Wraith's turned round, and comes back the same" {
    const world: W.World = .{ .up = .y, .forward = .minusZ, .leftHanded = false, .unitsPerMetre = 100 };
    const ahead: W.Transform = .{ .position = .init(0, 200, -300), .rotation = .identity, .scale = .init(1, 2, 3) };
    const ours = toWraith(world, ahead);
    try testing.expect(ours.position.approxEql(.init(0, 2, 3), 1e-5));
    try testing.expect(ours.scale.approxEql(.init(1, 2, 3), 1e-5));
    // Unturned in the game faces its ahead, which is Wraith's +Z
    try testing.expect(ours.rotation.rotate(.init(0, 0, 1)).approxEql(.init(0, 0, 1), 1e-5));

    const turned: W.Transform = .{ .position = .init(5, 6, 7), .rotation = math.Quatd.fromAxisAngle(.init(1, 2, 3), 0.7), .scale = .init(1, 2, 3) };
    for ([_]W.World{ world, .{ .up = .z, .forward = .x, .leftHanded = true }, .{} }) |w| {
        const there = fromWraith(w, toWraith(w, turned));
        try testing.expect(there.position.approxEql(turned.position, 1e-4));
        try testing.expect(there.scale.approxEql(turned.scale, 1e-4));
        try testing.expect(@abs(there.rotation.dot(turned.rotation)) > 1 - 1e-4);
    }
}

test "Z up and right-handed: Wraith's ahead is the world's ahead, and its up the world's up" {
    const world: W.World = .{ .up = .z, .forward = .y, .leftHanded = false };
    const b = axesOf(world);
    try testing.expect(b.transformDir(.init(0, 1, 0)).approxEql(.init(0, 0, 1), 1e-6));
    try testing.expect(b.transformDir(.init(0, 0, 1)).approxEql(.init(0, 1, 0), 1e-6));
    // Right of looking down +Y with Z up is +X
    try testing.expect(b.transformDir(.init(1, 0, 0)).approxEql(.init(1, 0, 0), 1e-6));
}
