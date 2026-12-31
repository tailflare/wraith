//! `Wraith.Animations`: animations in memory, whole, so any time of one can be had at once.

const std = @import("std");
const atomic = @import("lib_atomic");
const copied = @import("lib_memory").copied;
const math = @import("lib_math");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("../game/Answers.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const Animation = @This();

const Mat4d = math.Mat4d;
const gpa = usage.heap.named("animations");

pub const Made = skry.Result(W.AnimationError, W.Animation);

thing: Things.Thing,
is: *Data,

/// What every plugin's of one shares.
const Data = struct {
    refs: atomic.RefCount(u32) = .init(1),
    arena: std.heap.ArenaAllocator,
    info: W.AnimationInfo,

    /// Every bone's in the first frame, then in the next.
    places: []const Place,

    fn release(d: *Data) void {
        if (!d.refs.release()) return;
        d.arena.deinit();
        gpa.destroy(d);
    }
};

/// Half the size of a `W.Transform`, as there are many.
const Place = struct {
    position: math.Vec3f,
    rotation: math.Quatf,
    scale: math.Vec3f,

    fn of(t: W.Transform) Place {
        return .{ .position = t.position.cast(f32), .rotation = t.rotation.cast(f32).normalize(), .scale = t.scale.cast(f32) };
    }

    fn between(a: Place, b: Place, part: f32) Place {
        return .{ .position = a.position.lerp(b.position, part), .rotation = a.rotation.slerp(b.rotation, part), .scale = a.scale.lerp(b.scale, part) };
    }

    fn matrix(p: Place) Mat4d {
        return .transform(p.position.cast(f64), p.rotation.cast(f64), p.scale.cast(f64));
    }
};

/// `is` is its from here, even if it fails.
fn create(things: *Things, is: *Data) error{ OutOfMemory, Closing }!W.Animation {
    errdefer is.release();
    const x = try gpa.create(Animation);
    errdefer gpa.destroy(x);
    x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .is = is };
    try things.add(&x.thing);
    return .from(x);
}

/// Keeps it until none of its plugin's code runs, as it may be in use.
fn end(_: *Things.Thing) void {}

fn destroy(t: *Things.Thing) void {
    const x = t.as(Animation);
    x.is.release();
    gpa.destroy(x);
}

/// Moves one from another plugin to `to`. That plugin must not be able to unload meanwhile.
pub fn handOver(given: W.Animation, to: *Things) error{ OutOfMemory, Closing, NotOurs }!W.Animation {
    defer given.drop();
    if (given.table != &W.Animation.Impl(Animation).table) return error.NotOurs;
    const x: *Animation = @ptrCast(@alignCast(given.self));
    x.is.refs.retain();
    return create(to, x.is);
}

fn makeData(what: W.AnimationInfo, places: []const W.Transform) error{ OutOfMemory, Invalid }!*Data {
    const bones = what.bones.slice();
    if (what.frames == 0 or !(what.frameRate > 0) or places.len != (std.math.mul(usize, bones.len, what.frames) catch return error.Invalid)) return error.Invalid;
    for (bones, 0..) |*bone, i| if (bone.parent.get()) |p| if (p >= i) return error.Invalid;
    const d = try gpa.create(Data);
    d.* = .{ .arena = .init(gpa), .info = undefined, .places = undefined };
    errdefer d.release();
    const a = d.arena.allocator();
    d.info = try copied(a, what);
    const to = try a.alloc(Place, places.len);
    for (to, places) |*one, t| one.* = .of(t);
    d.places = to;
    return d;
}

// `Wraith.Animation`

pub fn drop(x: *Animation) void {
    x.thing.drop();
}

pub fn info(x: *Animation) W.AnimationInfo {
    return x.is.info;
}

pub fn pose(x: *Animation, time: f64) []const Mat4d {
    const a = Answers.fresh() catch return &.{};
    return x.poseIn(a, time) catch &.{};
}

fn poseIn(x: *const Animation, a: std.mem.Allocator, time: f64) error{OutOfMemory}![]Mat4d {
    const bones = x.is.info.bones.slice();
    const last: f64 = @floatFromInt(x.is.info.frames - 1);
    // Not a number is the start
    const at = @min(@max(time * x.is.info.frameRate, 0), last);
    const frame: usize = @trunc(at);
    const part: f32 = @floatCast(at - @floor(at));
    const from = x.is.places[frame * bones.len ..][0..bones.len];
    const to = if (part > 0) x.is.places[(frame + 1) * bones.len ..][0..bones.len] else from;
    const out = try a.alloc(Mat4d, bones.len);
    for (out, bones, from, to) |*m, *bone, p, q| {
        const local = (if (part > 0) p.between(q, part) else p).matrix();
        m.* = if (bone.parent.get()) |parent| local.mul(out[parent]) else local;
    }
    return out;
}

/// A plugin's `Things`, as its `Wraith.Animations`.
pub const Api = opaque {
    pub fn make(x: *Api, what: W.AnimationInfo, places: []const W.Transform) Made {
        const things: *Things = @ptrCast(@alignCast(x));
        const runtime = things.tasks.runtime;
        const made = makeData(what, places) catch |err| return .from(switch (err) {
            error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
            error.Invalid => rt.explain(runtime, error.Invalid, "{d} places don't fit {d} bones for {d} frames, or a bone's before its parent", .{ places.len, what.bones.len, what.frames }),
        });
        return .from(create(things, made) catch |err| return .from(rt.explain(runtime, error.Failed, "{s}", .{if (err == error.Closing) "the plugin's unloading" else "out of memory"})));
    }
};

pub const tests = struct {
    const testing = std.testing;

    /// Two bones, whose first goes from 0 to 10 along x and turns a quarter about z.
    pub fn sample(animations: W.Animations) !W.Animation {
        const h = @sqrt(0.5);
        const none: math.Quatd = .init(0, 0, 0, 1);
        const bones = [_]W.Bone{ .{ .id = @fromBackingInt(1), .name = .from("root"), .parent = .none }, .{ .id = @fromBackingInt(2), .name = .from("tip"), .parent = .from(0) } };
        const up: W.Transform = .{ .position = .init(0, 1, 0), .rotation = none };
        return animations.make(.{ .bones = .from(&bones), .frames = 2, .frameRate = 2 }, &.{
            .{ .position = .init(0, 0, 0), .rotation = none },               up,
            .{ .position = .init(10, 0, 0), .rotation = .init(0, 0, h, h) }, up,
        });
    }

    test "a pose is of any time, each bone from its parent" {
        var h: @import("../Harness.zig") = undefined;
        try h.init(true);
        defer h.deinit();
        const all: W.Animations = .from(@as(*Api, @ptrCast(&h.plugins[0].things)));
        const it = try sample(all);
        const given = try handOver(it, &h.plugins[1].things);
        defer given.drop();
        try testing.expectEqualStrings("tip", given.info().bones.slice()[1].name.slice());
        for ([_]f64{ 0, 0.25, 0.5, 9, -1, std.math.nan(f64) }, [_]f64{ 0, 5, 10, 10, 0, 0 }, [_]f64{ 0, 45, 90, 90, 0, 0 }) |time, x, degrees| {
            const pose_ = given.pose(time);
            const turn = std.math.degreesToRadians(degrees);
            try testing.expect(pose_[0].getTranslation().approxEql(.init(x, 0, 0), 1e-5));
            try testing.expect(pose_[1].getTranslation().approxEql(.init(x - @sin(turn), @cos(turn), 0), 1e-5));
        }
        const bone = [_]W.Bone{.{ .id = @fromBackingInt(1), .name = .from("a"), .parent = .from(0) }};
        const one: W.Transform = .{ .position = .init(0, 0, 0), .rotation = .init(0, 0, 0, 1) };
        try testing.expectError(error.Invalid, all.make(.{ .bones = .from(&bone), .frames = 1 }, &.{one}));
        try testing.expectError(error.Invalid, all.make(.{ .bones = .empty, .frames = 0 }, &.{}));
    }
};

test {
    _ = tests;
}
