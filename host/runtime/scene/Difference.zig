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

/// `now`, with what's still as in `with` as it is in `was`.
pub fn back(a: Allocator, now: dyn.Value, with: dyn.Value, was: dyn.Value) error{OutOfMemory}!dyn.Value {
    const out = try dyn.fill.make(a, now.unit, now.variant, now.type);
    put(out, now);
    undo(out, with, was) catch put(out, now);
    return out;
}

fn undo(x: dyn.Value, with: dyn.Value, was: dyn.Value) dyn.Value.Error!void {
    if (try dyn.equal(x, with)) return put(x, was);
    switch (x.kind()) {
        .array => for (0..@intCast(try x.len())) |i| try undo(try x.element(i), try with.element(i), try was.element(i)),
        .@"struct" => {
            // No part of one means anything alone
            if (isQuat(x.unit.decl(x.decl().?).name)) return;
            if (try x.base()) |b| try undo(b, (try with.base()).?, (try was.base()).?);
            for (try x.fields(), 0..) |f, i| if (f.only.contains(x.variant) and f.type != null) try undo(try x.field(@intCast(i)), try with.field(@intCast(i)), try was.field(@intCast(i)));
        },
        else => {},
    }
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
            if (isQuat(name)) return turn(x, from, to);
            // No part of one means anything alone
            if (std.mem.eql(u8, name, "Wraith.Math.Mat4f") or std.mem.eql(u8, name, "Wraith.Math.Mat4d")) return;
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
            if (dragged and isQuat(x.unit.decl(x.decl().?).name)) return turn(x, from, to);
            if (try x.base()) |b| try follow(b, (try from.base()).?, (try to.base()).?, dragged, &.{});
            for (try x.fields(), 0..) |f, i| if (f.only.contains(x.variant) and f.type != null) try follow(try x.field(@intCast(i)), try from.field(@intCast(i)), try to.field(@intCast(i)), dragged, f.attributes);
        },
        else => put(x, to),
    }
}

fn isQuat(name: []const u8) bool {
    return std.mem.eql(u8, name, "Wraith.Math.Quatf") or std.mem.eql(u8, name, "Wraith.Math.Quatd");
}

/// The index of the rotation a `Vec3f` or `Vec3d` field's `In`.
fn inOf(x: dyn.Value, f: Unit.Field) ?u32 {
    const named = switch (Field.argument(x.unit.attribute(f.attributes, "Wraith.In") orelse return null, 0) orelse return null) {
        .name => |n| n,
        else => return null,
    };
    if (named.fields.len != 1 or !(isNamed(x.unit, f.type.?, "Wraith.Math.Vec3f") or isNamed(x.unit, f.type.?, "Wraith.Math.Vec3d"))) return null;
    const all = x.fields() catch return null;
    for (all, 0..) |r, i| if (r.only.contains(x.variant) and r.type != null and std.mem.eql(u8, r.name, named.fields[0])) {
        return if (isNamed(x.unit, r.type.?, "Wraith.Math.Quatf") or isNamed(x.unit, r.type.?, "Wraith.Math.Quatd")) @intCast(i) else null;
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
    if (std.mem.eql(u8, bytes(turning), bytes(turned))) return move(x, from, to);
    if (x.size() == @sizeOf(math.Vec3d)) moveIn(f64, x, from, to, turning, turned) else moveIn(f32, x, from, to, turning, turned);
}

fn moveIn(comptime T: type, x: dyn.Value, from: dyn.Value, to: dyn.Value, turning: dyn.Value, turned: dyn.Value) void {
    const by = as(math.Vec3(T), to).sub(as(math.Vec3(T), from).*);
    if (by.lengthSq() == 0) return;
    const local = quatAs(T, turned).inverse().rotate(by);
    as(math.Vec3(T), x).* = as(math.Vec3(T), x).add(quatAs(T, turning).rotate(local));
}

/// Either precision of rotation, as `T`.
fn quatAs(comptime T: type, x: dyn.Value) math.Quat(T) {
    return if (x.size() == @sizeOf(math.Quatd)) as(math.Quatd, x).cast(T) else as(math.Quatf, x).cast(T);
}

fn bytes(x: dyn.Value) []const u8 {
    return x.ptr[0..@intCast(x.size())];
}

fn as(comptime T: type, x: dyn.Value) *T {
    return @ptrCast(@alignCast(x.ptr));
}

/// By the same turn, about its own axes.
fn turn(x: dyn.Value, from: dyn.Value, to: dyn.Value) void {
    if (x.size() == @sizeOf(math.Quatd)) turnAs(math.Quatd, x, from, to) else turnAs(math.Quatf, x, from, to);
}

fn turnAs(comptime Q: type, x: dyn.Value, from: dyn.Value, to: dyn.Value) void {
    const now = as(Q, x);
    now.* = as(Q, to).mul(as(Q, from).inverse()).mul(now.*).normalize();
}
