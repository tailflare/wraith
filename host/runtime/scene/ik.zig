//! IK solvers. They turn a chain of bones in world space, root first, so its tip reaches a target.

const std = @import("std");
const math = @import("lib_math");
const placing = @import("placing.zig");
const W = @import("wraith").Wraith;
const Skry = @import("wraith").Skry;
const posing = @import("posing.zig");
const Allocator = std.mem.Allocator;
const Mat4d = math.Mat4d;
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

const tiny = 1e-6;

/// Solves enabled `chains` in order on `worlds`, and adds each bone's turn to `turns`, in `a`. False if nothing changed.
/// `around` has `limitsOf` and `solve` for solvers, and `whereIs` for other entities' places.
pub fn apply(a: Allocator, around: anytype, bones: []const W.Bone, chains: []const W.IkChain, worlds: []Mat4d, turns: *std.ArrayList(Turn)) error{OutOfMemory}!bool {
    if (bones.len != worlds.len or bones.len == 0) return false;
    var any = false;
    for (chains) |*c| if (c.enabled and c.weight > 0) {
        if (try solve(a, around, bones, c, worlds, turns)) any = true;
    }
    return any;
}

/// How the chain ending at `tip` turned `bone`, in the bone's axes, and where it was before.
pub const Turn = struct { tip: W.PartId, bone: W.PartId, by: Quatd, from: Mat4d };

/// How many bones a solver takes.
pub const Limits = struct { fewest: usize = 2, most: usize = std.math.maxInt(usize) };

/// A chain being solved.
pub const Work = struct {
    a: Allocator,
    of: W.EntityId,
    ids: []const W.PartId,
    chain: []Mat4d,
    goal: W.Transform,

    context: *anyopaque,
    where: *const fn (work: *Work, place: W.Place) error{OutOfMemory}!?W.Transform,

    pub fn entity(w: *Work) W.EntityId {
        return w.of;
    }

    pub fn parts(w: *Work) []const W.PartId {
        return w.ids;
    }

    pub fn bones(w: *Work) []Mat4d {
        return w.chain;
    }

    pub fn target(w: *Work) W.Transform {
        return w.goal;
    }

    pub fn whereIs(w: *Work, place: W.Place) ?W.Transform {
        return w.where(w, place) catch null;
    }
};

/// `edits` with the turns of the chain ending at `tip`, in `a`.
pub fn baked(a: Allocator, edits: []const W.BoneOverride, turns: []const Turn, tip: W.PartId) error{OutOfMemory}![]const W.BoneOverride {
    var out: std.ArrayList(W.BoneOverride) = .empty;
    try out.appendSlice(a, edits);
    for (turns) |t| {
        if (t.tip != tip or @abs(t.by.w) >= 1 - 1e-7) continue;
        const had = for (out.items) |*e| {
            if (e.bone == t.bone) break e;
        } else null;
        if (had) |e| {
            // Pinned with the game's rotation, so there's nothing to turn further
            if (e.mode != .onTop and e.rotation.get() == null) continue;
            e.rotation = .from(t.by.mul(e.rotation.get() orelse .identity).normalize());
        } else {
            try out.append(a, .{ .bone = t.bone, .position = .none, .rotation = .from(t.by), .scale = .none });
        }
    }
    return out.items;
}

/// The tip and up to `count` bones above it, root first. Skips roots and bones that copy others.
fn chainOf(a: Allocator, bones: []const W.Bone, tip: usize, count: usize) error{OutOfMemory}![]const u32 {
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

/// The target is already at the tip, so there's nothing to solve.
fn isIdle(c: *const W.IkChain, entity: W.EntityId) bool {
    const t = &c.target;
    if (t.part.get() != c.tip or (t.on.get() orelse entity) != entity or !t.position.approxEql(.zero, tiny)) return false;
    return !c.turnsTip or @abs(t.rotation.normalize().w) >= 1 - 1e-9;
}

fn solve(a: Allocator, around: anytype, bones: []const W.Bone, c: *const W.IkChain, worlds: []Mat4d, turns: *std.ArrayList(Turn)) error{OutOfMemory}!bool {
    const tip = indexOf(bones, c.tip) orelse return false;
    if (isIdle(c, around.entity)) {
        try turns.append(a, .{ .tip = c.tip, .bone = c.tip, .by = .identity, .from = worlds[tip] });
        return false;
    }
    const limits = around.limitsOf(&c.solver) orelse return false;
    const at = try chainOf(a, bones, tip, @min(@max(c.bones, limits.fewest), limits.most));
    defer a.free(at);
    if (at.len == 0 or at.len < limits.fewest) return false;
    const chain = try a.alloc(Mat4d, at.len);
    defer a.free(chain);
    const ids = try a.alloc(W.PartId, at.len);
    defer a.free(ids);
    for (chain, ids, at) |*m, *id_, i| {
        m.* = worlds[i];
        id_.* = bones[i].id;
    }

    const Around = @TypeOf(around);
    const Inside = struct {
        around: Around,
        bones: []const W.Bone,
        worlds: []const Mat4d,

        fn where(w: *Work, place: W.Place) error{OutOfMemory}!?W.Transform {
            const x: *const @This() = @ptrCast(@alignCast(w.context));
            return x.whereIs(w.a, w.of, place);
        }

        /// Uses its own bones as posed so far.
        fn whereIs(x: *const @This(), a_: Allocator, entity: W.EntityId, place: W.Place) error{OutOfMemory}!?W.Transform {
            const part = place.part.get();
            if (part == null or (place.on.get() orelse entity) != entity) return x.around.whereIs(a_, place);
            const m = x.worlds[indexOf(x.bones, part.?) orelse return null];
            return placing.beside(.{ .position = m.getTranslation(), .rotation = m.rotation() }, place);
        }
    };
    var inside: Inside = .{ .around = around, .bones = bones, .worlds = worlds };
    const goal = try inside.whereIs(a, around.entity, c.target) orelse return false;
    var work: Work = .{ .a = a, .of = around.entity, .ids = ids, .chain = chain, .goal = goal, .context = &inside, .where = Inside.where };
    if (!try around.solve(a, &c.solver, &work)) return false;
    if (c.turnsTip) {
        const last = &chain[chain.len - 1];
        last.* = .transform(last.getTranslation(), goal.rotation, posing.sizeOf(last.*));
    }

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
        }
        if (next == at.len or at[next] != i) continue;
        const want = chain[next];
        next += 1;
        // Only turned, so its length and size don't change
        var by = want.rotation().mul(world.rotation().conjugate()).normalize();
        if (weight < 1) by = Quatd.identity.slerp(by, weight).normalize();
        const undo = was.inverse() orelse continue;
        const now = by.toMat4().mul(world.*);
        if (!posing.isFinite(now)) continue;
        world.* = now;
        moves[i] = undo.mul(now);
        any = true;
        try turns.append(a, .{ .tip = c.tip, .bone = bones[i].id, .by = by, .from = was });
    }
    return any;
}

fn indexOf(bones: []const W.Bone, part: W.PartId) ?usize {
    return for (bones, 0..) |*b, i| {
        if (b.id == part) break i;
    } else null;
}

/// Solves with Wraith's own solvers. False for others.
pub fn solveOwn(a: Allocator, settings: *const Skry.AnyStruct, w: *Work) error{OutOfMemory}!bool {
    const target = w.goal.position;
    if (settings.as(W.Ccd)) |x| {
        ccd(w.chain, target, x.iterations, x.tolerance);
    } else if (settings.as(W.Fabrik)) |x| {
        try fabrik(a, w.chain, target, x.iterations, x.tolerance);
    } else if (settings.as(W.LookAt)) |x| {
        lookAt(w.chain, target, axisOf(x.axis));
    } else if (settings.as(W.TwoBone)) |x| {
        const at = if (x.pole.get()) |place| try w.where(w, place) else null;
        twoBone(w.chain, target, if (at) |p| p.position else null, x.bends.get());
    } else return false;
    return true;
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

/// Turns `chain[from..]` so `dir` points along `to`. Does nothing if either is zero.
fn turnToward(chain: []Mat4d, from: usize, dir: Vec3d, to: Vec3d) void {
    if (dir.lengthSq() < tiny * tiny or to.lengthSq() < tiny * tiny) return;
    turnAt(chain, from, .between(dir.normalize(), to.normalize()));
}

/// `v` must be 1 long.
fn anyPerpendicular(v: Vec3d) Vec3d {
    const c = Vec3d.unit_x.cross(v);
    return if (c.lengthSq() > tiny) c.normalize() else Vec3d.unit_y.cross(v).normalize();
}

/// Bends the joint to the right length, aims at the target, then twists toward the pole.
fn twoBone(chain: []Mat4d, target: Vec3d, pole: ?Vec3d, bends: ?W.IkAxis) void {
    if (chain.len < 3) return;
    const tip = chain.len - 1;
    const joint = tip - 1;
    const a = pos(chain, 0);
    const b = pos(chain, joint);
    const c = pos(chain, tip);
    const upper = b.distance(a);
    const lower = c.distance(b);
    const far = target.distance(a);
    if (upper < tiny or lower < tiny or far < tiny) return;
    const reach = std.math.clamp(far, @abs(upper - lower), upper + lower);
    // The joint's inner angle for that reach
    const want = std.math.acos(std.math.clamp((upper * upper + lower * lower - reach * reach) / (2 * upper * lower), -1, 1));
    const u = a.sub(b).normalize();
    const w = c.sub(b).normalize();
    // Perpendicular to `u` in the bend's plane, on its current side, or away from the pole if it's straight
    var v = w.sub(u.scale(w.dot(u)));
    // Bent the wrong way
    const usual: Vec3d = if (pole != null or bends == null) .zero else u.cross(chain[joint].rotation().rotate(axisOf(bends.?)));
    // Nearly straight, so its own plane is unreliable
    if (usual.length() > 0.1 and v.dot(usual.normalize()) < 0.1) {
        v = usual;
    } else if (v.lengthSq() < tiny) {
        const away = if (pole) |p| b.sub(p).normalize() else Vec3d.zero;
        v = away.sub(u.scale(away.dot(u)));
        if (v.lengthSq() < tiny) v = anyPerpendicular(u);
    }
    v = v.normalize();
    turnToward(chain, joint, w, u.scale(@cos(want)).add(v.scale(@sin(want))));
    turnToward(chain, 0, pos(chain, tip).sub(a), target.sub(a));
    const toward = (pole orelse return).sub(a);
    const axis = target.sub(a).normalize();
    const mid = pos(chain, joint).sub(a);
    const from = mid.sub(axis.scale(mid.dot(axis)));
    const to = toward.sub(axis.scale(toward.dot(axis)));
    if (from.length() < tiny or to.length() < tiny) return;
    // Round that line, as the shortest turn is ambiguous when they're opposite
    turnAt(chain, 0, .fromAxisAngle(axis, std.math.atan2(axis.dot(from.cross(to)), from.dot(to))));
}

/// From the bone above the tip to the root, turns each so the tip is in line with the target.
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

/// Moves joints to the target and back to the root, keeping their lengths, then turns the bones to match.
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
        // Out of reach, so point straight at it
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

/// The direction from `from` to `to`, or `fallback` if they're the same place.
fn towards(from: Vec3d, to: Vec3d, fallback: Vec3d) Vec3d {
    const d = to.sub(from);
    if (d.length() > tiny) return d.normalize();
    const f = fallback.sub(from);
    return if (f.length() > tiny) f.normalize() else Vec3d.unit_x;
}

/// Turns only the last bone.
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
            // Each has its own turn and size, like in a game
            w.* = .transform(.init(x, if (i % 2 == 0) 0.1 else 0, 0), .fromAxisAngle(.unit_y, x), .splat(1 + x));
        }
        return .{ .bones = bones, .worlds = worlds };
    }

    const two_: W.TwoBone = .{};
    const ccd_: W.Ccd = .{ .iterations = 64, .tolerance = 1e-4 };
    const fabrik_: W.Fabrik = .{ .iterations = 64, .tolerance = 1e-4 };

    fn chainTo(solver: Skry.AnyStruct, n: u32, target: Vec3d) W.IkChain {
        return .{ .tip = id(n + 1), .solver = solver, .bones = n, .target = inWorld(target) };
    }

    fn inWorld(at: Vec3d) W.Place {
        return .{ .on = .from(W.game_entity), .position = at };
    }

    /// Only Wraith's own solvers, and places in the world.
    const Alone = struct {
        entity: W.EntityId = @fromBackingInt(7),

        pub fn limitsOf(_: Alone, settings: *const Skry.AnyStruct) ?Limits {
            if (settings.as(W.TwoBone) != null) return .{ .fewest = 3 };
            return if (settings.as(W.LookAt) != null) .{ .fewest = 1, .most = 1 } else .{};
        }

        pub fn solve(_: Alone, a: Allocator, settings: *const Skry.AnyStruct, w: *Work) error{OutOfMemory}!bool {
            return solveOwn(a, settings, w);
        }

        pub fn whereIs(_: Alone, _: Allocator, place: W.Place) error{OutOfMemory}!?W.Transform {
            return if (place.on.get() == W.game_entity) placing.beside(.{}, place) else null;
        }
    };

    fn applied(bones: []const W.Bone, chains: []const W.IkChain, worlds: []Mat4d) !bool {
        var turns: std.ArrayList(Turn) = .empty;
        defer turns.deinit(testing.allocator);
        return apply(testing.allocator, Alone{}, bones, chains, worlds, &turns);
    }

    fn expectLengths(before: []const Mat4d, after: []const Mat4d) !void {
        for (1..before.len) |i| try testing.expectApproxEqAbs(pos(before, i).distance(pos(before, i - 1)), pos(after, i).distance(pos(after, i - 1)), 1e-3);
        for (before, after) |b, x| try testing.expect(posing.sizeOf(b).approxEql(posing.sizeOf(x), 1e-3));
    }

    test "every solver reaches what's in reach, with each bone as long and big as it was, and what's on the tip goes along" {
        inline for (.{ .{ Skry.AnyStruct.from(&two_), 3 }, .{ Skry.AnyStruct.from(&ccd_), 5 }, .{ Skry.AnyStruct.from(&fabrik_), 5 } }) |x| {
            const arm = armOf(x[1]);
            for ([_]Vec3d{ .init(2, 1, 0.5), .init(1.5, -0.5, 1) }) |target| {
                var worlds = arm.worlds;
                try testing.expect(try applied(&arm.bones, &.{chainTo(x[0], x[1], target)}, &worlds));
                try testing.expect(pos(&worlds, x[1]).distance(target) < 1e-2);
                try testing.expectEqual(arm.worlds[0], worlds[0]);
                try testing.expect(pos(&worlds, 1).approxEql(pos(&arm.worlds, 1), 1e-4));
                try expectLengths(&arm.worlds, &worlds);
            }
            // Out of reach, it points straight at the target
            var worlds = arm.worlds;
            _ = try applied(&arm.bones, &.{chainTo(x[0], x[1], .init(1, 100, 0))}, &worlds);
            try testing.expect(pos(&worlds, x[1]).sub(pos(&worlds, 1)).normalize().approxEql(.unit_y, 0.05));
        }
    }

    test "two bones bend toward the pole, from any side" {
        const arm = armOf(3);
        for ([_]Vec3d{ .init(0, 5, 0), .init(0, -5, 0), .init(0, 0, 5), .init(0, 0, -5) }) |pole| {
            var worlds = arm.worlds;
            const settings: W.TwoBone = .{ .pole = .from(inWorld(pole)) };
            const c = chainTo(.from(&settings), 3, .init(2.5, 0, 0));
            _ = try applied(&arm.bones, &.{c}, &worlds);
            try testing.expect(pos(&worlds, 3).approxEql(c.target.position, 1e-2));
            try testing.expect(pos(&worlds, 2).dot(pole) > 0);
        }
    }

    test "a limb of more than three bones only bends above its tip" {
        const arm = armOf(4);
        var worlds = arm.worlds;
        const settings: W.TwoBone = .{ .pole = .from(inWorld(.init(0, 5, 0))) };
        const c = chainTo(.from(&settings), 4, .init(2.5, 0, 0));
        _ = try applied(&arm.bones, &.{c}, &worlds);
        try testing.expect(pos(&worlds, 4).approxEql(c.target.position, 1e-2));
        try expectLengths(&arm.worlds, &worlds);
        try testing.expectApproxEqAbs(pos(&arm.worlds, 3).distance(pos(&arm.worlds, 1)), pos(&worlds, 3).distance(pos(&worlds, 1)), 1e-3);
    }

    test "a straight limb bends around its axis, also if it's bent the wrong way" {
        const arm = armOf(3);
        const target: Vec3d = .init(2.5, 0, 0);
        for ([_]W.IkAxis{ .z, .minusZ }, [_]f64{ 1, -1 }) |axis, side| {
            const settings: W.TwoBone = .{ .bends = .from(axis) };
            const c = chainTo(.from(&settings), 3, target);
            // Straight, then bent the other way
            for ([_]f64{ 0, -0.4 * side }) |down| {
                var worlds = arm.worlds;
                worlds[2] = .translation(.init(2, 0, 0));
                worlds[3] = .translation(.init(3, down, 0));
                _ = try applied(&arm.bones, &.{c}, &worlds);
                try testing.expect(pos(&worlds, 3).approxEql(target, 1e-2));
                // Turned around +Z, the tip goes up, so the joint's below the line
                try testing.expect(pos(&worlds, 2).y * side < -0.1);
            }
        }
    }

    test "looking turns one bone's axis at the target" {
        const arm = armOf(3);
        var worlds = arm.worlds;
        const settings: W.LookAt = .{ .axis = .minusZ };
        var c = chainTo(.from(&settings), 3, .init(2, 5, 0));
        c.tip = id(3);
        _ = try applied(&arm.bones, &.{c}, &worlds);
        const want = c.target.position.sub(pos(&worlds, 2)).normalize();
        try testing.expect(worlds[2].transformDir(.init(0, 0, -1)).normalize().approxEql(want, 1e-4));
        try testing.expectEqual(arm.worlds[1], worlds[1]);
    }

    test "a target goes with its entity or stays, its turn's the tip's, and half a weight goes less far" {
        const arm = armOf(3);
        const moved: Mat4d = .transform(.init(10, 0, 3), .fromAxisAngle(.unit_y, 0.8), .one);
        var elsewhere = arm.worlds;
        for (&elsewhere) |*w| w.* = w.mul(moved);
        const turn: Quatd = .fromAxisAngle(.unit_z, 1);
        var c = chainTo(.from(&two_), 3, .zero);
        c.target = .{ .part = .from(id(1)), .position = .init(2, 1, 0.5), .rotation = turn };
        c.turnsTip = true;
        _ = try applied(&arm.bones, &.{c}, &elsewhere);
        try testing.expect(pos(&elsewhere, 3).approxEql(placing.beside(.{ .position = elsewhere[0].getTranslation(), .rotation = elsewhere[0].rotation() }, c.target).position, 1e-2));
        const want = turn.mul(arm.worlds[0].rotation()).mul(moved.rotation());
        try testing.expect(@abs(elsewhere[3].rotation().dot(want)) > 1 - 1e-4);

        c = chainTo(.from(&two_), 3, .init(2, 1, 0.5));
        c.weight = 0.5;
        var worlds = arm.worlds;
        _ = try applied(&arm.bones, &.{c}, &worlds);
        const left = pos(&worlds, 3).distance(c.target.position);
        try testing.expect(left > 0.1 and left < pos(&arm.worlds, 3).distance(c.target.position));
        try expectLengths(&arm.worlds, &worlds);
        c.enabled = false;
        worlds = arm.worlds;
        try testing.expect(!try applied(&arm.bones, &.{c}, &worlds));
        try testing.expectEqual(arm.worlds, worlds);
    }

    test "a target on the tip itself does nothing until it's moved, or turned if the tip turns with it" {
        const arm = armOf(3);
        var c = chainTo(.from(&two_), 3, .zero);
        c.target = .{ .part = .from(c.tip) };
        c.turnsTip = true;
        var worlds = arm.worlds;
        try testing.expect(!try applied(&arm.bones, &.{c}, &worlds));
        try testing.expectEqual(arm.worlds, worlds);

        const at: W.Transform = .{ .position = pos(&arm.worlds, 3), .rotation = arm.worlds[3].rotation() };
        // Along its own axes
        c.target.position = at.rotation.conjugate().rotate(.init(-0.3, 0.4, 0.1));
        try testing.expect(try applied(&arm.bones, &.{c}, &worlds));
        try testing.expect(pos(&worlds, 3).approxEql(placing.beside(at, c.target).position, 1e-2));
        try testing.expect(@abs(worlds[3].rotation().dot(at.rotation)) > 1 - 1e-6);

        c.target = .{ .part = .from(c.tip), .rotation = .fromAxisAngle(.unit_z, 0.5) };
        worlds = arm.worlds;
        try testing.expect(try applied(&arm.bones, &.{c}, &worlds));
        try testing.expect(pos(&worlds, 3).approxEql(at.position, 1e-2));
        try testing.expect(@abs(worlds[3].rotation().dot(placing.beside(at, c.target).rotation)) > 1 - 1e-6);
        c.turnsTip = false;
        worlds = arm.worlds;
        try testing.expect(!try applied(&arm.bones, &.{c}, &worlds));
    }

    test "baked, the bones are where the chain had them" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const arm = armOf(4);
        const edits = [_]W.BoneOverride{.{ .bone = id(3), .position = .none, .rotation = .from(math.Quatd.fromAxisAngle(.unit_x, 0.6)), .scale = .none }};
        const c = chainTo(.from(&ccd_), 4, .init(2, 1, 1));
        var solved = arm.worlds;
        _ = try posing.apply(a, &arm.bones, &edits, &solved, .all);
        var turns: std.ArrayList(Turn) = .empty;
        _ = try apply(a, Alone{}, &arm.bones, &.{c}, &solved, &turns);

        var worlds = arm.worlds;
        _ = try posing.apply(a, &arm.bones, try baked(a, &edits, turns.items, c.tip), &worlds, .all);
        for (solved, worlds) |want, got| try testing.expect(got.approxEql(want, 1e-3));
    }
};

test {
    _ = tests;
}
