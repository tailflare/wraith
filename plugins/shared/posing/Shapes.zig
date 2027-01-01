//! Blend shapes of the selected, by mesh. Tool's thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const names = @import("../names.zig");
const pose = @import("../scene/pose.zig");
const Steps = @import("../Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Shapes = @This();

a: std.mem.Allocator,
api: W.Api,
selection: W.Selection,
steps: *Steps,
search: lib_view.Text = .{},

/// One slider per name, for every mesh that has it.
linked: bool = true,

/// Holds what the last build showed.
arena: std.heap.ArenaAllocator,

/// The shapes a slider sets: one, or linked, each of that name.
const Row = struct { of: *Shapes, entity: W.EntityId, shapes: []const W.PartId };

pub fn init(a: std.mem.Allocator, api: W.Api, selection: W.Selection, steps: *Steps) Shapes {
    return .{ .a = a, .api = api, .selection = selection, .steps = steps, .arena = .init(a) };
}

pub fn deinit(x: *Shapes) void {
    x.search.deinit();
    x.arena.deinit();
}

/// Each frame, as the game's weights change.
pub fn build(x: *Shapes, in: Ui.View) void {
    x.describe(in) catch |err| std.log.warn("can't show the blend shapes: {t}", .{err});
}

fn describe(x: *Shapes, in: Ui.View) !void {
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    const ui = in.with(.{ .spacing = 6 }).column();
    const scene = x.api.scene();
    switch (scene.components(W.BlendShapesOverride).applied()) {
        .yes => {},
        .unneeded => return ui.with(.{ .tone = .quiet }).text("This game has no blend shapes."),
        else => return ui.with(.{ .tone = .quiet }).text("Blend shapes aren't supported in this game."),
    }
    ui.search("Search", x.search.get(), .init(x, setSearch));
    ui.toggle("Same name on every mesh", x.linked, .init(x, setLinked));
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var tops: std.ArrayList(W.EntityId) = .empty;
    for (x.selection.all()) |pick| {
        const top = pose.topOf(scene, v, pick.entity);
        if (std.mem.findScalar(W.EntityId, tops.items, top) == null) try tops.append(a, top);
    }
    var any = false;
    for (v.having(W.BlendShapes)) |entity| {
        if (std.mem.findScalar(W.EntityId, tops.items, pose.topOf(scene, v, entity)) == null) continue;
        const shapes = (scene.components(W.BlendShapes).read(v, entity) orelse continue).shapes.slice();
        if (shapes.len == 0) continue;
        any = true;
        const weights = if (scene.components(W.BlendWeights).read(v, entity)) |w| w.weights.items() else &.{};
        try x.shown(ui.with(.{ .key = .from(try std.fmt.allocPrint(a, "{d}", .{@backingInt(entity)})), .spacing = 6 }).column(), entity, shapes, weights, editsOf(scene, v, entity));
    }
    if (!any) ui.with(.{ .tone = .quiet }).text(if (tops.items.len == 0) "Nothing selected." else "No blend shapes.");
}

/// A section for each of its meshes, or with `linked` one list by name.
fn shown(x: *Shapes, ui: Ui.View, of: W.EntityId, shapes: []const W.BlendShape, weights: []const f64, edits: []const W.BlendShapeOverride) !void {
    const a = x.arena.allocator();
    const reset = try a.create(Row);
    reset.* = .{ .of = x, .entity = of, .shapes = &.{} };
    ui.with(.{ .key = .from("reset"), .enabled = edits.len > 0, .tip = .from("Back to the game's") }).reset("Reset", .init(reset, resetAll));
    const wanted = x.search.get();
    if (x.linked) {
        var done: std.ArrayList([]const u8) = .empty;
        for (shapes, 0..) |s, i| {
            const name = s.name.slice();
            if (contains(done.items, name)) continue;
            try done.append(a, name);
            const alias = try names.aliasOf(a, x.api, W.ShapeNames, name);
            if (!names.matches(alias, name, wanted)) continue;
            var ids: std.ArrayList(W.PartId) = .empty;
            for (shapes) |o| if (std.mem.eql(u8, o.name.slice(), name)) try ids.append(a, o.id);
            try x.slider(ui.with(.{ .key = .from(name) }), of, s, try names.both(a, alias, name), ids.items, weightOf(edits, weights, s, i));
        }
        return;
    }
    var meshes: std.ArrayList([]const u8) = .empty;
    for (shapes) |s| if (!contains(meshes.items, s.mesh.slice())) try meshes.append(a, s.mesh.slice());
    for (meshes.items) |mesh| {
        var in: ?Ui.View = null;
        for (shapes, 0..) |s, i| {
            if (!std.mem.eql(u8, s.mesh.slice(), mesh)) continue;
            const alias = try names.aliasOf(a, x.api, W.ShapeNames, s.name.slice());
            if (!names.matches(alias, s.name.slice(), wanted)) continue;
            const section = in orelse ui.with(.{ .key = .from(mesh), .spacing = 4 }).section(if (mesh.len > 0) mesh else "Mesh");
            in = section;
            const ids = try a.dupe(W.PartId, &.{s.id});
            try x.slider(section.with(.{ .key = .from(try std.fmt.allocPrint(a, "{d}", .{i})) }), of, s, try names.both(a, alias, s.name.slice()), ids, weightOf(edits, weights, s, i));
        }
    }
}

fn slider(x: *Shapes, at: Ui.View, of: W.EntityId, s: W.BlendShape, label: []const u8, ids: []const W.PartId, weight: f64) !void {
    const row = try x.arena.allocator().create(Row);
    row.* = .{ .of = x, .entity = of, .shapes = ids };
    if (s.toggle) at.toggle(label, weight >= 0.5, .init(row, setOn)) else at.slider(label, weight, .{ .min = 0, .max = 1, .step = 0.01 }, .init(row, setWeight));
}

fn weightOf(edits: []const W.BlendShapeOverride, weights: []const f64, s: W.BlendShape, i: usize) f64 {
    return if (find(edits, s.id)) |e| e.weight else if (i < weights.len) weights[i] else 0;
}

fn setSearch(x: *Shapes, to: []const u8) void {
    x.search.set(x.a, to) catch return;
}

fn setLinked(x: *Shapes, on: bool) void {
    x.linked = on;
}

fn contains(all: []const []const u8, one: []const u8) bool {
    for (all) |x| if (std.mem.eql(u8, x, one)) return true;
    return false;
}

fn editsOf(scene: W.Scene, v: W.SceneView, one: W.EntityId) []const W.BlendShapeOverride {
    return if (scene.components(W.BlendShapesOverride).read(v, one)) |x| x.shapes.slice() else &.{};
}

fn find(edits: []const W.BlendShapeOverride, shape: W.PartId) ?W.BlendShapeOverride {
    for (edits) |e| if (e.shape == shape) return e;
    return null;
}

fn setOn(r: *Row, on: bool) void {
    set(r, if (on) 1 else 0);
}

fn setWeight(r: *Row, to: f64) void {
    set(r, to);
}

fn resetAll(r: *Row) void {
    const x = r.of;
    x.api.scene().components(W.BlendShapesOverride).remove(r.entity) catch |err| if (err != error.NotFound) std.log.warn("can't reset the blend shapes: {t}", .{err});
    x.steps.did("Reset blend shapes");
}

/// Its override's weight, in place of what it had.
fn put(r: *Row, to: f64) !void {
    const x = r.of;
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var all: std.ArrayList(W.BlendShapeOverride) = .empty;
    defer all.deinit(x.a);
    try all.appendSlice(x.a, editsOf(scene, v, r.entity));
    for (r.shapes) |shape| {
        for (all.items) |*e| {
            if (e.shape != shape) continue;
            e.weight = to;
            break;
        } else try all.append(x.a, .{ .shape = shape, .weight = to });
    }
    try scene.components(W.BlendShapesOverride).set(r.entity, .{ .shapes = .from(@as([]const W.BlendShapeOverride, all.items)) });
}

fn set(r: *Row, to: f64) void {
    put(r, to) catch |err| std.log.warn("can't change the blend shape: {t}", .{err});
    r.of.steps.did("Blend shape");
}
