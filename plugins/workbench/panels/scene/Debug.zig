//! Scene debug: the epoch, open views, stored component values, and every entity's components with their generations.

const std = @import("std");
const Shared = @import("../../Shared.zig");
const described = @import("../../Described.zig");
const units = @import("../../units.zig");
const listing = @import("../Rows.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;

const Debug = @This();

view: described.Described(Debug),
shared: *Shared,
showing: u32 = 0,
kinds: listing.Rows(KindRow),
entities: listing.Rows(EntityRow),

/// The scene's generation when `entities` was listed.
listed_at: ?u64 = null,

/// Components of the entities whose rows are drawn, since the last refresh.
read: std.hash_map.Auto(W.EntityId, []const Read) = .empty,
reading: std.heap.ArenaAllocator,

/// The text above the table, read along with the rows.
said: std.ArrayList(u8) = .empty,

/// Live values stop updating if they aren't read for 250 ms.
const entities_often = 200;

/// One component's value, as text.
const Read = struct { component: []const u8, generation: u64, value: []const u8 };

const shown = [_]wraith.skry.String{ .from("Components"), .from("Entities") };

const kind_columns = [_]Ui.Column{
    .{ .title = .from("Component"), .part = 30, .digits = 12 },
    .{ .title = .from("Kind"), .part = 12, .digits = 6 },
    .{ .title = .from("Values"), .part = 12, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Kept for views"), .part = 14, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Replaced in epochs"), .part = 18, .digits = 8, .@"align" = .right },
    .{ .title = .from("Free to reuse"), .part = 12, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Queries"), .part = 10, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("Appliers"), .part = 10, .digits = 5, .@"align" = .right, .down = true },
};

const KindRow = struct {
    key: u64,
    name: []const u8,
    of: W.KindFigures,

    pub fn text(r: KindRow, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.name,
            1 => kindName(r.of.kind),
            2 => units.count(a, r.of.values),
            3 => units.count(a, r.of.retired),
            4 => if (r.of.retired == 0) "" else if (r.of.oldestRetired == r.of.newestRetired) units.count(a, r.of.oldestRetired) else units.say(a, "{d} to {d}", .{ r.of.oldestRetired, r.of.newestRetired }),
            5 => units.count(a, r.of.spare),
            6 => units.count(a, r.of.queried),
            else => units.count(a, r.of.appliers),
        };
    }

    pub fn tone(_: KindRow, column: usize) Ui.Tone {
        return if (column == 0) .plain else .soft;
    }

    pub fn order(a: KindRow, b: KindRow, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.name, b.name),
            1 => std.math.order(@backingInt(a.of.kind), @backingInt(b.of.kind)),
            2 => std.math.order(a.of.values, b.of.values),
            3 => std.math.order(a.of.retired, b.of.retired),
            4 => std.math.order(a.of.oldestRetired, b.of.oldestRetired),
            5 => std.math.order(a.of.spare, b.of.spare),
            6 => std.math.order(a.of.queried, b.of.queried),
            else => std.math.order(a.of.appliers, b.of.appliers),
        };
    }
};

const entity_columns = [_]Ui.Column{
    .{ .title = .from("Entity"), .part = 24, .digits = 10 },
    .{ .title = .from("Component"), .part = 20, .digits = 10 },
    .{ .title = .from("Generation"), .part = 12, .digits = 6, .@"align" = .right, .sorts = false },
    .{ .title = .from("Value"), .part = 44, .digits = 16, .sorts = false },
};

const EntityRow = struct {
    key: u64,
    panel: *Debug,
    entity: W.EntityId,
    label: []const u8,
    component: []const u8,

    pub fn text(r: EntityRow, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.label,
            1 => r.component,
            else => {
                const now = r.panel.readOf(r.entity, r.component) orelse return "";
                return if (column == 2) units.count(a, now.generation) else now.value;
            },
        };
    }

    /// Reading every value slows the game.
    pub fn searches(column: usize) bool {
        return column < 2;
    }

    pub fn tone(_: EntityRow, column: usize) Ui.Tone {
        return if (column == 0) .plain else .soft;
    }

    pub fn order(a: EntityRow, b: EntityRow, column: usize) std.math.Order {
        const by = if (column == 0) std.math.order(@backingInt(a.entity), @backingInt(b.entity)) else listing.words(a.component, b.component);
        return if (by == .eq) listing.words(a.component, b.component) else by;
    }
};

fn kindName(kind: W.ComponentKind) []const u8 {
    return switch (kind) {
        .state => "state",
        .cached => "cached",
        .live => "live",
        else => "",
    };
}

pub fn open(p: *Debug, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .kinds = .init(shared.a, shared.api.clipboard(), &kind_columns, .{ .column = 0 }),
        .entities = .init(shared.a, shared.api.clipboard(), &entity_columns, .{ .column = 0 }),
        .reading = .init(shared.a),
    };
    p.view.open(shared, p, .{ .key = .from("scene_debug"), .title = .from("Scene debug"), .icon = .from("bug") });
}

pub fn close(p: *Debug) void {
    p.view.close();
    p.kinds.deinit();
    p.entities.deinit();
    p.read.deinit(p.shared.a);
    p.reading.deinit();
    p.said.deinit(p.shared.a);
}

pub fn build(p: *Debug, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(if (p.showing == 1) entities_often else described.often, .init(p, list));
    const corner = ui.corner();
    corner.with(.{ .key = .from("showing"), .width = 124 }).choice("", @as([]const wraith.skry.String, &shown), p.showing, .init(p, setShowing));
    switch (p.showing) {
        inline 0, 1 => |i| {
            p.rowsOf(i).search(corner);
            p.rowsOf(i).copying(ui, p.shared.keys.panel.now.copy);
        },
        else => {},
    }
}

fn rowsOf(p: *Debug, comptime i: u32) *@FieldType(Debug, names[i]) {
    return &@field(p, names[i]);
}

/// Of the rows of each of `shown`.
const names = [_][]const u8{ "kinds", "entities" };

fn list(p: *Debug, ui: Ui.View) void {
    switch (p.showing) {
        0 => p.listed(ui, 0, takeKinds, "No components declared."),
        else => p.listed(ui, 1, takeEntities, "The scene is empty."),
    }
}

fn listed(p: *Debug, ui: Ui.View, comptime i: u32, comptime take: fn (*Debug) anyerror!void, none: []const u8) void {
    const rows = p.rowsOf(i);
    take(p) catch {};
    ui.with(.{ .padding = 8 }).row().with(.{ .grow = 1, .size = .small, .tone = .soft }).text(p.said.items);
    rows.table(ui.with(.{ .key = .from(names[i]) }).column(), none, .none) catch {};
}

fn setShowing(p: *Debug, to: u32) void {
    p.showing = to;
}

/// The epoch and the views open, the oldest of which holds back reuse, as the line above the table.
fn say(p: *Debug, f: W.SceneFigures) !void {
    const a = p.shared.a;
    p.said.clearRetainingCapacity();
    try p.said.print(a, "Epoch {d}.", .{f.epoch});
    const views = f.views.slice();
    if (views.len == 0) return p.said.appendSlice(a, " No views open.");
    try p.said.appendSlice(a, " Views open:");
    for (views, 0..) |x, i| try p.said.print(a, "{s} {d} in {d}", .{ if (i > 0) "," else "", x.views, x.epoch });
    try p.said.print(a, ". Nothing replaced since epoch {d} is reused till they're dropped.", .{views[0].epoch});
}

fn takeKinds(p: *Debug) anyerror!void {
    p.kinds.restart();
    const f = p.shared.api.scene().figures();
    try p.say(f);
    for (f.kinds.slice()) |k| {
        const name = try p.kinds.text(k.name.slice());
        try p.kinds.add(.{ .key = listing.keyOf(.{name}), .name = name, .of = k });
    }
}

/// Lists them again if any came or went. Values are read as rows are drawn.
fn takeEntities(p: *Debug) anyerror!void {
    p.read.clearRetainingCapacity();
    _ = p.reading.reset(.retain_capacity);
    const api = p.shared.api.scene();
    try p.say(api.figures());
    const view = api.view();
    if (view.table == null) return;
    defer view.drop();
    const generation = view.generation();
    if (p.listed_at == generation) return;
    p.listed_at = null;
    p.entities.restart();
    const a = p.entities.arena.allocator();
    var labels: std.hash_map.Auto(W.EntityId, []const u8) = .empty;
    defer labels.deinit(p.shared.a);
    for (view.entities()) |one| try labels.put(p.shared.a, one.entity, try std.fmt.allocPrint(a, "{d} {s}", .{ @backingInt(one.entity), one.name.slice() }));
    for (view.types()) |one| {
        const component = try p.entities.text(one.name.slice());
        for (view.having(component)) |entity| {
            const label = labels.get(entity) orelse continue;
            try p.entities.add(.{ .key = listing.keyOf(.{ @backingInt(entity), component }), .panel = p, .entity = entity, .label = label, .component = component });
        }
    }
    p.listed_at = generation;
}

/// `entity`'s `component`, or null without a value yet. Lasts until the next refresh.
fn readOf(p: *Debug, entity: W.EntityId, component: []const u8) ?Read {
    const all = p.read.get(entity) orelse (p.readAll(entity) catch return null);
    for (all) |one| if (std.mem.eql(u8, one.component, component)) return one;
    return null;
}

fn readAll(p: *Debug, entity: W.EntityId) ![]const Read {
    const view = p.shared.api.scene().view();
    if (view.table == null) return error.OutOfMemory;
    defer view.drop();
    const a = p.reading.allocator();
    const from: []const W.ComponentInfo = view.components(entity) catch &.{};
    const all = try a.alloc(Read, from.len);
    for (all, from) |*to, c| to.* = .{ .component = try a.dupe(u8, c.name.slice()), .generation = c.generation, .value = try valueOf(a, c) };
    try p.read.put(p.shared.a, entity, all);
    return all;
}

/// Its fields with their values, in `a`.
fn valueOf(a: std.mem.Allocator, c: W.ComponentInfo) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (c.values.slice(), 0..) |v, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.print(a, "{s} ", .{v.name.slice()});
        switch (v.value.get() orelse continue) {
            .toggle => |on| try out.appendSlice(a, if (on) "yes" else "no"),
            .number => |n| try out.print(a, "{d}", .{n}),
            .choice => |at| try out.appendSlice(a, if (at < v.choices.slice().len) v.choices.slice()[at].slice() else "?"),
            .text => |t| try out.appendSlice(a, t.slice()),
            .keys => try out.appendSlice(a, "keys"),
            .entity => |x| if (x.get()) |e| try out.print(a, "entity {d}", .{@backingInt(e)}) else try out.appendSlice(a, "none"),
            .none => try out.appendSlice(a, "none"),
        }
    }
    return out.items;
}
