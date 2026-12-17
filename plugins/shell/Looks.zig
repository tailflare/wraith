//! How `Wraith.Math`'s types are shown: vectors side by side, rotations as angles and matrices as a grid.

const std = @import("std");
const math = @import("wraith_math").Wraith.Math;
const Pool = @import("lib_memory").Pool;
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Looks = @This();

vec2s: Numbers(math.Vec2, Axes),
vec3s: Whole(math.Vec3),
vec4s: Numbers(math.Vec4, Axes),
quats: Whole(math.Quat),
mat4s: Numbers(math.Mat4, Cells),

/// They last until the plugin unloads. Don't move `l`. `a` is used from any thread.
pub fn start(l: *Looks, api: W.Api, a: std.mem.Allocator) void {
    inline for (@typeInfo(Looks).@"struct".field_names) |name| {
        @field(l, name) = .{ .ones = .init(a) };
        _ = api.drawers(@FieldType(Looks, name).Shows).add(.from(&@field(l, name)));
    }
}

/// One that the panel has all of.
fn Whole(comptime T: type) type {
    return struct {
        const Self = @This();
        const Shows = T;

        ones: Pool(One),

        pub fn draw(x: *Self, ui: Ui.View, value: W.Shown(T)) void {
            const one = x.ones.take() catch return;
            one.* = .{ .of = x, .value = value };
            const in = ui.with(.{ .enabled = value.canSet() });
            if (T == math.Quat) in.rotations(value.all(), .owned(one, One.set, One.drop)) else in.vectors(value.all(), alike(value.range()), .owned(one, One.set, One.drop));
        }

        pub fn summary(_: *Self, _: T) skry.String {
            return .from(null);
        }

        pub fn drop(x: *Self) void {
            x.ones.deinit();
        }

        const One = struct {
            of: *Self,
            value: W.Shown(T),

            fn set(x: *One, to: skry.ConstSlice(T)) void {
                x.value.setAll(to);
            }

            fn drop(x: *One) void {
                x.of.ones.give(x);
            }
        };
    };
}

/// Each moves as fast as the rest, whatever it is.
fn alike(range: Ui.Range) Ui.Range {
    var out = range;
    if (out.speed == 0 and out.step == 0 and out.max <= out.min) out.speed = 0.005;
    return out;
}

/// `T` from `As(T)`: `n` numbers, in rows of `across`.
fn Numbers(comptime T: type, comptime As: fn (type) type) type {
    const as = As(T);
    return struct {
        const Self = @This();
        const Shows = T;

        ones: Pool(One),

        pub fn draw(x: *Self, ui: Ui.View, value: W.Shown(T)) void {
            const range = alike(value.range());
            const values = value.all().slice();
            var at = ui;
            for (0..as.n) |i| {
                if (as.across < as.n and i % as.across == 0) at = ui.with(.{ .spacing = 4 }).row();
                const one = x.ones.take() catch return;
                one.* = .{ .of = x, .value = value, .i = @intCast(i), .arena = one.arena };
                const all = one.arena.allocator().alloc(f64, values.len) catch return one.drop();
                for (all, values) |*to, each| to.* = as.numbers(each)[i];
                at.with(.{ .grow = 1, .tone = as.tones[i % as.tones.len], .enabled = value.canSet() }).numbers(.from(if (as.across < as.n) "" else as.labels[i]), .from(@as([]const f64, all)), range, .owned(one, One.set, One.drop));
            }
        }

        pub fn summary(_: *Self, value: T) skry.String {
            return if (@hasDecl(as, "summary")) .from(as.summary(value)) else .from(null);
        }

        pub fn drop(x: *Self) void {
            x.ones.deinit();
        }

        const One = struct {
            of: *Self,
            value: W.Shown(T),
            i: u32,
            arena: std.heap.ArenaAllocator,

            fn set(x: *One, to: skry.ConstSlice(f64)) void {
                const now = x.value.all().slice();
                if (now.len != to.len) return;
                const out = x.arena.allocator().alloc(T, now.len) catch return;
                for (out, now, to.slice()) |*one, was, n| {
                    var numbers = as.numbers(was);
                    numbers[x.i] = n;
                    one.* = as.from(numbers);
                }
                x.value.setAll(.from(@as([]const T, out)));
            }

            fn drop(x: *One) void {
                x.of.ones.give(x);
            }
        };
    };
}

fn Axes(comptime T: type) type {
    const names = @typeInfo(T).@"struct".field_names;
    return struct {
        const n = names.len;
        const across = n;
        const labels = [_][]const u8{ "X", "Y", "Z", "W" };
        const tones = [_]Ui.Tone{ .danger, .success, .main, .plain };

        fn numbers(x: T) [n]f64 {
            return x.vec();
        }

        fn from(x: [n]f64) T {
            var out: T = undefined;
            inline for (names, 0..) |name, i| @field(out, name) = @floatCast(x[i]);
            return out;
        }
    };
}

fn Cells(comptime T: type) type {
    return struct {
        const n = 16;
        const across = 4;
        const tones = [_]Ui.Tone{.plain};

        fn numbers(x: T) [n]f64 {
            return @as(@Vector(n, f32), x.m);
        }

        fn from(x: [n]f64) T {
            return .{ .m = @as(@Vector(n, f32), @floatCast(@as(@Vector(n, f64), x))) };
        }

        /// Its numbers for the rest.
        pub fn summary(x: T) []const u8 {
            return if (std.meta.eql(x, T.identity)) "Identity" else "";
        }
    };
}

test "numbers of each go back to what they came from" {
    const testing = std.testing;
    const v: math.Vec3 = .{ .x = 1, .y = -2, .z = 3.5 };
    try testing.expectEqual(v, Axes(math.Vec3).from(Axes(math.Vec3).numbers(v)));
    const m: math.Mat4 = .translation(v);
    try testing.expectEqual(m, Cells(math.Mat4).from(Cells(math.Mat4).numbers(m)));
}
