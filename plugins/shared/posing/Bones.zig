//! The selected models' bones as a tree, with anything attached to a bone under it. Tool's thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const Marks = @import("../scene/Marks.zig");
const names = @import("../names.zig");
const pose = @import("../scene/pose.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Bones = @This();

a: std.mem.Allocator,
api: W.Api,
marks: *Marks,

selection: W.Selection,

search: lib_view.Text = .{},

/// Folded or opened by the player. A model on another starts folded, and the rest open.
turned: std.hash_map.Auto(u64, void) = .empty,

/// The selection's `changes` when it last opened to the picks.
opened_to: ?u64 = null,

rows: lib_view.Tree(Row),

/// Holds everything below and the text in `rows`, from the last build.
arena: std.heap.ArenaAllocator,

/// Every model in the scene, visible or not.
models: std.ArrayList(W.EntityId) = .empty,

under: []const Under = &.{},

chosen: []const u64 = &.{},

/// The keys of the models with a selected bone.
lit: []const u64 = &.{},

/// Hashes of the attachments and poses, and of the scene's entities, as shown.
arranged: u64 = 0,
seen: u64 = 0,

/// Counts changes that need a rebuild.
turns: u64 = 0,

const Row = struct { entity: W.EntityId, part: ?W.PartId, name: []const u8, alias: ?[]const u8 = null, posed: bool, has_ik: bool = false, is_hidden: bool = false };

/// An entity with bones, attached to another with bones.
const Under = struct { entity: W.EntityId, name: []const u8, on: W.EntityId, bone: ?W.PartId };

pub fn init(a: std.mem.Allocator, api: W.Api, marks: *Marks, selection: W.Selection) Bones {
    return .{ .a = a, .api = api, .marks = marks, .selection = selection, .rows = .init(a), .arena = .init(a) };
}

pub fn deinit(b: *Bones) void {
    b.search.deinit();
    b.turned.deinit(b.a);
    b.rows.deinit();
    b.arena.deinit();
}

/// No part's ID has the top bit set.
fn keyOf(entity: W.EntityId, part: ?W.PartId) u64 {
    return if (part) |id| @backingInt(id) else @as(u64, @backingInt(entity)) | (1 << 63);
}

fn gather(b: *Bones) !void {
    b.rows.cut(0);
    _ = b.arena.reset(.retain_capacity);
    b.models = .empty;
    b.under = &.{};
    b.chosen = &.{};
    b.lit = &.{};
    const a = b.arena.allocator();
    const picks = try a.dupe(W.Pick, b.selection.all());
    const scene = b.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    b.under = try underOf(a, scene, v);
    b.seen = v.changes();
    const picked = b.selection.changes();
    if (b.opened_to != picked) for (picks) |pick| try b.openTo(scene, v, pick);
    b.opened_to = picked;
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
    b.gather() catch |err| std.log.warn("can't show the bones: {t}", .{err});
    const top = ui.with(.{ .key = .from("top"), .spacing = 4 }).row();
    top.with(.{ .grow = 1 }).search("Search", b.search.get(), .init(b, setSearch));
    const shown = b.marks.shows_hidden.load(.acquire);
    top.with(.{ .key = .from("hidden"), .on = shown, .icon = .from(if (shown) "eye" else "eye-off"), .tip = .from("Show hidden bones") }).button("", .init(b, showHidden));
    const t = ui.with(.{ .key = .from("all"), .size = .small }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, b.rows.keys.items), .init(b, row));
    t.empty(if (b.isSearching() and b.models.items.len > 0) "No matches." else if (b.chosen.len == 0) "Select a character to see their bones." else "No bones.");
    t.tree(@as([]const Ui.Shape, b.rows.shapes.items));
    t.picks(b.chosen);
    t.lit(b.lit);
    t.picked(.init(b, setPicks));
    t.hovered(.init(b, setHovered));
    t.folded(.init(b, setFolded));
}

/// Unfolds everything `pick` is in.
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

/// A model on another starts folded.
fn unfold(b: *Bones, entity: W.EntityId, is_on: bool) !void {
    const key = keyOf(entity, null);
    if (is_on) try b.turned.put(b.a, key, {}) else _ = b.turned.remove(key);
}

fn underOf(a: std.mem.Allocator, scene: W.Scene, v: W.SceneView) ![]const Under {
    var out: std.ArrayList(Under) = .empty;
    for (v.having(W.Skeleton)) |one| {
        const on = parentOf(scene, v, one) orelse continue;
        if (scene.components(W.Skeleton).read(v, on.entity) == null) continue;
        try out.append(a, .{ .entity = one, .name = try pose.nameOf(a, scene, v, one), .on = on.entity, .bone = on.bone.get() });
    }
    return out.items;
}

/// The model it's attached to, if that has bones too. Null for the game.
fn parentOf(scene: W.Scene, v: W.SceneView, entity: W.EntityId) ?W.Parent {
    const on = scene.components(W.Parent).read(v, entity) orelse return null;
    if (on.entity == W.game_entity or on.entity == entity or scene.components(W.Skeleton).read(v, entity) == null) return null;
    return on.*;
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
    const tree: Bony = .{ .entity = entity, .bones = bones, .edits = edits, .hidden = v.hiddenBones(entity), .shows_hidden = b.marks.shows_hidden.load(.acquire), .first = try a.alloc(?u32, bones.len), .next = try a.alloc(?u32, bones.len) };
    @memset(tree.first, null);
    var tops: ?u32 = null;
    var i = bones.len;
    while (i > 0) {
        i -= 1;
        if (!tree.isListed(i)) continue;
        const on = if (tree.parentOf(i)) |p| &tree.first[p] else &tops;
        tree.next[i] = on.*;
        on.* = @intCast(i);
    }
    // Its bone is unknown or gone
    for (b.under) |*x| if (x.on == entity) {
        const is_known = if (x.bone) |id| (if (pose.indexOf(bones, id)) |at| tree.isListed(at) else false) else false;
        if (!is_known) if (is_open) try b.model(v, x.entity, x.name, depth + 1, true) else try b.unseen(x.entity);
    }
    var it = tops;
    while (it) |at| : (it = tree.next[at]) try b.bone(v, &tree, at, depth + 1, is_open);
}

/// A model's bones, each with its first child and next sibling.
const Bony = struct {
    entity: W.EntityId,
    bones: []const W.Bone,
    edits: []const W.BoneOverride,
    hidden: []const W.PartId,
    shows_hidden: bool,
    first: []?u32,
    next: []?u32,

    /// Bones that copy another can't be posed.
    fn isListed(t: *const Bony, i: usize) bool {
        return t.bones[i].copies.get() == null and (t.shows_hidden or !pose.isHidden(t.hidden, t.bones[i].id));
    }

    /// The nearest listed parent.
    fn parentOf(t: *const Bony, i: usize) ?u32 {
        var at = i;
        while (t.bones[at].parent.get()) |on| : (at = on) {
            if (on >= at or t.bones[on].copies.get() != null) return null;
            if (t.isListed(on)) return on;
        }
        return null;
    }
};

fn bone(b: *Bones, v: W.SceneView, tree: *const Bony, i: u32, depth: u32, is_seen: bool) error{OutOfMemory}!void {
    const one = &tree.bones[i];
    const key = keyOf(tree.entity, one.id);
    const is_open = is_seen and (b.isSearching() or !b.turned.contains(key));
    const has = for (b.under) |*x| {
        if (x.on == tree.entity and std.meta.eql(x.bone, @as(?W.PartId, one.id))) break true;
    } else false;
    const a = b.arena.allocator();
    if (is_seen) try b.add(
        .{ .entity = tree.entity, .part = one.id, .name = try a.dupe(u8, one.name.slice()), .alias = try names.aliasOf(a, b.api, W.BoneNames, one.name.slice()), .posed = pose.find(tree.edits, one.id) != null, .has_ik = pose.liveIkOf(b.api.scene(), v, tree.entity, one.id) != null, .is_hidden = pose.isHidden(tree.hidden, one.id) },
        .{ .depth = depth, .folds = has or tree.first[i] != null, .open = is_open },
    );
    if (has) for (b.under) |*x| if (x.on == tree.entity and std.meta.eql(x.bone, @as(?W.PartId, one.id))) {
        if (is_open) try b.model(v, x.entity, x.name, depth + 1, true) else try b.unseen(x.entity);
    }
    var it = tree.first[i];
    while (it) |at| : (it = tree.next[at]) try b.bone(v, tree, at, depth + 1, is_open);
}

/// A folded model and what's attached, without rows.
fn unseen(b: *Bones, entity: W.EntityId) error{OutOfMemory}!void {
    if (std.mem.findScalar(W.EntityId, b.models.items, entity) != null) return;
    try b.models.append(b.arena.allocator(), entity);
    for (b.under) |*x| if (x.on == entity) try b.unseen(x.entity);
}

fn add(b: *Bones, one: Row, shape: Ui.Shape) !void {
    if (b.isSearching() and !names.matches(one.alias, one.name, b.search.get())) return;
    try b.rows.add(one, keyOf(one.entity, one.part), if (b.isSearching()) .{} else shape);
}

fn row(b: *Bones, ui: Ui.View, i: u64) void {
    const one = b.rows.at(i) orelse return;
    const in = ui.with(.{ .grow = 1 }).row();
    if (one.part == null) in.with(.{ .grow = 1, .cut = true, .icon = .from("box"), .tone = .second }).text(one.name) else names.show(in, one.alias, one.name, .plain);
    if (one.has_ik) in.with(.{ .key = .from("ik"), .tone = .main, .size = .small }).tag("IK");
    if (one.is_hidden) in.with(.{ .key = .from("hidden"), .tone = .quiet, .size = .small }).tag("Hidden");
    if (one.posed) in.with(.{ .key = .from("posed"), .tone = .second, .size = .small }).tag("Posed");
}

/// Anything not in the tree stays selected.
fn setPicks(b: *Bones, keys: []const u64) void {
    b.choose(keys) catch |err| std.log.warn("can't select bones: {t}", .{err});
}

fn choose(b: *Bones, keys: []const u64) !void {
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(b.a);
    for (b.selection.all()) |x| {
        if (std.mem.findScalar(W.EntityId, b.models.items, x.entity) == null) try picks.append(b.a, x);
    }
    for (b.rows.rows.items, b.rows.keys.items) |*one, key| {
        if (std.mem.findScalar(u64, keys, key) != null) try picks.append(b.a, .{ .entity = one.entity, .part = if (one.part) |id| .from(id) else .none });
    }
    // Otherwise it'd disappear when deselected
    if (keys.len == 0 and b.models.items.len > 0) try picks.append(b.a, .{ .entity = b.models.items[0] });
    b.selection.set(@as([]const W.Pick, picks.items));
}

/// Lights it up in the game.
fn setHovered(b: *Bones, key: ?u64) void {
    const one = b.rows.find(key orelse return b.marks.light(null)) orelse return b.marks.light(null);
    b.marks.light(.{ .entity = one.entity, .part = if (one.part) |id| .from(id) else .none });
}

fn setFolded(b: *Bones, key: u64, _: bool) void {
    if (!b.turned.remove(key)) b.turned.put(b.a, key, {}) catch return;
    b.turns += 1;
}

fn showHidden(b: *Bones) void {
    b.marks.shows_hidden.store(!b.marks.shows_hidden.load(.acquire), .release);
    b.turns += 1;
}

fn setSearch(b: *Bones, to: []const u8) void {
    b.search.set(b.a, to) catch return;
    b.turns += 1;
}

fn isSearching(b: *const Bones) bool {
    return b.search.get().len > 0;
}

fn hashOf(b: *const Bones, v: W.SceneView) u64 {
    const scene = b.api.scene();
    var h: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&h, b.api.aliases().changes());
    for (b.models.items) |one| {
        std.hash.autoHash(&h, .{ @backingInt(one), scene.components(W.Skeleton).changes(v, one), scene.components(W.Parent).changes(v, one) });
        for (pose.editsOf(scene, v, one)) |*e| std.hash.autoHash(&h, e.bone);
        for (pose.chainsOf(scene, v, one)) |*c| std.hash.autoHash(&h, .{ c.tip, c.enabled });
        std.hash.autoHash(&h, scene.components(W.Rig).changes(v, one));
        for (v.hiddenBones(one)) |id| std.hash.autoHash(&h, id);
    }
    return h.final();
}

/// Changes when it needs a rebuild, except for the selection. Each frame.
pub fn changes(b: *Bones) u64 {
    const v = b.api.scene().view();
    if (v.table != null) {
        defer v.drop();
        if (b.isOld(v)) b.turns += 1;
    }
    return b.turns;
}

/// The attachments changed since the last build.
fn isOld(b: *Bones, v: W.SceneView) bool {
    if (b.hashOf(v) != b.arranged) return true;
    const now = v.changes();
    if (now == b.seen) return false;
    b.seen = now;
    var count: usize = 0;
    const scene = b.api.scene();
    for (v.having(W.Skeleton)) |one| {
        const on = parentOf(scene, v, one) orelse continue;
        if (std.mem.findScalar(W.EntityId, b.models.items, on.entity) == null) continue;
        if (std.mem.findScalar(W.EntityId, b.models.items, one) == null) return true;
        count += 1;
    }
    var had: usize = 0;
    for (b.under) |*x| had += @intFromBool(std.mem.findScalar(W.EntityId, b.models.items, x.on) != null);
    return count != had;
}
