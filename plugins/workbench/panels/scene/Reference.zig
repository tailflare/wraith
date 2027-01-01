//! Draws an entity value in any panel: its name, and a list to choose from.

const std = @import("std");
const lib_view = @import("lib_view");
const atomic = @import("lib_atomic");
const Pool = @import("lib_memory").Pool;
const wraith = @import("wraith");
const Entities = @import("plugins_shared").Entities;
const Field = @import("../../Field.zig").Field;
const Marks = @import("plugins_shared").Marks;
const pose = @import("plugins_shared").pose;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Reference = @This();

/// Tool thread only, like all but `draw`.
entities: *Entities,

/// Held by Details, the drawer and each `ones` in use. Can outlast the workbench.
refs: atomic.RefCount(u32) = .init(1),
added: Skry.Owned = .none,
a: std.mem.Allocator,
ones: Pool(One),
api: W.Scene,
thread: u32 = 0,

marks: ?*Marks = null,

/// What the next click in the game sets, by name.
asking: ?Asking = null,
name: lib_view.Text = .{},

/// Names of the components it must have.
wanted: std.heap.ArenaAllocator,

/// The clicked entity, until next drawn.
answer: ?W.EntityId = null,

/// For Scene to go to.
visit: ?W.EntityId = null,

const Asking = struct {
    entity: W.EntityId,
};

pub fn open(entities: *Entities, api: W.Api, marks: ?*Marks) error{OutOfMemory}!*Reference {
    const a = entities.common.a;
    const x = try a.create(Reference);
    x.* = .{ .entities = entities, .a = a, .ones = .init(a), .api = entities.api, .marks = marks, .wanted = .init(a) };
    x.refs.retain();
    x.added = api.drawers(W.EntityId).add(.from(x));
    return x;
}

pub fn close(x: *Reference) void {
    x.added.drop();
    x.thread = 0;
    x.marks = null;
    x.release();
}

pub fn release(x: *Reference) void {
    if (!x.refs.release()) return;
    x.name.deinit();
    x.wanted.deinit();
    x.ones.deinit();
    x.a.destroy(x);
}

/// Call each frame, after `Marks.follow`.
pub fn follow(x: *Reference) void {
    x.thread = std.Thread.getCurrentId();
    const one = x.asking orelse return;
    const m = x.marks orelse return;
    if (x.answer != null) return;
    // Another was selected, so stop asking
    if (one.entity != x.entities.picked) m.setPicking(false);
    if (!m.isFor(x)) x.asking = null;
}

fn answered(ctx: *anyopaque, one: W.Pick) void {
    const x: *Reference = @ptrCast(@alignCast(ctx));
    x.answer = one.entity;
}

fn isAsking(x: *const Reference, name: []const u8) bool {
    return x.asking != null and std.mem.eql(u8, x.name.get(), name);
}

pub fn draw(x: *Reference, ui: Ui.View, value: W.Shown(W.EntityId)) void {
    const view = x.api.view();
    if (view.table == null) return;
    defer view.drop();
    const is_ours = std.Thread.getCurrentId() == x.thread and value.name().len > 0;
    if (is_ours and x.answer != null and x.isAsking(value.name())) {
        value.set(x.answer.?);
        x.answer = null;
        x.asking = null;
    }
    const entity = value.get();
    const there = view.exists(entity);
    var buf: [32]u8 = undefined;
    const label: skry.String = if (@backingInt(entity) == 0) .from("Not set") else if (!there) .from("Not in the scene") else if (x.api.components(W.Name).read(view, entity)) |n| n.text else .from(std.fmt.bufPrint(&buf, "Entity {d}", .{@backingInt(entity)}) catch unreachable);
    const lacks = if (there) Entities.lacking(view, entity, value.has()) else null;
    const one = One.create(x, value) orelse return;
    defer one.letGo();
    if (value.canSet()) ui.with(.{ .grow = 1 }).find("", label.slice(), @bitCast(@backingInt(entity)), one.held(all), one.held(set)) else ui.with(.{ .grow = 1, .tone = if (there) .plain else .quiet }).text(label.slice());
    if (lacks) |what| {
        const said = std.mem.concat(x.a, u8, &.{ "No ", what }) catch return;
        defer x.a.free(said);
        ui.with(.{ .tone = .warning, .tip = .from(said), .icon = .from("triangle-alert") }).text("");
    }
    if (!is_ours) return;
    ui.with(.{ .tone = .quiet, .icon = .from("arrow-right"), .tip = .from("Go to it"), .enabled = there }).button("", one.held(go));
    if (x.marks != null and value.canSet()) ui.with(.{ .tone = .quiet, .icon = .from("crosshair"), .on = x.isAsking(value.name()), .tip = .from("Click something in the game to use it here") }).button("", one.held(ask));
}

pub fn summary(_: *Reference, _: W.EntityId) skry.String {
    return .from(null);
}

pub fn drop(x: *Reference) void {
    x.release();
}

const One = Field(Reference, W.EntityId);

/// Entities with every component it needs, by name.
fn all(o: *One) skry.ConstSlice(Ui.Choice) {
    return list(o) catch .empty;
}

fn list(o: *One) error{OutOfMemory}!skry.ConstSlice(Ui.Choice) {
    _ = o.arena.reset(.retain_capacity);
    const a = o.arena.allocator();
    const view = o.of.api.view();
    if (view.table == null) return .empty;
    defer view.drop();
    var out: std.ArrayList(Ui.Choice) = .empty;
    const names = o.value.has();
    if (names.len == 0) {
        for (view.entities()) |*one| try out.append(a, .{ .value = @bitCast(@backingInt(one.entity)), .label = .from(try a.dupe(u8, one.name.slice())) });
        return .from(out.items);
    }
    for (view.havingNamed(names[0].slice())) |entity| {
        if (!for (names[1..]) |name| {
            if (!view.hasNamed(entity, name.slice())) break false;
        } else true) continue;
        try out.append(a, .{ .value = @bitCast(@backingInt(entity)), .label = .from(try pose.nameOf(a, o.of.api, view, entity)) });
    }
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
    const m = x.marks orelse return;
    const name = o.value.name();
    const is_again = x.isAsking(name);
    // Nothing uses `wanted` after this
    m.setPicking(false);
    x.asking = null;
    x.answer = null;
    if (is_again) return;
    x.name.set(x.a, name) catch return;
    _ = x.wanted.reset(.retain_capacity);
    const with = x.wanted.allocator().dupe(skry.String, o.value.has()) catch return;
    for (with) |*one| one.* = .from(x.wanted.allocator().dupe(u8, one.slice()) catch return);
    m.pickFor(.{ .ctx = x, .answer = answered, .with = with });
    x.asking = .{ .entity = x.entities.picked };
}
