//! Shows an asset's animation on its skeleton: drag to look around it, with a playhead below and controls to play it. One that's a skeleton alone is only at rest.

const std = @import("std");
const lib_view = @import("lib_view");
const units = @import("../../units.zig");
const Code = @import("../../places/Code.zig");
const Facts = @import("../../places/Facts.zig");
const Ghost = @import("../../Ghost.zig");
const Shared = @import("../../Shared.zig");
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const Math = @import("wraith_math").Wraith.Math;
const W = @import("wraith").Wraith;
const Mat4d = Math.Mat4d;
const Vec2f = Math.Vec2f;
const Vec3d = Math.Vec3d;
const fixed = lib_view.keys.fixed;

const Animation = @This();

const Asking = @TypeOf(@as(W.Assets, undefined).animationAsync(0, 0));
const status_h = 22;
const track_h = 20;

/// How far the pointer can be from a joint to name it.
const reach = 10;

shared: *Shared,
name: Text = .{},
asking: ?Asking = null,

/// `none` until it's open.
it: W.Animation = .none,

/// Why it can't be read, or empty.
problem: Text = .{},

/// In seconds.
at: f64 = 0,

playing: bool = false,
loops: bool = true,

/// When it was last moved on, in real time.
moved: f64 = 0,

camera: Camera = .{},

/// Where the pointer was as it was dragged.
was: Vec2f = .zero,

pub fn init(shared: *Shared) Animation {
    return .{ .shared = shared };
}

pub fn deinit(x: *Animation) void {
    x.clear();
    x.name.deinit();
    x.problem.deinit();
}

/// Shows nothing.
pub fn clear(x: *Animation) void {
    if (x.asking) |p| p.drop();
    x.asking = null;
    x.it.drop();
    x.it = .none;
    x.at = 0;
    x.playing = false;
    x.problem.clear();
}

pub fn show(x: *Animation, number: u32, item: u64, name: []const u8) void {
    x.clear();
    x.name.set(x.shared.a, name) catch x.name.clear();
    const p = x.shared.api.assets().animationAsync(number, item);
    if (p.table != null) x.asking = p;
}

/// Each visible frame.
pub fn follow(x: *Animation) void {
    const now = x.shared.api.time().real();
    defer x.moved = now;
    if (lib_view.answered(&x.asking)) |got| x.take(got) catch |err| x.problem.set(x.shared.a, x.shared.why(err)) catch {};
    if (!x.playing) return;
    const info = x.there() orelse return;
    const length = lengthOf(info);
    const to = x.at + now - x.moved;
    x.at = if (to < length) to else if (x.loops and length > 0) @mod(to, length) else length;
    if (x.at == length) x.playing = false;
}

fn take(x: *Animation, got: anyerror!W.Animation) !void {
    x.it = try got;
    const length = lengthOf(x.it.info());
    x.playing = length > 0;
    var box: Box = .{};
    for (0..5) |i| for (x.it.pose(length * @as(f64, @floatFromInt(i)) / 4)) |*m| box.add(m.getTranslation());
    x.camera = .around(box, x.shared.world());
}

fn there(x: *const Animation) ?W.AnimationInfo {
    return if (x.it.table != null) x.it.info() else null;
}

/// It's a skeleton alone.
pub fn isStill(x: *const Animation) bool {
    return (x.there() orelse return false).frames == 1;
}

fn lengthOf(i: W.AnimationInfo) f64 {
    return @as(f64, @floatFromInt(i.frames - 1)) / i.frameRate;
}

// Building

/// Its controls go after the ones in `tools`.
pub fn build(x: *Animation, a: std.mem.Allocator, ui: Ui.View, tools: Ui.View) !void {
    if (!x.isStill()) {
        const i = x.there();
        const on = i != null;
        tools.with(.{ .key = .from("play"), .size = .small, .enabled = on, .icon = .from(if (x.playing) "pause" else "play"), .tip = .from(if (x.playing) "Pause" else "Play") }).button("", .init(x, toggle));
        tools.with(.{ .key = .from("back"), .size = .small, .enabled = on, .icon = .from("step-back"), .tip = .from("Previous frame") }).button("", .init(x, back));
        if (i) |now| {
            tools.with(.{ .key = .from("frame"), .width = 70, .tip = .from("Frame") }).number("", @floor(x.at * now.frameRate + slack), .{ .min = 0, .max = @floatFromInt(now.frames - 1), .step = 1, .speed = 0.25 }, .init(x, setFrame));
            tools.with(.{ .key = .from("at"), .width = 90, .tip = .from("Position in seconds") }).number("", x.at, .{ .min = 0, .max = lengthOf(now), .speed = 0.01, .unit = .from("s") }, .init(x, seek));
        }
        tools.with(.{ .key = .from("forward"), .size = .small, .enabled = on, .icon = .from("step-forward"), .tip = .from("Next frame") }).button("", .init(x, forward));
        tools.with(.{ .key = .from("loops"), .size = .small, .enabled = on, .icon = .from("repeat"), .on = x.loops, .tip = .from("Loop") }).button("", .init(x, toggleLoops));
    }
    if (x.problem.get().len == 0) return;
    const row = ui.with(.{ .key = .from("problem"), .padding = 4 }).row();
    row.with(.{ .tone = .danger, .grow = 1 }).text(try a.dupe(u8, x.problem.get()));
}

/// Allocates in `a`, until it's drawn.
pub fn draw(x: *Animation, a: std.mem.Allocator, d: Ui.Draw, all: Vec2f) void {
    const colors = d.colors();
    const i = x.there() orelse {
        // Its problem's above it
        if (x.problem.get().len == 0) Ghost.draw(d, all, units.say(a, "Opening {s}", .{x.name.get()}));
        return;
    };
    const moves = i.frames > 1;
    const room: Vec2f = .{ .x = all.x, .y = all.y - status_h - @as(f32, if (moves) track_h else 0) };
    if (room.x < 8 or room.y < 8) return;
    if (moves) {
        if (d.pressed(fixed("Space").slice())) x.toggle();
        if (d.pressed(fixed("Left").slice())) x.back();
        if (d.pressed(fixed("Right").slice())) x.forward();
        if (d.pressed(fixed("Home").slice())) x.seek(0);
        x.drawTrack(d, room.y, all.x, lengthOf(i));
    }

    d.rect(.zero, room, colors.well, 0, 0);
    const area = d.area(1, .zero, room);
    x.look(area, room);
    const in = d.within(.zero, room);
    const eye = x.camera.eye(room);
    drawGround(in, eye, x.camera, Code.faded(colors.line, 0.6));
    const bones = i.bones.slice();
    const pose = x.it.pose(x.at);
    const places = a.alloc(?Vec2f, pose.len) catch return;
    for (places, pose) |*to, *m| to.* = eye.project(m.getTranslation());
    for (bones[0..pose.len], pose) |*bone, *m| {
        const parent = bone.parent.get() orelse continue;
        eye.line(in, pose[parent].getTranslation(), m.getTranslation(), colors.accent, 2);
    }
    var near: ?usize = null;
    var least: f32 = reach;
    for (places, 0..) |place, n| {
        const at = place orelse continue;
        in.circle(at, 2.5, colors.text, 0);
        const far = at.distance(area.at);
        if (!area.over or area.held or far > least) continue;
        least = far;
        near = n;
    }
    if (near) |n| {
        const at = places[n].?;
        in.circle(at, 5, colors.third, 1.5);
        _ = in.text(.{ .x = at.x + 10, .y = at.y - 8 }, bones[n].name.slice(), .{ .font = .code, .size = 12, .color = colors.text });
    }
    const now = if (moves)
        units.say(a, "{d:.2} of {d:.2} s   {d} frames, {d} bones", .{ x.at, lengthOf(i), i.frames, bones.len })
    else
        units.say(a, "{d} bones", .{bones.len});
    _ = d.text(.{ .x = 8, .y = all.y - status_h + 4 }, now, .{ .font = .code, .size = 12, .color = colors.dim, .room = @max(all.x - 16, 1), .fit = .cut });
}

/// Turned by a drag, moved by one with Shift, and closer with the wheel.
fn look(x: *Animation, area: Ui.Area, room: Vec2f) void {
    if (area.wheel != 0) x.camera.distance *= std.math.pow(f64, 1.15, area.wheel);
    if (area.held and !area.pressed) {
        const by = area.at.sub(x.was);
        if (area.shift) x.camera.move(by, room) else x.camera.turn(by);
    }
    x.was = area.at;
}

fn drawTrack(x: *Animation, d: Ui.Draw, top: f32, wide: f32, length: f64) void {
    const colors = d.colors();
    const area = d.area(2, .{ .x = 0, .y = top }, .{ .x = wide, .y = track_h });
    if (area.held) x.seek(std.math.clamp(@as(f64, area.at.x) / wide, 0, 1) * length);
    const at: f32 = @floatCast(x.at / length * wide);
    d.rect(.{ .x = 0, .y = top }, .{ .x = wide, .y = track_h }, colors.panel, 0, 0);
    d.rect(.{ .x = 0, .y = top }, .{ .x = at, .y = track_h }, Code.faded(colors.accent, 0.25), 0, 0);
    d.line(.{ .x = at, .y = top }, .{ .x = at, .y = top + track_h }, colors.text, 2);
}

/// A grid where it stands, as wide as what's shown.
fn drawGround(d: Ui.Draw, eye: Eye, camera: Camera, color: u32) void {
    const each = std.math.pow(f64, 10, @floor(@log10(camera.size)));
    for (0..11) |n| {
        const off = (@as(f64, @floatFromInt(n)) - 5) * each;
        const far = 5 * each;
        for ([_][2]Vec3d{ .{ camera.forward, camera.side }, .{ camera.side, camera.forward } }) |axes| {
            const from = axes[0].scale(off);
            eye.line(d, from.sub(axes[1].scale(far)), from.add(axes[1].scale(far)), color, 1);
        }
    }
}

/// What it is, for the Inspector.
pub fn inspect(x: *Animation, a: std.mem.Allocator, f: Facts) void {
    const i = x.there() orelse return;
    const is = f.head("animation", if (i.frames == 1) "Skeleton" else "Animation");
    if (i.frames > 1) {
        is.say("Length", .plain, units.say(a, "{d:.3} s", .{lengthOf(i)}));
        is.say("Frames", .plain, units.count(a, i.frames));
        is.say("Rate", .plain, units.say(a, "{d:.4} a second", .{i.frameRate}));
    }
    is.say("Bones", .plain, units.count(a, i.bones.len));
}

// Actions

fn toggle(x: *Animation) void {
    const i = x.there() orelse return;
    if (!x.playing and x.at >= lengthOf(i)) x.at = 0;
    x.playing = !x.playing;
}

fn toggleLoops(x: *Animation) void {
    x.loops = !x.loops;
}

fn seek(x: *Animation, to: f64) void {
    const i = x.there() orelse return;
    x.playing = false;
    x.at = std.math.clamp(to, 0, lengthOf(i));
}

fn setFrame(x: *Animation, to: f64) void {
    const i = x.there() orelse return;
    x.seek(@round(to) / i.frameRate);
}

/// Of a frame, as a time on one can come out just before it.
const slack = 1e-6;

fn back(x: *Animation) void {
    const i = x.there() orelse return;
    x.setFrame(@ceil(x.at * i.frameRate - slack) - 1);
}

fn forward(x: *Animation) void {
    const i = x.there() orelse return;
    x.setFrame(@floor(x.at * i.frameRate + slack) + 1);
}

const Box = struct {
    least: Vec3d = .splat(std.math.inf(f64)),
    most: Vec3d = .splat(-std.math.inf(f64)),

    fn add(b: *Box, at: Vec3d) void {
        b.least = b.least.min(at);
        b.most = b.most.max(at);
    }
};

/// Around `centre`, by the game's axes.
const Camera = struct {
    centre: Vec3d = .splat(0),
    distance: f64 = 1,

    /// How big what it was made for is.
    size: f64 = 1,

    /// In radians. 0 is from in front.
    yaw: f64 = 0.5,

    pitch: f64 = 0.15,
    up: Vec3d = .init(0, 1, 0),
    forward: Vec3d = .init(0, 0, 1),
    side: Vec3d = .init(1, 0, 0),
    left_handed: bool = true,

    const field = std.math.degreesToRadians(40.0);
    const steepest = std.math.degreesToRadians(89.0);

    fn around(box: Box, world: W.World) Camera {
        const up = directionOf(world.up);
        const forward_ = directionOf(world.forward);
        var c: Camera = .{ .up = up, .forward = forward_, .side = up.cross(forward_), .left_handed = world.leftHanded };
        if (box.least.x > box.most.x) return c;
        c.centre = box.least.lerp(box.most, 0.5);
        c.size = @max(box.least.distance(box.most), 1e-3);
        c.distance = c.size * 0.6 / @tan(field / 2.0);
        return c;
    }

    /// From what it looks at to it.
    fn away(c: Camera) Vec3d {
        const flat = c.forward.scale(@cos(c.yaw)).add(c.side.scale(@sin(c.yaw)));
        return flat.scale(@cos(c.pitch)).add(c.up.scale(@sin(c.pitch)));
    }

    fn turn(c: *Camera, by: Vec2f) void {
        // The front follows the pointer, whichever hand the axes are
        const way: f64 = if (c.left_handed) 0.01 else -0.01;
        c.yaw = @mod(c.yaw + by.x * way, 2 * std.math.pi);
        c.pitch = std.math.clamp(c.pitch + by.y * 0.01, -steepest, steepest);
    }

    /// What's there follows the pointer.
    fn move(c: *Camera, by: Vec2f, room: Vec2f) void {
        const view = c.viewed();
        const each = 2 * c.distance * @tan(field / 2.0) / room.y;
        const right: Vec3d = .init(view.at(0, 0), view.at(1, 0), view.at(2, 0));
        const top: Vec3d = .init(view.at(0, 1), view.at(1, 1), view.at(2, 1));
        c.centre = c.centre.sub(right.scale(by.x * each)).add(top.scale(by.y * each));
    }

    fn viewed(c: Camera) Mat4d {
        return .lookAt(c.centre.add(c.away().scale(c.distance)), c.centre, c.up, if (c.left_handed) .left else .right);
    }

    fn eye(c: Camera, room: Vec2f) Eye {
        const near = c.distance * 0.01;
        return .{ .through = c.viewed().mul(.perspective(field, room.x / room.y, near, c.distance * 1000, if (c.left_handed) .left else .right)), .near = near, .room = room };
    }
};

fn directionOf(axis: W.Axis) Vec3d {
    return switch (axis) {
        .x => .init(1, 0, 0),
        .y => .init(0, 1, 0),
        .z => .init(0, 0, 1),
        .minusX => .init(-1, 0, 0),
        .minusY => .init(0, -1, 0),
        .minusZ => .init(0, 0, -1),
        _ => .init(0, 1, 0),
    };
}

/// From places to where they are on the canvas.
const Eye = struct {
    through: Mat4d,
    near: f64,
    room: Vec2f,

    const Seen = @TypeOf(@as(Mat4d, undefined).transformVec4(undefined));

    /// Null for what's behind it.
    fn project(e: Eye, at: Vec3d) ?Vec2f {
        const p = e.through.transformVec4(at.withW(1));
        return if (p.w >= e.near) e.put(p) else null;
    }

    fn put(e: Eye, p: Seen) Vec2f {
        return .{ .x = @floatCast((p.x / p.w + 1) / 2 * e.room.x), .y = @floatCast((1 - p.y / p.w) / 2 * e.room.y) };
    }

    /// The part in front of it.
    fn line(e: Eye, d: Ui.Draw, from: Vec3d, to: Vec3d, color: u32, thickness: f32) void {
        const p = e.through.transformVec4(from.withW(1));
        const q = e.through.transformVec4(to.withW(1));
        if (p.w < e.near and q.w < e.near) return;
        d.line(e.put(e.cut(p, q)), e.put(e.cut(q, p)), color, thickness);
    }

    /// `p`, or where the line to `q` comes in front if that's behind.
    fn cut(e: Eye, p: Seen, q: Seen) Seen {
        if (p.w >= e.near) return p;
        const t = (e.near - p.w) / (q.w - p.w);
        return .{ .x = p.x + (q.x - p.x) * t, .y = p.y + (q.y - p.y) * t, .z = p.z + (q.z - p.z) * t, .w = e.near };
    }
};

const tests = struct {
    const testing = std.testing;

    const room: Vec2f = .{ .x = 200, .y = 100 };

    fn boxed() Box {
        var box: Box = .{};
        box.add(.init(-1, 0, -1));
        box.add(.init(1, 2, 1));
        return box;
    }

    test "all of it's seen, from its front, whichever hand" {
        for ([_]bool{ true, false }) |left| {
            var c: Camera = .around(boxed(), .{ .leftHanded = left });
            c.yaw = 0;
            c.pitch = 0;
            const e = c.eye(room);
            try testing.expect(e.project(c.centre).?.approxEql(.{ .x = 100, .y = 50 }, 1e-3));
            try testing.expect(e.project(.init(0, 2, 0)).?.y < 50);
            try testing.expect(e.project(.init(0, 2, 1)).?.y > 0);
            // What faces us has its left on our right in the usual axes, so x goes the other way in the others
            const right = e.project(.init(1, 1, 1)).?.x;
            try testing.expect(if (left) right < 100 else right > 100);
            // Its front goes right as it's dragged right
            c.turn(.{ .x = 20, .y = 0 });
            try testing.expect(c.eye(room).project(.init(0, 1, 1)).?.x > 100);
            // And all of it when it's moved
            const before = c.eye(room).project(c.centre).?;
            const at = c.centre;
            c.move(.{ .x = 10, .y = 5 }, room);
            try testing.expect(c.eye(room).project(at).?.approxEql(before.add(.{ .x = 10, .y = 5 }), 1e-3));
        }
    }

    test "a line's cut where it goes behind" {
        const c: Camera = .around(boxed(), .{});
        const e = c.eye(room);
        const behind = c.centre.add(c.away().scale(c.distance * 2));
        try testing.expectEqual(null, e.project(behind));
        const p = e.through.transformVec4(behind.withW(1));
        const q = e.through.transformVec4(c.centre.withW(1));
        try testing.expectApproxEqAbs(e.near, e.cut(p, q).w, 1e-9);
        try testing.expectEqual(q.w, e.cut(q, p).w);
    }
};

test {
    _ = tests;
}
