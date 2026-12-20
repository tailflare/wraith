//! Applies an edit to the game's current value. Unchanged values are restored exactly, and changed ones move by the difference.

const std = @import("std");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const math = @import("lib_math");
const Field = @import("../settings/Field.zig");
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

/// `now` as `from` becomes `to`, all of one type, in `a` with its text and lists still theirs.
pub fn of(a: Allocator, now: dyn.Value, from: dyn.Value, to: dyn.Value) error{OutOfMemory}!dyn.Value {
    const out = try dyn.fill.make(a, now.unit, now.variant, now.type);
    put(out, now);
    // Values that can't be fully read are left alone
    move(out, from, to) catch put(out, now);
    return out;
}

fn put(x: dyn.Value, to: dyn.Value) void {
    const n: usize = @intCast(x.size());
    @memcpy(x.ptr[0..n], to.ptr[0..n]);
}

fn move(x: dyn.Value, from: dyn.Value, to: dyn.Value) dyn.Value.Error!void {
    if (try dyn.equal(from, to) or try dyn.equal(x, to)) return;
    if (try dyn.equal(x, from)) return put(x, to);
    switch (x.kind()) {
        .float => try x.setFloat(try x.float() + (try to.float() - try from.float())),
        .int => {
            const size: u7 = @intCast(x.size() * 8);
            const signed = x.unit.resolved(x.type) == .isize or (x.unit.resolved(x.type) == .int and x.unit.resolved(x.type).int.signed);
            const least: i128 = if (signed) -(@as(i128, 1) << (size - 1)) else 0;
            const most: i128 = (@as(i128, 1) << (if (signed) size - 1 else size)) - 1;
            try x.setInt(std.math.clamp(try x.int() + try to.int() - try from.int(), least, most));
        },
        .array => for (0..@intCast(try x.len())) |i| try move(try x.element(i), try from.element(i), try to.element(i)),
        .optional => if (try x.some()) |y| if (try from.some()) |f| if (try to.some()) |t| try move(y, f, t),
        .@"struct" => {
            const name = x.unit.decl(x.decl().?).name;
            if (std.mem.eql(u8, name, "Wraith.Math.Quat")) return turn(x, from, to);
            // No part of one means anything alone
            if (std.mem.eql(u8, name, "Wraith.Math.Mat4")) return;
            if (try x.base()) |b| try move(b, (try from.base()).?, (try to.base()).?);
            const fields = try x.fields();
            for (fields, 0..) |f, i| if (f.only.contains(x.variant) and f.type != null and inOf(x, f) == null) try move(try x.field(@intCast(i)), try from.field(@intCast(i)), try to.field(@intCast(i)));
            // After the rotations they're in
            for (fields, 0..) |f, i| if (f.only.contains(x.variant) and f.type != null) if (inOf(x, f)) |r| {
                const n: u32 = @intCast(i);
                try inAxes(try x.field(n), try from.field(n), try to.field(n), try x.field(r), try to.field(r));
            };
        },
        else => {},
    }
}

/// `now` with the edit from `from` to `to` applied. `dragged` numbers move by the same amount, others are set.
pub fn along(a: Allocator, now: dyn.Value, from: dyn.Value, to: dyn.Value, dragged: bool) error{OutOfMemory}!dyn.Value {
    const out = try dyn.fill.make(a, now.unit, now.variant, now.type);
    put(out, now);
    follow(out, from, to, dragged, &.{}) catch put(out, now);
    return out;
}

/// `said` is about the field containing it.
fn follow(x: dyn.Value, from: dyn.Value, to: dyn.Value, dragged: bool, said: []const Unit.Attribute) dyn.Value.Error!void {
    if (try dyn.equal(from, to)) return;
    switch (x.kind()) {
        .float => {
            if (!dragged) return put(x, to);
            var n = try x.float() + (try to.float() - try from.float());
            if (x.unit.attribute(said, "Wraith.Range")) |r| if (Field.number(r, 0)) |least| if (Field.number(r, 1)) |most| {
                n = std.math.clamp(n, @as(@TypeOf(n), @floatCast(least)), @as(@TypeOf(n), @floatCast(most)));
            };
            try x.setFloat(n);
        },
        .int => if (dragged) try move(x, from, to) else put(x, to),
        .array => for (0..@intCast(try x.len())) |i| try follow(try x.element(i), try from.element(i), try to.element(i), dragged, said),
        .optional => {
            const y = try x.some() orelse return put(x, to);
            const f = try from.some() orelse return put(x, to);
            try follow(y, f, try to.some() orelse return put(x, to), dragged, said);
        },
        .@"struct" => {
            if (dragged and std.mem.eql(u8, x.unit.decl(x.decl().?).name, "Wraith.Math.Quat")) return turn(x, from, to);
            if (try x.base()) |b| try follow(b, (try from.base()).?, (try to.base()).?, dragged, &.{});
            for (try x.fields(), 0..) |f, i| if (f.only.contains(x.variant) and f.type != null) try follow(try x.field(@intCast(i)), try from.field(@intCast(i)), try to.field(@intCast(i)), dragged, f.attributes);
        },
        else => put(x, to),
    }
}

/// The index of the rotation a `Vec3` field's `In`.
fn inOf(x: dyn.Value, f: Unit.Field) ?u32 {
    const named = switch (Field.argument(x.unit.attribute(f.attributes, "Wraith.In") orelse return null, 0) orelse return null) {
        .name => |n| n,
        else => return null,
    };
    if (named.fields.len != 1 or !isNamed(x.unit, f.type.?, "Wraith.Math.Vec3")) return null;
    const all = x.fields() catch return null;
    for (all, 0..) |r, i| if (r.only.contains(x.variant) and r.type != null and std.mem.eql(u8, r.name, named.fields[0])) {
        return if (isNamed(x.unit, r.type.?, "Wraith.Math.Quat")) @intCast(i) else null;
    };
    return null;
}

fn isNamed(u: *const Unit, t: Unit.TypeId, name: []const u8) bool {
    return switch (u.resolved(t)) {
        .decl => |d| std.mem.eql(u8, u.decl(d).name, name),
        else => false,
    };
}

/// Moved as far as from `from` to `to`, in the axes of `turning` as `turned` had them.
fn inAxes(x: dyn.Value, from: dyn.Value, to: dyn.Value, turning: dyn.Value, turned: dyn.Value) dyn.Value.Error!void {
    // Unturned, each part's restored exactly
    if (std.meta.eql(quat(turning).*, quat(turned).*)) return move(x, from, to);
    const by = vec3(to).sub(vec3(from).*);
    if (by.lengthSq() == 0) return;
    const local = quat(turned).inverse().rotate(by);
    vec3(x).* = vec3(x).add(quat(turning).rotate(local));
}

fn vec3(x: dyn.Value) *math.Vec3 {
    return @ptrCast(@alignCast(x.ptr));
}

/// By the same turn, about its own axes.
fn turn(x: dyn.Value, from: dyn.Value, to: dyn.Value) void {
    const now = quat(x);
    now.* = quat(to).mul(quat(from).inverse()).mul(now.*).normalize();
}

fn quat(x: dyn.Value) *math.Quat {
    return @ptrCast(@alignCast(x.ptr));
}
