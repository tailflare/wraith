//! Positions, sizes and rotations of several things, as a `numbers` for each axis. Rotation angles stay as typed while the rotation is the same, as many angles give the same one.

const std = @import("std");
const math = @import("lib_math");
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const Builder = @import("Builder.zig");
const Tree = @import("Tree.zig");
const Quatd = math.Quatd;
const Vec3d = math.Vec3d;

/// `T` is a `Vec3d` or a `Quatd`. `changed` is the tree's already.
pub fn add(v: *Builder, comptime T: type, values: []const T, range: Ui.Range, changed: Changed(T)) error{OutOfMemory}!void {
    const a = v.t.arena.allocator();
    const as = v.next;
    if (as.grow == 0 and as.width == 0) v.next.grow = 1;
    v.next.spacing = 4;
    const n = v.add(.row) orelse return;
    const in = try v.t.place(n);
    const x = try a.create(Axes(T));
    x.* = .{ .from = v.t.from, .id = n.id, .all = try a.alloc(Vec3d, values.len), .to = try a.alloc(T, values.len), .changed = changed };
    const set: []const Vec3d = if (T == Quatd) v.t.from.turned.get(n.id) orelse &.{} else &.{};
    for (x.all, values, 0..) |*to, value, i| to.* = if (T == Vec3d) value else if (i < set.len and isSame(turnOf(set[i]), value)) set[i] else anglesOf(value);
    const one = try a.alloc(f64, values.len);
    inline for (.{ "x", "y", "z" }, .{ "X", "Y", "Z" }, .{ Ui.Tone.danger, Ui.Tone.success, Ui.Tone.main }) |axis, label, tone| {
        for (one, x.all) |*to, all| to.* = @field(all, axis);
        in.next = .{ .id = 0, .what = .gap, .grow = 1, .tone = tone, .enabled = as.enabled, .tip = as.tip, .size = as.size };
        in.numbers(label, @as([]const f64, one), range, .init(x, Axes(T).set(axis)));
    }
}

pub fn Changed(comptime T: type) type {
    return if (T == Vec3d) Tree.Given("vectors", 3) else Tree.Given("rotations", 2);
}

fn Axes(comptime T: type) type {
    return struct {
        const Self = @This();

        from: *Tree.Maker,
        id: Tree.Id,
        all: []Vec3d,
        to: []T,
        changed: Changed(T),

        fn set(comptime axis: []const u8) fn (*Self, []const f64) void {
            return struct {
                fn run(x: *Self, to: []const f64) void {
                    for (x.all, x.to, to) |*all, *one, value| {
                        @field(all, axis) = value;
                        one.* = if (T == Vec3d) all.* else turnOf(all.*);
                    }
                    if (T == Quatd) x.from.turn(x.id, x.all);
                    if (x.changed.table != null) x.changed.call(.{@as([]const T, x.to)});
                }
            }.run;
        }
    };
}

/// In degrees around X, then Y, then Z, rounded to its precision.
fn anglesOf(q: Quatd) Vec3d {
    var out = q.angles();
    inline for (.{ "x", "y", "z" }) |axis| @field(out, axis) = @round(std.math.radiansToDegrees(@field(out, axis)) * 1000) / 1000 + 0;
    return out;
}

fn turnOf(degrees: Vec3d) Quatd {
    var out = degrees;
    inline for (.{ "x", "y", "z" }) |axis| @field(out, axis) = std.math.degreesToRadians(@mod(@field(out, axis) + 180, 360) - 180);
    return .fromAngles(out);
}

fn isSame(one: Quatd, other: Quatd) bool {
    return one.approxEql(other, 1e-5) or one.approxEql(.init(-other.x, -other.y, -other.z, -other.w), 1e-5);
}

const tests = struct {
    test "a turn's the one it was set as, past where the same one has other angles" {
        for ([_]Vec3d{ .init(120, 0, 0), .init(10, -200, 30), .zero }) |angles| {
            const q = turnOf(angles);
            const back = turnOf(anglesOf(q));
            try std.testing.expect(q.approxEql(back, 1e-4) or q.approxEql(.init(-back.x, -back.y, -back.z, -back.w), 1e-4));
        }
    }
};

test {
    _ = tests;
}
