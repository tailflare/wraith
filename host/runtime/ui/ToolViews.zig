//! A `Wraith.ToolViews`: what plugins show of one thing at a time, in a document of a tool's. Only on its thread, but for its end.

const std = @import("std");
const wraith = @import("wraith");
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const Added = @import("Added.zig");
const Docked = @import("Docked.zig");
const ToolDocument = @import("ToolDocument.zig");
const kit = @import("lib_ui");
const PluginScene = @import("../scene/PluginScene.zig");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const ToolViews = @This();

const Asking = @TypeOf(@as(W.Assets, undefined).itemsAsync(0));

thing: Things.Thing,
a: std.mem.Allocator,

/// Has a reference to it.
of: *Docked,

/// Null in tests.
scene: ?*PluginScene,

/// Whose they are. Null beside a list.
document: ?*ToolDocument = null,

/// Its document only has the one that was moved to it.
is_moved: bool = false,

/// Has the subject's text and its type.
arena: std.heap.ArenaAllocator,

subject: ?W.Subject.Value = null,
type: []const u8 = "",

/// The items in the last asset, which stay for the next view of it.
items: []const W.AssetItem = &.{},

items_arena: std.heap.ArenaAllocator,

/// The number of the asset they're in.
items_of: ?u32 = null,

/// Its views are opened once it's answered.
asking: ?Asking = null,

/// Why the asset's items can't be read, or empty.
problem: []const u8 = "",

/// Those for the subject, those hidden and over too.
all: std.ArrayList(*Added.Open) = .empty,

/// `Added.changes` when `all` was found, or null to find it again.
found: ?u32 = null,

/// The title of the one the player picked, or empty for the first.
chosen: []const u8 = "",

/// What `follow` last saw.
last: u64 = 0,

pub fn create(x: *Docked, scene: ?*PluginScene) error{ OutOfMemory, Closing }!*ToolViews {
    const v = try x.a.create(ToolViews);
    errdefer x.a.destroy(v);
    v.* = .{ .thing = .{ .things = x.thing.things, .end = end, .destroy = destroy }, .a = x.a, .of = x, .scene = scene, .arena = .init(x.a), .items_arena = .init(x.a) };
    try x.thing.things.add(&v.thing);
    x.thing.ref();
    return v;
}

fn end(_: *Things.Thing) void {}

/// Its document's gone by now, or its tool's thread.
fn destroy(t: *Things.Thing) void {
    const v = t.as(ToolViews);
    v.letGo();
    v.all.deinit(v.a);
    v.a.free(v.chosen);
    v.arena.deinit();
    v.items_arena.deinit();
    v.of.thing.unref();
    v.a.destroy(v);
}

fn closeAll(v: *ToolViews) void {
    for (v.all.items) |o| o.close();
    v.all.clearRetainingCapacity();
}

fn letGo(v: *ToolViews) void {
    v.closeAll();
    if (v.asking) |p| p.drop();
    v.asking = null;
    v.subject = null;
}

fn added(v: *const ToolViews) *Added {
    return &v.of.thing.things.display.added;
}

/// Opens those it lacks and closes those that are over, in order.
fn find(v: *ToolViews) error{OutOfMemory}!void {
    const subject = v.subject orelse return;
    const s = v.added();
    v.found = s.changes.load(.acquire);
    if (v.is_moved) return;
    const what = v.shown() orelse return;
    const scratch = &v.of.thing.things.display.drawers.scratch;
    const room = try scratch.take();
    defer scratch.give(room);
    const about: Added.About = .{ .subject = subject, .type = v.type, .ctx = v, .has = has };
    const kinds = try s.views(room.arena.allocator(), v.of.place.key, &about);
    defer for (kinds) |k| k.thing.unref();
    var now: std.ArrayList(*Added.Open) = try .initCapacity(v.a, kinds.len);
    defer now.deinit(v.a);
    const place: Added.Place = if (v.document) |d| .{ .document = d } else .none;
    for (kinds) |k| {
        if (v.document) |d| if (d.of.hasMoved(d, k.id)) continue;
        const had = for (v.all.items, 0..) |o, i| {
            if (o.id == k.id) break v.all.orderedRemove(i);
        } else null;
        const o = had orelse (s.open(k, what, place) catch null) orelse continue;
        now.appendAssumeCapacity(o);
    }
    v.closeAll();
    std.mem.swap(std.ArrayList(*Added.Open), &v.all, &now);
}

/// Null while it's asked what's in it, or if it can't be known.
fn shown(v: *const ToolViews) ?Added.Shown {
    return switch (v.subject orelse return null) {
        .entity => |x| .{ .entity = x },
        .named => |x| .{ .named = x.name.slice() },
        .asset => |x| {
            if (v.asking != null) return null;
            const has_items = v.items_of == x.asset;
            const id = x.item.get() orelse return .{ .asset = .{ .number = x.asset, .item = .none, .items = if (has_items) .from(v.items) else .empty } };
            return .{ .asset = .{ .number = x.asset, .item = .from(v.itemOf(id) orelse return null), .items = .empty } };
        },
    };
}

fn itemOf(v: *const ToolViews, id: u64) ?W.AssetItem {
    for (v.items) |one| if (one.id == id) return one;
    return null;
}

/// Of the item it's of, once that's known. Valid until the next `show`.
pub fn itemName(v: *const ToolViews) ?[]const u8 {
    const subject = v.subject orelse return null;
    if (subject != .asset or v.items_of != subject.asset.asset) return null;
    const one = v.itemOf(subject.asset.item.get() orelse return null) orelse return null;
    return one.name.slice();
}

/// Asks what's in the asset, unless it's known.
fn ask(v: *ToolViews, number: u32) void {
    if (v.items_of == number) return;
    v.items_of = null;
    v.items = &.{};
    _ = v.items_arena.reset(.retain_capacity);
    const p = v.of.thing.things.api.assets().itemsAsync(number);
    if (p.table != null) v.asking = p;
}

/// Whether what's in it has just been answered.
fn hear(v: *ToolViews) bool {
    const got = lib_view.answered(&v.asking) orelse return false;
    v.takeItems(got) catch |err| {
        const things = v.of.thing.things;
        v.problem = v.arena.allocator().dupe(u8, rt.explanation(things.tasks.runtime, err)) catch @errorName(err);
    };
    return true;
}

fn takeItems(v: *ToolViews, got: anyerror![]const W.AssetItem) !void {
    const all = try got;
    const a = v.items_arena.allocator();
    const items = try a.dupe(W.AssetItem, all);
    for (items) |*one| {
        one.name = .from(try a.dupe(u8, one.name.slice()));
        const layers = try a.dupe(skry.String, one.layers.slice());
        for (layers) |*l| l.* = .from(try a.dupe(u8, l.slice()));
        one.layers = .from(layers);
    }
    v.items = items;
    const part = (v.subject orelse return).asset;
    v.items_of = part.asset;
    if (part.item.get()) |id| if (v.itemOf(id) == null) {
        v.problem = "It isn't in there any more.";
    };
}

fn again(v: *ToolViews) void {
    const subject = v.subject orelse return;
    if (subject != .asset) return;
    v.problem = "";
    v.items_of = null;
    v.closeAll();
    v.ask(subject.asset.asset);
}

fn has(ctx: *anyopaque, entity: W.EntityId, component: []const u8) bool {
    const v: *ToolViews = @ptrCast(@alignCast(ctx));
    const scene = v.scene orelse return false;
    return scene.scene.fits(.{ .entity = entity }, component, "");
}

/// The one that's shown.
fn current(v: *const ToolViews) ?*Added.Open {
    var first: ?*Added.Open = null;
    for (v.all.items) |o| {
        if (!o.isShown()) continue;
        if (std.mem.eql(u8, o.title, v.chosen)) return o;
        if (first == null) first = o;
    }
    return first;
}

// `Wraith.ToolViews`

pub fn drop(v: *ToolViews) void {
    // A handler can still have it
    v.letGo();
    v.thing.drop();
}

pub fn show(v: *ToolViews, subject: W.Subject) void {
    v.letGo();
    v.found = null;
    v.problem = "";
    _ = v.arena.reset(.retain_capacity);
    v.take(subject) catch {
        v.subject = null;
        return;
    };
    v.find() catch {};
}

/// Gives the one with `id` to `to`, a document's that's for it alone, or the one it came from.
pub fn moveTo(v: *ToolViews, id: u64, to: *ToolViews) error{OutOfMemory}!void {
    try to.all.ensureUnusedCapacity(to.a, 1);
    for (v.all.items, 0..) |o, i| {
        if (o.id != id) continue;
        _ = v.all.orderedRemove(i);
        to.all.appendAssumeCapacity(o);
        o.setPlace(.{ .document = to.document.? });
        // In its order
        to.found = null;
        return;
    }
}

/// The title of the one with `id`.
pub fn titleOf(v: *const ToolViews, id: u64) ?[]const u8 {
    for (v.all.items) |o| if (o.id == id) return o.title;
    return null;
}

/// Its plugin's taken back the only one.
pub fn isOver(v: *const ToolViews) bool {
    return v.is_moved and (v.all.items.len == 0 or v.all.items[0].isOver());
}

fn take(v: *ToolViews, subject: W.Subject) error{OutOfMemory}!void {
    const a = v.arena.allocator();
    var to = subject.get() orelse return;
    switch (to) {
        .named => |*x| x.* = .{ .kind = .from(try a.dupe(u8, x.kind.slice())), .name = .from(try a.dupe(u8, x.name.slice())), .title = .empty, .icon = .empty },
        .asset => |x| {
            const all = v.of.thing.things.api.assets().get(&[_]u32{x.asset});
            v.type = if (all.len > 0) try a.dupe(u8, typeOf(all[0])) else "";
            // Set first, as it can be answered at once
            v.subject = to;
            if (all.len > 0 and all[0].isHandled and !v.is_moved) v.ask(x.asset) else v.items_of = null;
        },
        .entity => {},
    }
    v.subject = to;
}

/// What it's of is called this now.
pub fn renamed(v: *ToolViews, name: []const u8) void {
    if (v.subject) |*subject| if (subject.* == .named) {
        subject.named.name = .from(v.arena.allocator().dupe(u8, name) catch return);
    };
}

/// What plugins name it by.
pub fn typeOf(x: W.Asset) []const u8 {
    if (x.type.len > 0) return x.type.slice();
    for (x.ids.slice()) |id| if (id.kind == .path) {
        const extension = std.fs.path.extension(id.text.slice());
        if (extension.len > 1) return extension[1..];
    };
    return "";
}

pub fn follow(v: *ToolViews) bool {
    const is_new = v.hear();
    if (is_new or v.found != v.added().changes.load(.acquire)) v.find() catch {};
    if (v.current()) |o| o.seen();
    for (v.all.items) |o| _ = o.takeTitle();
    var h: std.hash.Wyhash = .init(0);
    for (v.all.items) |o| if (o.isShown()) {
        std.hash.autoHash(&h, o.id);
        h.update(o.title);
    };
    if (v.current()) |o| std.hash.autoHash(&h, .{ o.id, o.changes() });
    std.hash.autoHash(&h, v.asking != null);
    h.update(v.problem);
    const now = h.final();
    defer v.last = now;
    return v.last != now;
}

pub fn picked(v: *ToolViews) []const u8 {
    return if (v.current()) |o| o.title else "";
}

pub fn pick(v: *ToolViews, title: []const u8) void {
    const copy = v.a.dupe(u8, title) catch return;
    v.a.free(v.chosen);
    v.chosen = copy;
}

pub fn count(v: *ToolViews) ?u64 {
    return if (v.current()) |o| o.count() else null;
}

pub fn hasDetails(v: *ToolViews) bool {
    return if (v.current()) |o| o.hasDetails() else false;
}

pub fn detailedAsset(v: *ToolViews) ?W.AssetPart {
    return if (v.current()) |o| o.detailedAsset() else null;
}

pub fn build(v: *ToolViews, ui: Ui.View) void {
    if (v.asking != null) return ui.with(.{ .key = .from("opening"), .padding = 8 }).row().with(.{ .tone = .quiet }).text("Opening...");
    if (v.problem.len > 0) {
        const row = ui.with(.{ .key = .from("problem"), .padding = 4, .spacing = 8 }).row();
        row.with(.{ .tone = .danger, .grow = 1 }).text(v.problem);
        v.thing.ref();
        row.with(.{ .size = .small }).button("Try again", .owned(v, again, unref));
    }
    const now = v.current() orelse return;
    const row = ui.with(.{ .key = .from("views"), .spacing = 6 }).toolbar();
    v.putTabs(row, now) catch return ui.with(.{ .tone = .danger }).text("Out of memory to show this");
    now.build(keyed(now, ui).with(.{ .spacing = 0 }).column(), keyed(now, row));
    if (v.document == null or v.shownCount() < 2) return;
    ui.line();
    v.thing.ref();
    ui.with(.{ .key = .from("move out") }).command("Open in its own tab", &.{}, .owned(v, moveOut, unref));
}

fn shownCount(v: *const ToolViews) usize {
    var n: usize = 0;
    for (v.all.items) |o| n += @intFromBool(o.isShown());
    return n;
}

pub fn details(v: *ToolViews, ui: Ui.View) void {
    const now = v.current() orelse return;
    now.details(keyed(now, ui).column());
}

fn putTabs(v: *ToolViews, row: Ui.View, now: *const Added.Open) error{OutOfMemory}!void {
    const scratch = &v.of.thing.things.display.drawers.scratch;
    const room = try scratch.take();
    defer scratch.give(room);
    var titles: std.ArrayList(skry.String) = .empty;
    var at: u32 = 0;
    for (v.all.items) |o| if (o.isShown()) {
        if (o == now) at = @intCast(titles.items.len);
        try titles.append(room.arena.allocator(), .from(o.title));
    };
    if (titles.items.len < 2) return;
    const place = row.with(.{ .key = .from("tabs") });
    v.thing.ref();
    if (v.document == null) return place.tabs(titles.items, at, .owned(v, clicked, unref));
    v.thing.ref();
    kit.Panel.addTabs(place, titles.items, at, .owned(v, clicked, unref), .owned(v, dragged, unref));
}

/// So one's state isn't taken for another's.
fn keyed(o: *const Added.Open, ui: Ui.View) Ui.View {
    return ui.with(.{ .key = .from(std.mem.asBytes(&o.id)) });
}

fn clicked(v: *ToolViews, to: u32) void {
    if (v.tabAt(to)) |o| v.pick(o.title);
}

fn tabAt(v: *const ToolViews, tab: u32) ?*Added.Open {
    var i: u32 = 0;
    for (v.all.items) |o| if (o.isShown()) {
        if (i == tab) return o;
        i += 1;
    };
    return null;
}

/// Off the others, by the mouse, which still has it.
fn dragged(v: *ToolViews, tab: u32) void {
    if (v.tabAt(tab)) |o| if (v.document) |d| d.of.moveOut(d, o.id, true);
}

fn moveOut(v: *ToolViews) void {
    if (v.current()) |o| if (v.document) |d| d.of.moveOut(d, o.id, false);
}

fn unref(v: *ToolViews) void {
    v.thing.unref();
}
