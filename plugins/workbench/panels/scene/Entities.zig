//! A copy of the scene, taken a few times a second at most, and edits to it, each with undo. Doesn't draw.

const std = @import("std");
const units = @import("../../units.zig");
const copied = @import("lib_memory").copied;
const lib_view = @import("lib_view");
const Shared = @import("../../Shared.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Entities = @This();

shared: *Shared,
api: W.Scene,

/// The scene's contents, default state for new components, every component type, and when they were copied.
arena: std.heap.ArenaAllocator,

all: []const W.EntityInfo = &.{},
kinds: []const W.ComponentInfo = &.{},
types: []const W.ComponentType = &.{},
copied_at: u64 = 0,

/// The selection, which starts as the game.
picker: W.Picker,

/// This frame's selection in order. The last is the active one.
picks: std.ArrayList(W.EntityId) = .empty,

picked: W.EntityId = W.game_entity,

/// This frame's view, for what all of `picks` have. Live values are only read when needed, so it's opened each frame.
now: W.SceneView = .none,

components: []const W.ComponentInfo = &.{},

/// Holds `components` when several are selected.
common: std.ArrayList(W.ComponentInfo) = .empty,

/// The version of the copy, which changes with its contents.
copies: ?u64 = null,

/// The name of the change in progress, until it's an undo step. Empty if there's none.
doing: lib_view.Text = .{},

/// Why the last change failed, or empty.
problem: lib_view.Text = .{},

/// The least time between reading it again as it changes.
const reread_ns = 250 * std.time.ns_per_ms;

pub fn init(shared: *Shared) Entities {
    const api = shared.api.scene();
    const picker = api.picker();
    if (picker.table != null) picker.set(.from(&[_]W.Pick{.{ .entity = W.game_entity }}));
    return .{ .shared = shared, .api = api, .arena = .init(shared.a), .picker = picker };
}

pub fn deinit(e: *Entities) void {
    e.letGo();
    if (e.picker.table != null) e.picker.drop();
    e.picks.deinit(e.shared.a);
    e.common.deinit(e.shared.a);
    e.arena.deinit();
    e.doing.deinit();
    e.problem.deinit();
}

/// Each frame, before anything's drawn. With something `held`, like a slider, it isn't done yet.
pub fn follow(e: *Entities, held: bool) void {
    if (!held and e.doing.get().len > 0) {
        e.history().step(.from(e.doing.get()));
        e.doing.clear();
    }
    e.letGo();
    e.sync();
    e.now = e.api.view();
    if (e.now.table == null) return;
    defer e.look();
    const generation = e.now.generation();
    if (e.copies == generation) return;
    // Games make and free things every frame, so it's copied a few times a second at most
    const at = units.nanos(e.shared.api);
    if (e.copies != null and at -% e.copied_at < reread_ns) return;
    e.copied_at = at;
    _ = e.arena.reset(.retain_capacity);
    e.all = &.{};
    e.kinds = &.{};
    e.types = &.{};
    const a = e.arena.allocator();
    e.all = (copied(a, e.now.entities()) catch return).slice();
    e.kinds = (copied(a, e.now.kinds()) catch return).slice();
    e.types = (copied(a, e.now.types()) catch return).slice();
    e.copies = generation;
}

/// Closes this frame's view, as open views stop freed game memory from being reused.
pub fn letGo(e: *Entities) void {
    e.components = &.{};
    if (e.now.table != null) e.now.drop();
    e.now = .none;
}

fn look(e: *Entities) void {
    if (e.of(e.picked) == null) return;
    e.components = (e.now.components(e.picked).get() catch return).slice();
    if (e.picks.items.len < 2) return;
    e.common.clearRetainingCapacity();
    e.common.appendSlice(e.shared.a, e.components) catch return;
    e.components = &.{};
    for (e.picks.items) |one| if (one != e.picked) {
        const its = (e.now.components(one).get() catch return).slice();
        var n: usize = 0;
        for (e.common.items) |x| if (named(its, x.name.slice())) |y| {
            e.common.items[n] = x;
            e.common.items[n].canSet = x.canSet and y.canSet;
            n += 1;
        };
        e.common.items.len = n;
    };
    e.components = e.common.items;
}

fn named(all: []const W.ComponentInfo, name: []const u8) ?*const W.ComponentInfo {
    for (all) |*x| if (std.mem.eql(u8, x.name.slice(), name)) return x;
    return null;
}

/// Picks these, the last the active one.
pub fn pick(e: *Entities, entities: []const W.EntityId) void {
    if (e.picker.table == null) return;
    const picks = e.shared.a.alloc(W.Pick, entities.len) catch return;
    defer e.shared.a.free(picks);
    for (picks, entities) |*to, one| to.* = .{ .entity = one };
    e.picker.set(.from(picks));
    e.sync();
}

/// Reads the current selection.
fn sync(e: *Entities) void {
    e.picks.clearRetainingCapacity();
    if (e.picker.table != null) for (e.picker.all().slice()) |one| {
        if (!e.isPicked(one.entity)) e.picks.append(e.shared.a, one.entity) catch {};
    };
    e.picked = e.picks.getLastOrNull() orelse W.game_entity;
    e.shared.picked = e.picked;
}

pub fn isPicked(e: *const Entities, entity: W.EntityId) bool {
    return std.mem.findScalar(W.EntityId, e.picks.items, entity) != null;
}

pub fn of(e: *const Entities, entity: W.EntityId) ?*const W.EntityInfo {
    for (e.all) |*x| if (x.entity == entity) return x;
    return null;
}

/// Whether components called `name` are hidden in the Inspector.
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

/// Entities with every component in `names`, or all if it's empty, in `a` for this frame.
pub fn having(e: *const Entities, a: std.mem.Allocator, names: []const skry.String) ![]const *const W.EntityInfo {
    var counts: std.hash_map.Auto(W.EntityId, usize) = .empty;
    if (e.now.table != null) for (names) |name| for (e.now.having(name).slice()) |entity| {
        (try counts.getOrPutValue(a, entity, 0)).value_ptr.* += 1;
    };
    var out: std.ArrayList(*const W.EntityInfo) = .empty;
    for (e.all) |*x| if (names.len == 0 or counts.get(x.entity) == names.len) try out.append(a, x);
    return out.items;
}

/// The first of the components in `names` that `entity` hasn't, by label.
pub fn lacking(e: *const Entities, entity: W.EntityId, names: []const skry.String) ?[]const u8 {
    if (e.now.table == null) return null;
    for (names) |name| {
        if (std.mem.findScalar(W.EntityId, e.now.having(name).slice(), entity) != null) continue;
        for (e.types) |*x| if (std.mem.eql(u8, x.name.slice(), name.slice())) return x.label.slice();
        return name.slice();
    }
    return null;
}

/// The label of the first component `x` needs that some of the selection is missing.
pub fn missing(e: *const Entities, x: *const W.ComponentInfo) ?[]const u8 {
    for (e.picks.items) |one| if (e.lacking(one, x.has.slice())) |what| return what;
    return null;
}

/// Adds it to each selected one that doesn't have it.
pub fn add(e: *Entities, k: *const W.ComponentInfo) void {
    for (e.picks.items) |one| e.did("Add ", k.label.slice(), e.api.add(one, k.name).check());
}

/// Removes it from everything selected.
pub fn remove(e: *Entities, component: []const u8, label: []const u8) void {
    for (e.picks.items) |one| e.did("Remove ", label, e.api.remove(one, .from(component)).check());
}

/// Pins the game's value of each, or goes back to what its plugin said.
pub fn pin(e: *Entities, component: []const u8, on: bool) void {
    for (e.picks.items) |one| e.api.hold(one, .from(component), if (on) .from(.pinned) else .none).check() catch |err| return e.failed(e.shared.why(err));
    e.problem.clear();
}

/// Each has the game's value from before its edits again.
pub fn letGoOf(e: *Entities, component: []const u8, label: []const u8) void {
    for (e.picks.items) |one| e.did("Let go of ", label, e.api.letGo(one, .from(component)).check());
}

pub fn failed(e: *Entities, why: []const u8) void {
    e.problem.set(e.shared.a, why) catch {};
}

fn did(e: *Entities, what: []const u8, of_: []const u8, result: anyerror!void) void {
    result catch |err| return e.failed(e.shared.why(err));
    e.done(what, of_);
}

/// It's been changed, which is a step to undo once nothing's held.
pub fn done(e: *Entities, what: []const u8, of_: []const u8) void {
    e.problem.clear();
    const a = e.shared.a;
    const title = std.mem.concat(a, u8, &.{ what, of_ }) catch return;
    defer a.free(title);
    e.doing.set(a, title) catch {};
}

pub fn history(e: *const Entities) W.History {
    return e.shared.api.history();
}
