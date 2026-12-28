//! A dock's layout as the player left it, by its pages' ids. Documents aren't in it.

const std = @import("std");
const Dock = @import("Dock.zig");
const Rect = @import("../draw/paint.zig").Rect;

const Saved = @This();

root: ?Part = null,
outs: []const Window = &.{},

/// Pages that weren't open. One in neither is new, and goes where the plan says.
closed: []const []const u8 = &.{},

pub const Part = union(enum) {
    tabs: Tabs,
    across: Pair,
    down: Pair,

    fn has(p: *const Part, id: []const u8) bool {
        return switch (p.*) {
            .tabs => |t| listed(t.ids, id),
            .across, .down => |pair| pair.first.has(id) or pair.second.has(id),
        };
    }

    /// The tabs `id` is in, or documents go in if it's null. For parts that were just made.
    fn find(p: *Part, id: ?[]const u8) ?*Part {
        switch (p.*) {
            .tabs => |t| return if (if (id) |one| listed(t.ids, one) else t.documents) p else null,
            .across, .down => |pair| return @constCast(pair.first).find(id) orelse @constCast(pair.second).find(id),
        }
    }
};

pub const Tabs = struct {
    ids: []const []const u8 = &.{},
    shown: ?[]const u8 = null,
    documents: bool = false,
    away: bool = false,
};

pub const Pair = struct { part: f32, first: *const Part, second: *const Part };

/// One that's out, counted as `Dock.Out.at`.
pub const Window = struct { at: Rect, root: Part };

/// It says the page called `id` is open.
pub fn opens(s: *const Saved, id: []const u8) bool {
    if (s.root) |*part| if (part.has(id)) return true;
    for (s.outs) |*o| if (o.root.has(id)) return true;
    return false;
}

pub fn closes(s: *const Saved, id: []const u8) bool {
    return listed(s.closed, id);
}

fn listed(ids: []const []const u8, id: []const u8) bool {
    for (ids) |one| if (std.mem.eql(u8, one, id)) return true;
    return false;
}

/// Adds what `was` says of pages that aren't in `pages`, about where they were. `s` was just made in `a`.
pub fn addAbsent(s: *Saved, a: std.mem.Allocator, was: *const Saved, pages: []const *Dock.Page) error{OutOfMemory}!void {
    const absent: Absent = .{ .to = s, .a = a, .pages = pages };
    if (was.root) |*part| try absent.bring(part, null);
    for (was.outs) |*o| {
        if (absent.anchor(&o.root) != null) try absent.bring(&o.root, null) else if (try absent.only(&o.root)) |root|
            s.outs = try std.mem.concat(a, Window, &.{ s.outs, &.{.{ .at = o.at, .root = root }} });
    }
    s.closed = try std.mem.concat(a, []const u8, &.{ s.closed, try absent.of(was.closed) });
}

const Absent = struct {
    to: *Saved,
    a: std.mem.Allocator,
    pages: []const *Dock.Page,

    /// What a part is beside, and what that is.
    const Up = struct { axis: Dock.Axis, part: f32, first: bool, other: *const Part, over: ?*const Up };

    fn of(x: Absent, ids: []const []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        next: for (ids) |id| {
            for (x.pages) |p| if (std.mem.eql(u8, p.id, id)) continue :next;
            try out.append(x.a, id);
        }
        return out.items;
    }

    fn bring(x: Absent, part: *const Part, up: ?*const Up) error{OutOfMemory}!void {
        switch (part.*) {
            .tabs => |t| {
                const ids = try x.of(t.ids);
                if (ids.len == 0) return;
                if (x.anchor(part)) |with| {
                    with.tabs.ids = try std.mem.concat(x.a, []const u8, &.{ with.tabs.ids, ids });
                    return;
                }
                const alone: Part = .{ .tabs = .{ .ids = ids, .shown = t.shown, .away = t.away } };
                var at = up;
                while (at) |one| : (at = one.over) {
                    const beside = x.anchor(one.other) orelse continue;
                    const kids = try x.a.alloc(Part, 2);
                    kids[if (one.first) 0 else 1] = alone;
                    kids[if (one.first) 1 else 0] = beside.*;
                    const pair: Pair = .{ .part = one.part, .first = &kids[0], .second = &kids[1] };
                    beside.* = if (one.axis == .across) .{ .across = pair } else .{ .down = pair };
                    return;
                }
                if (x.to.root == null) x.to.root = alone;
            },
            .across, .down => |pair, tag| {
                const axis: Dock.Axis = if (tag == .across) .across else .down;
                try x.bring(pair.first, &.{ .axis = axis, .part = pair.part, .first = true, .other = pair.second, .over = up });
                try x.bring(pair.second, &.{ .axis = axis, .part = pair.part, .first = false, .other = pair.first, .over = up });
            },
        }
    }

    /// Where the first of `part` that's still open is now.
    fn anchor(x: Absent, part: *const Part) ?*Part {
        switch (part.*) {
            .tabs => |t| {
                for (t.ids) |id| {
                    if (x.to.root) |*root| if (root.find(id)) |found| return found;
                    for (x.to.outs) |*o| if (@constCast(&o.root).find(id)) |found| return found;
                }
                return if (t.documents) (if (x.to.root) |*root| root.find(null) else null) else null;
            },
            .across, .down => |pair| return x.anchor(pair.first) orelse x.anchor(pair.second),
        }
    }

    /// `part` with only those, or null if it has none.
    fn only(x: Absent, part: *const Part) error{OutOfMemory}!?Part {
        switch (part.*) {
            .tabs => |t| {
                const ids = try x.of(t.ids);
                return if (ids.len == 0) null else .{ .tabs = .{ .ids = ids, .shown = t.shown, .away = t.away } };
            },
            .across, .down => |pair, tag| {
                const kids = try x.a.alloc(Part, 2);
                const second = try x.only(pair.second);
                kids[0] = try x.only(pair.first) orelse return second;
                kids[1] = second orelse return kids[0];
                const both: Pair = .{ .part = pair.part, .first = &kids[0], .second = &kids[1] };
                return if (tag == .across) .{ .across = both } else .{ .down = both };
            },
        }
    }
};
