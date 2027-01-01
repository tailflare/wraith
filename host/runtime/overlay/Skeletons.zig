//! Draws bones by the player's `Wraith.SkeletonSettings`. A bone goes from its joint to each child's.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const wraith = @import("wraith");
const Layers = @import("Layers.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const World = Layers.World;
const Vec2f = math.Vec2f;
const Vec3d = math.Vec3d;

const Skeletons = @This();

a: std.mem.Allocator,
shape: os.atomic.Value(W.BoneShape) = .init(.line),
lock: os.sync.Mutex = .{},

/// Null until `start`.
setting: ?W.Setting(W.SkeletonSettings) = null,

changes: Skry.Owned = .none,

/// Unused lists, one for each thread drawing at once.
spare: std.ArrayList(*Order) = .empty,

/// Farthest first.
const Order = std.ArrayList(struct { bone: u32, away: f64 });

pub fn deinit(s: *Skeletons) void {
    for (s.spare.items) |x| s.free(x);
    s.spare.deinit(s.a);
}

fn free(s: *Skeletons, x: *Order) void {
    x.deinit(s.a);
    s.a.destroy(x);
}

/// Uses Wraith's own plugin. Call `stop` before that's freed.
pub fn start(s: *Skeletons, api: W.Api) void {
    const setting = api.settings().of(W.SkeletonSettings);
    s.changed(setting.get());
    s.changes = setting.changed(.init(s, changed));
    s.lock.lock();
    defer s.lock.unlock();
    s.setting = setting;
}

pub fn stop(s: *Skeletons) void {
    s.changes.drop();
    s.changes = .none;
    s.lock.lock();
    defer s.lock.unlock();
    s.setting = null;
}

fn changed(s: *Skeletons, now: W.SkeletonSettings) void {
    s.shape.store(now.shape, .release);
}

pub fn choose(s: *Skeletons, shape: W.BoneShape) void {
    s.shape.store(shape, .release);
    const setting = setting: {
        s.lock.lock();
        defer s.lock.unlock();
        break :setting s.setting;
    };
    if (setting) |x| x.set(.{ .shape = shape });
}

/// In the order of `BoneShape`.
pub const names = [_]skry.String{ .from("Lines"), .from("Octahedra"), .from("Sticks"), .from("Boxes"), .from("Envelopes") };

pub fn list(s: *Skeletons, ui: Ui.View) void {
    ui.choice("", &names, @intCast(@backingInt(s.shape.load(.acquire))), .init(s, picked));
}

fn picked(s: *Skeletons, i: u32) void {
    if (i < names.len) s.choose(@fromBackingInt(@intCast(i)));
}

fn take(s: *Skeletons) ?*Order {
    s.lock.lock();
    defer s.lock.unlock();
    if (s.spare.pop()) |x| return x;
    const x = s.a.create(Order) catch return null;
    x.* = .empty;
    return x;
}

fn give(s: *Skeletons, x: *Order) void {
    s.lock.lock();
    defer s.lock.unlock();
    s.spare.append(s.a, x) catch s.free(x);
}

const Drawing = struct {
    w: *World,
    bones: []const W.Bone,
    pose: []const math.Mat4d,
    style: *const W.SkeletonStyle,

    /// Half a box's thickness, in the world.
    thick: f64 = 0,

    fn at(d: *const Drawing, i: usize) Vec3d {
        return d.pose[i].getTranslation();
    }

    /// The nearest drawn parent.
    fn parentOf(d: *const Drawing, i: usize) ?u32 {
        if (d.isHidden(i)) return null;
        var under = i;
        while (d.bones[under].parent.get()) |on| : (under = on) {
            if (on >= under) return null;
            if (!d.isHidden(on)) return on;
        }
        return null;
    }

    fn isHidden(d: *const Drawing, i: usize) bool {
        return std.mem.findScalar(W.PartId, d.style.hidden.slice(), d.bones[i].id) != null;
    }

    fn colorOf(d: *const Drawing, i: usize) u32 {
        for (d.style.picked.slice()) |id| if (id == d.bones[i].id) return d.style.pickedColor;
        return d.style.color;
    }

    /// A joint's radius as an envelope.
    fn around(d: *const Drawing, i: usize) f64 {
        const on = d.parentOf(i) orelse return d.thick;
        return @min(d.thick, d.at(on).distance(d.at(i)) * 0.3);
    }
};

pub fn draw(s: *Skeletons, w: *World, bones: []const W.Bone, pose: []const math.Mat4d, style: W.SkeletonStyle) void {
    const n = @min(bones.len, pose.len);
    var d: Drawing = .{ .w = w, .bones = bones[0..n], .pose = pose[0..n], .style = &style };
    const shape = style.shape.get() orelse s.shape.load(.acquire);
    defer if (style.joints > 0) for (0..n) |i| if (!d.isHidden(i)) w.point(d.at(i), style.joints, d.colorOf(i));
    const order = (if (shape == .line) null else s.take()) orelse {
        for (0..n) |i| if (d.parentOf(i)) |on| w.line(d.at(on), d.at(i), d.colorOf(on), style.thickness);
        return;
    };
    defer s.give(order);
    order.clearRetainingCapacity();
    order.ensureTotalCapacity(s.a, n) catch return;
    var all: f64 = 0;
    var squared: f64 = 0;
    for (0..n) |i| if (d.parentOf(i)) |on| {
        const long = d.at(on).distance(d.at(i));
        if (!(long > 1e-6)) continue;
        all += long;
        squared += long * long;
        order.appendAssumeCapacity(.{ .bone = @intCast(i), .away = w.from.distance(d.at(on).lerp(d.at(i), 0.5)) });
    }
    // Weighted to long bones, however many small ones there are
    if (all > 0) d.thick = squared / all * 0.045;
    std.mem.sortUnstable(@typeInfo(Order.Slice).pointer.child, order.items, {}, struct {
        fn isFarther(_: void, a: @typeInfo(Order.Slice).pointer.child, b: @typeInfo(Order.Slice).pointer.child) bool {
            return if (a.away == b.away) a.bone < b.bone else a.away > b.away;
        }
    }.isFarther);
    for (order.items) |x| {
        const on = d.parentOf(x.bone).?;
        switch (shape) {
            .octahedron => solid(&d, on, x.bone, .octahedron),
            .box => solid(&d, on, x.bone, .box),
            .envelope => envelope(&d, on, x.bone),
            else => {
                const color = d.colorOf(on);
                w.line(d.at(on), d.at(x.bone), darker(color, 0.35), 6);
                w.line(d.at(on), d.at(x.bone), color, 3.5);
            },
        }
    }
}

/// `faces` lists each face's corners in order.
const Solid = struct {
    corners: []const Vec3d,
    faces: []const []const u8,
};

const octahedron_faces = [_][]const u8{ &.{ 0, 1, 2 }, &.{ 0, 2, 3 }, &.{ 0, 3, 4 }, &.{ 0, 4, 1 }, &.{ 5, 1, 2 }, &.{ 5, 2, 3 }, &.{ 5, 3, 4 }, &.{ 5, 4, 1 } };
const box_faces = [_][]const u8{ &.{ 0, 1, 2, 3 }, &.{ 4, 5, 6, 7 }, &.{ 0, 1, 5, 4 }, &.{ 1, 2, 6, 5 }, &.{ 2, 3, 7, 6 }, &.{ 3, 0, 4, 7 } };

fn solid(d: *const Drawing, on: usize, i: usize, shape: enum { octahedron, box }) void {
    const from = d.at(on);
    const to = d.at(i);
    const long = from.distance(to);
    const way = to.sub(from).scale(1 / long);
    const side, const up = across(d.pose[on], way);
    const wide = switch (shape) {
        .octahedron => @min(d.thick * 2, long * 0.1),
        .box => @min(d.thick, long * 0.25),
    };
    var ring: [4]Vec3d = undefined;
    for (&ring, [_][2]f64{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } }) |*x, by| x.* = side.scale(by[0] * wide).add(up.scale(by[1] * wide));
    const color = d.colorOf(on);
    switch (shape) {
        .octahedron => {
            const waist = from.add(way.scale(long * 0.1));
            paint(d, &.{ .corners = &.{ from, waist.add(ring[0]), waist.add(ring[1]), waist.add(ring[2]), waist.add(ring[3]), to }, .faces = &octahedron_faces }, color);
        },
        .box => {
            var corners: [8]Vec3d = undefined;
            for (ring, 0..) |x, k| {
                corners[k] = from.add(x);
                corners[k + 4] = to.add(x);
            }
            paint(d, &.{ .corners = &corners, .faces = &box_faces }, color);
        },
    }
}

/// Two directions at right angles to `way`, turning with the joint.
fn across(joint: math.Mat4d, way: Vec3d) [2]Vec3d {
    var best: Vec3d = if (@abs(way.y) < 0.9) .init(0, 1, 0) else .init(1, 0, 0);
    var least: f64 = 0.99;
    for (0..3) |k| {
        const axis = joint.row(k).xyz();
        const long = axis.length();
        if (!(long > 1e-9)) continue;
        const along = @abs(axis.dot(way)) / long;
        // The first axis square enough, so it doesn't switch as it moves
        if (along >= least) continue;
        least = along;
        best = axis.scale(1 / long);
        if (along < 0.7) break;
    }
    const side = way.cross(best).normalize();
    return .{ side, side.cross(way) };
}

fn paint(d: *const Drawing, x: *const Solid, color: u32) void {
    const w = d.w;
    var seen: [8]Vec2f = undefined;
    var middle: Vec3d = .splat(0);
    for (x.corners, seen[0..x.corners.len]) |at, *to| {
        middle = middle.add(at.scale(1 / @as(f64, @floatFromInt(x.corners.len))));
        // Partly behind the camera
        to.* = w.projected(at) orelse return w.line(x.corners[0], x.corners[x.corners.len - 1], color, d.style.thickness);
    }
    const toward = w.from.sub(middle).normalize();
    for (x.faces) |face| {
        const first = x.corners[face[0]];
        var normal = x.corners[face[1]].sub(first).cross(x.corners[face[2]].sub(first)).normalize();
        if (normal.dot(first.sub(middle)) < 0) normal = normal.scale(-1);
        if (normal.dot(w.from.sub(first)) <= 0) continue;
        var points: [4]Vec2f = undefined;
        for (face, points[0..face.len]) |k, *to| to.* = seen[k];
        w.on.shape(points[0..face.len], darker(color, @floatCast(0.55 + 0.45 * @max(normal.dot(toward), 0))));
        w.on.path(points[0..face.len], darker(color, 0.3), 1, true);
    }
}

/// A round bone, each end as wide as its joint.
fn envelope(d: *const Drawing, on: usize, i: usize) void {
    const w = d.w;
    const color = d.colorOf(on);
    const ends = [_]usize{ on, i };
    var at: [2]Vec2f = undefined;
    var wide: [2]f32 = undefined;
    for (ends, &at, &wide) |k, *to, *r| {
        to.* = w.projected(d.at(k)) orelse return w.line(d.at(on), d.at(i), color, d.style.thickness);
        const edge = w.projected(d.at(k).add(w.right.scale(d.around(k)))) orelse to.*;
        r.* = @max(edge.distance(to.*), 1);
    }
    var points: [2 * (round + 1)]Vec2f = undefined;
    const outline = hull(&points, at, wide);
    w.on.shape(outline, darker(color, 0.8));
    w.on.path(outline, darker(color, 0.3), 1, true);
}

/// Segments in each end's arc.
const round = 12;

/// The outline of both circles, or only the bigger if the other is inside it.
fn hull(points: *[2 * (round + 1)]Vec2f, at: [2]Vec2f, wide: [2]f32) []const Vec2f {
    const between = at[1].sub(at[0]);
    const long = between.length();
    if (long <= @abs(wide[0] - wide[1]) + 1e-3) {
        const big: usize = if (wide[0] > wide[1]) 0 else 1;
        const all = points[0 .. 2 * round];
        for (all, 0..) |*to, k| to.* = around(at[big], wide[big], std.math.tau * @as(f32, @floatFromInt(k)) / (2 * round));
        return all;
    }
    const way = std.math.atan2(between.y, between.x);
    // Angle from the line between them to a shared tangent
    const lean = std.math.acos((wide[0] - wide[1]) / long);
    for (0..round + 1) |k| {
        const t = @as(f32, @floatFromInt(k)) / round;
        points[k] = around(at[0], wide[0], way + lean + t * (std.math.tau - 2 * lean));
        points[round + 1 + k] = around(at[1], wide[1], way - lean + t * 2 * lean);
    }
    return points;
}

fn around(at: Vec2f, wide: f32, angle: f32) Vec2f {
    return .{ .x = at.x + @cos(angle) * wide, .y = at.y + @sin(angle) * wide };
}

/// `0xRRGGBBAA`. Keeps the alpha.
fn darker(color: u32, by: f32) u32 {
    var out = color & 0xFF;
    for ([_]u5{ 8, 16, 24 }) |shift| out |= @as(u32, @trunc(@as(f32, @floatFromInt((color >> shift) & 0xFF)) * by)) << shift;
    return out;
}

const tests = struct {
    const testing = std.testing;

    test "a round bone goes around both its ends" {
        var points: [2 * (round + 1)]Vec2f = undefined;
        const at = [2]Vec2f{ .{ .x = 10, .y = 10 }, .{ .x = 50, .y = 30 } };
        const wide = [2]f32{ 8, 3 };
        for (hull(&points, at, wide)) |p| {
            const off = [2]f32{ p.distance(at[0]) - wide[0], p.distance(at[1]) - wide[1] };
            // On the edge of one, and inside neither
            try testing.expect(@min(off[0], off[1]) > -1e-2 and @min(@abs(off[0]), @abs(off[1])) < 1e-2);
        }
        // One end hides the other
        for (hull(&points, .{ at[0], at[0].add(.{ .x = 2, .y = 0 }) }, wide)) |p| try testing.expectApproxEqAbs(8, p.distance(at[0]), 1e-2);
    }

    test "a bone's sides are square to it, whichever way its joint's turned" {
        const way = Vec3d.init(1, 2, -3).normalize();
        for ([_]math.Mat4d{ .identity, .translation(.init(4, 5, 6)), std.mem.zeroes(math.Mat4d) }) |joint| {
            const side, const up = across(joint, way);
            try testing.expectApproxEqAbs(0, side.dot(way), 1e-9);
            try testing.expectApproxEqAbs(0, up.dot(way), 1e-9);
            try testing.expectApproxEqAbs(0, up.dot(side), 1e-9);
            try testing.expectApproxEqAbs(1, side.length(), 1e-9);
        }
    }

    test "a darker colour is as see-through" {
        try testing.expectEqual(0x7F401080, darker(0xFF802080, 0.5));
    }
};

test {
    _ = tests;
}
