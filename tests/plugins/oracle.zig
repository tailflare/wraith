//! Implements `Oracle` from `skry/oracle.skry` as a DLL, so calls work like game code.

const std = @import("std");
const V = @import("wraith").Skry;
const skry = @import("wraith").skry;
const O = @import("wraith_tests_plugins").Example.Oracle;

export fn echo(point: O.Point) O.Point {
    return point;
}

export fn sum(points: skry.ConstSlice(O.Point)) i64 {
    var n: i64 = 0;
    for (points.slice()) |p| n += p.x;
    return n;
}

export fn either(value: O.Either) O.Either {
    return value;
}

var reverse_buffer: [64]u8 = undefined;

export fn reversed(bytes: skry.ConstSlice(u8)) skry.ConstSlice(u8) {
    const from = bytes.slice();
    const out = reverse_buffer[0..from.len];
    for (from, 0..) |b, i| out[from.len - 1 - i] = b;
    return .from(out);
}

const Number = @typeInfo(@TypeOf(O.apply)).@"fn".param_types[0].?;

export fn apply(f: Number, n: i32) i32 {
    defer f.drop();
    return f.call(.{n});
}

var last: Number = .none;

export fn keep(f: Number) i32 {
    const had = last;
    last = f;
    if (had.table == null) return 0;
    defer had.drop();
    return had.call(.{1});
}

var shapes_dropped: u32 = 0;

fn done(shape: O.Shape) void {
    shape.drop();
    shapes_dropped += 1;
}

export fn measure(shape: O.Shape) f32 {
    defer done(shape);
    return shape.area(2);
}

var described: [64]u8 = undefined;

export fn describe(shape: O.Shape) skry.String {
    defer done(shape);
    return .from(std.fmt.bufPrint(&described, "a {s}", .{shape.name()}) catch unreachable);
}

export fn checked(shape: O.Shape, limit: u32) skry.Result(O.OracleError, u32) {
    defer done(shape);
    return .from(shape.check(limit));
}

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

export fn waited(shape: O.Shape, n: u32) skry.Result(O.OracleError, u32) {
    defer done(shape);
    const p = shape.later(n);
    defer p.drop();
    while (!p.settled()) Sleep(1);
    var out: skry.Result(O.OracleError, u32) = undefined;
    p.take(&out) catch return .from(error.Failed);
    return out;
}

const Square = struct {
    side_: f32,

    pub fn side(s: *Square) f32 {
        return s.side_;
    }

    pub fn area(s: *Square, scale: f32) f32 {
        return s.side_ * s.side_ * scale;
    }

    pub fn name(_: *Square) skry.String {
        return .from("square");
    }

    pub fn check(_: *Square, limit: u32) skry.Result(O.OracleError, u32) {
        return if (limit > 10) .from(error.TooBig) else .from(@as(O.OracleError.Error!u32, limit));
    }

    pub fn later(_: *Square, _: u32) V.Promise(skry.Result(O.OracleError, u32)) {
        return .none;
    }

    pub fn drop(s: *Square) void {
        s.side_ = 0;
    }
};

var the_square: Square = .{ .side_ = 0 };

export fn square(side: f32) O.Square {
    the_square = .{ .side_ = side };
    return .from(&the_square);
}

export fn same(shape: O.Shape) O.Shape {
    return shape;
}

export fn dropped() u32 {
    return shapes_dropped;
}

export var mob: O.Mob = .{
    .hp = 100,
    .at = .{ .x = 1, .y = 2 },
    .spots = .{ .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 } },
    .next = &second,
    .name = "boss",
    .flags = @bitCast(@as(u8, 0b101)),
};
var second: O.Mob = .{ .hp = 7, .at = .{ .x = 0, .y = 0 }, .spots = @splat(.{ .x = 0, .y = 0 }), .next = null, .name = "minion", .flags = @bitCast(@as(u8, 0)) };
export var lanes: O.Lanes = .{ .floats = .{ 1, 2, 3, 4 } };
export var boss: ?*O.Mob = null;
export var count: i32 = 5;

export var brute: O.Brute = .{ .base = .{ .hp = 20, .at = .{ .x = 0, .y = 0 }, .spots = @splat(.{ .x = 0, .y = 0 }), .next = null, .name = "brute", .flags = @bitCast(@as(u8, 0)) }, .rage = 3 };
export var record: O.Record = .{ .id = .of(0x01020304), .scale = .of(1.5), .parts = .{ .of(1), .of(2) }, .color = .of(.blue), .last = 9 };

const ghost_table = [_]*const anyopaque{ @ptrCast(&haunt), @ptrCast(&ghostAt) };
export var ghost: O.Ghost = .{ .table = @ptrCast(@constCast(&ghost_table)), .hp = 10 };

fn haunt(g: *O.Ghost, by: i32) callconv(skry.thiscall) i32 {
    g.hp += by;
    return g.hp;
}

/// As MSVC does, its struct goes through a pointer after the object.
fn ghostAt(g: *O.Ghost, out: *O.Place, scale: f32) callconv(skry.thiscall) *O.Place {
    out.* = .{ .x = scale, .y = 2 * scale, .z = @floatFromInt(g.hp) };
    return out;
}

export fn Mob_heal(m: *O.Mob, by: i32) i32 {
    m.hp += by;
    return m.hp;
}

export fn hurt(m: *O.Mob, by: i32) ?*O.Mob {
    m.hp -= by;
    return m.next;
}
