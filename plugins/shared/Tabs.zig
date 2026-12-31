//! The tabs of details: a tool's own, then plugins'. The one picked stays as something else is, with the first shown for what doesn't have it.

const std = @import("std");
const Text = @import("lib_view").Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const Tabs = @This();

a: std.mem.Allocator,
details: W.ToolDetails,

/// The title of the one the player picked, or empty for the first.
picked: Text = .{},

/// Goes up as another is.
turns: u32 = 0,

/// As last shown.
all: []const skry.String = &.{},

arena: std.heap.ArenaAllocator,

pub fn init(a: std.mem.Allocator, tool: W.Tool) Tabs {
    return .{ .a = a, .details = tool.details(), .arena = .init(a) };
}

pub fn deinit(t: *Tabs) void {
    t.picked.deinit();
    t.arena.deinit();
}

/// Shows them if there's more than one, for `of`. Gives which of `own` is picked, or null for one of plugins', for `sections` to show.
pub fn put(t: *Tabs, ui: Ui.View, of: W.Detailed, own: []const skry.String) error{OutOfMemory}!?usize {
    _ = t.arena.reset(.retain_capacity);
    t.all = &.{};
    const a = t.arena.allocator();
    var all: std.ArrayList(skry.String) = .empty;
    for (own) |one| try all.append(a, .from(try a.dupe(u8, one.slice())));
    for (t.details.tabs(of)) |one| if (find(own, one.slice()) == null) try all.append(a, .from(try a.dupe(u8, one.slice())));
    t.all = all.items;
    const i = t.at();
    if (t.all.len > 1) ui.tabs(t.all, @intCast(i), .init(t, pick));
    return if (i < own.len) i else null;
}

/// What plugins have on the one that's picked.
pub fn sections(t: *const Tabs, ui: Ui.View, of: W.Detailed) void {
    const i = t.at();
    if (i == 0) t.details.show(ui.with(.{ .key = .from("first") }).column(), of, "");
    if (i < t.all.len) t.details.show(ui.with(.{ .key = t.all[i] }).column(), of, t.all[i].slice());
}

fn at(t: *const Tabs) usize {
    return find(t.all, t.picked.get()) orelse 0;
}

fn find(all: []const skry.String, title: []const u8) ?usize {
    return for (all, 0..) |one, i| {
        if (std.mem.eql(u8, one.slice(), title)) break i;
    } else null;
}

fn pick(t: *Tabs, to: u32) void {
    if (to >= t.all.len) return;
    t.picked.set(t.a, t.all[to].slice()) catch return;
    t.turns += 1;
}

const tests = struct {
    test "one that's gone is the first till it's back" {
        var t: Tabs = .{ .a = std.testing.allocator, .details = .none, .arena = .init(std.testing.allocator) };
        defer t.deinit();
        t.all = &.{ .from("Bones"), .from("Appearance") };
        t.pick(1);
        try std.testing.expectEqual(1, t.at());
        t.all = &.{.from("Bones")};
        try std.testing.expectEqual(0, t.at());
        t.all = &.{ .from("Bones"), .from("IK"), .from("Appearance") };
        try std.testing.expectEqual(2, t.at());
    }
};

test {
    _ = tests;
}
