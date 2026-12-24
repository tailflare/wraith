//! Real time, and each world's own time at its own speed.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Component = @import("../scene/Component.zig");
const Scene = @import("../scene/Scene.zig");
const Clocks = @import("Clocks.zig");
const W = wraith.Wraith;

const Time = @This();

scene: *Scene,

/// What the game reads the time from. Null when nothing's hooked, as in tests.
clocks: ?*Clocks = null,

// Under the scene's lock

/// How long each world's run, in seconds. The game's is always there.
worlds: std.array_hash_map.Auto(W.EntityId, f64) = .empty,

/// When the last update was, or 0 before the first.
last: u64 = 0,

pub fn deinit(t: *Time) void {
    t.worlds.deinit(t.scene.a);
}

/// Advances every world's time after a game update at `now`, in nanoseconds.
pub fn tick(t: *Time, now: u64) void {
    const s = t.scene;
    s.lock.lock();
    defer s.lock.unlock();
    const passed = if (t.last == 0) 0 else @as(f64, @floatFromInt(now -| t.last)) / std.time.ns_per_s;
    t.last = now;
    var i = t.worlds.count();
    while (i > 0) {
        i -= 1;
        const e = t.worlds.keys()[i];
        if (e != Scene.game and !s.worlds.values.contains(e)) t.worlds.swapRemoveAt(i);
    }
    t.add(Scene.game, passed);
    var all = s.worlds.values.each();
    while (all.next()) |one| if (one[0] != Scene.game) t.add(one[0], passed);
}

/// New worlds start at 0.
fn add(t: *Time, world: W.EntityId, passed: f64) void {
    const at = t.worlds.getOrPut(t.scene.a, world) catch return t.scene.log.print(.err, "wraith.time", "out of memory for a world's time", .{});
    if (at.found_existing) at.value_ptr.* += passed * t.speedOf(world) else at.value_ptr.* = 0;
}

/// Under the scene's lock.
fn speedOf(t: *const Time, entity: W.EntityId) f64 {
    const s = t.scene;
    var all: f64 = 1;
    var at = if (s.tree.has(entity)) entity else Scene.game;
    while (true) : (at = s.tree.parentOf(at)) {
        all *= t.speedAlone(at);
        if (at == Scene.game) return all;
    }
}

/// What `entity`'s own is, whatever it's under.
fn speedAlone(t: *const Time, entity: W.EntityId) f64 {
    const s = t.scene;
    const range = valueOf(W.SpeedRange, s, s.speed_ranges, s.speed_range, entity) orelse return 1;
    const asked = valueOf(W.Speed, s, s.speeds, s.speed, entity) orelse return 1;
    if (asked.paused and range.pauses) return 0;
    return @max(@min(asked.simulation, range.max), range.min);
}

fn valueOf(comptime T: type, s: *Scene, k: *const Scene.Kind, c: *const Component, entity: W.EntityId) ?T {
    const x = k.values.get(entity) orelse return null;
    if (x.isOf(c)) return @as(*const T, @ptrCast(@alignCast(x.value.ptr))).*;
    // Another version of its type
    const room = s.scratch.take() catch return null;
    defer s.scratch.give(room);
    const v = (x.as(room.arena.allocator(), c) catch return null) orelse return null;
    return @as(*const T, @ptrCast(@alignCast(v.ptr))).*;
}

// Any thread

pub fn real(_: *Time) f64 {
    return @as(f64, @floatFromInt(os.time.nanos())) / std.time.ns_per_s;
}

pub fn ofDay(_: *Time) f64 {
    return @as(f64, @floatFromInt(@mod(os.time.localOf(os.time.unix()), std.time.ms_per_day))) / std.time.ms_per_s;
}

pub fn date(_: *Time) W.Date {
    const now = os.time.local();
    return .{ .year = now.year, .month = now.month, .day = now.day, .hour = now.hour, .minute = now.minute, .second = now.second, .millisecond = now.millisecond };
}

pub fn simulation(t: *Time, entity: W.EntityId) f64 {
    const s = t.scene;
    s.lock.lock();
    defer s.lock.unlock();
    return t.worlds.get(s.worldEntity(entity)) orelse 0;
}

pub fn secondsBy(t: *Time, entity: W.EntityId, source: W.TimeSource) f64 {
    return if (source == .real) t.real() else t.simulation(entity);
}

pub fn speed(t: *Time, entity: W.EntityId) f64 {
    t.scene.lock.lock();
    defer t.scene.lock.unlock();
    return t.speedOf(entity);
}
