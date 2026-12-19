//! Blend shapes of the selected, by mesh: a slider each, or a box for one that's on or off. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const pose = @import("pose.zig");
const Steps = @import("Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Shapes = @This();

a: std.mem.Allocator,
api: W.Api,
picker: W.Picker,
steps: *Steps,

/// Holds what the last build showed.
arena: std.heap.ArenaAllocator,

const Row = struct { of: *Shapes, entity: W.EntityId, shape: W.PartId };

pub fn init(a: std.mem.Allocator, api: W.Api, picker: W.Picker, steps: *Steps) Shapes {
    return .{ .a = a, .api = api, .picker = picker, .steps = steps, .arena = .init(a) };
}

pub fn deinit(x: *Shapes) void {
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
        .unneeded => return ui.with(.{ .tone = .quiet }).text(.from("This game has no blend shapes.")),
        else => return ui.with(.{ .tone = .quiet }).text(.from("Blend shapes aren't supported in this game.")),
    }
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var tops: std.ArrayList(W.EntityId) = .empty;
    for (x.picker.all().slice()) |pick| {
        const top = pose.topOf(scene, v, pick.entity);
        if (std.mem.findScalar(W.EntityId, tops.items, top) == null) try tops.append(a, top);
    }
    var any = false;
    for (v.having(.from("Wraith.BlendShapes")).slice()) |entity| {
        if (std.mem.findScalar(W.EntityId, tops.items, pose.topOf(scene, v, entity)) == null) continue;
        const shapes = (scene.components(W.BlendShapes).read(v, entity) orelse continue).shapes.slice();
        if (shapes.len == 0) continue;
        any = true;
        const weights = if (scene.components(W.BlendWeights).read(v, entity)) |w| w.weights.items().slice() else &.{};
        try x.shown(ui.with(.{ .key = .from(try std.fmt.allocPrint(a, "{d}", .{@backingInt(entity)})), .spacing = 6 }).column(), entity, shapes, weights, editsOf(scene, v, entity));
    }
    if (!any) ui.with(.{ .tone = .quiet }).text(.from(if (tops.items.len == 0) "Nothing selected." else "No blend shapes."));
}

/// A section for each of its meshes.
fn shown(x: *Shapes, ui: Ui.View, of: W.EntityId, shapes: []const W.BlendShape, weights: []const f32, edits: []const W.BlendShapeOverride) !void {
    const a = x.arena.allocator();
    const reset = try a.create(Row);
    reset.* = .{ .of = x, .entity = of, .shape = @fromBackingInt(0) };
    ui.with(.{ .key = .from("reset"), .enabled = edits.len > 0, .tip = .from("Back to the game's") }).reset(.from("Reset"), .init(reset, resetAll));
    var meshes: std.ArrayList([]const u8) = .empty;
    for (shapes) |s| if (!contains(meshes.items, s.mesh.slice())) try meshes.append(a, s.mesh.slice());
    for (meshes.items) |mesh| {
        const in = ui.with(.{ .key = .from(mesh), .spacing = 4 }).section(.from(if (mesh.len > 0) mesh else "Mesh"));
        for (shapes, 0..) |s, i| {
            if (!std.mem.eql(u8, s.mesh.slice(), mesh)) continue;
            const row = try a.create(Row);
            row.* = .{ .of = x, .entity = of, .shape = s.id };
            const weight = if (find(edits, s.id)) |e| e.weight else if (i < weights.len) weights[i] else 0;
            const at = in.with(.{ .key = .from(try std.fmt.allocPrint(a, "{d}", .{i})) });
            if (s.toggle) at.toggle(s.name, weight >= 0.5, .init(row, setOn)) else at.slider(s.name, weight, .{ .min = 0, .max = 1, .step = 0.01 }, .init(row, setWeight));
        }
    }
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

fn setWeight(r: *Row, to: f32) void {
    set(r, to);
}

fn resetAll(r: *Row) void {
    const x = r.of;
    x.api.scene().components(W.BlendShapesOverride).remove(r.entity).check() catch |err| if (err != error.NotFound) std.log.warn("can't reset the blend shapes: {t}", .{err});
    x.steps.did("Reset blend shapes");
}

/// Its override's weight, in place of what it had.
fn put(r: *Row, to: f32) !void {
    const x = r.of;
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var all: std.ArrayList(W.BlendShapeOverride) = .empty;
    defer all.deinit(x.a);
    try all.appendSlice(x.a, editsOf(scene, v, r.entity));
    for (all.items) |*e| {
        if (e.shape != r.shape) continue;
        e.weight = to;
        break;
    } else try all.append(x.a, .{ .shape = r.shape, .weight = to });
    try scene.components(W.BlendShapesOverride).set(r.entity, .{ .shapes = .from(@as([]const W.BlendShapeOverride, all.items)) }).check();
}

fn set(r: *Row, to: f32) void {
    put(r, to) catch |err| std.log.warn("can't change the blend shape: {t}", .{err});
    r.of.steps.did("Blend shape");
}
