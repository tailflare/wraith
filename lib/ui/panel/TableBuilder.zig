//! The `Wraith.Ui.Table` for a table being built. Adds its handlers to the node.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const Builder = @import("Builder.zig");
const Tree = @import("Tree.zig");
const Table = @import("../widgets/Table.zig");

const log = std.log.scoped(.ui);

const TableBuilder = @This();

/// Null if out of memory, so its handlers are dropped.
v: ?*Builder = null,
n: *Tree.Node = undefined,

/// Which columns it can be sorted by, once something sorts it.
sorts: []const bool = &.{},

fn Given(comptime function: []const u8, comptime i: usize) type {
    return Tree.GivenIn(Ui.Table, function, i);
}

/// Dropped with the tree.
fn hold(b: *TableBuilder, f: anytype) ?@TypeOf(f) {
    if (b.v) |v| return v.dropLater(f);
    if (f.table) |t| if (t.drop) |drop| drop(f.self);
    return null;
}

pub fn tree(b: *TableBuilder, shapes: skry.ConstSlice(Ui.Shape)) void {
    const v = b.v orelse return;
    const t = &b.n.what.table;
    if (shapes.len != t.keys.len) return log.err("A table has {d} shapes for its {d} keys, so it isn't a tree", .{ shapes.len, t.keys.len });
    const all = v.t.arena.allocator().alloc(Table.Shape, shapes.len) catch return v.failed();
    for (all, shapes.slice()) |*to, s| to.* = .{ .depth = s.depth, .folds = s.folds, .open = s.open, .fixed = s.fixed, .takes = s.takes };
    t.shapes = all;
}

pub fn sorted(b: *TableBuilder, by: skry.Opt(Ui.Sort), changed: Given("sorted", 2)) void {
    const heard = b.hold(changed) orelse return;
    const t = &b.n.what.table;
    t.sorted = heard;
    t.by = by.get();
    for (t.columns, b.sorts) |*one, sorts| one.sorts = sorts;
}

pub fn empty(b: *TableBuilder, text: skry.String) void {
    if (b.v) |v| b.n.what.table.empty = v.copy(text);
}

pub fn picked(b: *TableBuilder, changed: Given("picked", 1)) void {
    b.n.what.table.picked = b.hold(changed) orelse return;
}

pub fn picks(b: *TableBuilder, keys: skry.ConstSlice(u64)) void {
    const v = b.v orelse return;
    b.n.what.table.picks = v.t.arena.allocator().dupe(u64, keys.slice()) catch return v.failed();
}

pub fn lit(b: *TableBuilder, keys: skry.ConstSlice(u64)) void {
    const v = b.v orelse return;
    b.n.what.table.lit = v.t.arena.allocator().dupe(u64, keys.slice()) catch return v.failed();
}

pub fn hovered(b: *TableBuilder, changed: Given("hovered", 1)) void {
    b.n.what.table.hovered = b.hold(changed) orelse return;
}

pub fn opened(b: *TableBuilder, run: Given("opened", 1)) void {
    b.n.what.table.opened = b.hold(run) orelse return;
}

pub fn folded(b: *TableBuilder, changed: Given("folded", 1)) void {
    b.n.what.table.folded = b.hold(changed) orelse return;
}

pub fn dragged(b: *TableBuilder, dropped: Given("dragged", 1)) void {
    b.n.what.table.dragged = b.hold(dropped) orelse return;
}

pub fn show(b: *TableBuilder, keys: skry.ConstSlice(u64)) void {
    const v = b.v orelse return;
    b.n.what.table.show = v.t.arena.allocator().dupe(u64, keys.slice()) catch return v.failed();
}
