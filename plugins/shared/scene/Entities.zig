//! A copy of the scene, taken a few times a second at most, and edits to it, each with undo. Doesn't draw.

const std = @import("std");
const units = @import("../units.zig");
const copied = @import("lib_memory").copied;
const lib_view = @import("lib_view");
const Nodes = @import("Nodes.zig");
const Common = @import("../Common.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Entities = @This();

common: *Common,
api: W.Scene,

/// The scene's contents, default state for new components, every component type, and when they were copied.
arena: std.heap.ArenaAllocator,

nodes: Nodes = .{},
kinds: []const W.ComponentInfo = &.{},
types: []const W.ComponentType = &.{},
copied_at: u64 = 0,

selection: W.Selection,

/// The game itself is picked while nothing else is, rather than nothing.
or_game: bool,

/// Some of what's picked is a part, like a bone, rather than all of an entity.
has_parts: bool = false,

/// This frame's selection in order. The last is the active one.
picks: std.ArrayList(W.EntityId) = .empty,

picked: W.EntityId = W.game_entity,

/// This frame's view, for what all of `picks` have. Live values are only read when needed, so it's opened each frame.
now: W.SceneView = .none,

components: []const W.ComponentInfo = &.{},

/// Holds `components` when several are selected.
in_all: std.ArrayList(W.ComponentInfo) = .empty,

/// The version of the copy, which changes with its contents.
copies: ?u64 = null,

/// The name of the change in progress, until it's an undo step. Empty if there's none.
doing: lib_view.Text = .{},

/// Why the last change failed, or empty.
problem: lib_view.Text = .{},

/// The least time between reading it again as it changes.
const reread_ns = 250 * std.time.ns_per_ms;

pub fn init(common: *Common, or_game: bool) Entities {
    const api = common.api.scene();
    return .{ .common = common, .api = api, .arena = .init(common.a), .selection = api.selection(), .or_game = or_game };
}

pub fn deinit(e: *Entities) void {
    e.letGo();
    e.picks.deinit(e.common.a);
    e.in_all.deinit(e.common.a);
    e.arena.deinit();
    e.doing.deinit();
    e.problem.deinit();
}

/// Each frame, before anything's drawn. With something `held`, like a slider, it isn't done yet.
pub fn follow(e: *Entities, held: bool) void {
    if (!held) e.finish();
    e.letGo();
    e.sync();
    e.now = e.api.view();
    if (e.now.table == null) return;
    defer e.look();
    const changes = e.now.changes();
    if (e.copies == changes) return;
    // Games make and free things every frame, so it's copied a few times a second at most
    const at = units.nanos(e.common.api);
    if (e.copies != null and at -% e.copied_at < reread_ns) return;
    e.copied_at = at;
    _ = e.arena.reset(.retain_capacity);
    e.nodes = .{};
    e.kinds = &.{};
    e.types = &.{};
    const a = e.arena.allocator();
    e.nodes = Nodes.copy(a, e.now.entities(), .empty) catch return;
    e.kinds = (copied(a, e.now.kinds()) catch return);
    e.types = (copied(a, e.now.types()) catch return);
    e.copies = changes;
}

/// What's being changed is done.
pub fn finish(e: *Entities) void {
    if (e.doing.get().len == 0) return;
    e.history().step(e.doing.get());
    e.doing.clear();
}

/// Closes this frame's view, as open views stop freed game memory from being reused.
pub fn letGo(e: *Entities) void {
    e.components = &.{};
    e.now.drop();
    e.now = .none;
}

fn look(e: *Entities) void {
    if (e.of(e.picked) == null) return;
    e.components = (e.now.components(e.picked) catch return);
    if (e.picks.items.len < 2) return;
    e.in_all.clearRetainingCapacity();
    e.in_all.appendSlice(e.common.a, e.components) catch return;
    e.components = &.{};
    for (e.picks.items) |one| if (one != e.picked) {
        const its = (e.now.components(one) catch return);
        var n: usize = 0;
        for (e.in_all.items) |x| if (named(its, x.name.slice())) |y| {
            e.in_all.items[n] = x;
            e.in_all.items[n].canSet = x.canSet and y.canSet;
            n += 1;
        };
        e.in_all.items.len = n;
    };
    e.components = e.in_all.items;
}

fn named(all: []const W.ComponentInfo, name: []const u8) ?*const W.ComponentInfo {
    for (all) |*x| if (std.mem.eql(u8, x.name.slice(), name)) return x;
    return null;
}

/// Picks these, the last the active one. With several, those picked by their parts stay that way.
pub fn pick(e: *Entities, entities: []const W.EntityId) void {
    e.tryPick(entities) catch return;
    e.sync();
}

fn tryPick(e: *Entities, entities: []const W.EntityId) error{OutOfMemory}!void {
    const a = e.common.a;
    var picks: std.ArrayList(W.Pick) = .empty;
    defer picks.deinit(a);
    const was = e.selection.all();
    for (entities) |one| {
        if (e.or_game and entities.len == 1 and one == W.game_entity) break;
        const before = picks.items.len;
        if (entities.len > 1) for (was) |x| if (x.entity == one) try picks.append(a, x);
        if (picks.items.len == before) try picks.append(a, .{ .entity = one });
    }
    e.selection.set(@as([]const W.Pick, picks.items));
}

/// Reads the current selection.
fn sync(e: *Entities) void {
    e.picks.clearRetainingCapacity();
    e.has_parts = false;
    for (e.selection.all()) |one| {
        if (one.part.get() != null) e.has_parts = true;
        if (!e.isPicked(one.entity)) e.picks.append(e.common.a, one.entity) catch {};
    }
    if (e.or_game and e.picks.items.len == 0) e.picks.append(e.common.a, W.game_entity) catch {};
    e.picked = e.picks.getLastOrNull() orelse W.game_entity;
}

/// What's asked of details for the selection, in `a`.
pub fn detailed(e: *const Entities, a: std.mem.Allocator) error{OutOfMemory}!W.Detailed {
    const all = e.selection.all();
    return .of(.{ .picks = .from(try a.dupe(W.Pick, if (all.len == 0 and e.or_game) &.{.{ .entity = W.game_entity }} else all)) });
}

pub fn isPicked(e: *const Entities, entity: W.EntityId) bool {
    return std.mem.findScalar(W.EntityId, e.picks.items, entity) != null;
}

pub fn of(e: *const Entities, entity: W.EntityId) ?*const W.EntityInfo {
    return e.nodes.of(entity);
}

/// Whether components called `name` are hidden in Details.
pub fn isHidden(e: *const Entities, name: []const u8) bool {
    for (e.types) |*x| if (std.mem.eql(u8, x.name.slice(), name)) return x.hidden;
    return false;
}

/// Whether everything selected has `name`, and it can be set.
pub fn canSet(e: *const Entities, name: []const u8) bool {
    return if (named(e.components, name)) |x| x.canSet else false;
}

/// Whether everything selected has `name`.
pub fn has(e: *const Entities, name: []const u8) bool {
    return named(e.components, name) != null;
}

/// The first of the components in `names` that `entity` hasn't, by label. Valid as long as `view`.
pub fn lacking(view: W.SceneView, entity: W.EntityId, names: []const skry.String) ?[]const u8 {
    for (names) |name| {
        if (std.mem.findScalar(W.EntityId, view.havingNamed(name.slice()), entity) != null) continue;
        for (view.types()) |*x| if (std.mem.eql(u8, x.name.slice(), name.slice())) return x.label.slice();
        return name.slice();
    }
    return null;
}

/// The label of the first component `x` needs that some of the selection is missing.
pub fn missing(e: *const Entities, x: *const W.ComponentInfo) ?[]const u8 {
    if (e.now.table == null) return null;
    for (e.picks.items) |one| if (lacking(e.now, one, x.has.slice())) |what| return what;
    return null;
}

/// Adds it to each selected one that doesn't have it.
pub fn add(e: *Entities, k: *const W.ComponentInfo) void {
    for (e.picks.items) |one| e.did("Add ", k.label.slice(), e.api.addNamed(one, k.name.slice()));
}

/// Removes it from everything selected.
pub fn remove(e: *Entities, component: []const u8, label: []const u8) void {
    for (e.picks.items) |one| e.did("Remove ", label, e.api.removeNamed(one, component));
}

/// Pins the game's value of each, or goes back to what its plugin said.
pub fn pin(e: *Entities, component: []const u8, on: bool) void {
    for (e.picks.items) |one| e.api.holdNamed(one, component, if (on) .pinned else null) catch |err| return e.failed(e.common.why(err));
    e.problem.clear();
}

/// Each has the game's value from before its edits again.
pub fn letGoOf(e: *Entities, component: []const u8, label: []const u8) void {
    for (e.picks.items) |one| e.did("Let go of ", label, e.api.letGoNamed(one, component));
}

pub fn failed(e: *Entities, why: []const u8) void {
    e.problem.set(e.common.a, why) catch {};
}

fn did(e: *Entities, what: []const u8, of_: []const u8, result: anyerror!void) void {
    result catch |err| return e.failed(e.common.why(err));
    e.done(what, of_);
}

/// It's been changed, which is a step to undo once nothing's held.
pub fn done(e: *Entities, what: []const u8, of_: []const u8) void {
    e.problem.clear();
    const a = e.common.a;
    const title = std.mem.concat(a, u8, &.{ what, of_ }) catch return;
    defer a.free(title);
    e.doing.set(a, title) catch {};
}

pub fn history(e: *const Entities) W.History {
    return e.common.api.history();
}
