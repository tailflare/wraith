//! The problems in the project's files, from the last check.

const std = @import("std");
const copied = @import("lib_memory").copied;
const W = @import("wraith").Wraith;

const Checks = @This();

project: W.Project,

/// Has `all`.
arena: std.heap.ArenaAllocator,
all: []const W.FileProblem = &.{},
changes: ?u32 = null,

pub fn init(a: std.mem.Allocator, project: W.Project) Checks {
    return .{ .project = project, .arena = .init(a) };
}

pub fn deinit(x: *Checks) void {
    x.arena.deinit();
}

/// Call each frame. `changes` goes up when there's something new, and the old ones are gone.
pub fn follow(x: *Checks) void {
    const now = x.project.checks();
    if (x.changes == now) return;
    x.changes = now;
    _ = x.arena.reset(.retain_capacity);
    x.all = &.{};
    x.all = (copied(x.arena.allocator(), x.project.problems()) catch return).slice();
}

/// How many things are wrong in `path`.
pub fn count(x: *const Checks, path: []const u8) usize {
    var n: usize = 0;
    for (x.all) |p| n += @intFromBool(std.mem.eql(u8, p.file.slice(), path));
    return n;
}

/// The first problem in `path`.
pub fn first(x: *const Checks, path: []const u8) ?W.FileProblem {
    for (x.all) |p| if (std.mem.eql(u8, p.file.slice(), path)) return p;
    return null;
}
