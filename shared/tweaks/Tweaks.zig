//! A copy of the game's tweaks, from the project and plugins.

const std = @import("std");
const copied = @import("lib_memory").copied;
const W = @import("wraith").Wraith;

pub const Play = @import("Play.zig");

const Tweaks = @This();

api: W.Tweaks,

/// Holds `all`, with each after its group.
arena: std.heap.ArenaAllocator,

all: []const W.TweakInfo = &.{},
changes: ?u32 = null,

/// Goes up when `all` is replaced.
copies: u32 = 0,

/// Values need reading again.
stale: bool = false,

pub fn init(a: std.mem.Allocator, api: W.Tweaks) Tweaks {
    return .{ .api = api, .arena = .init(a) };
}

pub fn deinit(x: *Tweaks) void {
    x.arena.deinit();
}

/// Call each frame, before drawing.
pub fn follow(x: *Tweaks) void {
    const now = x.api.changes();
    if (x.changes == now and !x.stale) return;
    x.changes = now;
    x.stale = false;
    x.copies +%= 1;
    _ = x.arena.reset(.retain_capacity);
    x.all = &.{};
    x.all = (copied(x.arena.allocator(), x.api.list()) catch return);
}

pub fn of(x: *const Tweaks, id: []const u8) ?*const W.TweakInfo {
    for (x.all) |*t| if (std.mem.eql(u8, t.id.slice(), id)) return t;
    return null;
}

/// Moves `moved` to `at`, in the same group.
pub fn drop(x: *const Tweaks, moved: *const W.TweakInfo, at: *const W.TweakInfo, after: bool) W.TweakError.Error!void {
    return x.api.move(moved.id.slice(), if (after) next(x.all, moved, at) else at.id.slice());
}

/// The one after `at` in the same group, skipping `moved`, or empty.
fn next(all: []const W.TweakInfo, moved: *const W.TweakInfo, at: *const W.TweakInfo) []const u8 {
    var past = false;
    for (all) |*t| {
        if (past and std.mem.eql(u8, t.parent.slice(), at.parent.slice()) and !std.mem.eql(u8, t.id.slice(), moved.id.slice())) return t.id.slice();
        if (std.mem.eql(u8, t.id.slice(), at.id.slice())) past = true;
    }
    return "";
}

/// Whether any value differs from its file's.
pub fn isChanged(t: *const W.TweakInfo) bool {
    for (t.values.slice()) |*v| if (!v.isDefault) return true;
    return false;
}

/// Its shortcut as written, in `a`, or empty.
pub fn keyOf(a: std.mem.Allocator, input: W.Input, t: *const W.TweakInfo) []const u8 {
    const key = t.key.get() orelse return "";
    return a.dupe(u8, input.chordText(key)) catch "";
}

/// The project's file at `path` has any.
pub fn has(x: *const Tweaks, path: []const u8) bool {
    for (x.all) |*t| if (t.plugin.len == 0 and placeIn(t, path) != null) return true;
    return false;
}

/// Where it's declared in its plugin's file `path`, if it is.
pub fn placeIn(t: *const W.TweakInfo, path: []const u8) ?*const W.TweakPlace {
    for (t.places.slice()) |*p| if (std.mem.eql(u8, p.file.slice(), path)) return p;
    return null;
}

pub fn anyOn(x: *const Tweaks) bool {
    for (x.all) |*t| if (t.on) return true;
    return false;
}

/// How many are on, less the groups, or failed.
pub fn count(x: *const Tweaks, what: enum { on, failed }) usize {
    var n: usize = 0;
    for (x.all) |*t| n += @intFromBool(switch (what) {
        .on => t.on and t.kind == .tweak,
        .failed => t.state == .failed and t.kind != .group,
    });
    return n;
}

/// Like `3 on, 1 failed`, or empty if there are none.
pub fn says(x: *const Tweaks, a: std.mem.Allocator) []const u8 {
    if (x.all.len == 0) return "";
    const on = x.count(.on);
    const failed = x.count(.failed);
    return (if (failed > 0) std.fmt.allocPrint(a, "{d} on, {d} failed", .{ on, failed }) else std.fmt.allocPrint(a, "{d} on", .{on})) catch "";
}

test {
    _ = Play;
}
