//! IK with plugins' solvers, and places on other entities.

const std = @import("std");
const math = @import("lib_math");
const wraith = @import("wraith");
const IkSolvers = @import("IkSolvers.zig");
const Test = @import("tests.zig").Test;
const Mat4d = math.Mat4d;
const Vec3d = math.Vec3d;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const testing = std.testing;

const source =
    \\namespace Example;
    \\use Wraith;
    \\[IkSolver(2, most: 2), Label("Lifts up")] struct Lift { by: f64 = 2, beside: ?Place }
    \\struct Plain { a: i32 }
;

const Lift = extern struct { by: f64 = 2, beside: skry.Opt(W.Place) = .none };

/// A root, and an arm of 3 bones along x, for two characters.
const World = struct {
    at: [2]Vec3d = .{ .zero, .init(0, 0, 5) },
    bones: [2][4]W.Bone = undefined,
    bodies: [2]u8 = undefined,
    characters: [2]W.EntityId = undefined,

    fn make(x: *World, t: *Test) !void {
        const scene = t.all(0);
        const skeletons = scene.components(W.Skeleton);
        for (&x.characters, &x.bodies, &x.bones) |*e, *body, *bones| {
            e.* = scene.addEntity(.of(.{ .pointer = body }));
            for (bones, 0..) |*b, i| b.* = .{ .id = skeletons.addPart(e.*, .of(.{ .number = @intCast(i) })), .name = .from(([_][]const u8{ "root", "upper", "lower", "hand" })[i]), .parent = if (i == 0) .none else .from(@as(u32, @intCast(i - 1))) };
            try skeletons.map(.init(x, readBones)).add(e.*, .{});
            try scene.components(W.Pose).map(.init(x, readPose)).add(e.*, .{});
            try scene.components(W.Transform).map(.init(x, readPlace)).add(e.*, .{});
        }
        for (0..3) |_| {
            for (x.characters) |e| _ = skeletons.read(t.view(), e);
            t.tick();
        }
    }

    fn indexOf(x: *const World, e: W.EntityId) usize {
        return if (e == x.characters[0]) 0 else 1;
    }

    fn readBones(x: *World, e: W.EntityId, into: *W.Skeleton) bool {
        into.bones = .from(&x.bones[x.indexOf(e)]);
        return true;
    }

    fn readPose(x: *World, e: W.EntityId, into: *W.Pose) bool {
        if (!into.bones.resize(4)) return false;
        into.model = .identity;
        into.bones.items()[0..4].* = x.worlds(x.indexOf(e));
        return true;
    }

    fn readPlace(x: *World, e: W.EntityId, into: *W.Transform) bool {
        into.* = .{ .position = x.at[x.indexOf(e)] };
        return true;
    }

    fn worlds(x: *const World, i: usize) [4]Mat4d {
        var out: [4]Mat4d = undefined;
        for (&out, 0..) |*m, n| m.* = .translation(x.at[i].add(.init(@floatFromInt(n), if (n == 2) 0.1 else 0, 0)));
        return out;
    }

    /// Where the first one's hand is posed.
    fn hand(x: *const World, t: *Test) Vec3d {
        var bones = x.worlds(0);
        _ = t.all(0).pose(x.characters[0], &bones);
        return bones[3].getTranslation();
    }

    fn set(x: *const World, t: *Test, chain: W.IkChain) !void {
        try t.all(0).components(W.SkeletonOverride).set(x.characters[0], .{ .chains = .from(&[_]W.IkChain{chain}) });
        t.tick();
    }
};

/// Plugin 1's solver. Turns the chain up 90°, or away from a place.
const Lifter = struct {
    runs: u32 = 0,
    can: bool = true,
    by: f64 = 0,
    parts: usize = 0,
    beside: ?W.Transform = null,

    fn solve(x: *Lifter, work: W.IkWork, settings: *const Lift) bool {
        x.runs += 1;
        x.by = settings.by;
        x.parts = work.parts().len;
        if (settings.beside.get()) |p| x.beside = work.whereIs(p);
        const bones = work.bones();
        const from = bones[0].getTranslation();
        for (bones[1..]) |*m| m.* = .translation(from.add(.init(0, m.getTranslation().distance(from), 0)));
        bones[0] = math.Quatd.fromAxisAngle(.unit_z, std.math.pi / 2.0).toMat4().mul(.translation(from));
        return x.can;
    }
};

fn expectAt(want: Vec3d, got: Vec3d) !void {
    if (!got.approxEql(want, 1e-2)) {
        std.debug.print("{any}, not {any}\n", .{ got, want });
        return error.Elsewhere;
    }
}

fn labels(infos: []const W.IkSolverInfo, a: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (infos) |x| try out.print(a, "{s}{s}", .{ if (out.items.len > 0) ", " else "", x.label.slice() });
    return out.toOwnedSlice(a);
}

test "a hand reaches for the world, its own bones, and others" {
    var t: Test = undefined;
    try t.initWith(.{ source, source });
    defer t.deinit();
    var x: World = .{};
    try x.make(&t);
    const tip = x.bones[0][3].id;
    const ccd: W.Ccd = .{ .iterations = 128, .tolerance = 1e-4 };
    var chain: W.IkChain = .{ .tip = tip, .target = .{ .on = .from(W.game_entity), .position = .init(2, 1, 0.5) } };
    try x.set(&t, chain);
    try expectAt(.init(2, 1, 0.5), x.hand(&t));
    chain.solver = .from(&ccd);
    try x.set(&t, chain);
    try expectAt(.init(2, 1, 0.5), x.hand(&t));

    // Moves with its own root
    chain.target = .{ .part = .from(x.bones[0][0].id), .position = .init(2, -1, 0) };
    try x.set(&t, chain);
    x.at[0] = .init(10, 0, 0);
    try expectAt(.init(12, -1, 0), x.hand(&t));
    x.at[0] = .zero;

    // Another character's hand, then the character itself
    x.at[1] = .init(-1, 1, 0);
    chain.target = .{ .on = .from(x.characters[1]), .part = .from(x.bones[1][3].id) };
    try x.set(&t, chain);
    try expectAt(.init(2, 1, 0), x.hand(&t));
    chain.target = .{ .on = .from(x.characters[1]), .position = .init(3, 0, 0.5) };
    try x.set(&t, chain);
    try expectAt(.init(2, 1, 0.5), x.hand(&t));
    x.at[1] = .init(-1, -1, 0);
    try expectAt(.init(2, -1, 0.5), x.hand(&t));

    // Listed as a place, for the bone
    for (0..3) |_| {
        // Live values are only read once something asks
        _ = t.view().places(x.characters[0]);
        t.tick();
    }
    const places = t.view().places(x.characters[0]);
    try testing.expectEqual(1, places.len);
    try testing.expectEqualStrings("hand's target", places[0].label.slice());
    try testing.expectEqualStrings("chains[0].target", places[0].field.slice());

    // It's gone, so nothing changes
    t.all(0).removeEntity(.of(.{ .pointer = &x.bodies[1] }));
    t.tick();
    try expectAt(x.worlds(0)[3].getTranslation(), x.hand(&t));
}

test "a target on its own tip follows the animation, and moves from where the tip was before" {
    var t: Test = undefined;
    try t.initWith(.{ source, source });
    defer t.deinit();
    var x: World = .{};
    try x.make(&t);
    const scene = t.all(0);
    const tip = x.bones[0][3].id;
    const mine = x.characters[0];
    try x.set(&t, .{ .tip = tip, .target = .{ .part = .from(tip) } });
    var bones = x.worlds(0);
    try testing.expect(!scene.pose(mine, &bones));
    try testing.expectEqual(x.worlds(0), bones);

    // Moved twice, as the second must not include the first
    for ([_]Vec3d{ .init(2.5, 0.5, 0), .init(2, 1, 0) }) |at| {
        for (0..3) |_| {
            // Live values are only read once something asks
            _ = t.view().places(mine);
            t.tick();
        }
        try scene.movePlace(mine, t.view().places(mine)[0].part, .{ .position = at });
        t.tick();
        try expectAt(at, x.hand(&t));
        try expectAt(at, t.view().places(mine)[0].at.position);
    }
    x.at[0] = .init(0, 3, 0);
    try expectAt(.init(2, 4, 0), x.hand(&t));
}

test "a pole is a place in the solver's settings, and moves like one" {
    var t: Test = undefined;
    try t.initWith(.{ source, source });
    defer t.deinit();
    var x: World = .{};
    try x.make(&t);
    const scene = t.all(0);
    const settings: W.TwoBone = .{ .pole = .from(W.Place{ .on = .from(W.game_entity), .position = .init(1, -5, 0) }) };
    try x.set(&t, .{ .tip = x.bones[0][3].id, .target = .{ .on = .from(W.game_entity), .position = .init(2.5, 0, 0) }, .solver = .from(&settings) });
    var bones = x.worlds(0);
    _ = scene.pose(x.characters[0], &bones);
    try testing.expect(bones[2].getTranslation().y < 0);

    const places = t.view().places(x.characters[0]);
    try testing.expectEqual(2, places.len);
    try testing.expectEqualStrings("hand's pole", places[1].label.slice());
    try scene.movePlace(x.characters[0], places[1].part, .{ .position = .init(1, 5, 0) });
    t.tick();
    bones = x.worlds(0);
    _ = scene.pose(x.characters[0], &bones);
    try testing.expect(bones[2].getTranslation().y > 0);

    // As last posed
    const baked = try scene.bakeIk(x.characters[0], x.bones[0][3].id);
    try testing.expect(baked.len > 0);
}

test "plugins add, replace and hide solvers" {
    var t: Test = undefined;
    try t.initWith(.{ source, source });
    defer t.deinit();
    var x: World = .{};
    try x.make(&t);
    const scene = t.all(0);
    const a = testing.allocator;

    const solvers = skry.cast(W.IkSolvers(Lift), IkSolvers.of(&t.plugins[1].scene, t.idOf(1, "Example.Lift")));
    var lifter: Lifter = .{};
    const added = solvers.add("", .init(&lifter, Lifter.solve));
    try testing.expect(added.table != null);

    // Both plugins see it, with default settings
    const infos = t.view().ikSolverInfos();
    const said = try labels(infos, a);
    defer a.free(said);
    try testing.expectEqualStrings("Two bones, CCD, FABRIK, Look at, Lifts up", said);
    try testing.expectEqual(2, infos[4].fewest);
    try testing.expectEqual(2, infos[4].most.get());
    try testing.expectEqual(2, @as(*const Lift, @ptrCast(@alignCast(infos[4].settings.value.?))).by);

    const on: W.Place = .{ .on = .from(x.characters[1]), .position = .init(0, 1, 0) };
    const settings: Lift = .{ .by = 3, .beside = .from(on) };
    const id = t.idOf(0, "Example.Lift");
    var chain: W.IkChain = .{ .tip = x.bones[0][3].id, .target = .{}, .solver = .{ .type = id, .value = @ptrCast(&settings) } };
    try x.set(&t, chain);
    // From the bone above the tip, as it only takes two
    try expectAt(.init(2.1, 1.1, 0), x.hand(&t));
    try testing.expectEqual(3, lifter.by);
    try testing.expectEqual(2, lifter.parts);
    try expectAt(.init(0, 1, 5), lifter.beside.?.position);

    // Its settings stay, but do nothing
    added.drop();
    lifter.runs = 0;
    try expectAt(x.worlds(0)[3].getTranslation(), x.hand(&t));
    try testing.expectEqual(0, lifter.runs);

    // Goes before Wraith's own, unless it can't solve
    const Over = struct {
        can: bool = true,

        fn solve(o: *@This(), work: W.IkWork, _: *const W.Ccd) bool {
            work.bones()[0] = math.Quatd.fromAxisAngle(.unit_z, std.math.pi / 2.0).toMat4().mul(work.bones()[0]);
            return o.can;
        }
    };
    var over: Over = .{};
    const replaced = scene.ikSolvers(W.Ccd).add("Mine", .init(&over, Over.solve));
    try testing.expectEqualStrings("CCD (Mine)", t.view().ikSolverInfos()[1].label.slice());
    const ccd: W.Ccd = .{ .iterations = 128 };
    chain.solver = .from(&ccd);
    chain.target = .{ .on = .from(W.game_entity), .position = .init(2, -1, 0) };
    try x.set(&t, chain);
    // The rest face the same way
    try expectAt(.init(1.9, 0.9, 0), x.hand(&t));
    over.can = false;
    try expectAt(.init(2, -1, 0), x.hand(&t));
    replaced.drop();

    const hidden = scene.ikSolvers(W.Fabrik).hide();
    const fewer = try labels(t.view().ikSolverInfos(), a);
    defer a.free(fewer);
    try testing.expectEqualStrings("Two bones, CCD, Look at", fewer);
    hidden.drop();
    try testing.expectEqual(4, t.view().ikSolverInfos().len);
    try testing.expect(skry.cast(W.IkSolvers(Lift), IkSolvers.of(&t.plugins[0].scene, t.idOf(0, "Example.Plain"))).hide().table == null);
}

test "two characters can reach for each other" {
    var t: Test = undefined;
    try t.initWith(.{ source, source });
    defer t.deinit();
    var x: World = .{};
    try x.make(&t);
    for (x.characters, 0..) |e, i| {
        const on: W.Place = .{ .on = .from(x.characters[1 - i]), .part = .from(x.bones[1 - i][3].id) };
        try t.all(0).components(W.SkeletonOverride).set(e, .{ .chains = .from(&[_]W.IkChain{.{ .tip = x.bones[i][3].id, .target = on }}) });
    }
    t.tick();
    // Out of reach, so it points straight at it
    try testing.expect(x.hand(&t).z > 1);
}
