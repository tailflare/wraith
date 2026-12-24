//! The `Wraith.Ui.Editing` for an editor being built. Adds its handlers to the node.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const Builder = @import("Builder.zig");
const Tree = @import("Tree.zig");

const EditorBuilder = @This();

/// Null if it doesn't exist, so its handlers are dropped.
v: ?*Builder = null,

n: *Tree.Node = undefined,

fn Given(comptime function: []const u8) type {
    return Tree.GivenIn(Ui.Editing, function, 1);
}

/// Dropped with the tree.
fn hold(b: *EditorBuilder, f: anytype) ?@TypeOf(f) {
    if (b.v) |v| return v.dropLater(f);
    if (f.table) |t| if (t.drop) |drop| drop(f.self);
    return null;
}

pub fn changed(b: *EditorBuilder, run: Given("changed")) void {
    b.n.what.editor.changed = b.hold(run) orelse return;
}

pub fn entered(b: *EditorBuilder, run: Given("entered")) void {
    b.n.what.editor.entered = b.hold(run) orelse return;
}

pub fn stepped(b: *EditorBuilder, run: Given("stepped")) void {
    b.n.what.editor.stepped = b.hold(run) orelse return;
}

pub fn completes(b: *EditorBuilder, ask: Given("completes")) void {
    b.n.what.editor.completes = b.hold(ask) orelse return;
}
