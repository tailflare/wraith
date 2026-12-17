//! Which of the project's files run with the game, as its `plugin.skry` says. The tool's thread's.

const std = @import("std");
const Edits = @import("Edits.zig");
const W = @import("wraith").Wraith;

const Starts = @This();

const file = "plugin.skry";

edits: *Edits,
project: W.Project,

/// Has the rest.
arena: std.heap.ArenaAllocator,
paths: []const []const u8 = &.{},

/// Its text when last read, as reading it is slow.
text: []const u8 = "",
changes: ?u32 = null,

pub fn init(a: std.mem.Allocator, edits: *Edits, project: W.Project) Starts {
    return .{ .edits = edits, .project = project, .arena = .init(a) };
}

pub fn deinit(x: *Starts) void {
    x.arena.deinit();
}

/// Call each frame. If it can't be read, nothing changes.
pub fn follow(x: *Starts) void {
    const now = x.project.changes();
    if (x.changes == now) return;
    x.changes = now;
    const text = if (x.project.read(.from(file)).get()) |t| t.slice() else |_| "";
    if (std.mem.eql(u8, text, x.text)) return;
    x.read(text) catch {};
}

fn read(x: *Starts, text: []const u8) !void {
    var next: std.heap.ArenaAllocator = .init(x.arena.child_allocator);
    errdefer next.deinit();
    const a = next.allocator();
    const copy = try a.dupe(u8, text);
    const plugin: ?W.Plugin = if (text.len > 0) (try x.project.plugin().get()).get() else null;
    const scripts = if (plugin) |p| p.scripts.slice() else &.{};
    const paths = try a.alloc([]const u8, scripts.len);
    for (scripts, paths) |s, *to| to.* = try a.dupe(u8, s.slice());
    x.arena.deinit();
    x.arena = next;
    x.text = copy;
    x.paths = paths;
}

pub fn has(x: *const Starts, path: []const u8) bool {
    for (x.paths) |p| if (std.mem.eql(u8, p, path)) return true;
    return false;
}

/// Has the file at `path` run with the game, last, or not.
pub fn set(x: *const Starts, path: []const u8, on: bool) !void {
    if (x.has(path) == on) return;
    const a = x.edits.a;
    var to: std.ArrayList([]const u8) = .empty;
    defer to.deinit(a);
    for (x.paths) |p| if (!std.mem.eql(u8, p, path)) try to.append(a, p);
    if (on) try to.append(a, path);
    try x.edits.setScripts(to.items);
}

/// The file at `path` has moved to `to`, or is gone if that's null.
pub fn moved(x: *Starts, path: []const u8, to: ?[]const u8) !void {
    if (!x.has(path)) return;
    const there = to orelse return x.set(path, false);
    const a = x.edits.a;
    const all = try a.dupe([]const u8, x.paths);
    defer a.free(all);
    for (all) |*p| if (std.mem.eql(u8, p.*, path)) {
        p.* = there;
    };
    try x.edits.setScripts(all);
}
