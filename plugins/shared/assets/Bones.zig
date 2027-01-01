//! An animation's bones as a tree. The view and Details share its selected bone.

const std = @import("std");
const lib_view = @import("lib_view");
const names = @import("../names.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Skry = @import("wraith").Skry;
const skry = @import("wraith").skry;

const Bones = @This();

a: std.mem.Allocator,
aliases: W.Aliases,

/// Parents first.
all: []const W.Bone = &.{},

/// Each bone's first child and next sibling.
first: []?u32 = &.{},
next: []?u32 = &.{},
top: ?u32 = null,

rows: lib_view.Tree(u32),
folded: std.hash_map.Auto(u32, void) = .empty,
search: lib_view.Text = .{},
picked: ?u32 = null,

hovered: ?u32 = null,

pub fn init(a: std.mem.Allocator, aliases: W.Aliases) Bones {
    return .{ .a = a, .aliases = aliases, .rows = .init(a) };
}

pub fn deinit(b: *Bones) void {
    b.clear();
    b.rows.deinit();
    b.folded.deinit(b.a);
    b.search.deinit();
}

pub fn clear(b: *Bones) void {
    b.a.free(b.first);
    b.a.free(b.next);
    b.* = .{ .a = b.a, .aliases = b.aliases, .rows = b.rows, .folded = b.folded, .search = b.search };
    b.rows.cut(0);
    b.folded.clearRetainingCapacity();
}

/// `all` must last until `clear`.
pub fn set(b: *Bones, all: []const W.Bone) !void {
    b.clear();
    b.first = try b.a.alloc(?u32, all.len);
    b.next = try b.a.alloc(?u32, all.len);
    b.all = all;
    @memset(b.first, null);
    var i = all.len;
    while (i > 0) {
        i -= 1;
        const on = if (all[i].parent.get()) |p| &b.first[p] else &b.top;
        b.next[i] = on.*;
        on.* = @intCast(i);
    }
    try b.arrange();
}

/// 0 means none.
fn keyOf(i: u32) u64 {
    return @as(u64, i) + 1;
}

/// By what's folded and searched for.
fn arrange(b: *Bones) !void {
    b.rows.cut(0);
    const text = b.search.get();
    if (text.len == 0) return b.addIn(b.top, 0);
    for (b.all, 0..) |*bone, i| {
        if (names.matches(b.aliasOf(bone), bone.name.slice(), text)) try b.rows.add(@intCast(i), keyOf(@intCast(i)), .{});
    }
}

fn addIn(b: *Bones, from: ?u32, depth: u32) error{OutOfMemory}!void {
    var it = from;
    while (it) |i| : (it = b.next[i]) {
        const is_open = !b.folded.contains(i);
        try b.rows.add(i, keyOf(i), .{ .depth = depth, .folds = b.first[i] != null, .open = is_open });
        if (is_open) try b.addIn(b.first[i], depth + 1);
    }
}

/// Null for none. Unfolds its parents and scrolls to it.
pub fn pick(b: *Bones, to: ?u32) void {
    b.picked = to;
    var on = b.all[to orelse return].parent.get();
    var opened = false;
    while (on) |p| : (on = b.all[p].parent.get()) opened = b.folded.remove(p) or opened;
    if (opened) b.arrange() catch {};
}

pub fn build(b: *Bones, ui: Ui.View) void {
    ui.search("Search", b.search.get(), .init(b, setSearch));
    const t = ui.with(.{ .key = .from("bones"), .size = .small }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, b.rows.keys.items), .init(b, row));
    t.empty(if (b.search.get().len > 0) "No matches." else "No bones.");
    t.tree(@as([]const Ui.Shape, b.rows.shapes.items));
    t.picks(if (b.picked) |i| &[_]u64{keyOf(i)} else &[_]u64{});
    t.picked(.init(b, setPicks));
    t.hovered(.init(b, setHovered));
    t.folded(.init(b, setFolded));
}

fn row(b: *Bones, ui: Ui.View, i: u64) void {
    const at = (b.rows.at(i) orelse return).*;
    names.show(ui.with(.{ .grow = 1 }).row(), b.aliasOf(&b.all[at]), b.all[at].name.slice(), .plain);
}

/// Lasts until the next call.
pub fn aliasOf(b: *const Bones, bone: *const W.Bone) ?[]const u8 {
    return b.aliases.of(W.BoneNames, bone.name.slice());
}

fn setPicks(b: *Bones, keys: []const u64) void {
    b.picked = if (keys.len > 0) (b.rows.find(keys[@intCast(keys.len - 1)]) orelse return).* else null;
}

fn setHovered(b: *Bones, key: ?u64) void {
    b.hovered = if (b.rows.find(key orelse 0)) |i| i.* else null;
}

fn setFolded(b: *Bones, key: u64, open: bool) void {
    const i = (b.rows.find(key) orelse return).*;
    if (open) _ = b.folded.remove(i) else b.folded.put(b.a, i, {}) catch return;
    b.arrange() catch {};
}

fn setSearch(b: *Bones, to: []const u8) void {
    b.search.set(b.a, to) catch return;
    b.arrange() catch {};
}

const tests = struct {
    const testing = std.testing;

    /// Has one alias.
    const Named = struct {
        pub fn add(_: *Named, _: Skry.TypeId, _: skry.ConstSlice(W.Alias)) Skry.Owned {
            return .none;
        }

        pub fn of(_: *Named, _: Skry.TypeId, name: skry.String) skry.String {
            return .from(if (std.mem.eql(u8, name.slice(), "elbow_l")) "Funny bone" else null);
        }

        pub fn changes(_: *Named) u64 {
            return 0;
        }
    };

    fn expectRows(b: *const Bones, wanted: []const u32) !void {
        try testing.expectEqualSlices(u32, wanted, b.rows.rows.items);
    }

    test "children go under their parents, whatever order they're in" {
        var aliases: Named = .{};
        var b: Bones = .init(testing.allocator, .from(&aliases));
        defer b.deinit();
        const parents = [_]?u32{ null, 0, 0, 1, 2, 1 };
        var all: [parents.len]W.Bone = undefined;
        for (&all, parents, [_][]const u8{ "root", "arm_l", "arm_r", "hand_l", "hand_r", "elbow_l" }) |*one, parent, name| one.* = .{ .id = undefined, .name = .from(name), .parent = if (parent) |p| .from(p) else .none };
        try b.set(&all);
        try expectRows(&b, &.{ 0, 1, 3, 5, 2, 4 });
        try testing.expectEqual(2, b.rows.shapes.items[2].depth);

        b.setFolded(keyOf(1), false);
        try expectRows(&b, &.{ 0, 1, 2, 4 });
        // Picked in the view, so the tree shows it
        b.pick(3);
        try expectRows(&b, &.{ 0, 1, 3, 5, 2, 4 });

        b.setSearch("HAND");
        try expectRows(&b, &.{ 3, 4 });
        b.setSearch("funny");
        try expectRows(&b, &.{5});
        b.setSearch("hand");
        b.setPicks(&.{keyOf(4)});
        try testing.expectEqual(4, b.picked);
    }
};

test {
    _ = tests;
}
