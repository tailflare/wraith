//! What's been changed in the scene and what was added, for a tree that marks it, and undoing all of it. Tool's thread only.

const std = @import("std");
const Nodes = @import("Nodes.zig");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Changes = @This();

a: std.mem.Allocator,
api: W.Api,

/// By a row's key, which an entity's is its id.
marks: std.hash_map.Auto(u64, Mark) = .empty,

/// Anything's changed or added.
any: bool = false,

/// Of what's changed and added, as last read.
was: u64 = 0,

read_at: f64 = -every,

pub const Mark = enum {
    /// Only something under it is changed or added.
    inside,

    changed,
    added,
};

/// How often it's read, in seconds.
const every = 0.25;

/// What adds cameras. Each has a mark of its own.
const adds_cameras = "Wraith.AddedCameras";

pub fn deinit(c: *Changes) void {
    c.marks.deinit(c.a);
}

/// Each frame. True if what's changed or added did, so `mark` is to be called.
pub fn follow(c: *Changes) bool {
    const now = c.api.time().real();
    if (now - c.read_at < every) return false;
    c.read_at = now;
    const v = c.api.scene().view();
    if (v.table == null) return false;
    defer v.drop();
    const edits = v.edits();
    const added = addedIn(v);
    var h: std.hash.Wyhash = .init(0);
    for (edits) |*one| std.hash.autoHash(&h, one.entity);
    for (added) |all| {
        std.hash.autoHash(&h, all.len);
        h.update(std.mem.sliceAsBytes(all));
    }
    const is = h.final();
    if (is == c.was) return false;
    c.was = is;
    c.any = edits.len > 0 or added[0].len > 0 or added[1].len > 0;
    return true;
}

fn addedIn(v: W.SceneView) [2][]const W.EntityId {
    return .{ v.having(W.Created), v.having(W.AddedCamera) };
}

/// Marks what's changed and added, and the rows they're in, which `tree`'s `above` says.
pub fn mark(c: *Changes, tree: anytype) error{OutOfMemory}!void {
    c.marks.clearRetainingCapacity();
    const v = c.api.scene().view();
    if (v.table == null) return;
    defer v.drop();
    for (v.edits()) |*one| if (!std.mem.eql(u8, one.component.slice(), adds_cameras)) try c.raise(tree, one.entity, .changed);
    for (addedIn(v)) |all| for (all) |one| try c.raise(tree, one, .added);
}

fn raise(c: *Changes, tree: anytype, entity: W.EntityId, as: Mark) !void {
    const key = @backingInt(entity);
    const at = try c.marks.getOrPutValue(c.a, key, as);
    at.value_ptr.* = @fromBackingInt(@max(@backingInt(at.value_ptr.*), @backingInt(as)));
    var up = Nodes.over(tree, key);
    while (up.next()) |x| {
        // Those it's in are too
        if ((try c.marks.getOrPutValue(c.a, x, .inside)).found_existing) return;
    }
}

pub fn of(c: *const Changes, key: u64) ?Mark {
    return c.marks.get(key);
}

/// The colour of its name, null for the usual one.
pub fn toneOf(m: ?Mark) ?Ui.Tone {
    return switch (m orelse return null) {
        .inside => null,
        .changed => .changed,
        .added => .added,
    };
}

/// At the end of a row, `in`, whose name isn't coloured for what's under it.
pub fn dot(in: Ui.View, m: ?Mark) void {
    if (m == .inside) in.with(.{ .key = .from("inside"), .tone = .changed, .tip = .from("Something in it was changed or added") }).text("•");
}

/// Under a tree with changes: undoes them all, away from what's clicked to look for something.
pub fn foot(ui: Ui.View, clicked: @typeInfo(@TypeOf(Ui.View.button)).@"fn".param_types[2].?) void {
    ui.with(.{ .key = .from("foot") }).toolbar().with(.{ .key = .from("reset all"), .grow = 1, .icon = .from("rotate-ccw"), .tip = .from(reset_tip) }).button("Reset all", clicked);
}

pub const reset_tip = "Undo every change and delete everything added";

/// Undoes every edit and deletes what was added, as one step.
pub fn reset(c: *Changes) void {
    const scene = c.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    resetOf(scene, v.edits());
    const made = v.having(W.Created);
    for (made) |one| scene.delete(one) catch |err| switch (err) {
        // Gone with what it was on
        error.NotFound => {},
        else => std.log.warn("can't delete it: {t}", .{err}),
    };
    var left: std.ArrayList(W.Pick) = .empty;
    defer left.deinit(c.a);
    const selection = scene.selection();
    for (selection.all()) |pick| if (std.mem.findScalar(W.EntityId, made, pick.entity) == null) left.append(c.a, pick) catch return;
    selection.set(@as([]const W.Pick, left.items));
    c.api.history().step("Reset all");
    c.read_at = -every;
}

/// Undoes these.
pub fn resetOf(scene: W.Scene, edits: []const W.EntityEdit) void {
    for (edits) |one| scene.letGoNamed(one.entity, one.component.slice()) catch |err| std.log.warn("can't reset {s}: {t}", .{ one.component.slice(), err });
}
