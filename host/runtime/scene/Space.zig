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

pub fn axis(a: W.Axis) Vec3d {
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

pub fn aimOf(world: W.World, place: W.Transform, distance: f64) W.Aim {
    const b = axesOf(world);
    const turn = place.rotation.normalize();
    const over = turn.rotate(b.row(1).xyz());
    var ahead = turn.rotate(b.row(2).xyz());
    // Straight up or down there's no level to roll from
    if (@abs(ahead.dot(b.row(1).xyz())) > 1 - 1e-6) ahead = ahead.add(over.scale(1e-3)).normalize();
    const level = levelOf(world, b.row(1).xyz(), ahead);
    return .{
        .up = over,
        .eye = place.position,
        .target = place.position.add(ahead.scale(distance)),
        .roll = std.math.atan2(over.dot(level.right), over.dot(level.up)),
    };
}

pub fn placeOf(world: W.World, eye: Vec3d, target: Vec3d, top: ?Vec3d, roll: f64) W.Transform {
    const b = axesOf(world);
    const up = (top orelse b.row(1).xyz()).normalize();
    var ahead = target.sub(eye).normalize();
    if (ahead.length() == 0) ahead = b.row(2).xyz();
    if (@abs(ahead.dot(up)) > 1 - 1e-9) ahead = ahead.add(b.row(2).xyz().scale(1e-4)).normalize();
    const level = levelOf(world, up, ahead);
    const over = level.up.scale(@cos(roll)).add(level.right.scale(@sin(roll)));
    const right = level.right.scale(@cos(roll)).sub(level.up.scale(@sin(roll)));
    const turned: Mat4d = .fromRows(right.withW(0), over.withW(0), ahead.withW(0), .{ .w = 1 });
    return .{ .position = eye, .rotation = b.transpose().mul(turned).rotation() };
}

/// Right and up of looking along `ahead` with no roll.
fn levelOf(world: W.World, up: Vec3d, ahead: Vec3d) struct { right: Vec3d, up: Vec3d } {
    const right = (if (world.leftHanded) up.cross(ahead) else ahead.cross(up)).normalize();
    return .{ .right = right, .up = if (world.leftHanded) ahead.cross(right) else right.cross(ahead) };
}

/// Sizes follow their axes, whichever way those point.
fn sizes(m: Mat4d, s: Vec3d) Vec3d {
    const turned = m.transformDir(s);
    return .init(@abs(turned.x), @abs(turned.y), @abs(turned.z));
}

const tests = struct {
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

    test "a camera's eye and target are its place, whatever the world's axes" {
        const worlds = [_]W.World{
            .{},
            .{ .up = .y, .forward = .minusZ, .leftHanded = false },
            .{ .up = .z, .forward = .y, .leftHanded = false },
            .{ .up = .z, .forward = .x, .leftHanded = true },
        };
        const turns = [_]math.Quatd{
            .identity,
            .fromAxisAngle(.init(0, 1, 0), 2.5),
            .fromAxisAngle(.init(0, 0, 1), 0.8),
            .fromAxisAngle(.init(1, 0, 0), 2.6),
            .fromAxisAngle(math.Vec3d.init(1, 2, -1).normalize(), 1.9),
        };
        for (worlds) |world| {
            const ahead = axesOf(world).row(2).xyz();
            for (turns) |turn| {
                const aim = aimOf(world, .{ .position = .init(1, 2, 3), .rotation = turn }, 4);
                try testing.expect(aim.target.approxEql(turn.rotate(ahead).scale(4).add(.init(1, 2, 3)), 0.01));
                // By either
                for ([_]W.Transform{ placeOf(world, aim.eye, aim.target, null, aim.roll), placeOf(world, aim.eye, aim.target, aim.up, 0) }) |same| {
                    try testing.expect(same.position.approxEql(.init(1, 2, 3), 1e-9));
                    try testing.expect(@abs(same.rotation.dot(turn)) > 1 - 1e-5);
                }
            }
            // Level has none, and tipping its top to the right is above 0
            const up = axesOf(world).row(1).xyz();
            const right = axesOf(world).row(0).xyz();
            try testing.expectApproxEqAbs(0, aimOf(world, .{ .rotation = .fromAxisAngle(up, 0.4) }, 1).roll, 1e-9);
            const tipped = placeOf(world, .init(0, 0, 0), ahead, null, 0.3);
            try testing.expect(tipped.rotation.rotate(up).dot(right) > 0.29);
        }
    }
};

test {
    _ = tests;
}
