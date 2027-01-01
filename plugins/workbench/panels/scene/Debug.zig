//! Scene debug: the epoch, open views, stored component values, every entity's components with their generations, and what plugins have of each.

const std = @import("std");
const Shared = @import("../../Shared.zig");
const described = @import("../../Described.zig");
const units = @import("plugins_shared").units;
const listing = @import("plugins_shared").Rows;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;

const Debug = @This();

view: described.Described(Debug),
shared: *Shared,
showing: u32 = 0,
kinds: listing.Rows(KindRow),
entities: listing.Rows(EntityRow),
data: listing.Rows(DataRow),

listed_at: ?u64 = null,

data_of: ?u64 = null,

/// While rows are listed.
labels: std.hash_map.Auto(W.EntityId, []const u8) = .empty,

/// For the drawn rows, since the last refresh.
read: std.hash_map.Auto(W.EntityId, []const Read) = .empty,
reading: std.heap.ArenaAllocator,

/// The text above the table.
said: std.ArrayList(u8) = .empty,

/// For the drawn rows, since the last refresh.
read_data: std.hash_map.Auto(W.EntityId, []const Data) = .empty,

/// Live values stop updating if they aren't read for 250 ms.
const entities_often = 200;

const Read = struct { component: []const u8, changes: u64, value: []const u8 };

const Data = struct { type: []const u8, plugin: []const u8, value: []const u8 };

const shown = [_]wraith.skry.String{ .from("Components"), .from("Entities"), .from("Entity data") };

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
                return if (column == 2) units.count(a, now.changes) else now.value;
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

const data_columns = [_]Ui.Column{
    .{ .title = .from("Entity"), .part = 20, .digits = 10 },
    .{ .title = .from("Plugin"), .part = 14, .digits = 8 },
    .{ .title = .from("Type"), .part = 18, .digits = 10 },
    .{ .title = .from("Bytes"), .part = 8, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("Value"), .part = 40, .digits = 16, .sorts = false },
};

const DataRow = struct {
    key: u64,
    panel: *Debug,
    entity: W.EntityId,
    label: []const u8,
    plugin: []const u8,
    type: []const u8,
    bytes: u32,

    pub fn text(r: DataRow, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.label,
            1 => r.plugin,
            2 => r.type,
            3 => units.count(a, r.bytes),
            else => r.panel.dataOf(r),
        };
    }

    /// Reading every value slows the game.
    pub fn searches(column: usize) bool {
        return column < 3;
    }

    pub fn tone(_: DataRow, column: usize) Ui.Tone {
        return if (column == 0) .plain else .soft;
    }

    pub fn order(a: DataRow, b: DataRow, column: usize) std.math.Order {
        const by = switch (column) {
            0 => std.math.order(@backingInt(a.entity), @backingInt(b.entity)),
            1 => listing.words(a.plugin, b.plugin),
            2 => listing.words(a.type, b.type),
            else => std.math.order(a.bytes, b.bytes),
        };
        if (by != .eq) return by;
        const next = std.math.order(@backingInt(a.entity), @backingInt(b.entity));
        return if (next == .eq) listing.words(a.type, b.type) else next;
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
        .data = .init(shared.a, shared.api.clipboard(), &data_columns, .{ .column = 0 }),
        .reading = .init(shared.a),
    };
    p.view.open(shared, p, .{ .key = .from("scene_debug"), .title = .from("Scene debug"), .icon = .from("bug") });
}

pub fn close(p: *Debug) void {
    p.view.close();
    p.kinds.deinit();
    p.entities.deinit();
    p.data.deinit();
    p.read_data.deinit(p.shared.a);
    p.read.deinit(p.shared.a);
    p.labels.deinit(p.shared.a);
    p.reading.deinit();
    p.said.deinit(p.shared.a);
}

pub fn build(p: *Debug, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(if (p.showing > 0) entities_often else described.often, .init(p, list));
    const corner = ui.corner();
    corner.with(.{ .key = .from("showing"), .width = 124 }).choice("", @as([]const wraith.skry.String, &shown), p.showing, .init(p, setShowing));
    switch (p.showing) {
        inline 0, 1, 2 => |i| {
            p.rowsOf(i).search(corner);
            p.rowsOf(i).copying(ui, p.shared.keys.panel.now.copy);
        },
        else => {},
    }
}

fn rowsOf(p: *Debug, comptime i: u32) *@FieldType(Debug, names[i]) {
    return &@field(p, names[i]);
}

/// The field with each tab's rows, in the order of `shown`.
const names = [_][]const u8{ "kinds", "entities", "data" };

fn list(p: *Debug, ui: Ui.View) void {
    switch (p.showing) {
        0 => p.listed(ui, 0, takeKinds, "No components declared."),
        1 => p.listed(ui, 1, takeEntities, "The scene is empty."),
        else => p.listed(ui, 2, takeData, "No plugin has any."),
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

/// The epoch and open views. The oldest view holds back reuse.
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

/// Lists entities again if any came or went. Values are read as drawn.
fn takeEntities(p: *Debug) anyerror!void {
    p.read.clearRetainingCapacity();
    _ = p.reading.reset(.retain_capacity);
    const api = p.shared.api.scene();
    try p.say(api.figures());
    const view = api.view();
    if (view.table == null) return;
    defer view.drop();
    const changes = view.changes();
    if (p.listed_at == changes) return;
    p.listed_at = null;
    p.entities.restart();
    const a = p.entities.arena.allocator();
    try p.listLabels(a, view);
    for (view.types()) |one| {
        const component = try p.entities.text(one.name.slice());
        for (view.havingNamed(component)) |entity| {
            const label = p.labels.get(entity) orelse continue;
            try p.entities.add(.{ .key = listing.keyOf(.{ @backingInt(entity), component }), .panel = p, .entity = entity, .label = label, .component = component });
        }
    }
    p.listed_at = changes;
}

fn listLabels(p: *Debug, a: std.mem.Allocator, view: W.SceneView) !void {
    p.labels.clearRetainingCapacity();
    for (view.entities()) |one| try p.labels.put(p.shared.a, one.entity, try std.fmt.allocPrint(a, "{d} {s}", .{ @backingInt(one.entity), one.name.slice() }));
}

/// Its number, then its name if it has one.
fn labelOf(a: std.mem.Allocator, scene: W.Scene, view: W.SceneView, entity: W.EntityId) ![]const u8 {
    const name = if (scene.components(W.Name).read(view, entity)) |x| x.text.slice() else "";
    return std.fmt.allocPrint(a, "{d} {s}", .{ @backingInt(entity), name });
}

/// Lists the data again if any came or went, which the scene's `changes` doesn't count.
fn takeData(p: *Debug) anyerror!void {
    p.read_data.clearRetainingCapacity();
    _ = p.reading.reset(.retain_capacity);
    const api = p.shared.api.scene();
    const view = api.view();
    if (view.table == null) return;
    defer view.drop();
    var h: std.hash.Wyhash = .init(view.changes());
    const f = api.figures();
    try p.say(f);
    for (f.data.slice()) |one| {
        h.update(one.plugin.slice());
        h.update(one.type.slice());
        h.update(std.mem.sliceAsBytes(one.entities.slice()));
    }
    const now = h.final();
    if (p.data_of == now) return;
    p.data_of = null;
    p.data.restart();
    const a = p.data.arena.allocator();
    p.labels.clearRetainingCapacity();
    // The last is gone by now
    for (api.figures().data.slice()) |one| {
        const plugin = try p.data.text(one.plugin.slice());
        const name = try p.data.text(one.type.slice());
        for (one.entities.slice()) |entity| {
            const label = try p.labels.getOrPut(p.shared.a, entity);
            if (!label.found_existing) label.value_ptr.* = try labelOf(a, api, view, entity);
            try p.data.add(.{ .key = listing.keyOf(.{ @backingInt(entity), plugin, name }), .panel = p, .entity = entity, .label = label.value_ptr.*, .plugin = plugin, .type = name, .bytes = one.bytes });
        }
    }
    p.data_of = now;
}

/// Valid until the next refresh.
fn dataOf(p: *Debug, r: DataRow) []const u8 {
    const all = p.read_data.get(r.entity) orelse (p.readData(r.entity) catch return "");
    for (all) |one| if (std.mem.eql(u8, one.type, r.type) and std.mem.eql(u8, one.plugin, r.plugin)) return one.value;
    return "";
}

fn readData(p: *Debug, entity: W.EntityId) ![]const Data {
    const a = p.reading.allocator();
    const from = p.shared.api.scene().dataOf(entity);
    const all = try a.alloc(Data, from.len);
    for (all, from) |*to, x| to.* = .{ .type = try a.dupe(u8, x.type.slice()), .plugin = try a.dupe(u8, x.plugin.slice()), .value = try a.dupe(u8, x.value.slice()) };
    try p.read_data.put(p.shared.a, entity, all);
    return all;
}

/// Valid until the next refresh.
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
    for (all, from) |*to, c| to.* = .{ .component = try a.dupe(u8, c.name.slice()), .changes = c.changes, .value = try valueOf(a, c) };
    try p.read.put(p.shared.a, entity, all);
    return all;
}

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
