//! Draws an entity value in any panel: its name, and a list to choose from. The Inspector can also go to it or select it in the game.

const std = @import("std");
const lib_view = @import("lib_view");
const atomic = @import("lib_atomic");
const Pool = @import("lib_memory").Pool;
const wraith = @import("wraith");
const Entities = @import("Entities.zig");
const Over = @import("Over.zig");
const Workbench = @import("wraith_workbench").Wraith.Workbench;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Reference = @This();

/// The tool's thread's, as all of this is but what `draw` does for another's panel.
entities: *Entities,

/// Referenced by the Inspector, the drawer and each used one of `ones`, as the last two can outlast the workbench.
refs: atomic.RefCount(u32) = .init(1),
added: Skry.Owned = .none,
a: std.mem.Allocator,
ones: Pool(One),
api: W.Scene,
thread: u32 = 0,

/// What picks in the game, null without it.
over: ?*Over = null,

/// What the next click in the game is for, by name.
asking: ?Asking = null,
name: lib_view.Text = .{},

/// The entity clicked for it, until it's next drawn.
answer: ?W.EntityId = null,

/// One to go to, for Scene.
visit: ?W.EntityId = null,

const Asking = struct {
    /// Whose value it is.
    entity: W.EntityId,
};

/// `close` it.
pub fn open(entities: *Entities, api: W.Api, over: ?*Over) error{OutOfMemory}!*Reference {
    const a = entities.shared.a;
    const x = try a.create(Reference);
    x.* = .{ .entities = entities, .a = a, .ones = .init(a), .api = entities.api, .over = over };
    x.refs.retain();
    x.added = api.drawers(W.EntityId).add(.from(x));
    return x;
}

pub fn close(x: *Reference) void {
    if (x.added.table != null) x.added.drop();
    x.thread = 0;
    x.over = null;
    x.release();
}

fn release(x: *Reference) void {
    if (!x.refs.release()) return;
    x.name.deinit();
    x.ones.deinit();
    x.a.destroy(x);
}

/// Call each frame, with what was clicked in the game, if anything. True if that was for a value.
pub fn follow(x: *Reference, clicked: ?W.EntityId) bool {
    x.thread = std.Thread.getCurrentId();
    const one = x.asking orelse return false;
    const o = x.over orelse return false;
    if (clicked) |entity| {
        x.answer = entity;
        return true;
    }
    if (x.answer != null) return false;
    // Another was selected, so stop asking
    if (one.entity != x.entities.picked) o.setPicking(false);
    if (!o.isPicking()) x.asking = null;
    return false;
}

fn isAsking(x: *const Reference, name: []const u8) bool {
    return x.asking != null and std.mem.eql(u8, x.name.get(), name);
}

// `Wraith.Drawer`

pub fn draw(x: *Reference, ui: Ui.View, value: W.Shown(W.EntityId)) void {
    const view = x.api.view();
    if (view.table == null) return;
    defer view.drop();
    const is_ours = std.Thread.getCurrentId() == x.thread and value.name().len > 0;
    if (is_ours and x.answer != null and x.isAsking(value.name().slice())) {
        value.set(x.answer.?);
        x.answer = null;
        x.asking = null;
    }
    const entity = value.get();
    const there = view.exists(entity);
    var buf: [32]u8 = undefined;
    const label: skry.String = if (@backingInt(entity) == 0) .from("Not set") else if (!there) .from("Not in the scene") else if (x.api.components(W.Name).read(view, entity)) |n| n.text else .from(std.fmt.bufPrint(&buf, "Entity {d}", .{@backingInt(entity)}) catch unreachable);
    const lacks = if (there) lacking(view, entity, value.has()) else null;
    const one = One.create(x, value) orelse return;
    defer one.letGo();
    if (value.canSet()) ui.with(.{ .grow = 1 }).find(.empty, label, @bitCast(@backingInt(entity)), one.held(One.all), one.held(One.set)) else ui.with(.{ .grow = 1, .tone = if (there) .plain else .quiet }).text(label);
    if (lacks) |what| {
        const said = std.mem.concat(x.a, u8, &.{ "No ", what.slice() }) catch return;
        defer x.a.free(said);
        ui.with(.{ .tone = .warning, .tip = .from(said), .icon = .from("triangle-alert") }).text(.empty);
    }
    if (!is_ours) return;
    ui.with(.{ .tone = .quiet, .icon = .from("arrow-right"), .tip = .from("Go to it"), .enabled = there }).button(.empty, one.held(One.go));
    if (x.over != null and value.canSet()) ui.with(.{ .tone = .quiet, .icon = .from("crosshair"), .on = x.isAsking(value.name().slice()), .tip = .from("Click something in the game to use it here") }).button(.empty, one.held(One.ask));
}

pub fn summary(_: *Reference, _: W.EntityId) skry.String {
    return .from(null);
}

pub fn drop(x: *Reference) void {
    x.release();
}

/// The first of the components in `names` it hasn't, by label. Good as long as `view`.
fn lacking(view: W.SceneView, entity: W.EntityId, names: skry.ConstSlice(skry.String)) ?skry.String {
    if (names.len == 0) return null;
    const has = view.components(entity).get() catch return null;
    for (names.slice()) |name| {
        for (has.slice()) |*c| {
            if (std.mem.eql(u8, c.name.slice(), name.slice())) break;
        } else {
            for (view.types().slice()) |*t| if (std.mem.eql(u8, t.name.slice(), name.slice())) return t.label;
            return name;
        }
    }
    return null;
}

/// The handlers for one, as long as anything holds it.
const One = struct {
    of: *Reference,
    value: W.Shown(W.EntityId),
    arena: std.heap.ArenaAllocator,
    refs: atomic.RefCount(u32) = .init(1),

    fn create(x: *Reference, value: W.Shown(W.EntityId)) ?*One {
        const o = x.ones.take() catch return null;
        x.refs.retain();
        o.* = .{ .of = x, .value = value, .arena = o.arena };
        return o;
    }

    fn letGo(o: *One) void {
        if (!o.refs.release()) return;
        const x = o.of;
        x.ones.give(o);
        x.release();
    }

    fn held(o: *One, comptime function: anytype) Holding(@TypeOf(function)) {
        o.refs.retain();
        return .owned(o, function, letGo);
    }

    /// The type with `F`, found by its arguments.
    fn Holding(comptime F: type) type {
        const params = @typeInfo(@TypeOf(Ui.View.find)).@"fn".param_types;
        const f = @typeInfo(F).@"fn";
        if (f.return_type.? != void) return params[4].?;
        return if (f.param_types.len == 1) @typeInfo(@TypeOf(Ui.View.button)).@"fn".param_types[2].? else params[5].?;
    }

    /// The ones with every component it needs, by name.
    fn all(o: *One) skry.ConstSlice(Ui.Choice) {
        return o.list() catch .empty;
    }

    fn list(o: *One) error{OutOfMemory}!skry.ConstSlice(Ui.Choice) {
        _ = o.arena.reset(.retain_capacity);
        const a = o.arena.allocator();
        const view = o.of.api.view();
        if (view.table == null) return .empty;
        defer view.drop();
        var counts: std.hash_map.Auto(W.EntityId, usize) = .empty;
        const names = o.value.has();
        for (names.slice()) |name| for (view.having(name).slice()) |entity| {
            (try counts.getOrPutValue(a, entity, 0)).value_ptr.* += 1;
        };
        var out: std.ArrayList(Ui.Choice) = .empty;
        for (view.entities().slice()) |*one| if (names.len == 0 or counts.get(one.entity) == names.len) {
            try out.append(a, .{ .value = @bitCast(@backingInt(one.entity)), .label = .from(try a.dupe(u8, one.name.slice())) });
        };
        return .from(out.items);
    }

    fn set(o: *One, to: i64) void {
        o.value.set(@fromBackingInt(@bitCast(to)));
    }

    fn go(o: *One) void {
        o.of.visit = o.value.get();
    }

    fn ask(o: *One) void {
        const x = o.of;
        const over = x.over orelse return;
        const name = o.value.name().slice();
        if (x.isAsking(name)) return over.setPicking(false);
        x.name.set(x.a, name) catch return;
        over.pickWith(o.value.has().slice()) catch return;
        x.asking = .{ .entity = x.entities.picked };
    }
};
