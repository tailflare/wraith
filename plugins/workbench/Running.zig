//! Which project files can run, and the state of running ones, from the last check.

const std = @import("std");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Running = @This();

scripts: W.Scripts,

/// Has `files` and `runnable`.
arena: std.heap.ArenaAllocator,
files: []const W.ScriptFile = &.{},
runnable: []const skry.String = &.{},
changes: ?u32 = null,

pub fn init(a: std.mem.Allocator, scripts: W.Scripts) Running {
    return .{ .scripts = scripts, .arena = .init(a) };
}

pub fn deinit(x: *Running) void {
    x.arena.deinit();
}

/// Call each frame. `changes` goes up when there's something new, and the old ones are gone.
pub fn follow(x: *Running) void {
    const now = x.scripts.changes();
    if (x.changes == now) return;
    x.changes = now;
    _ = x.arena.reset(.retain_capacity);
    x.files = &.{};
    x.runnable = &.{};
    x.files = (copied(x.arena.allocator(), x.scripts.files()) catch return).slice();
    x.runnable = (copied(x.arena.allocator(), x.scripts.runnable()) catch return).slice();
}

pub fn of(x: *const Running, path: []const u8) ?*const W.ScriptFile {
    for (x.files) |*f| if (std.mem.eql(u8, f.path.slice(), path)) return f;
    return null;
}

/// Whether the file at `path` has code or tweaks.
pub fn canRun(x: *const Running, path: []const u8) bool {
    for (x.runnable) |r| if (std.mem.eql(u8, r.slice(), path)) return true;
    return false;
}
