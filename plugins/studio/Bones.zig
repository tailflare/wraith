//! The selected models' bones as a tree, with anything attached to a bone under it. Follows Studio's selection. Window thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const Marks = @import("Marks.zig");
const pose = @import("pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Bones = @This();

a: std.mem.Allocator,
api: W.Api,
marks: *Marks,

/// Owned by Studio.
picker: W.Picker,

/// Its panel, rebuilt when it changes.
panel: W.DockPanel = .none,
search: lib_view.Text = .{},

/// Rows folded or opened by the player. A model on another's starts folded, and the rest open.
turned: std.hash_map.Auto(u64, void) = .empty,

/// The picks it has opened to, by the picker's `revision`.
opened_to: ?u64 = null,

/// Holds everything below, from the last build.
arena: std.heap.ArenaAllocator,
rows: std.ArrayList(Row) = .empty,
keys: std.ArrayList(u64) = .empty,
shapes: std.ArrayList(Ui.Shape) = .empty,

/// Every model in the scene, visible or not.
models: std.ArrayList(W.EntityId) = .empty,
under: []const Under = &.{},

/// The selected rows' keys.
chosen: []const u64 = &.{},

/// The keys of the models with a selected bone.
lit: []const u64 = &.{},

/// Hashes of the attachments and poses, and of the scene's entities, as shown.
arranged: u64 = 0,
generation: u64 = 0,

const Row = struct { entity: W.EntityId, part: ?W.PartId, name: []const u8, posed: bool, has_ik: bool = false };

/// An entity with bones, attached to another with bones.
const Under = struct { entity: W.EntityId, name: []const u8, on: W.EntityId, bone: ?W.PartId };

pub fn init(a: std.mem.Allocator, api: W.Api, marks: *Marks, picker: W.Picker) Bones {
    return .{ .a = a, .api = api, .marks = marks, .picker = picker, .arena = .init(a) };
}

pub fn deinit(b: *Bones) void {
    b.search.deinit();
    b.turned.deinit(b.a);
    b.arena.deinit();
}

/// No part has one as high.
fn keyOf(entity: W.EntityId, part: ?W.PartId) u64 {
    return if (part) |id| @backingInt(id) else @as(u64, @backingInt(entity)) | (1 << 63);
}

/// Reads the current selection before it's `build`t.
pub fn gather(b: *Bones) !void {
    _ = b.arena.reset(.retain_capacity);
    b.rows = .empty;
    b.keys = .empty;
    b.shapes = .empty;
    b.models = .empty;
    b.under = &.{};
    b.chosen = &.{};
    b.lit = &.{};
    const picks = b.picker.all().slice();
    const a = b.arena.allocator();
    const scene = b.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    b.under = try underOf(a, scene, v);
    b.generation = v.generation();
    const revision = b.picker.revision();
    if (b.opened_to != revision) for (picks) |pick| try b.openTo(scene, v, pick);
    b.opened_to = revision;
    for (picks) |pick| {
        const top = pose.topOf(scene, v, pick.entity);
        if (scene.components(W.Skeleton).read(v, top) == null) continue;
        if (std.mem.findScalar(W.EntityId, b.models.items, top) != null) continue;
        const name = if (scene.components(W.Name).read(v, top)) |x| x.text.slice() else "Model";
        try b.model(v, top, try a.dupe(u8, name), 0, false);
    }
    b.arranged = b.hashOf(v);
    const chosen = try a.alloc(u64, picks.len);
    for (chosen, picks) |*key, pick| key.* = keyOf(pick.entity, pick.part.get());
    b.chosen = chosen;
    var lit: std.ArrayList(u64) = .empty;
    for (picks) |pick| {
        var it: pose.Owners = .{ .scene = scene, .view = v, .at = pick.entity };
        while (it.next()) |one| {
            const key = keyOf(one, null);
            if (std.mem.findScalar(u64, lit.items, key) == null) try lit.append(a, key);
        }
    }
    b.lit = lit.items;
}

pub fn build(b: *Bones, ui: Ui.View) void {
    ui.search(.from("Search"), .from(b.search.get()), .init(b, setSearch));
    const t = ui.with(.{ .key = .from("all"), .size = .small }).tableOf(.from(&[_]Ui.Column{.{ .sorts = false }}), .from(@as([]const u64, b.keys.items)), .init(b, row));
    t.empty(.from(if (b.isSearching() and b.models.items.len > 0) "No matches." else if (b.chosen.len == 0) "Select a character to see their bones." else "No bones."));
    t.tree(.from(@as([]const Ui.Shape, b.shapes.items)));
    t.picks(.from(b.chosen));
    t.lit(.from(b.lit));
    t.picked(.init(b, setPicks));
    t.hovered(.init(b, setHovered));
    t.folded(.init(b, setFolded));
}

/// Unfolds all that `pick` is in.
fn openTo(b: *Bones, scene: W.Scene, v: W.SceneView, pick: W.Pick) !void {
    var entity = pick.entity;
    var part = pick.part.get();
    const top = pose.topOf(scene, v, entity);
    // Never deeper than the number of entities
    for (0..64) |_| {
        if (part) |id| {
            const bones = pose.bonesOf(scene, v, entity);
            var on = pose.parentOf(bones, id);
            while (on) |one| : (on = pose.parentOf(bones, one)) _ = b.turned.remove(keyOf(entity, one));
            try b.unfold(entity, entity != top);
        }
        if (entity == top) return;
        const parent = scene.components(W.Parent).read(v, entity) orelse return;
        entity = parent.entity;
        part = parent.bone.get();
        if (part) |id| _ = b.turned.remove(keyOf(entity, id)) else try b.unfold(entity, entity != top);
    }
}

/// A model on another's starts folded.
fn unfold(b: *Bones, entity: W.EntityId, is_on: bool) !void {
    const key = keyOf(entity, null);
    if (is_on) try b.turned.put(b.a, key, {}) else _ = b.turned.remove(key);
}

fn underOf(a: std.mem.Allocator, scene: W.Scene, v: W.SceneView) ![]const Under {
    var out: std.ArrayList(Under) = .empty;
    for (v.entities().slice()) |*one| {
        if (one.parent == W.game_entity or one.parent == one.entity) continue;
        if (scene.components(W.Skeleton).read(v, one.entity) == null or scene.components(W.Skeleton).read(v, one.parent) == null) continue;
        const joint = if (scene.components(W.Parent).read(v, one.entity)) |x| x.bone.get() else null;
        try out.append(a, .{ .entity = one.entity, .name = try a.dupe(u8, one.name.slice()), .on = one.parent, .bone = joint });
    }
    return out.items;
}

/// Its row, its bones, and what's attached to them.
fn model(b: *Bones, v: W.SceneView, entity: W.EntityId, name: []const u8, depth: u32, is_on: bool) error{OutOfMemory}!void {
    if (std.mem.findScalar(W.EntityId, b.models.items, entity) != null) return;
    const a = b.arena.allocator();
    const scene = b.api.scene();
    try b.models.append(a, entity);
    const key = keyOf(entity, null);
    const is_open = b.isSearching() or b.turned.contains(key) == is_on;
    const edits = pose.editsOf(scene, v, entity);
    try b.add(.{ .entity = entity, .part = null, .name = name, .posed = pose.isPosed(scene, v, entity) }, .{ .depth = depth, .folds = true, .open = is_open });

    const bones = pose.bonesOf(scene, v, entity);
    const tree: Bony = .{ .entity = entity, .bones = bones, .edits = edits, .chains = pose.chainsOf(scene, v, entity), .first = try a.alloc(?u32, bones.len), .next = try a.alloc(?u32, bones.len) };
    @memset(tree.first, null);
    var tops: ?u32 = null;
    var i = bones.len;
    while (i > 0) {
        i -= 1;
        // What only follows another's isn't its own to pose
        if (bones[i].copies.get() != null) continue;
        const on = if (bones[i].parent.get()) |p| (if (p < i and bones[p].copies.get() == null) &tree.first[p] else &tops) else &tops;
        tree.next[i] = on.*;
        on.* = @intCast(i);
    }
    // Its bone is unknown or gone
    for (b.under) |*x| if (x.on == entity) {
        const is_known = if (x.bone) |id| pose.indexOf(bones, id) != null else false;
        if (!is_known) if (is_open) try b.model(v, x.entity, x.name, depth + 1, true) else try b.unseen(x.entity);
    };
    var it = tops;
    while (it) |at| : (it = tree.next[at]) try b.bone(v, &tree, at, depth + 1, is_open);
}

/// A model's bones, each with its first child and next sibling.
const Bony = struct { entity: W.EntityId, bones: []const W.Bone, edits: []const W.BoneOverride, chains: []const W.IkChain, first: []?u32, next: []?u32 };

fn bone(b: *Bones, v: W.SceneView, tree: *const Bony, i: u32, depth: u32, is_seen: bool) error{OutOfMemory}!void {
    const one = &tree.bones[i];
    const key = keyOf(tree.entity, one.id);
    const is_open = is_seen and (b.isSearching() or !b.turned.contains(key));
    const has = for (b.under) |*x| {
        if (x.on == tree.entity and std.meta.eql(x.bone, @as(?W.PartId, one.id))) break true;
    } else false;
    if (is_seen) try b.add(
        .{ .entity = tree.entity, .part = one.id, .name = try b.arena.allocator().dupe(u8, one.name.slice()), .posed = pose.find(tree.edits, one.id) != null, .has_ik = pose.chainAt(tree.chains, one.id) != null },
        .{ .depth = depth, .folds = has or tree.first[i] != null, .open = is_open },
    );
    if (has) for (b.under) |*x| if (x.on == tree.entity and std.meta.eql(x.bone, @as(?W.PartId, one.id))) {
        if (is_open) try b.model(v, x.entity, x.name, depth + 1, true) else try b.unseen(x.entity);
    };
    var it = tree.first[i];
    while (it) |at| : (it = tree.next[at]) try b.bone(v, tree, at, depth + 1, is_open);
}

/// Adds a folded one's bones and attachments, without rows.
fn unseen(b: *Bones, entity: W.EntityId) error{OutOfMemory}!void {
    if (std.mem.findScalar(W.EntityId, b.models.items, entity) != null) return;
    try b.models.append(b.arena.allocator(), entity);
    for (b.under) |*x| if (x.on == entity) try b.unseen(x.entity);
}

fn add(b: *Bones, one: Row, shape: Ui.Shape) !void {
    if (b.isSearching() and std.ascii.findIgnoreCase(one.name, b.search.get()) == null) return;
    const a = b.arena.allocator();
    try b.rows.append(a, one);
    try b.keys.append(a, keyOf(one.entity, one.part));
    try b.shapes.append(a, if (b.isSearching()) .{} else shape);
}

fn row(b: *Bones, ui: Ui.View, i: u64) void {
    if (i >= b.rows.items.len) return;
    const one = &b.rows.items[@intCast(i)];
    const in = ui.with(.{ .grow = 1 }).row();
    in.with(.{ .grow = 1, .cut = true, .icon = .from(if (one.part == null) "box" else ""), .tone = if (one.part == null) .second else .plain }).text(.from(one.name));
    if (one.has_ik) in.with(.{ .key = .from("ik"), .tone = .main, .size = .small }).tag(.from("IK"));
    if (one.posed) in.with(.{ .key = .from("posed"), .tone = .second, .size = .small }).tag(.from("Posed"));
}

/// Anything not in the tree stays selected.
fn setPicks(b: *Bones, keys: skry.ConstSlice(u64)) void {
    b.choose(keys.slice()) catch |err| std.log.warn("can't select bones: {t}", .{err});
}

fn choose(b: *Bones, keys: []const u64) !void {
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(b.a);
    for (b.picker.all().slice()) |x| {
        if (std.mem.findScalar(W.EntityId, b.models.items, x.entity) == null) try picks.append(b.a, x);
    }
    for (b.rows.items, b.keys.items) |*one, key| {
        if (std.mem.findScalar(u64, keys, key) != null) try picks.append(b.a, .{ .entity = one.entity, .part = if (one.part) |id| .from(id) else .none });
    }
    // Otherwise it'd disappear when deselected
    if (keys.len == 0 and b.models.items.len > 0) try picks.append(b.a, .{ .entity = b.models.items[0] });
    b.picker.set(.from(@as([]const W.Pick, picks.items)));
}

/// It's lit where it is in the game.
fn setHovered(b: *Bones, key: skry.Opt(u64)) void {
    const i = std.mem.findScalar(u64, b.keys.items, key.get() orelse return b.marks.light(null)) orelse return b.marks.light(null);
    const one = &b.rows.items[i];
    b.marks.light(.{ .entity = one.entity, .part = if (one.part) |id| .from(id) else .none });
}

fn setFolded(b: *Bones, key: u64, _: bool) void {
    if (!b.turned.remove(key)) b.turned.put(b.a, key, {}) catch return;
    if (b.panel.table != null) b.panel.changed();
}

fn setSearch(b: *Bones, to: skry.String) void {
    b.search.set(b.a, to.slice()) catch return;
    if (b.panel.table != null) b.panel.changed();
}

fn isSearching(b: *const Bones) bool {
    return b.search.get().len > 0;
}

fn hashOf(b: *const Bones, v: W.SceneView) u64 {
    const scene = b.api.scene();
    var h: std.hash.Wyhash = .init(0);
    for (b.models.items) |one| {
        std.hash.autoHash(&h, .{ @backingInt(one), scene.components(W.Skeleton).generation(v, one), scene.components(W.Parent).generation(v, one) });
        for (pose.editsOf(scene, v, one)) |*e| std.hash.autoHash(&h, e.bone);
        for (pose.chainsOf(scene, v, one)) |*c| std.hash.autoHash(&h, .{ c.tip, true });
    }
    return h.final();
}

/// Whether the attachments have changed since it was built.
pub fn isOld(b: *Bones, v: W.SceneView) bool {
    if (b.hashOf(v) != b.arranged) return true;
    const generation = v.generation();
    if (generation == b.generation) return false;
    b.generation = generation;
    var count: usize = 0;
    for (v.entities().slice()) |*one| {
        if (std.mem.findScalar(W.EntityId, b.models.items, one.parent) == null or one.parent == one.entity) continue;
        if (b.api.scene().components(W.Skeleton).read(v, one.entity) == null) continue;
        if (std.mem.findScalar(W.EntityId, b.models.items, one.entity) == null) return true;
        count += 1;
    }
    var had: usize = 0;
    for (b.under) |*x| had += @intFromBool(std.mem.findScalar(W.EntityId, b.models.items, x.on) != null);
    return count != had;
}
