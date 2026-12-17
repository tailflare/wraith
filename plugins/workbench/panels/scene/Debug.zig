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

/// The text above the table, read along with the rows.
said: std.ArrayList(u8) = .empty,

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
    .{ .title = .from("Generation"), .part = 12, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Value"), .part = 44, .digits = 16 },
};

const EntityRow = struct {
    key: u64,
    entity: u64,
    label: []const u8,
    component: []const u8,
    generation: u64,
    value: []const u8,

    pub fn text(r: EntityRow, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.label,
            1 => r.component,
            2 => units.count(a, r.generation),
            else => r.value,
        };
    }

    pub fn tone(_: EntityRow, column: usize) Ui.Tone {
        return if (column == 0) .plain else .soft;
    }

    pub fn order(a: EntityRow, b: EntityRow, column: usize) std.math.Order {
        const by = switch (column) {
            0 => std.math.order(a.entity, b.entity),
            1 => listing.words(a.component, b.component),
            2 => std.math.order(a.generation, b.generation),
            else => listing.words(a.value, b.value),
        };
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
    };
    p.view.open(shared, p, .{ .key = .from("scene_debug"), .title = .from("Scene debug"), .icon = .from("bug") });
}

pub fn close(p: *Debug) void {
    p.view.close();
    p.kinds.deinit();
    p.entities.deinit();
    p.said.deinit(p.shared.a);
}

pub fn build(p: *Debug, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    const corner = ui.corner();
    corner.with(.{ .key = .from("showing"), .width = 124 }).choice(.empty, .from(@as([]const wraith.skry.String, &shown)), p.showing, .init(p, setShowing));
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
    rows.restart();
    take(p) catch {};
    ui.with(.{ .padding = 8 }).row().with(.{ .grow = 1, .size = .small, .tone = .soft }).text(.from(p.said.items));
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
    const f = p.shared.api.scene().figures();
    try p.say(f);
    for (f.kinds.slice()) |k| {
        const name = try p.kinds.text(k.name.slice());
        try p.kinds.add(.{ .key = listing.keyOf(.{name}), .name = name, .of = k });
    }
}

/// From a view, with live values from the newest frame.
fn takeEntities(p: *Debug) anyerror!void {
    const api = p.shared.api.scene();
    try p.say(api.figures());
    const view = api.view();
    if (view.table == null) return;
    defer view.drop();
    const a = p.entities.arena.allocator();
    for (view.entities().slice()) |one| {
        const label = try std.fmt.allocPrint(a, "{d} {s}", .{ @backingInt(one.entity), one.name.slice() });
        for ((view.components(one.entity).get() catch continue).slice()) |c| {
            const component = try p.entities.text(c.name.slice());
            try p.entities.add(.{ .key = listing.keyOf(.{ @backingInt(one.entity), component }), .entity = @backingInt(one.entity), .label = label, .component = component, .generation = c.generation, .value = try valueOf(a, c) });
        }
    }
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
        }
    }
    return out.items;
}
