//! Scene: the game's entities as a tree. Details shows and edits the selected one's components.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const atomic = @import("lib_atomic");
const lib_view = @import("lib_view");
const described = @import("../../Described.zig");
const Filter = @import("Filter.zig");
const Posing = @import("plugins_shared").Posing;
const Steps = @import("plugins_shared").Steps;
const gizmo = @import("plugins_shared").gizmo;
const Actions = @import("plugins_shared").Actions;
const CameraViews = @import("plugins_shared").CameraViews;
const Changes = @import("plugins_shared").Changes;
const Components = @import("plugins_shared").Components;
const Entities = @import("plugins_shared").Entities;
const Flight = @import("plugins_shared").Flight;
const Flights = @import("plugins_shared").Flights;
const Handles = @import("plugins_shared").Handles;
const NewComponent = @import("plugins_shared").NewComponent;
const Nodes = @import("plugins_shared").Nodes;
const Over = @import("Over.zig");
const Reference = @import("Reference.zig");
const Shared = @import("../../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Scene = @This();

view: described.Described(Scene),
shared: *Shared,
entities: Entities,
changes: Changes,

/// What Studio has too.
actions: Actions,

new: NewComponent,

/// Its tab in Details.
components: Components,

/// Null without the memory for it.
reference: ?*Reference = null,

over: Over,

/// The cameras its views move.
flights: Flights,

cameras: CameraViews,

/// Goes up as the player's keys change.
keys_changes: u32 = 0,

/// The tabs in Details for what has bones.
posing: Posing,
steps: Steps,

/// Details' tabs' `turns` as last followed.
turns: u32 = 0,

/// Timings for updating the scene and its rows, and building the tree.
following: W.Scope,
tree: W.Scope,

/// Searches the names. Parents of matches are shown too, expanded.
search: lib_view.Text = .{},

filter: Filter,

// Made from `entities`, at this version
made: ?u64 = null,
rows: lib_view.Tree(*const W.EntityInfo),
folded: std.hash_map.Auto(u64, void) = .empty,

/// The rows to select and scroll to, until the player selects others.
shows: std.ArrayList(u64) = .empty,

/// The selection's `changes` the tree was last opened to.
opened_to: ?u64 = null,

is_shown: bool = false,

/// The undo listener, and the last entity an undo changed, or 0.
hearing: wraith.Skry.Owned = .none,
undone: atomic.Value(u64) = .init(0),

/// Of all it's built from but its rows, as that last was.
was: u64 = 0,

pub fn open(p: *Scene, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .entities = .init(&shared.common, true),
        .changes = .{ .a = shared.a, .api = shared.api },
        .actions = .init(shared.a, shared.api, &p.steps),
        .rows = .init(shared.a),
        .new = .{ .entities = &p.entities },
        .components = .{ .entities = &p.entities, .new = &p.new },
        .filter = .{ .entities = &p.entities },
        .over = undefined,
        .flights = .{ .a = shared.a, .api = shared.api, .title = "Workbench", .steps = &p.steps, .selection = shared.api.scene().selection() },
        .cameras = undefined,
        .steps = .{ .a = shared.a, .api = shared.api },
        .posing = undefined,
        .following = shared.api.scope("Scene tracking"),
        .tree = shared.api.scope("Scene tree"),
    };
    p.view.open(shared, p, .{ .key = .from("scene"), .title = .from("Scene"), .icon = .from("users") });
    p.over.open(shared.a, shared.api);
    p.cameras = .{ .a = shared.a, .api = shared.api, .flights = &p.flights, .marks = &p.over.marks, .handles = &p.over.handles, .given = .{ .ctx = p, .tool = "workbench", .toolOf = toolOf, .buttons = buttons, .pressed = pressed, .face = faceKeys, .changes = keysChanges } };
    if (p.flights.start()) {
        p.over.marks.circled = .{ .ctx = &p.flights, .func = Flights.circled };
        p.cameras.open();
    } else |err| std.log.warn("can't show cameras: {t}", .{err});
    p.posing = .init(&shared.common, &p.over.marks, &p.steps);
    p.reference = Reference.open(&p.entities, shared.api, &p.over.marks) catch null;
    p.hearing = shared.api.history().moved(.init(p, moved));
    p.showPicks();
}

/// Selects the entity it changed, when the next frame starts. Any thread.
fn moved(p: *Scene, step: W.HistoryStep) void {
    for (step.changes.slice()) |one| if (one.entity.get()) |entity| return p.undone.store(@backingInt(entity), .release);
}

pub fn close(p: *Scene) void {
    const a = p.shared.a;
    p.hearing.drop();
    p.view.close();
    p.posing.deinit();
    p.cameras.close();
    p.flights.stop();
    p.steps.deinit();
    p.over.close();
    p.search.deinit();
    p.filter.deinit();
    if (p.reference) |x| x.close();
    p.new.deinit();
    p.entities.deinit();
    p.changes.deinit();
    p.actions.deinit();
    p.rows.deinit();
    p.shows.deinit(a);
    p.folded.deinit(a);
}

fn of(ctx: *anyopaque) *Scene {
    return @ptrCast(@alignCast(ctx));
}

/// Each frame, before anything's drawn, as Details can show it with this closed.
pub fn follow(p: *Scene) void {
    const in = p.following.enter();
    defer p.following.leave(in);
    p.over.handles.seen_from.store(if (p.cameras.all.items.len > 0) p.flights.now().camera() orelse W.game_entity else W.game_entity, .release);
    const heard = p.over.follow(&p.shared.keys.scene.now);
    if (p.reference) |x| {
        x.follow();
        if (x.visit) |entity| {
            x.visit = null;
            p.goTo(entity);
        }
    }
    if (heard.cleared) p.unpick();
    const undone = p.undone.swap(0, .acquire);
    if (undone != 0 and !p.entities.isPicked(@fromBackingInt(undone))) p.goTo(@fromBackingInt(undone));
    p.entities.follow(p.shared.api.windows().mouse().buttons.left);
    p.shared.picked = p.entities.picked;
    if (heard.selected) {
        p.reveal(p.entities.picked);
        p.shared.visit = &p.view.page;
    }
    p.steps.follow();
    const turns = p.shared.details.entity_tabs.turns;
    if (p.turns != turns) p.posing.leave();
    p.turns = turns;
    if (p.is_shown and p.changes.follow()) p.made = null;
    p.openTo();
    p.arrange() catch {
        p.made = null;
    };
}

/// Whether the workbench is open.
pub fn setShown(p: *Scene, on: bool) void {
    if (!on) p.over.hide();
    if (!on and p.is_shown) p.flights.parkAll();
    // Undone while it was closed
    if (on and !p.is_shown) p.undone.store(0, .release);
    p.is_shown = on;
    if (!on) {
        p.steps.finish();
        p.entities.letGo();
    }
}

/// Shows what's picked in the tree once it changes, wherever that was.
fn openTo(p: *Scene) void {
    const now = p.entities.selection.changes();
    if (p.opened_to == now) return;
    // Till the copy has them, if they're new
    for (p.entities.picks.items) |one| if (p.entities.of(one) == null) return;
    p.opened_to = now;
    for (p.entities.picks.items) |one| p.expandTo(one);
    p.made = null;
    p.showPicks();
    p.view.changed();
    if (p.anyPicked()) p.showDetails();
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

/// Shows it with its parents expanded, and clears the search and filter if they hide it.
fn reveal(p: *Scene, entity: W.EntityId) void {
    const one = p.entities.of(entity) orelse return;
    if (!p.matches(one)) {
        p.search.clear();
        p.filter.clear();
    }
    p.expandTo(entity);
    p.made = null;
    p.showPicks();
    p.view.changed();
    p.showDetails();
}

fn expandTo(p: *Scene, entity: W.EntityId) void {
    var up = Nodes.over(@as(*const Scene, p), @backingInt(entity));
    while (up.next()) |key| _ = p.folded.remove(key);
}

/// The key of the row that the one with `key` is right under.
pub fn above(p: *const Scene, key: u64) ?u64 {
    return @backingInt(p.entities.nodes.parent(@fromBackingInt(key)) orelse return null);
}

/// Makes the table's selection match.
fn showPicks(p: *Scene) void {
    p.shows.clearRetainingCapacity();
    for (p.entities.picks.items) |one| p.shows.append(p.shared.a, @backingInt(one)) catch return;
    if (p.shows.items.len == 0) p.shows.append(p.shared.a, @backingInt(W.game_entity)) catch {};
}

fn showDetails(p: *Scene) void {
    p.shared.details.show(.{ .ctx = p, .page = &p.view.page, .build = describe, .moves = moves, .commands = commands });
}

fn arrange(p: *Scene) !void {
    if (p.made == p.entities.copies) return;
    p.view.changed();
    try p.filter.find();
    p.rows.cut(0);
    for (p.entities.nodes.all, 0..) |*one, at| if (one.parent == one.entity) try p.add(at, 0);
    try p.changes.mark(@as(*const Scene, p));
    p.made = p.entities.copies;
}

/// By name or by component.
fn isSearching(p: *const Scene) bool {
    return p.search.get().len > 0 or p.filter.isOn();
}

fn matches(p: *const Scene, one: *const W.EntityInfo) bool {
    return p.filter.has(one.entity) and std.ascii.findIgnoreCase(one.name.slice(), p.search.get()) != null;
}

/// Adds one of `entities.nodes`, then its children. While searching, only if any of them match.
fn add(p: *Scene, at: usize, depth: u32) !void {
    const nodes = &p.entities.nodes;
    const one = &nodes.all[at];
    const key = @backingInt(one.entity);
    const searching = p.isSearching();
    const opened = searching or !p.folded.contains(key);
    var in = nodes.children(at);
    const first = p.rows.len();
    try p.rows.add(one, key, .{ .depth = depth, .folds = in.at != null and !searching, .open = opened });
    if (!opened) return;
    while (in.next()) |child| try p.add(child, depth + 1);
    if (!searching or p.rows.len() > first + 1 or p.matches(one)) return;
    p.rows.cut(first);
}

pub fn used(p: *Scene) void {
    p.showDetails();
}

/// For what has nothing of its own for Details.
pub fn usedNow(ctx: *anyopaque) void {
    of(ctx).showDetails();
}

pub fn seen(p: *Scene) void {
    const now = p.fingerprint();
    if (now != p.was) p.view.changed();
    p.was = now;
}

/// Changes with everything `build` uses, except its rows, whose text is made when they're shown.
fn fingerprint(p: *Scene) u64 {
    const e = &p.entities;
    var h: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&h, .{ p.components.all, p.new.any() });
    h.update(std.mem.sliceAsBytes(e.picks.items));
    const g = &p.over.handles;
    std.hash.autoHash(&h, .{ p.isPicking(), p.over.marks.isSelecting(), g.mode.load(.acquire), g.pivot.load(.acquire), g.alignment.load(.acquire), g.snaps.load(.acquire), p.over.marks.has_bones.load(.acquire), p.over.isOnGame(), p.cameras.all.items.len > 0 });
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
    // A view has its own
    if (p.cameras.all.items.len == 0) top.with(.{ .key = .from("pick"), .icon = .from("crosshair"), .on = p.over.marks.isSelecting(), .marked = true, .tip = .from("Click something in the game to select it. [[key:Ctrl]] adds or removes") }).button("", .init(p, togglePicking));
    top.with(.{ .key = .from("on game"), .icon = .from("eye"), .on = p.over.isOnGame(), .marked = true, .tip = .from(on_game_tip) }).button("", .init(p, toggleOnGame));
    if (p.hasBonesToggle()) top.with(.{ .key = .from("bones"), .icon = .from("bone"), .on = p.over.marks.has_bones.load(.acquire), .tip = .from(bones_tip) }).button("", .init(p, toggleBones));
    top.with(.{ .grow = 1 }).search("Search", p.search.get(), .init(p, setSearch));
    try p.filter.put(a, top, p);

    const t = ui.with(.{ .size = .small }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, p.rows.keys.items), .init(p, row));
    // Wait until it's been read
    if (p.made != null) t.empty("No matches.");
    t.tree(@as([]const Ui.Shape, p.rows.shapes.items));
    t.picked(.init(p, setPicks));
    t.opened(.init(p, openRow));
    t.folded(.init(p, setFolded));
    t.show(@as([]const u64, p.shows.items));
    if (p.changes.any) Changes.foot(ui, .init(p, resetAll));
    try p.putOffers(a, ui_);
}

fn row(p: *Scene, ui: Ui.View, i: u64) void {
    const one = (p.rows.at(i) orelse return).*;
    const mark = p.changes.of(@backingInt(one.entity));
    const in = ui.with(.{ .grow = 1, .spacing = 6 }).row();
    // Quiet if it's only shown as a parent of others
    in.with(.{ .tone = if (p.isSearching() and !p.matches(one)) .quiet else Changes.toneOf(mark) orelse .plain }).text(one.name.slice());
    Changes.dot(in, mark);
}

fn setPicks(p: *Scene, all: []const u64) void {
    const a = p.shared.a;
    p.shows.clearRetainingCapacity();
    if (all.len == 0) return p.unpick();
    // Already selected ones keep their order, followed by the new ones
    var picks: std.ArrayList(W.EntityId) = .empty;
    defer picks.deinit(a);
    for (p.entities.picks.items) |one| if (std.mem.findScalar(u64, all, @backingInt(one)) != null) picks.append(a, one) catch return;
    for (all) |key| {
        const one = (p.rows.find(key) orelse continue).*.entity;
        if (std.mem.findScalar(W.EntityId, picks.items, one) == null) picks.append(a, one) catch return;
    }
    if (picks.items.len > 0) p.entities.pick(picks.items);
    p.opened_to = p.entities.selection.changes();
    p.showDetails();
}

fn setSearch(p: *Scene, text: []const u8) void {
    p.search.set(p.shared.a, text) catch return;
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

pub fn setTypeSearch(p: *Scene, text: []const u8) void {
    p.filter.search.set(p.shared.a, text) catch {};
}

fn setFolded(p: *Scene, key: u64, _: bool) void {
    p.fold(key);
}

fn fold(p: *Scene, key: u64) void {
    if (!p.rows.folds(key)) return;
    if (!p.folded.remove(key)) p.folded.put(p.shared.a, key, {}) catch return;
    p.again();
}

/// A camera's view, or what's under the row.
fn openRow(p: *Scene, key: u64) void {
    const one = (p.rows.find(key) orelse return).*.entity;
    if (p.isCamera(one) and p.cameras.show(p.shared.tool, one)) return;
    p.fold(key);
}

fn isCamera(p: *const Scene, entity: W.EntityId) bool {
    return p.flights.cameras.raw(entity) != null;
}

fn togglePicking(p: *Scene) void {
    const m = &p.over.marks;
    m.setPicking(!m.isSelecting());
}

fn resetAll(p: *Scene) void {
    p.steps.finish();
    p.entities.finish();
    p.changes.reset();
}

const on_game_tip = "Show in game. Marks the selection over the game, where the gizmo takes its mouse and keyboard";

fn toggleOnGame(p: *Scene) void {
    p.over.setOnGame(!p.over.isOnGame());
}

/// A view has its own, which goes for the game too.
fn hasBonesToggle(p: *const Scene) bool {
    return p.over.isOnGame() and p.cameras.all.items.len == 0;
}

const bones_tip = "Show bones over the game. Click one to select it while the gizmo is shown";

fn toggleBones(p: *Scene) void {
    const m = &p.over.marks;
    m.showBones(!m.has_bones.load(.acquire));
}

/// Changes with everything `showPicked` uses except the values, which update by themselves.
fn pickedNow(p: *Scene) u64 {
    p.actions.look();
    var arena: std.heap.ArenaAllocator = .init(p.shared.a);
    defer arena.deinit();
    const tabs = &p.shared.details.entity_tabs;
    const picked = p.entities.detailed(arena.allocator()) catch return 0;
    var h: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&h, .{ p.components.fingerprint(), tabs.turns, tabs.details.changes(picked), p.entities.selection.changes(), p.posing.hasAny(), p.posing.changes(), p.actions.now });
    return h.final();
}

fn showPicked(p: *Scene, a: std.mem.Allocator, in: Ui.View) !void {
    const ui = in.with(.{ .spacing = 6 }).column();
    const e = &p.entities;
    const one = e.of(e.picked) orelse return ui.with(.{ .tone = .quiet }).text("Select something in Scene to change it.");
    const many = e.picks.items.len;
    const whose = if (many > 1) try std.fmt.allocPrint(a, "{d} entities, showing shared components", .{many}) else if (one.plugin.len > 0) try std.fmt.allocPrint(a, "Entity {d}, from {s}", .{ @backingInt(one.entity), one.plugin.slice() }) else "Everything";
    const name = if (many > 1) try std.fmt.allocPrint(a, "{s} and {d} more", .{ one.name.slice(), many - 1 }) else one.name.slice();
    const is_camera = e.has("Wraith.Camera");
    const is_game = e.picked == W.game_entity;
    const top = p.actions.top(ui, .{ .name = name, .kind = whose, .has_place = !is_game and !is_camera and (e.has_parts or e.has("Wraith.Transform")), .can_reset = !is_game });
    p.components.buttons(top.name);
    p.actions.deselect(top.kind, p.anyPicked());
    const picked = try e.detailed(a);
    const tabs = &p.shared.details.entity_tabs;
    const own = [_]skry.String{.from("Components")} ++ Posing.titles;
    p.posing.tab = null;
    if (e.has_parts) p.posing.numbers(ui.with(.{ .key = .from("bones' numbers") }));
    if (try tabs.put(ui, picked, own[0..if (p.posing.hasAny()) own.len else 1])) |i| {
        if (i == 0) try p.components.build(a, ui) else p.posing.build(@fromBackingInt(@as(u32, @intCast(i - 1))), ui);
    }
    tabs.sections(ui, picked);
}

fn describe(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    try of(ctx).showPicked(a, ui);
}

fn moves(ctx: *anyopaque) u64 {
    return of(ctx).pickedNow();
}

// For `cameras`

fn toolOf(ctx: *anyopaque) W.Tool {
    return of(ctx).shared.tool;
}

fn buttons(ctx: *anyopaque, h: *Handles, a: std.mem.Allocator, ui: Ui.View) void {
    gizmo.modeButtons(h, a, ui, &of(ctx).shared.keys.scene.now);
}

fn faceKeys(ctx: *anyopaque) []const Ui.Chord {
    return of(ctx).shared.keys.scene.now.face.slice();
}

fn keysChanges(ctx: *anyopaque) u32 {
    return of(ctx).keys_changes;
}

fn pressed(ctx: *anyopaque, x: *Flight, d: Ui.Draw) void {
    const p = of(ctx);
    const keys = &p.shared.keys.scene.now;
    if (d.pressed(keys.orbit.slice())) x.goAround();
    if (d.pressed(keys.face.slice())) x.face();
    if (p.over.handles.up.load(.acquire)) gizmo.heed(&p.over.handles, keys, d, isPressed);
}

fn isPressed(d: Ui.Draw, all: []const Ui.Chord) bool {
    return d.pressed(all);
}

const Does = union(enum) {
    open,
    on_game,
    stop_picking,
    unpick,
    bones,
    add,
    hidden,
    remove: struct { name: []const u8, label: []const u8 },
    undo,
    redo,
    reset_all,
};

const O = @import("plugins_shared").offers.Offers(Scene, Does, do);

/// For Details, while it shows the selected one.
fn commands(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    try p.putOffers(a, ui);
}

/// For the selected one, with their handlers in `a`.
fn putOffers(p: *Scene, a: std.mem.Allocator, ui: Ui.View) !void {
    const g = &p.over.handles;
    const keys = &p.shared.keys.scene.now;
    try O.inView(p, a, ui, &.{
        if (p.isPicking()) .{ .does = .stop_picking, .label = "Stop selecting", .keys = fixed("Escape") } else .{ .does = .unpick, .label = "Deselect", .keys = fixed("Escape"), .enabled = p.anyPicked(), .tip = "" },
        .line,
        .{ .does = .open, .label = "Open its view", .enabled = p.isCamera(p.entities.picked), .tip = "Look through this camera" },
        .{ .does = .on_game, .label = "Show in game", .on = p.over.isOnGame(), .tip = on_game_tip },
        .{ .does = .bones, .label = "Bones", .enabled = p.hasBonesToggle(), .on = p.over.marks.has_bones.load(.acquire), .tip = bones_tip },
        .line,
    });
    gizmo.modeCommands(g, ui, keys);
    ui.line();
    gizmo.axisCommands(g, ui, p.entities.picks.items.len > 1);
    ui.line();
    try O.inView(p, a, ui, try p.offers(a));
}

fn isPicking(p: *const Scene) bool {
    return p.over.marks.picking.load(.acquire);
}

/// For its components and what's been done, in `a`.
fn offers(p: *Scene, a: std.mem.Allocator) ![]const O.Offer {
    var out: std.ArrayList(O.Offer) = .empty;
    try out.append(a, .{ .does = .add, .label = "Add component...", .keys = p.shared.keys.scene.now.addComponent, .enabled = p.new.any(), .tip = "" });
    try out.append(a, .{ .does = .hidden, .label = "Show hidden components", .on = p.components.all, .tip = "" });
    for (p.entities.components) |*x| if (x.kind == .state) {
        const label = try a.dupe(u8, x.label.slice());
        try out.append(a, .{ .does = .{ .remove = .{ .name = try a.dupe(u8, x.name.slice()), .label = label } }, .label = try std.mem.concat(a, u8, &.{ "Remove ", label }), .danger = true });
    };
    try out.append(a, .line);
    inline for (.{ .undo, .redo }) |way| {
        const one = p.shared.undoing(a, way);
        try out.append(a, .{ .does = way, .label = one.label, .keys = one.keys, .enabled = one.any });
    }
    try out.append(a, .{ .does = .reset_all, .label = "Reset all", .enabled = p.changes.any, .tip = Changes.reset_tip });
    return out.items;
}

fn do(p: *Scene, what: Does) void {
    switch (what) {
        .stop_picking => p.over.marks.setPicking(false),
        .unpick => p.unpick(),
        .open => _ = p.cameras.show(p.shared.tool, p.entities.picked),
        .on_game => p.toggleOnGame(),
        .bones => p.toggleBones(),
        .add => p.new.ask(),
        .hidden => p.components.all = !p.components.all,
        .remove => |x| p.entities.remove(x.name, x.label),
        .undo => p.entities.history().undo(),
        .redo => p.entities.history().redo(),
        .reset_all => p.resetAll(),
    }
}
