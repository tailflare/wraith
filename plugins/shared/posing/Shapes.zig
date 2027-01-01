//! Blend shapes of the selected, as a list, or a tree by mesh. Tool's thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const names = @import("../names.zig");
const pose = @import("../scene/pose.zig");
const Steps = @import("../Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Shapes = @This();

a: std.mem.Allocator,
api: W.Api,
selection: W.Selection,
steps: *Steps,
search: lib_view.Text = .{},

/// One row per name, for every mesh that has it.
linked: bool = true,

rows: lib_view.Tree(Row),

/// Models and meshes the player folded.
folded: std.hash_map.Auto(u64, void) = .empty,

/// Models with shapes, as of the last build.
entities: []const W.EntityId = &.{},

is_changed: bool = false,

/// Holds what the last build showed.
arena: std.heap.ArenaAllocator,

const Row = struct { title: []const u8 = "", slider: ?*Slider = null };

/// The shapes a row sets: one, or all with that name if linked.
const Slider = struct {
    of: *Shapes,
    entity: W.EntityId,
    shapes: []const W.PartId,
    name: []const u8,
    alias: ?[]const u8,
    weight: f64,

    toggle: bool,

    is_changed: bool,
};

pub fn init(a: std.mem.Allocator, api: W.Api, selection: W.Selection, steps: *Steps) Shapes {
    return .{ .a = a, .api = api, .selection = selection, .steps = steps, .rows = .init(a), .arena = .init(a) };
}

pub fn deinit(x: *Shapes) void {
    x.search.deinit();
    x.rows.deinit();
    x.folded.deinit(x.a);
    x.arena.deinit();
}

/// Each frame, as the game's weights change.
pub fn build(x: *Shapes, in: Ui.View) void {
    x.gather() catch |err| std.log.warn("can't show the blend shapes: {t}", .{err});
    const ui = in.with(.{ .spacing = 8 }).column();
    switch (x.api.scene().components(W.BlendShapesOverride).applied()) {
        .yes => {},
        .unneeded => return ui.with(.{ .tone = .quiet }).text("This game has no blend shapes."),
        else => return ui.with(.{ .tone = .quiet }).text("Blend shapes aren't supported in this game."),
    }
    const top = ui.row();
    top.with(.{ .grow = 1 }).search("Search", x.search.get(), .init(x, setSearch));
    top.with(.{ .key = .from("linked"), .icon = .from("link"), .on = x.linked, .tip = .from("Change shapes with the same name on every mesh together") }).button("", .init(x, turnLinked));
    top.with(.{ .key = .from("reset"), .enabled = x.is_changed }).reset("Put them all back to the game's", .init(x, resetAll));
    const t = ui.with(.{ .key = .from("all"), .size = .small }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, x.rows.keys.items), .init(x, showRow));
    t.empty(if (x.selection.all().len == 0) "Select a character to see their shapes." else if (x.entities.len > 0) "No matches." else "No blend shapes.");
    t.tree(@as([]const Ui.Shape, x.rows.shapes.items));
    t.folded(.init(x, setFolded));
}

fn gather(x: *Shapes) !void {
    x.rows.cut(0);
    x.entities = &.{};
    x.is_changed = false;
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var tops: std.ArrayList(W.EntityId) = .empty;
    for (x.selection.all()) |pick| {
        const top = pose.topOf(scene, v, pick.entity);
        if (std.mem.findScalar(W.EntityId, tops.items, top) == null) try tops.append(a, top);
    }
    var all: std.ArrayList(W.EntityId) = .empty;
    for (v.having(W.BlendShapes)) |entity| {
        if (std.mem.findScalar(W.EntityId, tops.items, pose.topOf(scene, v, entity)) == null) continue;
        if ((scene.components(W.BlendShapes).read(v, entity) orelse continue).shapes.slice().len > 0) try all.append(a, entity);
    }
    x.entities = all.items;
    for (all.items) |entity| {
        x.is_changed = x.is_changed or editsOf(scene, v, entity).len > 0;
        // With one model, its name isn't needed
        if (all.items.len == 1) {
            try x.add(v, entity, 0);
            continue;
        }
        const name = if (scene.components(W.Name).read(v, entity)) |n| n.text.slice() else "Model";
        const from = x.rows.len();
        if (try x.head(try a.dupe(u8, name), keyOf(entity, "", ""), 0)) try x.add(v, entity, 1);
        x.dropEmpty(from);
    }
}

/// Under its mesh if they aren't linked.
fn add(x: *Shapes, v: W.SceneView, entity: W.EntityId, depth: u32) !void {
    const a = x.arena.allocator();
    const scene = x.api.scene();
    const shapes = (scene.components(W.BlendShapes).read(v, entity) orelse return).shapes.slice();
    const weights = if (scene.components(W.BlendWeights).read(v, entity)) |w| w.weights.items() else &.{};
    const edits = editsOf(scene, v, entity);
    if (x.linked) {
        var done: std.ArrayList([]const u8) = .empty;
        for (shapes, 0..) |s, i| {
            if (contains(done.items, s.name.slice())) continue;
            try done.append(a, s.name.slice());
            var ids: std.ArrayList(W.PartId) = .empty;
            for (shapes) |o| if (std.mem.eql(u8, o.name.slice(), s.name.slice())) try ids.append(a, o.id);
            try x.addOne(entity, s, "", ids.items, edits, weightOf(edits, weights, s, i), depth);
        }
        return;
    }
    var meshes: std.ArrayList([]const u8) = .empty;
    for (shapes) |s| if (!contains(meshes.items, s.mesh.slice())) try meshes.append(a, s.mesh.slice());
    for (meshes.items) |mesh| {
        const from = x.rows.len();
        if (try x.head(if (mesh.len > 0) try a.dupe(u8, mesh) else "Mesh", keyOf(entity, mesh, ""), depth)) for (shapes, 0..) |s, i| {
            if (std.mem.eql(u8, s.mesh.slice(), mesh)) try x.addOne(entity, s, mesh, try a.dupe(W.PartId, &.{s.id}), edits, weightOf(edits, weights, s, i), depth + 1);
        }
        x.dropEmpty(from);
    }
}

/// True if it's open.
fn head(x: *Shapes, title: []const u8, key: u64, depth: u32) !bool {
    const is_open = x.search.get().len > 0 or !x.folded.contains(key);
    try x.rows.add(.{ .title = title }, key, .{ .depth = depth, .folds = true, .open = is_open });
    return is_open;
}

/// Removes the heading at `from` if a search found nothing in it.
fn dropEmpty(x: *Shapes, from: usize) void {
    if (x.search.get().len > 0 and x.rows.len() == from + 1) x.rows.cut(from);
}

fn addOne(x: *Shapes, entity: W.EntityId, s: W.BlendShape, mesh: []const u8, ids: []const W.PartId, edits: []const W.BlendShapeOverride, weight: f64, depth: u32) !void {
    const a = x.arena.allocator();
    const name = try a.dupe(u8, s.name.slice());
    const alias = try names.aliasOf(a, x.api, W.ShapeNames, name);
    if (!names.matches(alias, name, x.search.get())) return;
    const is_changed = for (ids) |id| {
        if (find(edits, id) != null) break true;
    } else false;
    const one = try a.create(Slider);
    one.* = .{ .of = x, .entity = entity, .shapes = ids, .name = name, .alias = alias, .weight = weight, .toggle = s.toggle, .is_changed = is_changed };
    // A mesh can have two with the same name
    const key = if (x.linked) keyOf(entity, mesh, name) else keyOf(entity, mesh, name) ^ @backingInt(s.id);
    try x.rows.add(.{ .slider = one }, key, .{ .depth = depth });
}

fn keyOf(entity: W.EntityId, mesh: []const u8, name: []const u8) u64 {
    var h: std.hash.Wyhash = .init(@backingInt(entity));
    std.hash.autoHashStrat(&h, mesh, .Deep);
    std.hash.autoHashStrat(&h, name, .Deep);
    return h.final();
}

fn showRow(x: *Shapes, ui: Ui.View, i: u64) void {
    const row = x.rows.at(i) orelse return;
    const in = ui.with(.{ .grow = 1 }).row();
    const one = row.slider orelse return in.with(.{ .grow = 1, .cut = true, .icon = .from("box"), .tone = .second }).text(row.title);
    if (one.toggle) {
        in.with(.{ .key = .from("on"), .size = .small }).toggle(one.alias orelse one.name, one.weight >= 0.5, .init(one, setOn));
        in.with(.{ .key = .from("name"), .tone = .quiet, .grow = 1, .cut = true }).text(if (one.alias != null) one.name else "");
    } else {
        names.show(in, one.alias, one.name, .plain);
        in.with(.{ .key = .from("weight"), .width = 150 }).slider("", one.weight, .{ .min = 0, .max = 1, .step = 0.01 }, .init(one, setWeight));
    }
    if (one.is_changed) in.with(.{ .key = .from("reset") }).reset("Back to the game's", .init(one, reset));
}

fn setFolded(x: *Shapes, key: u64, open: bool) void {
    if (open) _ = x.folded.remove(key) else x.folded.put(x.a, key, {}) catch return;
}

fn setSearch(x: *Shapes, to: []const u8) void {
    x.search.set(x.a, to) catch return;
}

fn turnLinked(x: *Shapes) void {
    x.linked = !x.linked;
}

fn weightOf(edits: []const W.BlendShapeOverride, weights: []const f64, s: W.BlendShape, i: usize) f64 {
    return if (find(edits, s.id)) |e| e.weight else if (i < weights.len) weights[i] else 0;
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

fn setOn(r: *Slider, on: bool) void {
    set(r, if (on) 1 else 0);
}

fn setWeight(r: *Slider, to: f64) void {
    set(r, to);
}

fn resetAll(x: *Shapes) void {
    for (x.entities) |entity| x.write(entity, &.{}) catch |err| std.log.warn("can't reset the blend shapes: {t}", .{err});
    x.steps.did("Reset blend shapes");
}

fn reset(r: *Slider) void {
    change(r, null) catch |err| std.log.warn("can't reset the blend shape: {t}", .{err});
    r.of.steps.did("Reset blend shape");
}

/// Removes the override if `all` is empty.
fn write(x: *Shapes, entity: W.EntityId, all: []const W.BlendShapeOverride) !void {
    const overrides = x.api.scene().components(W.BlendShapesOverride);
    if (all.len > 0) return overrides.set(entity, .{ .shapes = .from(all) });
    overrides.remove(entity) catch |err| if (err != error.NotFound) return err;
}

/// Null removes the override.
fn change(r: *Slider, to: ?f64) !void {
    const x = r.of;
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var all: std.ArrayList(W.BlendShapeOverride) = .empty;
    defer all.deinit(x.a);
    for (editsOf(scene, v, r.entity)) |e| if (std.mem.findScalar(W.PartId, r.shapes, e.shape) == null) try all.append(x.a, e);
    if (to) |weight| for (r.shapes) |shape| try all.append(x.a, .{ .shape = shape, .weight = weight });
    try x.write(r.entity, all.items);
}

fn set(r: *Slider, to: f64) void {
    change(r, to) catch |err| std.log.warn("can't change the blend shape: {t}", .{err});
    r.of.steps.did("Blend shape");
}
