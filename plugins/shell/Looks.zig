//! How `Wraith.Math`'s types are shown: vectors side by side, rotations as angles, matrices as a grid and colours as swatches.

const std = @import("std");
const math = @import("wraith_math").Wraith.Math;
const Pool = @import("lib_memory").Pool;
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Looks = @This();

vec2fs: Numbers(math.Vec2f, Axes),
vec2ds: Numbers(math.Vec2d, Axes),
vec3fs: Whole(math.Vec3f),
vec3ds: Whole(math.Vec3d),
vec4fs: Numbers(math.Vec4f, Axes),
vec4ds: Numbers(math.Vec4d, Axes),
colors: Whole(math.Color),
quatfs: Whole(math.Quatf),
quatds: Whole(math.Quatd),
mat4fs: Numbers(math.Mat4f, Cells),
mat4ds: Numbers(math.Mat4d, Cells),

/// They last until the plugin unloads. Don't move `l`. `a` is used from any thread.
pub fn start(l: *Looks, api: W.Api, a: std.mem.Allocator) void {
    inline for (@typeInfo(Looks).@"struct".field_names) |name| {
        @field(l, name) = .{ .ones = .init(a) };
        _ = api.drawers(@FieldType(Looks, name).Shows).add(.from(&@field(l, name)));
    }
}

/// One that the panel has all of. Numbers are edited in f64.
fn Whole(comptime T: type) type {
    const is_turn = T == math.Quatf or T == math.Quatd;
    const is_color = T == math.Color;
    const Edited = if (is_color) T else if (is_turn) math.Quatd else math.Vec3d;
    return struct {
        const Self = @This();
        const Shows = T;

        ones: Pool(One),

        pub fn draw(x: *Self, ui: Ui.View, value: W.Shown(T)) void {
            const one = x.ones.take() catch return;
            one.* = .{ .of = x, .value = value, .arena = one.arena };
            const values = value.all();
            const all = one.arena.allocator().alloc(Edited, values.len) catch return one.drop();
            for (all, values) |*to, each| to.* = if (is_color) each else each.cast(f64);
            const in = ui.with(.{ .enabled = value.canSet() });
            const given: skry.ConstSlice(Edited) = .from(@as([]const Edited, all));
            if (is_color) in.color("", given.slice(), value.isHdr(), .owned(one, One.set, One.drop)) else if (is_turn) in.rotations(given.slice(), .owned(one, One.set, One.drop)) else in.vectors(given.slice(), alike(value.range()), .owned(one, One.set, One.drop));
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
            arena: std.heap.ArenaAllocator,

            fn set(x: *One, to: []const Edited) void {
                const out = x.arena.allocator().alloc(T, to.len) catch return;
                for (out, to) |*one, each| one.* = if (is_color) each else each.cast(@FieldType(T, "x"));
                x.value.setAll(@as([]const T, out));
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
            const values = value.all();
            var at = ui;
            for (0..as.n) |i| {
                if (as.across < as.n and i % as.across == 0) at = ui.with(.{ .spacing = 4 }).row();
                const one = x.ones.take() catch return;
                one.* = .{ .of = x, .value = value, .i = @intCast(i), .arena = one.arena };
                const all = one.arena.allocator().alloc(f64, values.len) catch return one.drop();
                for (all, values) |*to, each| to.* = as.numbers(each)[i];
                at.with(.{ .grow = 1, .tone = as.tones[i % as.tones.len], .enabled = value.canSet() }).numbers(if (as.across < as.n) "" else as.labels[i], @as([]const f64, all), range, .owned(one, One.set, One.drop));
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

            fn set(x: *One, to: []const f64) void {
                const now = x.value.all();
                if (now.len != to.len) return;
                const out = x.arena.allocator().alloc(T, now.len) catch return;
                for (out, now, to) |*one, was, n| {
                    var numbers = as.numbers(was);
                    numbers[x.i] = n;
                    one.* = as.from(numbers);
                }
                x.value.setAll(@as([]const T, out));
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

        const E = @typeInfo(@FieldType(T, "m")).array.child;

        fn numbers(x: T) [n]f64 {
            return @as(@Vector(n, E), x.m);
        }

        fn from(x: [n]f64) T {
            return .{ .m = @as(@Vector(n, E), @floatCast(@as(@Vector(n, f64), x))) };
        }

        /// Its numbers for the rest.
        pub fn summary(x: T) []const u8 {
            return if (std.meta.eql(x, T.identity)) "Identity" else "";
        }
    };
}

const tests = struct {
    test "numbers of each go back to what they came from" {
        const testing = std.testing;
        const v: math.Vec3f = .{ .x = 1, .y = -2, .z = 3.5 };
        try testing.expectEqual(v, Axes(math.Vec3f).from(Axes(math.Vec3f).numbers(v)));
        const m: math.Mat4f = .translation(v);
        try testing.expectEqual(m, Cells(math.Mat4f).from(Cells(math.Mat4f).numbers(m)));
    }
};

test {
    _ = tests;
}
