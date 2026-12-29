//! One layout of a `Docked`'s panels: the plugin's plan, and the player's changes.

const std = @import("std");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const DockPanel = @import("DockPanel.zig");
const Docked = @import("Docked.zig");
const Build = @import("Panels.zig").Build;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Dock = kit.Dock;

const Mode = @This();

const log = std.log.scoped(.tools);

pub const Arrange = @typeInfo(@TypeOf(W.Tool.mode)).@"fn".param_types[2].?;

a: std.mem.Allocator,
things: *Things,

/// Its tool, once added.
of: ?*Docked = null,

label: []const u8 = "",
arena: std.heap.ArenaAllocator,

plan: ?*const Dock.Plan = null,

dock: Dock,
empty: ?Empty = null,

/// Where a layout's put something it can't.
spare: Place,

/// There wasn't the memory for all of it.
short: bool = false,

/// Its dock's `signature` as last saved.
signed: u64 = 0,

/// What to show while no documents are open.
const Empty = struct {
    build: Things.Callback(Build),
    view: *kit.Panel,
};

/// An empty one. Put it in its final place first.
pub fn init(a: std.mem.Allocator, things: *Things) Mode {
    return .{ .a = a, .things = things, .arena = .init(a), .dock = .init(a), .spare = undefined };
}

pub fn deinit(m: *Mode) void {
    m.dock.deinit();
    if (m.empty) |*e| {
        e.view.destroy();
        e.build.end();
    }
    m.arena.deinit();
}

pub fn create(a: std.mem.Allocator, things: *Things, label: []const u8) !*Mode {
    const m = try a.create(Mode);
    errdefer a.destroy(m);
    m.* = .init(a, things);
    errdefer m.deinit();
    m.spare = .{ .of = m, .room = 0 };
    m.label = try m.arena.allocator().dupe(u8, label);
    return m;
}

/// One that was created.
pub fn destroy(m: *Mode) void {
    m.deinit();
    m.a.destroy(m);
}

/// Its plugin's called to.
pub fn arrange(m: *Mode, how: Arrange) error{OutOfMemory}!void {
    var root: Place = .{ .of = m, .room = 1 };
    how.call(.{W.Layout.from(&root)});
    if (m.short) return error.OutOfMemory;
    m.plan = try root.plan();
}

/// It says where `page` is.
pub fn has(m: *const Mode, page: *const Dock.Page) bool {
    return if (m.plan) |p| p.nameOf(page) != null else false;
}

/// Puts `pages` as in `saved`, or in the plan, or all as tabs without one.
pub fn put(m: *Mode, pages: []const *Dock.Page, saved: ?*const Dock.Saved) error{OutOfMemory}!void {
    if (m.empty != null) m.dock.documents = .{ .ctx = m, .menu = menu, .empty = showEmpty };
    if (saved) |s| return m.dock.restore(s, m.plan, pages);
    if (m.plan) |plan| return m.dock.set(plan, pages);
    for (pages) |p| m.dock.remove(p);
    for (pages) |p| try m.dock.open(p);
}

fn from(ctx: *anyopaque) *Mode {
    return @ptrCast(@alignCast(ctx));
}

fn describe(m: *Mode, ui: Ui.View) void {
    m.empty.?.build.invoke(.{ui});
}

fn menu(ctx: *anyopaque, to: *kit.Menu) void {
    const view = from(ctx).empty.?.view;
    view.changed();
    view.run();
    view.commands(to);
}

fn showEmpty(ctx: *anyopaque, w: *kit.Widgets, r: kit.paint.Rect) void {
    const view = from(ctx).empty.?.view;
    view.changed();
    view.run();
    view.show(w, r);
}

/// A `Wraith.Layout`. The plugin's while it arranges.
pub const Place = struct {
    of: *Mode,

    /// How many things fit in it.
    room: u8,

    axis: Dock.Axis = .across,
    part: f32 = 0,
    sides: [2]Side = undefined,
    len: u8 = 0,

    const Side = union(enum) { plan: Dock.Plan, place: *Place };

    fn put(p: *Place, side: Side) void {
        if (p.len == p.room) return log.warn("{s}'s layout puts something where there's no space left", .{p.of.label});
        p.sides[p.len] = side;
        p.len += 1;
    }

    fn split(p: *Place, axis: Dock.Axis, part: f32) W.Layout {
        const m = p.of;
        const made = m.arena.allocator().create(Place) catch {
            m.short = true;
            return .from(&m.spare);
        };
        made.* = .{ .of = m, .room = 2, .axis = axis, .part = std.math.clamp(part, 0, 1) };
        p.put(.{ .place = made });
        return .from(made);
    }

    pub fn across(p: *Place, part: f32) W.Layout {
        return p.split(.across, part);
    }

    pub fn down(p: *Place, part: f32) W.Layout {
        return p.split(.down, part);
    }

    pub fn tabs(p: *Place, keys: []const skry.String) void {
        const ids = p.copy(keys) catch {
            p.of.short = true;
            return;
        };
        p.put(.{ .plan = .{ .tabs = ids } });
    }

    fn copy(p: *Place, keys: []const skry.String) ![]const []const u8 {
        const a = p.of.arena.allocator();
        const ids = try a.alloc([]const u8, keys.len);
        for (ids, keys) |*to, key| to.* = try a.dupe(u8, key.slice());
        return ids;
    }

    pub fn documents(p: *Place, keys: []const skry.String, build: Build) void {
        const m = p.of;
        if (m.empty != null or p.len == p.room) {
            build.drop();
            return log.warn("{s}'s layout has more than one place for documents", .{m.label});
        }
        const ids = p.copy(keys) catch {
            m.short = true;
            return build.drop();
        };
        const view = kit.Panel.create(.{ .a = m.a, .build = .init(m, describe), .wake = .{ .ctx = m, .func = DockPanel.woken }, .look = .small, .docked = true }) catch {
            m.short = true;
            return build.drop();
        };
        m.empty = .{ .build = .init(m.things, build), .view = view };
        p.put(.{ .plan = .{ .documents = ids } });
    }

    /// Null if it's empty. If it has one thing, returns just that.
    fn plan(p: *const Place) error{OutOfMemory}!?*const Dock.Plan {
        const a = p.of.arena.allocator();
        var made: [2]*const Dock.Plan = undefined;
        var n: usize = 0;
        for (p.sides[0..p.len]) |side| switch (side) {
            .plan => |one| {
                const to = try a.create(Dock.Plan);
                to.* = one;
                made[n] = to;
                n += 1;
            },
            .place => |one| {
                made[n] = try one.plan() orelse continue;
                n += 1;
            },
        };
        if (n < 2) return if (n == 0) null else made[0];
        const pair: Dock.Plan.Pair = .{ .part = p.part, .first = made[0], .second = made[1] };
        const to = try a.create(Dock.Plan);
        to.* = switch (p.axis) {
            .across => .{ .across = pair },
            .down => .{ .down = pair },
        };
        return to;
    }
};
