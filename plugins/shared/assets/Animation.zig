//! Shows an asset's animation on its skeleton, beside its bones: drag to look around it, with a playhead below and controls to play it. One that doesn't move, like a skeleton alone, has only the view.

const std = @import("std");
const lib_view = @import("lib_view");
const units = @import("../units.zig");
const Bones = @import("Bones.zig");
const Code = @import("../bytes/Code.zig");
const Facts = @import("../Facts.zig");
const Ghost = @import("../Ghost.zig");
const Common = @import("../Common.zig");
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

/// How far the pointer can be from a joint to name or pick it.
const reach = 10;

/// Moved further than this, it's a drag and not a click.
const still = 4;

common: *Common,
name: Text = .{},
asking: ?Asking = null,

/// `none` until it's open.
it: W.Animation = .none,

/// Not every frame is the same.
moves: bool = false,

bones: Bones,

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

/// Where it went down, until it's a drag or let go.
click: ?Vec2f = null,

pub fn init(common: *Common) Animation {
    return .{ .common = common, .bones = .init(common.a) };
}

pub fn deinit(x: *Animation) void {
    x.clear();
    x.bones.deinit();
    x.name.deinit();
    x.problem.deinit();
}

/// Shows nothing.
pub fn clear(x: *Animation) void {
    if (x.asking) |p| p.drop();
    x.asking = null;
    x.bones.clear();
    x.it.drop();
    x.it = .none;
    x.at = 0;
    x.playing = false;
    x.moves = false;
    x.click = null;
    x.problem.clear();
}

pub fn show(x: *Animation, number: u32, item: u64, name: []const u8) void {
    x.clear();
    x.name.set(x.common.a, name) catch x.name.clear();
    const p = x.common.api.assets().animationAsync(number, item);
    if (p.table != null) x.asking = p;
}

/// Each visible frame.
pub fn follow(x: *Animation) void {
    const now = x.common.api.time().real();
    defer x.moved = now;
    if (lib_view.answered(&x.asking)) |got| x.take(got) catch |err| x.problem.set(x.common.a, x.common.why(err)) catch {};
    if (!x.playing) return;
    const info = x.there() orelse return;
    const length = lengthOf(info);
    const to = x.at + now - x.moved;
    x.at = if (to < length) to else if (x.loops and length > 0) @mod(to, length) else length;
    if (x.at == length) x.playing = false;
}

fn take(x: *Animation, got: anyerror!W.Animation) !void {
    x.it = try got;
    const i = x.it.info();
    const length = lengthOf(i);
    try x.bones.set(i.bones.slice());
    x.moves = x.isMoving(i);
    // Two frames are a pose and the next, which only flicker
    x.playing = x.moves and i.frames > 2;
    var box: Box = .{};
    for (0..5) |n| for (x.it.pose(length * @as(f64, @floatFromInt(n)) / 4)) |*m| box.add(m.getTranslation());
    x.camera = .around(box, x.common.world());
}

fn there(x: *const Animation) ?W.AnimationInfo {
    return if (x.it.table != null) x.it.info() else null;
}

/// It's a skeleton alone.
pub fn isSkeleton(x: *const Animation) bool {
    return (x.there() orelse return false).frames == 1;
}

/// It's the same in every frame.
fn isPose(x: *const Animation) bool {
    return x.it.table != null and !x.moves;
}

fn isMoving(x: *const Animation, i: W.AnimationInfo) bool {
    if (i.frames == 1) return false;
    const a = x.common.a;
    const first = a.dupe(Mat4d, x.it.pose(0)) catch return true;
    defer a.free(first);
    for (1..i.frames) |n| {
        for (first, x.it.pose(@as(f64, @floatFromInt(n)) / i.frameRate)) |was, now| if (!was.approxEql(now, 1e-4)) return true;
    }
    return false;
}

fn lengthOf(i: W.AnimationInfo) f64 {
    return @as(f64, @floatFromInt(i.frames - 1)) / i.frameRate;
}

// Building

/// Its controls go after the ones in `tools`.
pub fn build(x: *Animation, a: std.mem.Allocator, ui: Ui.View, tools: Ui.View) !void {
    if (!x.isPose()) {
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
    x.common.api.overlay().boneShapes(tools.with(.{ .key = .from("shape"), .width = 130, .tip = .from("How bones look, here and in the game") }));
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
    const moves = x.moves;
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
    const bones = i.bones.slice();
    const view, const projection = x.camera.seen(room);
    var shown: Shown = .{ .x = x, .a = a, .d = in, .area = area, .bones = bones };
    x.common.api.overlay().drawWorld(in, room, view, projection, .init(&shown, Shown.draw));
    const now = if (moves)
        units.say(a, "{d:.2} of {d:.2} s   {d} frames, {d} bones", .{ x.at, lengthOf(i), i.frames, bones.len })
    else
        units.say(a, "{d} bones", .{bones.len});
    _ = d.text(.{ .x = 8, .y = all.y - status_h + 4 }, now, .{ .font = .code, .size = 12, .color = colors.dim, .room = @max(all.x - 16, 1), .fit = .cut });
}

/// For one draw.
const Shown = struct {
    x: *Animation,
    a: std.mem.Allocator,
    d: Ui.Draw,
    area: Ui.Area,
    bones: []const W.Bone,

    fn draw(s: *Shown, world: W.WorldDraw) void {
        const x = s.x;
        const colors = s.d.colors();
        drawGround(world, x.camera, Code.faded(colors.line, 0.6));
        const picked = x.bones.picked;
        const pose = x.it.pose(x.at);
        world.skeleton(s.bones, pose, .{
            .color = if (picked == null) colors.accent else Code.faded(colors.accent, 0.6),
            .thickness = 2,
            .joints = 2.5,
            .picked = if (picked) |n| .from(@as([]const W.PartId, &.{s.bones[n].id})) else .empty,
            .pickedColor = colors.third,
        });
        const places = s.a.alloc(?Vec2f, pose.len) catch return;
        var near: ?u32 = null;
        var least: f32 = reach;
        for (places, pose, 0..) |*place, *m, n| {
            place.* = world.project(m.getTranslation());
            const far = (place.* orelse continue).distance(s.area.at);
            if (!s.area.over or s.area.held or far > least) continue;
            least = far;
            near = @intCast(n);
        }
        if (x.clicked(s.area)) x.bones.pick(near);
        const over = near orelse x.bones.hovered;
        for ([_]?u32{ picked, if (over != picked) over else null }, [_]f32{ 0, 1.5 }) |one, thickness| {
            const n = one orelse continue;
            const at = places[n] orelse continue;
            s.d.circle(at, 5, colors.third, thickness);
            _ = s.d.text(.{ .x = at.x + 10, .y = at.y - 8 }, s.bones[n].name.slice(), .{ .font = .code, .size = 12, .color = colors.text });
        }
    }
};

/// Let go of where it went down.
fn clicked(x: *Animation, area: Ui.Area) bool {
    if (area.pressed) x.click = area.at;
    const from = x.click orelse return false;
    if (from.distance(area.at) > still) x.click = null else if (!area.held) {
        x.click = null;
        return true;
    }
    return false;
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
fn drawGround(world: W.WorldDraw, camera: Camera, color: u32) void {
    const each = std.math.pow(f64, 10, @floor(@log10(camera.size)));
    for (0..11) |n| {
        const off = (@as(f64, @floatFromInt(n)) - 5) * each;
        const far = 5 * each;
        for ([_][2]Vec3d{ .{ camera.forward, camera.side }, .{ camera.side, camera.forward } }) |axes| {
            const from = axes[0].scale(off);
            world.line(from.sub(axes[1].scale(far)), from.add(axes[1].scale(far)), color, 1);
        }
    }
}

/// What it is, for Details.
pub fn describe(x: *Animation, a: std.mem.Allocator, f: Facts) void {
    const i = x.there() orelse return;
    const is = f.head("animation", if (i.frames == 1) "Skeleton" else if (x.moves) "Animation" else "Pose");
    if (i.frames > 1) {
        is.say("Length", .plain, units.say(a, "{d:.3} s", .{lengthOf(i)}));
        is.say("Frames", .plain, units.count(a, i.frames));
        is.say("Rate", .plain, units.say(a, "{d} fps", .{@round(i.frameRate * 100) / 100}));
    }
    is.say("Bones", .plain, units.count(a, i.bones.len));
    if (i.skeleton.get()) |id| is.asset("Skeleton", id);
    const n = x.bones.picked orelse return;
    const bones = i.bones.slice();
    const pose = x.it.pose(x.at);
    const bone = f.head("bone", "Bone");
    bone.say("Name", .plain, bones[n].name.slice());
    const parent = bones[n].parent.get();
    if (parent) |on| {
        const r = bone.room("Parent");
        r.with(.{ .tone = .main, .grow = 1, .cut = true }).text(bones[on].name.slice());
        r.press(lib_view.handlers.press(a, Bones.pick, .{ &x.bones, on }) catch return);
    }
    const local = if (parent) |on| pose[n].mul(pose[on].inverse() orelse .identity) else pose[n];
    const turn = local.rotation().angles();
    const scale = local.scale();
    bone.say("Position", .plain, sayAxes(a, "{d:.4}, {d:.4}, {d:.4}", local.getTranslation()));
    bone.say("Rotation", .plain, sayAxes(a, "{d:.2}\u{b0}, {d:.2}\u{b0}, {d:.2}\u{b0}", turn.scale(std.math.deg_per_rad)));
    if (!scale.approxEql(.splat(1), 1e-4)) bone.say("Scale", .plain, sayAxes(a, "{d:.4}, {d:.4}, {d:.4}", scale));
}

fn sayAxes(a: std.mem.Allocator, comptime how: []const u8, v: Vec3d) []const u8 {
    return units.say(a, how, .{ v.x, v.y, v.z });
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

    /// The view, and its projection to `room`.
    fn seen(c: Camera, room: Vec2f) [2]Mat4d {
        return .{ c.viewed(), .perspective(field, room.x / room.y, c.distance * 0.01, c.distance * 1000, if (c.left_handed) .left else .right) };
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

const tests = struct {
    const testing = std.testing;

    test "let go where it went down is a click, and a drag isn't" {
        var x: Animation = .{ .common = undefined, .bones = undefined };
        var area: Ui.Area = std.mem.zeroes(Ui.Area);
        area.pressed = true;
        area.held = true;
        try testing.expect(!x.clicked(area));
        area.pressed = false;
        try testing.expect(!x.clicked(area));
        area.held = false;
        try testing.expect(x.clicked(area) and !x.clicked(area));

        area.pressed = true;
        area.held = true;
        _ = x.clicked(area);
        area.pressed = false;
        area.at.x = 20;
        try testing.expect(!x.clicked(area));
        area.at.x = 0;
        area.held = false;
        try testing.expect(!x.clicked(area));
    }

    const room: Vec2f = .{ .x = 200, .y = 100 };

    fn project(c: Camera, at: Vec3d) Vec2f {
        const view, const projection = c.seen(room);
        const p = view.mul(projection).transformVec4(at.withW(1));
        return .{ .x = @floatCast((p.x / p.w + 1) / 2 * room.x), .y = @floatCast((1 - p.y / p.w) / 2 * room.y) };
    }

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
            try testing.expect(project(c, c.centre).approxEql(.{ .x = 100, .y = 50 }, 1e-3));
            try testing.expect(project(c, .init(0, 2, 0)).y < 50);
            try testing.expect(project(c, .init(0, 2, 1)).y > 0);
            // What faces us has its left on our right in the usual axes, so x goes the other way in the others
            const right = project(c, .init(1, 1, 1)).x;
            try testing.expect(if (left) right < 100 else right > 100);
            // Its front goes right as it's dragged right
            c.turn(.{ .x = 20, .y = 0 });
            try testing.expect(project(c, .init(0, 1, 1)).x > 100);
            // And all of it when it's moved
            const before = project(c, c.centre);
            const at = c.centre;
            c.move(.{ .x = 10, .y = 5 }, room);
            try testing.expect(project(c, at).approxEql(before.add(.{ .x = 10, .y = 5 }), 1e-3));
        }
    }
};

test {
    _ = tests;
}
