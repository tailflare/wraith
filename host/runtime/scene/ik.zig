//! IK solvers. They turn a chain of bones in world space, root first, so its tip reaches a target.

const std = @import("std");
const math = @import("lib_math");
const W = @import("wraith").Wraith;
const posing = @import("posing.zig");
const Allocator = std.mem.Allocator;
const Mat4d = math.Mat4d;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const tiny = 1e-6;

/// Solves the enabled `chains` in order, on top of the pose in `worlds`. Bakes those ending at `baking`'s tip. False if nothing changed.
pub fn apply(a: Allocator, bones: []const W.Bone, chains: []const W.IkChain, worlds: []Mat4d, baking: ?*Baking) error{OutOfMemory}!bool {
    if (bones.len != worlds.len or bones.len == 0) return false;
    var any = false;
    for (chains) |*c| {
        const this = if (baking) |b| b.tip == c.tip else false;
        if (!this and !(c.enabled and c.weight > 0)) continue;
        if (try solve(a, bones, c, worlds, if (this) baking else null)) any = true;
        if (this) break;
    }
    return any;
}

/// What one chain turns its bones by, each in its own axes.
pub const Baking = struct {
    tip: W.PartId,
    turns: std.ArrayList(Turn) = .empty,

    pub const Turn = struct { bone: W.PartId, by: math.Quatd };
};

/// `edits` with what `turns` do on top of them, in `a`.
pub fn baked(a: Allocator, edits: []const W.BoneOverride, turns: []const Baking.Turn) error{OutOfMemory}![]const W.BoneOverride {
    var out: std.ArrayList(W.BoneOverride) = .empty;
    try out.appendSlice(a, edits);
    for (turns) |t| {
        const had = for (out.items) |*e| {
            if (e.bone == t.bone) break e;
        } else null;
        if (had) |e| {
            // In place of the game's, with the game's turn, it has none to turn further
            if (e.mode != .onTop and e.rotation.get() == null) continue;
            e.rotation = .from(t.by.mul(e.rotation.get() orelse .identity).normalize());
        } else if (@abs(t.by.w) < 1 - 1e-7) {
            try out.append(a, .{ .bone = t.bone, .position = .none, .rotation = .from(t.by), .scale = .none });
        }
    }
    return out.items;
}

/// The tip and up to `count` bones above it, root first. Skips roots and bones that copy others.
fn chainOf(a: Allocator, bones: []const W.Bone, tip: usize, count: u32) error{OutOfMemory}![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    var at = tip;
    while (out.items.len < count) {
        const on = bones[at].parent.get() orelse break;
        if (on >= at or bones[at].copies.get() != null) break;
        try out.append(a, @intCast(at));
        at = on;
    }
    std.mem.reverse(u32, out.items);
    return out.toOwnedSlice(a);
}

fn solve(a: Allocator, bones: []const W.Bone, c: *const W.IkChain, worlds: []Mat4d, baking: ?*Baking) error{OutOfMemory}!bool {
    const tip = for (bones, 0..) |*b, i| {
        if (b.id == c.tip) break i;
    } else return false;
    const at = try chainOf(a, bones, tip, c.bones);
    defer a.free(at);
    if (at.len == 0) return false;
    const chain = try a.alloc(Mat4d, at.len);
    defer a.free(chain);
    for (chain, at) |*m, i| m.* = worlds[i];

    const base = if (c.space == .world) Mat4d.identity else worlds[0];
    const target = base.transformPoint(c.target);
    switch (c.solver) {
        .ccd => ccd(chain, target, c.iterations, c.tolerance),
        .fabrik => try fabrik(a, chain, target, c.iterations, c.tolerance),
        .lookAt => lookAt(chain, target, axisOf(c.axis)),
        else => twoBone(chain, target, if (c.pole.get()) |p| base.transformPoint(p) else null),
    }
    if (c.rotation.get()) |q| if (q.length() > tiny) {
        const last = &chain[chain.len - 1];
        last.* = .transform(last.getTranslation(), q.normalize().mul(base.rotation()), posing.sizeOf(last.*));
    };

    const weight = std.math.clamp(c.weight, 0, 1);
    // The transform from its old place, or null if it hasn't moved
    const moves = try a.alloc(?Mat4d, bones.len);
    defer a.free(moves);
    @memset(moves, null);
    var next: usize = 0;
    var any = false;
    for (worlds[at[0]..], at[0]..) |*world, i| {
        const was = world.*;
        if (bones[i].parent.get()) |on| if (on < i) if (moves[on]) |m| {
            moves[i] = m;
            world.* = was.mul(m);
        };
        if (next == at.len or at[next] != i) continue;
        const want = chain[next];
        next += 1;
        // Only turned, so its length and size stay
        var by = want.rotation().mul(world.rotation().conjugate()).normalize();
        if (weight < 1) by = Quatd.identity.slerp(by, weight).normalize();
        const undo = was.inverse() orelse continue;
        const now = by.toMat4().mul(world.*);
        if (!posing.isFinite(now)) continue;
        world.* = now;
        moves[i] = undo.mul(now);
        any = true;
        if (baking) |b| try b.turns.append(a, .{ .bone = bones[i].id, .by = by });
    }
    return any;
}

fn pos(chain: []const Mat4d, i: usize) Vec3d {
    return chain[i].getTranslation();
}

/// Turns `chain[from..]` by `q`, in the world's axes, round `chain[from]`.
fn turnAt(chain: []Mat4d, from: usize, q: Quatd) void {
    const p = pos(chain, from);
    const m = Mat4d.translation(p.neg()).mul(q.toMat4()).mul(Mat4d.translation(p));
    for (chain[from..]) |*c| c.* = c.mul(m);
}

/// Turns `chain[from..]` so `dir` points along `to`. Nothing if either's zero.
fn turnToward(chain: []Mat4d, from: usize, dir: Vec3d, to: Vec3d) void {
    if (dir.lengthSq() < tiny * tiny or to.lengthSq() < tiny * tiny) return;
    turnAt(chain, from, .between(dir.normalize(), to.normalize()));
}

/// Any direction at right angles to `v`, which is 1 long.
fn anyPerpendicular(v: Vec3d) Vec3d {
    const c = Vec3d.unit_x.cross(v);
    return if (c.lengthSq() > tiny) c.normalize() else Vec3d.unit_y.cross(v).normalize();
}

/// Bends the middle joint to the right length, aims the root at the target, then twists the limb toward the pole.
fn twoBone(chain: []Mat4d, target: Vec3d, pole: ?Vec3d) void {
    if (chain.len != 3) return;
    const a = pos(chain, 0);
    const b = pos(chain, 1);
    const c = pos(chain, 2);
    const upper = b.distance(a);
    const lower = c.distance(b);
    const far = target.distance(a);
    if (upper < tiny or lower < tiny or far < tiny) return;
    const reach = std.math.clamp(far, @abs(upper - lower), upper + lower);
    // The middle's inside angle for that reach
    const want = std.math.acos(std.math.clamp((upper * upper + lower * lower - reach * reach) / (2 * upper * lower), -1, 1));
    const u = a.sub(b).normalize();
    const w = c.sub(b).normalize();
    // At right angles to `u` in the bend's plane, on the side it bends now, else away from the pole
    var v = w.sub(u.scale(w.dot(u)));
    if (v.lengthSq() < tiny) {
        const away = if (pole) |p| b.sub(p).normalize() else Vec3d.zero;
        v = away.sub(u.scale(away.dot(u)));
        if (v.lengthSq() < tiny) v = anyPerpendicular(u);
    }
    v = v.normalize();
    turnToward(chain, 1, w, u.scale(@cos(want)).add(v.scale(@sin(want))));
    turnToward(chain, 0, pos(chain, 2).sub(a), target.sub(a));
    const toward = (pole orelse return).sub(a);
    const axis = target.sub(a).normalize();
    const mid = pos(chain, 1).sub(a);
    const from = mid.sub(axis.scale(mid.dot(axis)));
    const to = toward.sub(axis.scale(toward.dot(axis)));
    if (from.length() < tiny or to.length() < tiny) return;
    // Round that line itself, as the short way between them is any way when they're opposite
    turnAt(chain, 0, .fromAxisAngle(axis, std.math.atan2(axis.dot(from.cross(to)), from.dot(to))));
}

/// From the bone above the tip back to the root, each turned to put the tip on the line to the target.
fn ccd(chain: []Mat4d, target: Vec3d, iterations: u32, tolerance: f64) void {
    const tip = chain.len - 1;
    for (0..@max(iterations, 1)) |_| {
        if (pos(chain, tip).distance(target) <= tolerance) return;
        var i = tip;
        while (i > 0) {
            i -= 1;
            const p = pos(chain, i);
            turnToward(chain, i, pos(chain, tip).sub(p), target.sub(p));
        }
    }
}

/// Joints moved to the target and back to the root, keeping their lengths, then bones turned to them.
fn fabrik(a: Allocator, chain: []Mat4d, target: Vec3d, iterations: u32, tolerance: f64) error{OutOfMemory}!void {
    const n = chain.len;
    if (n < 2) return;
    const p = try a.alloc(Vec3d, n);
    defer a.free(p);
    const long = try a.alloc(f64, n - 1);
    defer a.free(long);
    var total: f64 = 0;
    for (p, 0..) |*x, i| x.* = pos(chain, i);
    for (long, 0..) |*x, i| {
        x.* = p[i + 1].distance(p[i]);
        total += x.*;
    }
    const root = p[0];
    if (target.distance(root) >= total) {
        // Out of reach, so straight at it
        for (long, 0..) |x, i| p[i + 1] = p[i].add(towards(p[i], target, p[i + 1]).scale(x));
    } else for (0..@max(iterations, 1)) |_| {
        if (p[n - 1].distance(target) <= tolerance) break;
        p[n - 1] = target;
        var i = n - 1;
        while (i > 0) {
            i -= 1;
            p[i] = p[i + 1].add(towards(p[i + 1], p[i], p[i]).scale(long[i]));
        }
        p[0] = root;
        for (long, 0..) |x, j| p[j + 1] = p[j].add(towards(p[j], p[j + 1], p[j + 1]).scale(x));
    }
    for (0..n - 1) |i| {
        const from = pos(chain, i);
        turnToward(chain, i, pos(chain, i + 1).sub(from), p[i + 1].sub(from));
    }
}

/// The way from `from` to `to`, or to `fallback` when they're the same place.
fn towards(from: Vec3d, to: Vec3d, fallback: Vec3d) Vec3d {
    const d = to.sub(from);
    if (d.length() > tiny) return d.normalize();
    const f = fallback.sub(from);
    return if (f.length() > tiny) f.normalize() else Vec3d.unit_x;
}

/// Only the last of it.
fn lookAt(chain: []Mat4d, target: Vec3d, axis: Vec3d) void {
    const last = chain.len - 1;
    turnToward(chain, last, chain[last].transformDir(axis), target.sub(pos(chain, last)));
}

fn axisOf(axis: W.IkAxis) Vec3d {
    return switch (axis) {
        .minusX => Vec3d.unit_x.neg(),
        .y => Vec3d.unit_y,
        .minusY => Vec3d.unit_y.neg(),
        .z => Vec3d.unit_z,
        .minusZ => Vec3d.unit_z.neg(),
        else => Vec3d.unit_x,
    };
}

fn at_(x: f64, y: f64, z: f64) Mat4d {
    return .translation(.init(x, y, z));
}

fn id(n: u64) W.PartId {
    return @fromBackingInt(n);
}

const tests = struct {
    const testing = std.testing;

    /// A root, an arm of `n` bones along x with a slight bend, and a ring on its hand.
    fn armOf(comptime n: u32) struct { bones: [n + 2]W.Bone, worlds: [n + 2]Mat4d } {
        var bones: [n + 2]W.Bone = undefined;
        var worlds: [n + 2]Mat4d = undefined;
        for (&bones, &worlds, 0..) |*b, *w, i| {
            b.* = .{ .id = id(i + 1), .name = .empty, .parent = if (i == 0) .none else .from(@as(u32, @intCast(i - 1))) };
            const x: f64 = @floatFromInt(i);
            // Each turned and sized its own way, as a game's are
            w.* = .transform(.init(x, if (i % 2 == 0) 0.1 else 0, 0), .fromAxisAngle(.unit_y, x), .splat(1 + x));
        }
        return .{ .bones = bones, .worlds = worlds };
    }

    fn chainTo(solver: W.IkSolver, n: u32, target: Vec3d) W.IkChain {
        return .{ .tip = id(n + 1), .solver = solver, .bones = n, .space = .world, .target = target, .rotation = .none, .pole = .none, .iterations = 64, .tolerance = 1e-4 };
    }

    fn expectLengths(before: []const Mat4d, after: []const Mat4d) !void {
        for (1..before.len) |i| try testing.expectApproxEqAbs(pos(before, i).distance(pos(before, i - 1)), pos(after, i).distance(pos(after, i - 1)), 1e-3);
        for (before, after) |b, x| try testing.expect(posing.sizeOf(b).approxEql(posing.sizeOf(x), 1e-3));
    }

    test "every solver reaches what's in reach, with each bone as long and big as it was, and what's on the tip goes along" {
        inline for (.{ .{ W.IkSolver.twoBone, 3 }, .{ W.IkSolver.ccd, 5 }, .{ W.IkSolver.fabrik, 5 } }) |x| {
            const arm = armOf(x[1]);
            for ([_]Vec3d{ .init(2, 1, 0.5), .init(1.5, -0.5, 1) }) |target| {
                var worlds = arm.worlds;
                try testing.expect(try apply(testing.allocator, &arm.bones, &.{chainTo(x[0], x[1], target)}, &worlds, null));
                try testing.expect(pos(&worlds, x[1]).distance(target) < 1e-2);
                try testing.expectEqual(arm.worlds[0], worlds[0]);
                try testing.expect(pos(&worlds, 1).approxEql(pos(&arm.worlds, 1), 1e-4));
                try expectLengths(&arm.worlds, &worlds);
            }
            // Out of reach it points straight at it
            var worlds = arm.worlds;
            _ = try apply(testing.allocator, &arm.bones, &.{chainTo(x[0], x[1], .init(1, 100, 0))}, &worlds, null);
            try testing.expect(pos(&worlds, x[1]).sub(pos(&worlds, 1)).normalize().approxEql(.unit_y, 0.05));
        }
    }

    test "two bones bend toward the pole, from any side" {
        const arm = armOf(3);
        for ([_]Vec3d{ .init(0, 5, 0), .init(0, -5, 0), .init(0, 0, 5), .init(0, 0, -5) }) |pole| {
            var worlds = arm.worlds;
            var c = chainTo(.twoBone, 3, .init(2.5, 0, 0));
            c.pole = .from(pole);
            _ = try apply(testing.allocator, &arm.bones, &.{c}, &worlds, null);
            try testing.expect(pos(&worlds, 3).approxEql(c.target, 1e-2));
            try testing.expect(pos(&worlds, 2).dot(pole) > 0);
        }
    }

    test "looking turns one bone's axis at the target" {
        const arm = armOf(3);
        var worlds = arm.worlds;
        var c = chainTo(.lookAt, 1, .init(2, 5, 0));
        c.tip = id(3);
        c.axis = .minusZ;
        _ = try apply(testing.allocator, &arm.bones, &.{c}, &worlds, null);
        const want = c.target.sub(pos(&worlds, 2)).normalize();
        try testing.expect(worlds[2].transformDir(.init(0, 0, -1)).normalize().approxEql(want, 1e-4));
        try testing.expectEqual(arm.worlds[1], worlds[1]);
    }

    test "a target goes with its entity or stays, its turn's the tip's, and half a weight goes less far" {
        const arm = armOf(3);
        const moved: Mat4d = .transform(.init(10, 0, 3), .fromAxisAngle(.unit_y, 0.8), .one);
        var elsewhere = arm.worlds;
        for (&elsewhere) |*w| w.* = w.mul(moved);
        const turn: Quatd = .fromAxisAngle(.unit_z, 1);
        var c = chainTo(.twoBone, 3, .init(2, 1, 0.5));
        c.space = .entity;
        c.rotation = .from(turn);
        _ = try apply(testing.allocator, &arm.bones, &.{c}, &elsewhere, null);
        try testing.expect(pos(&elsewhere, 3).approxEql(arm.worlds[0].mul(moved).transformPoint(c.target), 1e-2));
        const want = turn.mul(arm.worlds[0].rotation()).mul(moved.rotation());
        try testing.expect(@abs(elsewhere[3].rotation().dot(want)) > 1 - 1e-4);

        c = chainTo(.twoBone, 3, .init(2, 1, 0.5));
        c.weight = 0.5;
        var worlds = arm.worlds;
        _ = try apply(testing.allocator, &arm.bones, &.{c}, &worlds, null);
        const left = pos(&worlds, 3).distance(c.target);
        try testing.expect(left > 0.1 and left < pos(&arm.worlds, 3).distance(c.target));
        try expectLengths(&arm.worlds, &worlds);
        c.enabled = false;
        worlds = arm.worlds;
        try testing.expect(!try apply(testing.allocator, &arm.bones, &.{c}, &worlds, null));
        try testing.expectEqual(arm.worlds, worlds);
    }

    test "baked, the bones are where the chain had them" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const arm = armOf(4);
        const edits = [_]W.BoneOverride{.{ .bone = id(3), .position = .none, .rotation = .from(math.Quatd.fromAxisAngle(.unit_x, 0.6)), .scale = .none }};
        const c = chainTo(.ccd, 4, .init(2, 1, 1));
        var solved = arm.worlds;
        _ = try posing.apply(a, &arm.bones, &edits, &solved, .all);
        _ = try apply(a, &arm.bones, &.{c}, &solved, null);

        var baking: Baking = .{ .tip = c.tip };
        var again = arm.worlds;
        _ = try posing.apply(a, &arm.bones, &edits, &again, .all);
        _ = try apply(a, &arm.bones, &.{c}, &again, &baking);
        var worlds = arm.worlds;
        _ = try posing.apply(a, &arm.bones, try baked(a, &edits, baking.turns.items), &worlds, .all);
        for (solved, worlds) |want, got| try testing.expect(got.approxEql(want, 1e-3));
    }
};

test {
    _ = tests;
}
