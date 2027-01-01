//! Rigs, and the bones tools don't show.

const std = @import("std");
const math = @import("lib_math");
const wraith = @import("wraith");
const WorkedOutBounds = @import("WorkedOutBounds.zig");
const Test = @import("tests.zig").Test;
const Mat4d = math.Mat4d;
const W = wraith.Wraith;
const testing = std.testing;

const source =
    \\namespace Example;
    \\use Wraith;
    \\[Component(state)] struct Unused {}
;

/// Two with one rig and one without, all with the same bones.
const World = struct {
    bodies: [3]u8 = undefined,
    entities: [3]W.EntityId = undefined,
    bones: [3][4]W.Bone = undefined,

    const names = [_][]const u8{ "root", "foot", "camera", "top" };

    fn make(x: *World, t: *Test) !void {
        const scene = t.all(0);
        const skeletons = scene.components(W.Skeleton);
        const limb: W.TwoBone = .{ .bends = .from(.z) };
        for (&x.entities, &x.bodies, &x.bones, 0..) |*e, *body, *bones, n| {
            e.* = scene.addEntity(.of(.{ .pointer = body }));
            for (bones, names, 0..) |*b, name, i| b.* = .{ .id = skeletons.addPart(e.*, .of(.{ .text = .from(name) })), .name = .from(name), .parent = if (i == 0) .none else .from(0) };
            try skeletons.give(e.*, .{ .bones = .from(bones) });
            if (n < 2) try scene.components(W.Rig).give(e.*, .{
                .name = .from("Human"),
                .bones = .from(&[_]W.RigBone{
                    .{ .name = .from("foot"), .ik = .from(W.RigIk{ .solver = .from(&limb) }) },
                    .{ .name = .from("camera"), .hidden = true },
                    .{ .name = .from("gone"), .hidden = true },
                }),
            });
        }
        t.tick();
    }

    fn expectHidden(x: *const World, t: *Test, n: usize, want: []const usize) !void {
        const hidden = t.view().hiddenBones(x.entities[n]);
        try testing.expectEqual(want.len, hidden.len);
        for (hidden, want) |id, i| try testing.expectEqual(x.bones[n][i].id, id);
    }
};

test "a rig hides bones, and the player hides or shows them for all with it" {
    var t: Test = undefined;
    try t.initWith(.{ source, source });
    defer t.deinit();
    var x: World = .{};
    try x.make(&t);
    const scene = t.all(1);
    for ([_][]const usize{ &.{2}, &.{2}, &.{} }, 0..) |want, n| try x.expectHidden(&t, n, want);

    try scene.hideBone(x.entities[0], x.bones[0][1].id, true);
    try scene.hideBone(x.entities[0], x.bones[0][2].id, false);
    for ([_][]const usize{ &.{1}, &.{1}, &.{} }, 0..) |want, n| try x.expectHidden(&t, n, want);
    try scene.hideBone(x.entities[1], x.bones[1][1].id, false);
    try scene.hideBone(x.entities[2], x.bones[2][3].id, true);
    for ([_][]const usize{ &.{}, &.{}, &.{3} }, 0..) |want, n| try x.expectHidden(&t, n, want);
    try testing.expectError(error.NotFound, scene.hideBone(x.entities[0], x.bones[1][1].id, true));

    const rig = t.all(0).components(W.Rig).read(t.view(), x.entities[0]).?;
    try testing.expectEqual(W.IkAxis.z, rig.bones.slice()[0].ik.get().?.solver.as(W.TwoBone).?.bends.get());
}

test "Maya's cameras are hidden, but not a bone that only shares a name" {
    var t: Test = undefined;
    try t.initWith(.{ source, source });
    defer t.deinit();
    const scene = t.all(0);
    for ([_][]const u8{ "persp", "chest" }, [_]usize{ 2, 0 }) |first, want| {
        var body: u8 = 0;
        const e = scene.addEntity(.of(.{ .pointer = &body }));
        var bones: [2]W.Bone = undefined;
        for (&bones, [_][]const u8{ first, "top" }) |*b, name| b.* = .{ .id = scene.components(W.Skeleton).addPart(e, .of(.{ .text = .from(name) })), .name = .from(name), .parent = .none };
        try scene.components(W.Skeleton).give(e, .{ .bones = .from(&bones) });
        t.tick();
        try testing.expectEqual(want, t.view().hiddenBones(e).len);
        scene.removeEntity(.of(.{ .pointer = &body }));
        t.tick();
    }
}

test "a hidden bone isn't in the box around a pose" {
    var t: Test = undefined;
    try t.initWith(.{ source, source });
    defer t.deinit();
    var x: World = .{};
    try x.make(&t);
    var host: WorkedOutBounds = .{};
    host.start(t.all(1));
    defer host.stop();
    const Posed = struct {
        fn read(_: W.EntityId, into: *W.Pose) bool {
            if (!into.bones.resize(4)) return false;
            @memcpy(into.bones.items(), &[_]Mat4d{ .translation(.init(1, 1, 1)), .translation(.init(2, 2, 2)), .translation(.init(100, 0, 0)), .translation(.init(1, 3, 1)) });
            return true;
        }
    };
    const scene = t.all(0);
    _ = scene.components(W.Pose).map(.from(Posed.read));
    const e = x.entities[0];
    try scene.components(W.Pose).add(e, .{});
    try scene.components(W.BoundsFromPose).give(e, .{ .skin = 0 });
    const boxes = t.components(W.Bounds, 1, "Wraith.Bounds");
    for (0..1000) |_| {
        if (t.now(W.Bounds, boxes, e)) |box| return testing.expectEqual(W.Bounds{ .min = .init(1, 1, 1), .max = .init(2, 3, 2) }, box);
        t.tick();
        @import("lib_os").thread.sleepMs(2);
    }
    return error.NoBounds;
}
