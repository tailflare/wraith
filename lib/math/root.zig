//! Vectors, rotations and matrices in f32 and f64, reflected by Skry. `Mat4` is for row vectors: `a.mul(b)` is `a`, then `b`. Angles are radians.

const std = @import("std");

const pi = std.math.pi;

/// Into -pi to pi, for the shortest turn.
pub fn wrapAngle(radians: anytype) @TypeOf(radians) {
    const whole = 2 * pi;
    return radians - whole * @floor((radians + pi) / whole);
}

pub const epsilon = 1e-5;

/// Which way z points.
pub const Hand = enum {
    /// As Direct3D: x right, y up, z into the screen.
    left,

    /// As OpenGL: x right, y up, z out of the screen.
    right,
};

fn Ops(comptime Self: type, comptime n: comptime_int, comptime T: type) type {
    return struct {
        pub const V = @Vector(n, T);

        pub fn vec(self: Self) V {
            return @as(*const [n]T, @ptrCast(&self)).*;
        }

        pub fn from(v: V) Self {
            var out: Self = undefined;
            @as(*[n]T, @ptrCast(&out)).* = v;
            return out;
        }

        pub fn splat(x: T) Self {
            return from(@splat(x));
        }

        pub fn add(a: Self, b: Self) Self {
            return from(a.vec() + b.vec());
        }

        pub fn sub(a: Self, b: Self) Self {
            return from(a.vec() - b.vec());
        }

        /// By component.
        pub fn mul(a: Self, b: Self) Self {
            return from(a.vec() * b.vec());
        }

        pub fn scale(a: Self, s: T) Self {
            return from(a.vec() * @as(V, @splat(s)));
        }

        pub fn neg(a: Self) Self {
            return from(-a.vec());
        }

        pub fn dot(a: Self, b: Self) T {
            return @reduce(.Add, a.vec() * b.vec());
        }

        pub fn lengthSq(a: Self) T {
            return a.dot(a);
        }

        pub fn length(a: Self) T {
            return @sqrt(a.lengthSq());
        }

        /// Zero stays zero.
        pub fn normalize(a: Self) Self {
            const l = a.length();
            return if (l > 0) a.scale(1 / l) else a;
        }

        pub fn distance(a: Self, b: Self) T {
            return a.sub(b).length();
        }

        pub fn lerp(a: Self, b: Self, t: T) Self {
            return a.add(b.sub(a).scale(t));
        }

        pub fn min(a: Self, b: Self) Self {
            return from(@min(a.vec(), b.vec()));
        }

        pub fn max(a: Self, b: Self) Self {
            return from(@max(a.vec(), b.vec()));
        }

        pub fn approxEql(a: Self, b: Self, tolerance: T) bool {
            return @reduce(.And, @abs(a.vec() - b.vec()) <= @as(V, @splat(tolerance)));
        }

        /// To another precision, like `Vec3f` to `Vec3d`.
        pub fn cast(a: Self, comptime U: type) Self.Of(U) {
            return Self.Of(U).from(@floatCast(a.vec()));
        }
    };
}

/// In whole pixels.
pub const Size = extern struct { width: u32 = 0, height: u32 = 0 };

/// In whole pixels.
pub const Point = extern struct { x: i32 = 0, y: i32 = 0 };

/// In whole pixels, from its top left.
pub const Rect = extern struct { x: i32 = 0, y: i32 = 0, width: u32 = 0, height: u32 = 0 };

pub fn Vec2(comptime T: type) type {
    return extern struct {
        x: T = 0,
        y: T = 0,

        const Self = @This();
        pub const Of = Vec2;
        const O = Ops(Self, 2, T);
        pub const vec = O.vec;
        pub const from = O.from;
        pub const splat = O.splat;
        pub const add = O.add;
        pub const sub = O.sub;
        pub const mul = O.mul;
        pub const scale = O.scale;
        pub const neg = O.neg;
        pub const dot = O.dot;
        pub const lengthSq = O.lengthSq;
        pub const length = O.length;
        pub const normalize = O.normalize;
        pub const distance = O.distance;
        pub const lerp = O.lerp;
        pub const min = O.min;
        pub const max = O.max;
        pub const approxEql = O.approxEql;
        pub const cast = O.cast;

        pub const zero: Self = .{};
        pub const one: Self = .{ .x = 1, .y = 1 };

        pub fn init(x: T, y: T) Self {
            return .{ .x = x, .y = y };
        }

        /// From the x axis toward y.
        pub fn angle(a: Self) T {
            return std.math.atan2(a.y, a.x);
        }

        /// Distance to the segment `a` to `b`.
        pub fn toLine(at: Self, a: Self, b: Self) T {
            const along = b.sub(a);
            const square = along.lengthSq();
            const t = if (square > 0) std.math.clamp(at.sub(a).dot(along) / square, 0, 1) else 0;
            return at.distance(a.lerp(b, t));
        }
    };
}

pub fn Vec3(comptime T: type) type {
    return extern struct {
        x: T = 0,
        y: T = 0,
        z: T = 0,

        const Self = @This();
        pub const Of = Vec3;
        const O = Ops(Self, 3, T);
        pub const vec = O.vec;
        pub const from = O.from;
        pub const splat = O.splat;
        pub const add = O.add;
        pub const sub = O.sub;
        pub const mul = O.mul;
        pub const scale = O.scale;
        pub const neg = O.neg;
        pub const dot = O.dot;
        pub const lengthSq = O.lengthSq;
        pub const length = O.length;
        pub const normalize = O.normalize;
        pub const distance = O.distance;
        pub const lerp = O.lerp;
        pub const min = O.min;
        pub const max = O.max;
        pub const approxEql = O.approxEql;
        pub const cast = O.cast;

        pub const zero: Self = .{};
        pub const one: Self = .{ .x = 1, .y = 1, .z = 1 };
        pub const unit_x: Self = .{ .x = 1 };
        pub const unit_y: Self = .{ .y = 1 };
        pub const unit_z: Self = .{ .z = 1 };

        pub fn init(x: T, y: T, z: T) Self {
            return .{ .x = x, .y = y, .z = z };
        }

        pub fn cross(a: Self, b: Self) Self {
            return .{ .x = a.y * b.z - a.z * b.y, .y = a.z * b.x - a.x * b.z, .z = a.x * b.y - a.y * b.x };
        }

        pub fn withW(a: Self, w: T) Vec4(T) {
            return .{ .x = a.x, .y = a.y, .z = a.z, .w = w };
        }
    };
}

pub fn Vec4(comptime T: type) type {
    return extern struct {
        x: T = 0,
        y: T = 0,
        z: T = 0,
        w: T = 0,

        const Self = @This();
        pub const Of = Vec4;
        const O = Ops(Self, 4, T);
        pub const vec = O.vec;
        pub const from = O.from;
        pub const splat = O.splat;
        pub const add = O.add;
        pub const sub = O.sub;
        pub const mul = O.mul;
        pub const scale = O.scale;
        pub const neg = O.neg;
        pub const dot = O.dot;
        pub const lengthSq = O.lengthSq;
        pub const length = O.length;
        pub const normalize = O.normalize;
        pub const distance = O.distance;
        pub const lerp = O.lerp;
        pub const min = O.min;
        pub const max = O.max;
        pub const approxEql = O.approxEql;
        pub const cast = O.cast;

        pub const zero: Self = .{};

        pub fn init(x: T, y: T, z: T, w: T) Self {
            return .{ .x = x, .y = y, .z = z, .w = w };
        }

        pub fn xyz(a: Self) Vec3(T) {
            return .{ .x = a.x, .y = a.y, .z = a.z };
        }
    };
}

pub const Vec2f = Vec2(f32);
pub const Vec3f = Vec3(f32);
pub const Vec4f = Vec4(f32);

/// For positions in large worlds.
pub const Vec3d = Vec3(f64);

/// A rotation. `w` is the real part.
pub fn Quat(comptime T: type) type {
    return extern struct {
        x: T = 0,
        y: T = 0,
        z: T = 0,
        w: T = 1,

        pub const identity: Self = .{};

        pub fn init(x: T, y: T, z: T, w: T) Self {
            return .{ .x = x, .y = y, .z = z, .w = w };
        }

        fn v4(q: Self) Vec4(T) {
            return .{ .x = q.x, .y = q.y, .z = q.z, .w = q.w };
        }

        fn of(v: Vec4(T)) Self {
            return .{ .x = v.x, .y = v.y, .z = v.z, .w = v.w };
        }

        /// Rotates `radians` around `axis`, by the right hand rule.
        pub fn fromAxisAngle(axis: Vec3(T), radians: T) Self {
            const a = axis.normalize().scale(@sin(radians / 2));
            return .{ .x = a.x, .y = a.y, .z = a.z, .w = @cos(radians / 2) };
        }

        /// `by.z` around z, then `by.x` around x, then `by.y` around y, in radians.
        pub fn fromAngles(by: Vec3(T)) Self {
            return fromAxisAngle(.unit_z, by.z).mul(fromAxisAngle(.unit_x, by.x)).mul(fromAxisAngle(.unit_y, by.y));
        }

        /// Reverses `fromAngles`. Must be unit length.
        pub fn angles(q: Self) Vec3(T) {
            const ahead = q.rotate(.unit_z);
            const x = -std.math.asin(std.math.clamp(ahead.y, -1, 1));
            // Straight up or down, yaw and roll are one turn
            const y = if (@abs(ahead.y) > 1 - epsilon) 0 else std.math.atan2(ahead.x, ahead.z);
            const z = q.mul(fromAxisAngle(.unit_y, -y)).mul(fromAxisAngle(.unit_x, -x));
            return .{ .x = x, .y = y, .z = wrapAngle(2 * std.math.atan2(z.z, z.w)) };
        }

        /// The shortest turn from one direction to another.
        pub fn between(from_dir: Vec3(T), to_dir: Vec3(T)) Self {
            const a = from_dir.normalize();
            const b = to_dir.normalize();
            const d = a.dot(b);
            if (d < -1 + epsilon) {
                // Opposite, so any perpendicular axis will do
                var axis = Vec3(T).unit_x.cross(a);
                if (axis.lengthSq() < epsilon) axis = Vec3(T).unit_y.cross(a);
                return fromAxisAngle(axis, pi);
            }
            const c = a.cross(b);
            return (Self{ .x = c.x, .y = c.y, .z = c.z, .w = 1 + d }).normalize();
        }

        /// `a`, then `b`.
        pub fn mul(a: Self, b: Self) Self {
            return .{
                .w = b.w * a.w - b.x * a.x - b.y * a.y - b.z * a.z,
                .x = b.w * a.x + b.x * a.w + b.y * a.z - b.z * a.y,
                .y = b.w * a.y - b.x * a.z + b.y * a.w + b.z * a.x,
                .z = b.w * a.z + b.x * a.y - b.y * a.x + b.z * a.w,
            };
        }

        pub fn conjugate(q: Self) Self {
            return .{ .x = -q.x, .y = -q.y, .z = -q.z, .w = q.w };
        }

        /// The opposite rotation. Must be unit length.
        pub const inverse = conjugate;

        pub fn dot(a: Self, b: Self) T {
            return a.v4().dot(b.v4());
        }

        pub fn length(q: Self) T {
            return q.v4().length();
        }

        pub fn normalize(q: Self) Self {
            return of(q.v4().normalize());
        }

        pub fn rotate(q: Self, v: Vec3(T)) Vec3(T) {
            const u: Vec3(T) = .{ .x = q.x, .y = q.y, .z = q.z };
            const t = u.cross(v).scale(2);
            return v.add(t.scale(q.w)).add(u.cross(t));
        }

        /// Takes the short way round.
        pub fn slerp(a: Self, b_in: Self, t: T) Self {
            var b = b_in;
            var d = a.dot(b);
            if (d < 0) {
                b = of(b.v4().neg());
                d = -d;
            }
            // Nearly equal, where slerp divides by almost zero
            if (d > 1 - epsilon) return of(a.v4().lerp(b.v4(), t)).normalize();
            const theta = std.math.acos(d);
            const s = @sin(theta);
            return of(a.v4().scale(@sin((1 - t) * theta) / s).add(b.v4().scale(@sin(t * theta) / s)));
        }

        pub fn approxEql(a: Self, b: Self, tolerance: T) bool {
            return a.v4().approxEql(b.v4(), tolerance);
        }

        pub fn cast(q: Self, comptime U: type) Quat(U) {
            return .{ .x = @floatCast(q.x), .y = @floatCast(q.y), .z = @floatCast(q.z), .w = @floatCast(q.w) };
        }

        pub fn toMat4(q: Self) Mat4(T) {
            const x, const y, const z, const w = .{ q.x, q.y, q.z, q.w };
            return .{ .m = .{
                1 - 2 * (y * y + z * z), 2 * (x * y + w * z),     2 * (x * z - w * y),     0,
                2 * (x * y - w * z),     1 - 2 * (x * x + z * z), 2 * (y * z + w * x),     0,
                2 * (x * z + w * y),     2 * (y * z - w * x),     1 - 2 * (x * x + y * y), 0,
                0,                       0,                       0,                       1,
            } };
        }

        const Self = @This();
    };
}

/// Row-major for row vectors, `m[row * 4 + column]`, with the translation in the last row.
pub fn Mat4(comptime T: type) type {
    return extern struct {
        m: [16]T = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },

        pub const identity: Self = .{};

        pub fn fromRows(r0: Vec4(T), r1: Vec4(T), r2: Vec4(T), r3: Vec4(T)) Self {
            var out: Self = undefined;
            for ([_]Vec4(T){ r0, r1, r2, r3 }, 0..) |r, i| out.m[i * 4 ..][0..4].* = .{ r.x, r.y, r.z, r.w };
            return out;
        }

        pub fn at(self: Self, r: usize, c: usize) T {
            return self.m[r * 4 + c];
        }

        pub fn row(self: Self, r: usize) Vec4(T) {
            return .{ .x = self.m[r * 4], .y = self.m[r * 4 + 1], .z = self.m[r * 4 + 2], .w = self.m[r * 4 + 3] };
        }

        /// `a`, then `b`.
        pub fn mul(a: Self, b: Self) Self {
            const Row = @Vector(4, T);
            var out: Self = undefined;
            // By row for speed, as poses do thousands a frame
            inline for (0..4) |r| {
                var sum = @as(Row, @splat(a.m[r * 4])) * @as(Row, b.m[0..4].*);
                inline for (1..4) |k| sum += @as(Row, @splat(a.m[r * 4 + k])) * @as(Row, b.m[k * 4 ..][0..4].*);
                out.m[r * 4 ..][0..4].* = sum;
            }
            return out;
        }

        pub fn transpose(a: Self) Self {
            var out: Self = undefined;
            for (0..4) |r| for (0..4) |c| {
                out.m[c * 4 + r] = a.at(r, c);
            }
            return out;
        }

        pub fn translation(v: Vec3(T)) Self {
            var out: Self = .identity;
            out.m[12..15].* = .{ v.x, v.y, v.z };
            return out;
        }

        pub fn scaling(v: Vec3(T)) Self {
            var out: Self = .identity;
            out.m[0] = v.x;
            out.m[5] = v.y;
            out.m[10] = v.z;
            return out;
        }

        /// Scale, then rotation, then position.
        pub fn transform(position: Vec3(T), turn: Quat(T), size: Vec3(T)) Self {
            var out = turn.toMat4();
            for ([_]T{ size.x, size.y, size.z }, 0..) |by, r| {
                for (out.m[r * 4 ..][0..3]) |*x| x.* *= by;
            }
            out.m[12..15].* = .{ position.x, position.y, position.z };
            return out;
        }

        pub fn getTranslation(a: Self) Vec3(T) {
            return a.row(3).xyz();
        }

        pub fn scale(a: Self) Vec3(T) {
            return .init(a.row(0).xyz().length(), a.row(1).xyz().length(), a.row(2).xyz().length());
        }

        /// From the top left 3x3, ignoring scale.
        pub fn rotation(a: Self) Quat(T) {
            // Rows are the transformed axes
            const r = [3]Vec3(T){ a.row(0).xyz().normalize(), a.row(1).xyz().normalize(), a.row(2).xyz().normalize() };
            const trace = r[0].x + r[1].y + r[2].z;
            var q: Quat(T) = undefined;
            if (trace > 0) {
                const s = @sqrt(trace + 1) * 2;
                q = .{ .w = 0.25 * s, .x = (r[1].z - r[2].y) / s, .y = (r[2].x - r[0].z) / s, .z = (r[0].y - r[1].x) / s };
            } else if (r[0].x > r[1].y and r[0].x > r[2].z) {
                const s = @sqrt(1 + r[0].x - r[1].y - r[2].z) * 2;
                q = .{ .w = (r[1].z - r[2].y) / s, .x = 0.25 * s, .y = (r[1].x + r[0].y) / s, .z = (r[2].x + r[0].z) / s };
            } else if (r[1].y > r[2].z) {
                const s = @sqrt(1 + r[1].y - r[0].x - r[2].z) * 2;
                q = .{ .w = (r[2].x - r[0].z) / s, .x = (r[1].x + r[0].y) / s, .y = 0.25 * s, .z = (r[2].y + r[1].z) / s };
            } else {
                const s = @sqrt(1 + r[2].z - r[0].x - r[1].y) * 2;
                q = .{ .w = (r[0].y - r[1].x) / s, .x = (r[2].x + r[0].z) / s, .y = (r[2].y + r[1].z) / s, .z = 0.25 * s };
            }
            return q.normalize();
        }

        /// `p * m`, divided by w for projections.
        pub fn transformPoint(a: Self, p: Vec3(T)) Vec3(T) {
            const v = a.transformVec4(p.withW(1));
            return if (v.w != 0 and v.w != 1) v.xyz().scale(1 / v.w) else v.xyz();
        }

        /// Ignores translation.
        pub fn transformDir(a: Self, d: Vec3(T)) Vec3(T) {
            return a.transformVec4(d.withW(0)).xyz();
        }

        pub fn transformVec4(a: Self, v: Vec4(T)) Vec4(T) {
            var out: [4]T = undefined;
            for (0..4) |c| out[c] = v.x * a.at(0, c) + v.y * a.at(1, c) + v.z * a.at(2, c) + v.w * a.at(3, c);
            return .{ .x = out[0], .y = out[1], .z = out[2], .w = out[3] };
        }

        pub fn inverse(a: Self) ?Self {
            const m = a.m;
            var inv: [16]T = undefined;
            inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
            inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
            inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
            inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
            inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
            inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
            inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
            inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
            inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
            inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
            inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
            inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
            inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
            inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
            inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
            inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
            const det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
            if (@abs(det) < 1e-12) return null;
            var out: Self = undefined;
            for (inv, 0..) |x, i| out.m[i] = x / det;
            return out;
        }

        pub fn lookAt(eye: Vec3(T), target: Vec3(T), up: Vec3(T), hand: Hand) Self {
            return lookTo(eye, target.sub(eye), up, hand);
        }

        /// A view from `eye` along `toward`. Precise far from the origin.
        pub fn lookTo(eye: Vec3(T), toward_raw: Vec3(T), up: Vec3(T), hand: Hand) Self {
            // Where it looks is +z for left-handed views and -z for right-handed ones
            const toward = toward_raw.normalize();
            const z = if (hand == .left) toward else toward.neg();
            const x = up.cross(z).normalize();
            const y = z.cross(x);
            return fromRows(
                .{ .x = x.x, .y = y.x, .z = z.x },
                .{ .x = x.y, .y = y.y, .z = z.y },
                .{ .x = x.z, .y = y.z, .z = z.z },
                .{ .x = -x.dot(eye), .y = -y.dot(eye), .z = -z.dot(eye), .w = 1 },
            );
        }

        /// Depth 0 at `near` to 1 at `far`. `fov_y` is the full vertical angle.
        pub fn perspective(fov_y: T, aspect: T, near: T, far: T, hand: Hand) Self {
            const y = 1 / @tan(fov_y / 2);
            const x = y / aspect;
            const range = far / (far - near);
            const s: T = if (hand == .left) 1 else -1;
            return fromRows(
                .{ .x = x },
                .{ .y = y },
                .{ .z = range * s, .w = s },
                .{ .z = -range * near },
            );
        }

        /// `width` by `height` of the world. Depth 0 at `near` to 1 at `far`.
        pub fn orthographic(width: T, height: T, near: T, far: T, hand: Hand) Self {
            const range = 1 / (far - near);
            return fromRows(
                .{ .x = 2 / width },
                .{ .y = 2 / height },
                .{ .z = if (hand == .left) range else -range },
                .{ .z = -range * near, .w = 1 },
            );
        }

        pub fn approxEql(a: Self, b: Self, tolerance: T) bool {
            for (a.m, b.m) |x, y| if (@abs(x - y) > tolerance) return false;
            return true;
        }

        pub fn cast(a: Self, comptime U: type) Mat4(U) {
            var out: Mat4(U) = undefined;
            for (&out.m, a.m) |*o, x| o.* = @floatCast(x);
            return out;
        }

        const Self = @This();
    };
}

/// Linear, so 0.5 is half the light. Can be over 1.
pub const Color = extern struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,

    pub const white: Color = .{ .r = 1, .g = 1, .b = 1 };

    /// From sRGB, as hex colours are.
    pub fn fromSrgb(r: f32, g: f32, b: f32) Color {
        return .{ .r = linear(r), .g = linear(g), .b = linear(b) };
    }

    pub fn toSrgb(x: Color) [3]f32 {
        return .{ curved(x.r), curved(x.g), curved(x.b) };
    }

    fn linear(x: f32) f32 {
        return if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
    }

    fn curved(x: f32) f32 {
        return if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
    }
};

pub const Quatf = Quat(f32);
pub const Quatd = Quat(f64);
pub const Mat4f = Mat4(f32);
pub const Mat4d = Mat4(f64);
pub const Vec2d = Vec2(f64);
pub const Vec4d = Vec4(f64);

const tests = struct {
    const testing = std.testing;

    test "a colour as screens have it" {
        const grey: Color = .fromSrgb(0.5, 0, 1);
        try testing.expectApproxEqAbs(0.214, grey.r, 1e-3);
        for (grey.toSrgb(), [3]f32{ 0.5, 0, 1 }) |x, want| try testing.expectApproxEqAbs(want, x, 1e-4);
    }

    fn expectVec(want: Vec3f, got: Vec3f) !void {
        if (!want.approxEql(got, 1e-4)) {
            std.debug.print("want {any}, got {any}\n", .{ want, got });
            return error.TestUnexpectedResult;
        }
    }

    test "vectors" {
        const a: Vec3f = .init(1, 2, 3);
        try expectVec(.init(5, 7, 9), a.add(.init(4, 5, 6)));
        try testing.expectEqual(32, a.dot(.init(4, 5, 6)));
        try expectVec(.unit_z, Vec3f.unit_x.cross(.unit_y));
        try testing.expectApproxEqAbs(1, a.normalize().length(), 1e-6);
        try expectVec(.zero, Vec3f.zero.normalize());
        try expectVec(.init(2.5, 3.5, 4.5), a.lerp(.init(4, 5, 6), 0.5));
        try testing.expectEqual(5, Vec2f.init(3, 4).length());
        try testing.expect(Vec4f.init(1, 2, 3, 4).approxEql(.from(.{ 1, 2, 3, 4 }), 0));
        try testing.expectEqual(2, Vec2f.init(5, 2).toLine(.zero, .init(10, 0)));
        try testing.expectEqual(5, Vec2f.init(13, 4).toLine(.zero, .init(10, 0)));
        try testing.expectEqual(5, Vec2f.init(3, 4).toLine(.zero, .zero));
    }

    test "angles" {
        try testing.expectApproxEqAbs(-pi / 2.0, wrapAngle(@as(f32, 3 * pi / 2.0)), 1e-5);
        try testing.expectApproxEqAbs(0.5, wrapAngle(@as(f64, 0.5 + 4 * pi)), 1e-9);
    }

    test "quaternions turn the way the right hand curls" {
        const quarter = Quatf.fromAxisAngle(.unit_y, pi / 2.0);
        // Around y, x goes to -z
        try expectVec(.init(0, 0, -1), quarter.rotate(.unit_x));
        const turned_x = Quatf.fromAxisAngle(.unit_x, pi / 2.0);
        try expectVec(turned_x.rotate(quarter.rotate(.unit_z)), quarter.mul(turned_x).rotate(.unit_z));
        try expectVec(.unit_x, quarter.inverse().rotate(quarter.rotate(.unit_x)));
        try expectVec(.init(0, 0, -1), Quatf.between(.unit_x, .init(0, 0, -1)).rotate(.unit_x));
        try expectVec(.init(-1, 0, 0), Quatf.between(.unit_x, .init(-1, 0, 0)).rotate(.unit_x));
        const half = Quatf.identity.slerp(quarter, 0.5);
        try testing.expect(half.approxEql(.fromAxisAngle(.unit_y, pi / 4.0), 1e-5));
    }

    test "a rotation's angles make it again" {
        for ([_]Vec3f{ .{}, .{ .x = 0.5, .y = -1, .z = 2 }, .{ .x = -1.2, .y = 3, .z = -3 }, .{ .x = pi / 2.0, .z = 1 }, .{ .x = -pi / 2.0, .y = 1 } }) |by| {
            const q: Quatf = .fromAngles(by);
            try std.testing.expect(@abs(q.dot(.fromAngles(q.angles()))) > 0.9999);
        }
        try std.testing.expect(Quatf.fromAngles(.{ .y = pi / 2.0 }).rotate(.unit_z).approxEql(.unit_x, 1e-5));
        try std.testing.expect(Quatf.fromAngles(.{ .x = 0.5, .y = -1, .z = 2 }).angles().approxEql(.{ .x = 0.5, .y = -1, .z = 2 }, 1e-4));
    }

    test "matrices and quaternions agree" {
        const q = Quatf.fromAxisAngle(Vec3f.init(1, 2, 3).normalize(), 0.7);
        const m = q.toMat4();
        for ([_]Vec3f{ .unit_x, .unit_y, .unit_z, .init(1, -2, 0.5) }) |v| try expectVec(q.rotate(v), m.transformDir(v));
        const back = m.rotation();
        try testing.expect(back.approxEql(q, 1e-5) or back.approxEql(.init(-q.x, -q.y, -q.z, -q.w), 1e-5));

        const t = Mat4f.transform(.init(1, 2, 3), q, .init(2, 2, 2));
        try expectVec(q.rotate(.init(2, 0, 0)).add(.init(1, 2, 3)), t.transformPoint(.unit_x));
        try expectVec(.init(1, 2, 3), t.getTranslation());
        try testing.expect(t.mul(t.inverse().?).approxEql(.identity, 1e-5));
        try testing.expectEqual(null, Mat4f.scaling(.zero).inverse());
        try testing.expect(t.transpose().transpose().approxEql(t, 0));
    }

    test "a transform scales, turns, then moves, and a product does one, then the other" {
        const turn: Quatd = .fromAxisAngle(Vec3d.init(1, 2, 3).normalize(), 0.7);
        const first: Mat4d = .transform(.init(4, 5, 6), turn, .init(1, 2, 3));
        const then: Mat4d = .transform(.init(-1, 0, 2), turn.conjugate(), .init(2, 1, 0.5));
        for ([_]Vec3d{ .zero, .unit_x, .unit_y, .init(1, -2, 0.5) }) |v| {
            try testing.expect(first.transformPoint(v).approxEql(turn.rotate(v.mul(.init(1, 2, 3))).add(.init(4, 5, 6)), 1e-12));
            try testing.expect(first.mul(then).transformPoint(v).approxEql(then.transformPoint(first.transformPoint(v)), 1e-12));
        }
    }

    test "views and projections" {
        for ([_]Hand{ .left, .right }) |hand| {
            const view = Mat4f.lookAt(.init(0, 0, -5), .zero, .unit_y, hand);
            const ahead = view.transformPoint(.zero);
            try testing.expectApproxEqAbs(@as(f32, if (hand == .left) 5 else -5), ahead.z, 1e-5);
            try testing.expectApproxEqAbs(0, ahead.x, 1e-5);
            const proj = Mat4f.perspective(std.math.degreesToRadians(60), 16.0 / 9.0, 0.1, 100, hand);
            const near = proj.transformPoint(.init(0, 0, if (hand == .left) 0.1 else -0.1));
            const far = proj.transformPoint(.init(0, 0, if (hand == .left) 100 else -100));
            try testing.expectApproxEqAbs(0, near.z, 1e-4);
            try testing.expectApproxEqAbs(1, far.z, 1e-4);
        }
    }

    test "an orthographic projection fits its size, whatever the depth" {
        const m = Mat4f.orthographic(200, 100, 10, 110, .left);
        try std.testing.expect(m.transformPoint(.init(100, -50, 10)).approxEql(.init(1, -1, 0), 1e-5));
        try std.testing.expect(m.transformPoint(.init(100, 50, 110)).approxEql(.init(1, 1, 1), 1e-5));
        try std.testing.expect(Mat4f.orthographic(200, 100, 10, 110, .right).transformPoint(.init(0, 0, -110)).approxEql(.init(0, 0, 1), 1e-5));
    }

    test "doubles and their casts" {
        const far: Vec3d = .init(123456789.25, -0.5, 1e-3);
        try testing.expectEqual(@as(f64, 123456789.25), far.add(.zero).x);
        const near = Vec3f.init(1.5, -2, 3).cast(f64);
        try testing.expectEqual(Vec3d.init(1.5, -2, 3), near);
        try testing.expectEqual(Vec3f.init(1.5, -2, 3), near.cast(f32));
        const turn = Quatd.fromAxisAngle(.unit_y, pi / 2.0);
        const m = Mat4d.transform(far, turn, .one);
        try testing.expectEqual(far, m.getTranslation());
        try testing.expect(turn.toMat4().cast(f32).approxEql(turn.cast(f32).toMat4(), 1e-6));
    }
};

test {
    _ = tests;
}
