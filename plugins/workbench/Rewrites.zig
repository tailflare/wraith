//! Files of the project's that a panel's changed, as the history has them.

const std = @import("std");
const wraith = @import("wraith");
const Shared = @import("Shared.zig");
const Workbench = @import("wraith_workbench").Wraith.Workbench;
const Text = @import("lib_view").Text;
const W = wraith.Wraith;
const skry = wraith.skry;

const Rewrites = @This();

/// From the first on.
handling: wraith.Skry.Owned = .none,

/// The file last undone or redone, and where in it, until it's shown.
lock: std.Io.Mutex = .init,
path: Text = .{},
place: ?u32 = null,

const io = std.Io.Threaded.global_single_threaded.io();

pub fn deinit(x: *Rewrites) void {
    if (x.handling.table != null) x.handling.drop();
    x.path.deinit();
}

/// The file at `path` has been written, which is undone with the history's next step.
pub fn note(x: *Rewrites, s: *Shared, path: []const u8, before: []const u8, after: []const u8) void {
    const changes = s.api.history().changes(Workbench.EditedFile, Workbench.EditedText);
    if (x.handling.table == null) x.handling = changes.handle(.init(s, put));
    changes.changed(.{ .path = .from(path) }, .from(Workbench.EditedText{ .text = .from(before) }), .from(Workbench.EditedText{ .text = .from(after) }));
}

/// The last that was undone or redone is opened where that was. The tool's thread's.
pub fn show(x: *Rewrites, s: *Shared, a: std.mem.Allocator) void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    const place = x.place orelse return;
    x.place = null;
    s.edit = .{ .path = a.dupe(u8, x.path.get()) catch return, .place = place };
}

fn went(x: *Rewrites, a: std.mem.Allocator, path: []const u8, from: []const u8, to: []const u8) void {
    var same: usize = 0;
    const start = std.mem.findDiff(u8, from, to) orelse return;
    while (same < @min(from.len, to.len) - start and from[from.len - 1 - same] == to[to.len - 1 - same]) same += 1;
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.path.set(a, path) catch return;
    x.place = @intCast(to.len - same);
}

/// If the file's still as that left it. Any thread.
fn put(s: *Shared, of: Workbench.EditedFile, from: skry.Opt(Workbench.EditedText), to: skry.Opt(Workbench.EditedText)) void {
    const why = if (putBack(s.api.project(), of.path, from.get().?.text, to.get().?.text)) return s.rewrites.went(s.a, of.path.slice(), from.get().?.text.slice(), to.get().?.text.slice()) else |err| s.why(err);
    _ = s.api.toasts().push(.{ .kind = .failure, .title = of.path, .text = .from(why) });
}

fn putBack(project: W.Project, path: skry.String, from: skry.String, to: skry.String) !void {
    const now = try project.read(path).get();
    if (!std.mem.eql(u8, now.slice(), from.slice())) return error.ChangedSince;
    try project.write(path, .from(to.slice())).check();
}
