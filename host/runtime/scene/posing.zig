//! Applies a `SkeletonOverride` to the game's bones.

const std = @import("std");
const math = @import("lib_math");
const W = @import("wraith").Wraith;
const Allocator = std.mem.Allocator;
const Mat4d = math.Mat4d;

pub const Which = enum { all, once, lasting };

/// Applies `edits` to the bones in `worlds`, parents first.
pub fn apply(a: Allocator, bones: []const W.Bone, edits: []const W.BoneOverride, worlds: []Mat4d, which: Which) error{OutOfMemory}!bool {
    if (bones.len != worlds.len) return false;
    const edit_of = try a.alloc(?*const W.BoneOverride, bones.len);
    defer a.free(edit_of);
    @memset(edit_of, null);
    var any = false;
    var next: usize = 0;
    for (edits) |*e| {
        if (which != .all and (e.mode == .once) != (which == .once)) continue;
        // They're mostly in the skeleton's order
        const i = find(bones, e.bone, next) orelse continue;
        next = i + 1;
        edit_of[i] = e;
        any = true;
    }
    if (!any) return false;

    // The transform from the game's place, or null if it hasn't moved
    const moves = try a.alloc(?Mat4d, bones.len);
    defer a.free(moves);
    for (bones, edit_of, moves, worlds, 0..) |*b, given, *move, *world, i| {
        const on: ?usize = if (b.parent.get()) |p| (if (p < i) p else null) else null;
        move.* = if (on) |p| moves[p] else null;
        const was = world.*;
        if (move.*) |m| world.* = was.mul(m);
        const e = given orelse continue;
        const undo = was.inverse() orelse continue;
        const now = switch (e.mode) {
            .onTop => Mat4d.transform(e.position.get() orelse .zero, turnOf(e) orelse .identity, e.scale.get() orelse .one).mul(world.*),
            else => instead: {
                const parent = if (on) |p| worlds[p] else Mat4d.identity;
                const was_parent = if (on) |p| (if (moves[p]) |m| parent.mul(m.inverse() orelse continue) else parent) else Mat4d.identity;
                const has = was.mul(was_parent.inverse() orelse continue);
                break :instead Mat4d.transform(
                    if (e.position.get()) |x| x else has.getTranslation(),
                    if (turnOf(e)) |q| q else has.rotation(),
                    if (e.scale.get()) |x| x else sizeOf(has),
                ).mul(parent);
            },
        };
        if (!isFinite(now)) continue;
        world.* = now;
        move.* = undo.mul(now);
    }
    return true;
}

fn turnOf(e: *const W.BoneOverride) ?math.Quatd {
    const q = e.rotation.get() orelse return null;
    // All zeros turns nothing
    return if (q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w < 1e-12) null else q.normalize();
}

pub fn sizeOf(m: Mat4d) math.Vec3d {
    return .init(m.row(0).xyz().length(), m.row(1).xyz().length(), m.row(2).xyz().length());
}

pub fn isFinite(m: Mat4d) bool {
    for (m.m) |x| if (!std.math.isFinite(x)) return false;
    return true;
}

/// From `start` on, then round.
fn find(bones: []const W.Bone, id: W.PartId, start: usize) ?usize {
    for (bones[start..], start..) |b, i| if (b.id == id) return i;
    for (bones[0..start], 0..) |b, i| if (b.id == id) return i;
    return null;
}
const Vec3d = math.Vec3d;
const Quatd = math.Quatd;

fn bone(id: u64, parent: ?u32) W.Bone {
    return .{ .id = @fromBackingInt(id), .name = .empty, .parent = .from(parent) };
}

const tests = struct {
    const testing = std.testing;

    fn at(x: f64, y: f64, z: f64) Mat4d {
        return .translation(.init(x, y, z));
    }

    const quarter: Quatd = .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0);

    /// A shoulder, elbow and hand along x, and a tail attached to the shoulder.
    const arm = [_]W.Bone{ bone(1, null), bone(2, 0), bone(3, 1), bone(4, 0) };
    const arm_at = [_]Mat4d{ at(0, 0, 0), at(1, 0, 0), at(2, 0, 0), at(0, 5, 0) };

    fn expectAt(want: math.Vec3d, m: Mat4d) !void {
        if (!m.getTranslation().approxEql(want, 1e-5)) {
            std.debug.print("{any} isn't {any}\n", .{ m.getTranslation(), want });
            return error.Elsewhere;
        }
    }

    fn edit(id: u64, mode: W.Held, position: ?Vec3d, rotation: ?Quatd) W.BoneOverride {
        return .{ .bone = @fromBackingInt(id), .mode = mode, .position = .from(position), .rotation = .from(rotation), .scale = .none };
    }

    test "what's on a bone goes with it, each edit on its parent's, whichever order they're in" {
        var worlds = arm_at;
        // A quarter turn about z takes x to y
        try testing.expect(try apply(testing.allocator, &arm, &.{ edit(2, .onTop, null, quarter), edit(1, .onTop, null, quarter), edit(99, .onTop, null, quarter) }, &worlds, .all));
        try expectAt(.init(0, 0, 0), worlds[0]);
        try expectAt(.init(0, 1, 0), worlds[1]);
        try expectAt(.init(-1, 1, 0), worlds[2]);
        try expectAt(.init(-5, 0, 0), worlds[3]);
    }

    test "one that's on top follows the game, and one that's pinned or once doesn't, but for what it doesn't say" {
        for ([_]f64{ 1, 3 }) |length| {
            const game = [_]Mat4d{ at(10, 0, 0), at(10 + length, 0, 0), at(11 + length, 0, 0), at(10, 5, 0) };
            var worlds = game;
            try testing.expect(try apply(testing.allocator, &arm, &.{edit(2, .onTop, .init(0, 1, 0), null)}, &worlds, .all));
            try expectAt(.init(10 + length, 1, 0), worlds[1]);
            try expectAt(.init(11 + length, 1, 0), worlds[2]);
            worlds = game;
            try testing.expect(try apply(testing.allocator, &arm, &.{edit(2, .pinned, .init(2, 0, 0), null)}, &worlds, .all));
            try expectAt(.init(12, 0, 0), worlds[1]);
            worlds = game;
            try testing.expect(!try apply(testing.allocator, &arm, &.{edit(2, .once, .init(2, 0, 0), null)}, &worlds, .lasting));
            try testing.expectEqual(game, worlds);
            try testing.expect(try apply(testing.allocator, &arm, &.{edit(2, .once, .init(2, 0, 0), null)}, &worlds, .all));
            try expectAt(.init(12, 0, 0), worlds[1]);
            worlds = game;
            // Where it is stays the game's
            try testing.expect(try apply(testing.allocator, &arm, &.{ edit(1, .onTop, null, quarter), edit(2, .pinned, null, quarter) }, &worlds, .all));
            try expectAt(.init(10, length, 0), worlds[1]);
            try expectAt(.init(9, length, 0), worlds[2]);
        }
    }

    test "nothing to change is said, and what's not moved is exactly as it was" {
        var worlds = arm_at;
        try testing.expect(!try apply(testing.allocator, &arm, &.{}, &worlds, .all));
        try testing.expect(!try apply(testing.allocator, &arm, &.{edit(99, .onTop, null, quarter)}, &worlds, .all));
        try testing.expect(!try apply(testing.allocator, arm[0..2], &.{edit(1, .onTop, null, quarter)}, &worlds, .all));
        try testing.expectEqual(arm_at, worlds);
        try testing.expect(try apply(testing.allocator, &arm, &.{edit(2, .onTop, .init(std.math.nan(f64), 0, 0), null)}, &worlds, .all));
        try testing.expectEqual(arm_at, worlds);
        try testing.expect(try apply(testing.allocator, &arm, &.{edit(2, .onTop, null, quarter)}, &worlds, .all));
        try testing.expectEqual(arm_at[0], worlds[0]);
        try testing.expectEqual(arm_at[3], worlds[3]);
    }
};

test {
    _ = tests;
}
