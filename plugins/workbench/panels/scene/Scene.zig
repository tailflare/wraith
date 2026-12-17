//! Scene: the game's entities as a tree. The Inspector shows and edits the selected one's components.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const atomic = @import("lib_atomic");
const lib_view = @import("lib_view");
const described = @import("../../Described.zig");
const Entities = @import("Entities.zig");
const Filter = @import("Filter.zig");
const Inspector = @import("Inspector.zig");
const NewComponent = @import("NewComponent.zig");
const Over = @import("Over.zig");
const Reference = @import("Reference.zig");
const Shared = @import("../../Shared.zig");
const keyOf = @import("../Rows.zig").keyOf;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Scene = @This();

view: described.Described(Scene),
shared: *Shared,
entities: Entities,
inspector: Inspector,
new: NewComponent,

/// Null without the memory for it.
over: ?*Over,

/// Timings for updating the scene and its rows, building the tree, and the Inspector.
following: W.Scope,
tree: W.Scope,

/// Searches the names. Parents of matches are shown too, expanded.
search: lib_view.Text = .{},
filter: Filter,

// Made from `entities`, at this version
made: ?u64 = null,
rows: std.ArrayList(*const W.EntityInfo) = .empty,
keys: std.ArrayList(u64) = .empty,
shapes: std.ArrayList(Ui.Shape) = .empty,
folded: std.hash_map.Auto(u64, void) = .empty,

/// The first under each, and the next beside each, in `entities.all`.
under: std.hash_map.Auto(W.EntityId, usize) = .empty,
nexts: std.ArrayList(?usize) = .empty,

/// The rows to select and scroll to, until the player selects others.
shows: std.ArrayList(u64) = .empty,

/// The undo listener, and the last entity an undo changed, or 0.
hearing: wraith.Skry.Owned = .none,
undone: atomic.Value(u64) = .init(0),

/// Of all it's built from but its rows, as that last was.
was: u64 = 0,

pub fn open(p: *Scene, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .entities = .init(shared),
        .inspector = undefined,
        .new = .{ .entities = &p.entities },
        .filter = .{ .entities = &p.entities },
        .over = Over.create(shared.a, shared.api) catch null,
        .following = shared.api.scope(.from("Scene tracking")),
        .tree = shared.api.scope(.from("Scene tree")),
    };
    p.view.open(shared, p, .{ .key = .from("scene"), .title = .from("Scene"), .icon = .from("users") });
    p.inspector = .{ .entities = &p.entities, .new = &p.new, .reference = Reference.open(&p.entities, shared.api, p.over) catch null };
    p.hearing = shared.api.history().moved(.init(p, moved));
    p.showPicks();
}

/// Selects the entity it changed, when the next frame starts. Any thread.
fn moved(p: *Scene, step: W.HistoryStep) void {
    for (step.changes.slice()) |one| if (one.entity.get()) |entity| return p.undone.store(@backingInt(entity), .release);
}

pub fn close(p: *Scene) void {
    const a = p.shared.a;
    if (p.hearing.table != null) p.hearing.drop();
    p.view.close();
    if (p.over) |o| o.close();
    p.search.deinit();
    p.filter.deinit();
    p.inspector.deinit();
    p.new.deinit();
    p.entities.deinit();
    p.rows.deinit(a);
    p.keys.deinit(a);
    p.shows.deinit(a);
    p.shapes.deinit(a);
    p.folded.deinit(a);
    p.under.deinit(a);
    p.nexts.deinit(a);
}

fn of(ctx: *anyopaque) *Scene {
    return @ptrCast(@alignCast(ctx));
}

/// Each frame, before anything's drawn, as the Inspector can show it with this closed.
pub fn follow(p: *Scene) void {
    const in = p.following.enter();
    defer p.following.leave(in);
    if (p.over) |o| {
        const clicked = o.follow(p.entities.picks.items, p.entities.canSet("Wraith.Transform"), &p.shared.keys.scene.now);
        const for_value = if (p.inspector.reference) |x| x.follow(if (clicked) |one| one.entity else null) else false;
        if (clicked) |one| if (!for_value) {
            if (one.more) p.pickToo(one.entity) else p.goTo(one.entity);
            p.shared.visit = &p.view.page;
        };
    }
    if (p.inspector.reference) |x| if (x.visit) |entity| {
        x.visit = null;
        p.goTo(entity);
    };
    if (p.over) |o| if (o.wasCleared()) p.unpick();
    const undone = p.undone.swap(0, .acquire);
    if (undone != 0 and !p.entities.isPicked(@fromBackingInt(undone))) p.goTo(@fromBackingInt(undone));
    p.entities.follow(p.shared.api.windows().mouse().buttons.left);
    p.arrange() catch {
        p.made = null;
    };
}

/// Called when the workbench opens or closes. Closing clears the selection, so nothing stays marked.
pub fn setShown(p: *Scene, on: bool) void {
    if (p.over) |o| o.setShown(on);
    if (on) return;
    p.unpick();
    p.entities.letGo();
}

/// Selects the game, like at the start, which isn't marked.
fn unpick(p: *Scene) void {
    if (p.anyPicked()) p.goTo(W.game_entity);
}

/// Anything but only the game.
fn anyPicked(p: *const Scene) bool {
    return p.entities.picks.items.len != 1 or p.entities.picked != W.game_entity;
}

/// Picks only it, and shows it.
pub fn goTo(p: *Scene, entity: W.EntityId) void {
    if (p.entities.of(entity) == null) return;
    p.entities.pick(&.{entity});
    p.reveal(entity);
}

/// Adds it to the selection, or removes it.
fn pickToo(p: *Scene, entity: W.EntityId) void {
    const a = p.shared.a;
    var all: std.ArrayList(W.EntityId) = .empty;
    defer all.deinit(a);
    // The game is only selected if nothing in it is
    for (p.entities.picks.items) |one| if (one != entity and one != W.game_entity) all.append(a, one) catch return;
    if (!p.entities.isPicked(entity)) all.append(a, entity) catch return;
    if (all.items.len == 0) all.append(a, W.game_entity) catch return;
    p.entities.pick(all.items);
    p.reveal(p.entities.picked);
}

/// Shows it with its parents expanded, and clears the search and filter if they hide it.
fn reveal(p: *Scene, entity: W.EntityId) void {
    const one = p.entities.of(entity) orelse return;
    if (!p.matches(one)) {
        p.search.clear();
        p.filter.clear();
    }
    var at = one;
    while (at.parent != at.entity) {
        at = p.entities.of(at.parent) orelse break;
        _ = p.folded.remove(keyOf(.{at.entity}));
    }
    p.made = null;
    p.showPicks();
    p.view.changed();
    p.inspectIt();
}

/// Makes the table's selection match.
fn showPicks(p: *Scene) void {
    p.shows.clearRetainingCapacity();
    for (p.entities.picks.items) |one| p.shows.append(p.shared.a, keyOf(.{one})) catch return;
    if (p.shows.items.len == 0) p.shows.append(p.shared.a, keyOf(.{W.game_entity})) catch {};
}

fn inspectIt(p: *Scene) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect, .moves = moves, .commands = commands });
}

fn arrange(p: *Scene) !void {
    if (p.made == p.entities.copies) return;
    p.view.changed();
    const a = p.shared.a;
    try p.filter.find();
    p.rows.clearRetainingCapacity();
    p.keys.clearRetainingCapacity();
    p.shapes.clearRetainingCapacity();
    // The children of each, in their order
    p.under.clearRetainingCapacity();
    p.nexts.clearRetainingCapacity();
    try p.nexts.resize(a, p.entities.all.len);
    var i = p.entities.all.len;
    while (i > 0) {
        i -= 1;
        const one = &p.entities.all[i];
        p.nexts.items[i] = null;
        if (one.parent == one.entity) continue;
        const first = try p.under.getOrPut(a, one.parent);
        if (first.found_existing) p.nexts.items[i] = first.value_ptr.*;
        first.value_ptr.* = i;
    }
    for (p.entities.all, 0..) |*one, at| if (one.parent == one.entity) try p.add(at, 0);
    p.made = p.entities.copies;
}

/// By name or by component.
fn isSearching(p: *const Scene) bool {
    return p.search.get().len > 0 or p.filter.isOn();
}

fn matches(p: *const Scene, one: *const W.EntityInfo) bool {
    return p.filter.has(one.entity) and std.ascii.findIgnoreCase(one.name.slice(), p.search.get()) != null;
}

/// Adds one of `entities.all`, then its children. While searching, only if any of them match.
fn add(p: *Scene, at: usize, depth: u32) !void {
    const a = p.shared.a;
    const one = &p.entities.all[at];
    const key = keyOf(.{one.entity});
    const searching = p.isSearching();
    const opened = searching or !p.folded.contains(key);
    var next = p.under.get(one.entity);
    const first = p.rows.items.len;
    try p.rows.append(a, one);
    try p.keys.append(a, key);
    try p.shapes.append(a, .{ .depth = depth, .folds = next != null and !searching, .open = opened });
    if (!opened) return;
    while (next) |child| : (next = p.nexts.items[child]) try p.add(child, depth + 1);
    if (!searching or p.rows.items.len > first + 1 or p.matches(one)) return;
    p.rows.items.len = first;
    p.keys.items.len = first;
    p.shapes.items.len = first;
}

/// What `key`'s row has.
fn entityOf(p: *const Scene, key: u64) ?W.EntityId {
    const i = std.mem.findScalar(u64, p.keys.items, key) orelse return null;
    return if (i < p.rows.items.len) p.rows.items[i].entity else null;
}

pub fn used(p: *Scene) void {
    p.inspectIt();
}

pub fn seen(p: *Scene) void {
    const now = p.fingerprint();
    if (now != p.was) p.view.changed();
    p.was = now;
}

/// Changes with everything `build` uses, except its rows, whose text is made when they're shown.
fn fingerprint(p: *const Scene) u64 {
    const e = &p.entities;
    var h: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&h, .{ p.inspector.all, p.new.any() });
    h.update(std.mem.sliceAsBytes(e.picks.items));
    if (p.over) |o| std.hash.autoHash(&h, .{ o.isPicking(), o.options.mode, o.options.pivot, o.options.axes.get() != null, o.showsBones() });
    for (e.components) |*x| if (x.kind == .state) {
        h.update(x.name.slice());
        h.update(&.{0});
    };
    std.hash.autoHash(&h, p.shared.undoable());
    return h.final();
}

pub fn build(p: *Scene, a: std.mem.Allocator, ui_: Ui.View) !void {
    const timed = p.tree.enter();
    defer p.tree.leave(timed);
    const ui = ui_.with(.{ .spacing = 0 }).column();
    const top = ui.toolbar();
    if (p.over) |o| {
        top.with(.{ .key = .from("pick"), .icon = .from("crosshair"), .on = o.isPicking(), .tip = .from("Click something in the game to select it. Ctrl adds or removes") }).button(.empty, .init(p, togglePicking));
        inline for (gizmo_modes) |m| top.with(.{ .key = .from(m.label), .icon = .from(m.icon), .on = o.options.mode == m.mode, .tip = .from(try lib_view.keys.tipped(a, m.tip, @field(p.shared.keys.scene.now, m.key).slice())) }).button(.empty, try lib_view.handlers.press(a, setMode, .{ p, @as(W.GizmoMode, m.mode) }));
        top.with(.{ .key = .from("axes"), .icon = .from("globe"), .on = o.options.axes.get() != null, .tip = .from(axes_tip ++ ". Scaling always uses the local axes") }).button(.empty, .init(p, toggleAxes));
        if (p.entities.picks.items.len > 1) top.with(.{ .key = .from("pivot"), .width = 84, .tip = .from(pivot_tip) }).choice(.empty, .from(&[_]skry.String{ .from(pivots[0].label), .from(pivots[1].label), .from(pivots[2].label) }), @intCast(@backingInt(o.options.pivot)), .init(p, pickPivot));
        top.with(.{ .key = .from("bones"), .icon = .from("bone"), .on = o.showsBones(), .tip = .from(bones_tip) }).button(.empty, .init(p, toggleBones));
    }
    top.with(.{ .grow = 1 }).search(.from("Search"), .from(p.search.get()), .init(p, setSearch));
    try p.filter.put(a, top, p);

    const t = ui.with(.{ .size = .small }).tableOf(.from(&[_]Ui.Column{.{ .sorts = false }}), .from(@as([]const u64, p.keys.items)), .init(p, row));
    // Wait until it's been read
    if (p.made != null) t.empty(.from("No matches."));
    t.tree(.from(@as([]const Ui.Shape, p.shapes.items)));
    t.picked(.init(p, setPicks));
    t.opened(.init(p, fold));
    t.folded(.init(p, setFolded));
    t.show(.from(@as([]const u64, p.shows.items)));
    try O.inView(p, a, ui_, try p.offers(a));
}

fn row(p: *Scene, ui: Ui.View, i: u64) void {
    if (i >= p.rows.items.len) return;
    const one = p.rows.items[@intCast(i)];
    // Only shown as a parent of others
    ui.with(.{ .tone = if (p.isSearching() and !p.matches(one)) .quiet else .plain }).text(one.name);
}

fn setPicks(p: *Scene, all: skry.ConstSlice(u64)) void {
    const a = p.shared.a;
    p.shows.clearRetainingCapacity();
    if (all.len == 0) return p.unpick();
    // Already selected ones keep their order, followed by the new ones
    var picks: std.ArrayList(W.EntityId) = .empty;
    defer picks.deinit(a);
    for (p.entities.picks.items) |one| if (std.mem.findScalar(u64, all.slice(), keyOf(.{one})) != null) picks.append(a, one) catch return;
    for (all.slice()) |key| {
        const one = p.entityOf(key) orelse continue;
        if (std.mem.findScalar(W.EntityId, picks.items, one) == null) picks.append(a, one) catch return;
    }
    if (picks.items.len > 0) p.entities.pick(picks.items);
    p.inspectIt();
}

fn setSearch(p: *Scene, text: skry.String) void {
    p.search.set(p.shared.a, text.slice()) catch return;
    p.again();
}

/// What fits has changed.
fn again(p: *Scene) void {
    p.made = null;
    p.arrange() catch {
        p.made = null;
    };
}

/// Only shows entities with any ticked component. Toggles `name`, or clears them all if it's empty.
pub fn turnType(p: *Scene, name: []const u8) void {
    if (name.len == 0) p.filter.clear() else p.filter.turn(name) catch return;
    p.again();
}

pub fn setTypeSearch(p: *Scene, text: skry.String) void {
    p.filter.search.set(p.shared.a, text.slice()) catch {};
}

fn setFolded(p: *Scene, key: u64, _: bool) void {
    p.fold(key);
}

fn fold(p: *Scene, key: u64) void {
    const i = std.mem.findScalar(u64, p.keys.items, key) orelse return;
    if (!p.shapes.items[i].folds) return;
    if (!p.folded.remove(key)) p.folded.put(p.shared.a, key, {}) catch return;
    p.again();
}

const gizmo_modes = [_]struct { mode: W.GizmoMode, label: [:0]const u8, icon: []const u8, key: []const u8, tip: []const u8 }{
    .{ .mode = .move, .label = "Move", .icon = "move-3d", .key = "move", .tip = "Move the selection. Hold Ctrl to snap" },
    .{ .mode = .rotate, .label = "Turn", .icon = "rotate-3d", .key = "rotate", .tip = "Turn the selection. Hold Ctrl to snap" },
    .{ .mode = .scale, .label = "Scale", .icon = "scale-3d", .key = "scale", .tip = "Scale the selection. Hold Ctrl to snap" },
};

const axes_tip = "Align the gizmo to the world";

fn togglePicking(p: *Scene) void {
    if (p.over) |o| o.setPicking(!o.isPicking());
}

fn setMode(p: *Scene, mode: W.GizmoMode) void {
    const o = p.over orelse return;
    var options = o.options;
    options.mode = mode;
    o.setGizmo(options);
}

const pivots = [_]struct { pivot: W.GizmoPivot, label: []const u8, tip: []const u8 }{
    .{ .pivot = .active, .label = "Active", .tip = "Around the last one selected" },
    .{ .pivot = .middle, .label = "Middle", .tip = "Around the center of the selection" },
    .{ .pivot = .each, .label = "Each", .tip = "Around its own center" },
};

const pivot_tip = "What to turn and scale around";

fn pickPivot(p: *Scene, i: u32) void {
    p.setPivot(pivots[i].pivot);
}

fn setPivot(p: *Scene, pivot: W.GizmoPivot) void {
    const o = p.over orelse return;
    var options = o.options;
    options.pivot = pivot;
    o.setGizmo(options);
}

const bones_tip = "Show bones over the game";

fn toggleBones(p: *Scene) void {
    if (p.over) |o| o.showBones(!o.showsBones());
}

fn toggleAxes(p: *Scene) void {
    const o = p.over orelse return;
    var options = o.options;
    options.axes = Over.toggled(options);
    o.setGizmo(options);
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    try of(ctx).inspector.build(a, ui);
}

fn moves(ctx: *anyopaque) u64 {
    return of(ctx).inspector.fingerprint();
}

const Does = union(enum) {
    stop_picking,
    unpick,
    mode: W.GizmoMode,
    axes,
    pivot: W.GizmoPivot,
    bones,
    add,
    hidden,
    remove: struct { name: []const u8, label: []const u8 },
    undo,
    redo,
};

const O = @import("../../offers.zig").Offers(Scene, Does, do);

/// For the Inspector, while it shows the selected one.
fn commands(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    try O.inView(p, a, ui, try p.offers(a));
}

/// For the selected one, in `a`.
fn offers(p: *Scene, a: std.mem.Allocator) ![]const O.Offer {
    var out: std.ArrayList(O.Offer) = .empty;
    const picking = if (p.over) |o| o.isPicking() else false;
    try out.append(a, if (picking) .{ .does = .stop_picking, .label = "Stop selecting", .keys = fixed("Escape") } else .{ .does = .unpick, .label = "Deselect", .keys = fixed("Escape"), .enabled = p.anyPicked(), .tip = "Hide markers in the game" });
    try out.append(a, .line);
    if (p.over) |o| {
        inline for (gizmo_modes) |x| try out.append(a, .{ .does = .{ .mode = x.mode }, .label = x.label, .keys = @field(p.shared.keys.scene.now, x.key), .on = o.options.mode == x.mode, .tip = x.tip });
        try out.append(a, .{ .does = .axes, .label = "World axes", .keys = p.shared.keys.scene.now.worldAxes, .on = o.options.axes.get() != null, .tip = axes_tip });
        if (p.entities.picks.items.len > 1) for (pivots) |x| try out.append(a, .{ .does = .{ .pivot = x.pivot }, .label = try std.mem.concat(a, u8, &.{ "Pivot: ", x.label }), .on = o.options.pivot == x.pivot, .tip = x.tip });
        try out.append(a, .{ .does = .bones, .label = "Bones", .on = o.showsBones(), .tip = bones_tip });
        try out.append(a, .line);
    }
    try out.append(a, .{ .does = .add, .label = "Add component...", .keys = p.shared.keys.scene.now.addComponent, .enabled = p.new.any(), .tip = "" });
    try out.append(a, .{ .does = .hidden, .label = "Show hidden components", .on = p.inspector.all, .tip = "" });
    for (p.entities.components) |*x| if (x.kind == .state) {
        const label = try a.dupe(u8, x.label.slice());
        try out.append(a, .{ .does = .{ .remove = .{ .name = try a.dupe(u8, x.name.slice()), .label = label } }, .label = try std.mem.concat(a, u8, &.{ "Remove ", label }), .danger = true });
    };
    try out.append(a, .line);
    inline for (.{ .undo, .redo }) |way| {
        const one = p.shared.undoing(a, way);
        try out.append(a, .{ .does = way, .label = one.label, .keys = one.keys, .enabled = one.any });
    }
    return out.items;
}

fn do(p: *Scene, what: Does) void {
    switch (what) {
        .stop_picking => if (p.over) |o| o.setPicking(false),
        .unpick => p.unpick(),
        .mode => |mode| p.setMode(mode),
        .axes => p.toggleAxes(),
        .pivot => |pivot| p.setPivot(pivot),
        .bones => p.toggleBones(),
        .add => p.new.ask(),
        .hidden => p.inspector.all = !p.inspector.all,
        .remove => |x| p.entities.remove(x.name, x.label),
        .undo => p.entities.history().undo(),
        .redo => p.entities.history().redo(),
    }
}
