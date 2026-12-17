//! The component filter in Scene: shows entities with any ticked type. Buttons for common ones, and a list of all.

const std = @import("std");
const lib_view = @import("lib_view");
const Entities = @import("Entities.zig");
const Scene = @import("Scene.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Filter = @This();

entities: *Entities,

/// The ticked names, whether they exist or not.
ticked: std.array_hash_map.String(void) = .empty,

/// With any of them, as `find` found them.
those: std.hash_map.Auto(W.EntityId, void) = .empty,

/// In the names of the types that are listed.
search: lib_view.Text = .{},

pub fn deinit(f: *Filter) void {
    f.clear();
    const a = f.entities.shared.a;
    f.ticked.deinit(a);
    f.those.deinit(a);
    f.search.deinit();
}

pub fn isOn(f: *const Filter) bool {
    return f.ticked.count() > 0;
}

pub fn clear(f: *Filter) void {
    for (f.ticked.keys()) |name| f.entities.shared.a.free(name);
    f.ticked.clearRetainingCapacity();
}

/// Updates the list.
pub fn find(f: *Filter) !void {
    f.those.clearRetainingCapacity();
    if (f.entities.now.table == null) return;
    for (f.ticked.keys()) |name| for (f.entities.now.having(.from(name)).slice()) |e| try f.those.put(f.entities.shared.a, e, {});
}

pub fn has(f: *const Filter, entity: W.EntityId) bool {
    return !f.isOn() or f.those.contains(entity);
}

pub fn turn(f: *Filter, name: []const u8) !void {
    const a = f.entities.shared.a;
    if (f.ticked.fetchOrderedRemove(name)) |was| return a.free(was.key);
    const copy = try a.dupe(u8, name);
    errdefer a.free(copy);
    try f.ticked.put(a, copy, {});
}

/// Adds it to `bar`. `a` lasts until the next build, and `scene` handles the clicks.
pub fn put(f: *const Filter, a: std.mem.Allocator, bar: Ui.View, scene: *Scene) !void {
    // Ticked with no button to say so
    var unseen = false;
    for (f.entities.types) |*x| {
        const name = x.name.slice();
        const on = f.ticked.contains(name);
        if (!x.filters) {
            unseen = unseen or on;
            continue;
        }
        bar.with(.{ .key = x.name, .icon = iconOf(x), .on = on, .tip = .from(units.say(a, "{s}: {d} in the scene", .{ x.label.slice(), x.entities })) }).button(.empty, try lib_view.handlers.press(a, Scene.turnType, .{ scene, try a.dupe(u8, name) }));
    }
    const sheet = bar.with(.{ .key = .from("all"), .icon = .from("ellipsis"), .on = unseen, .tip = .from("Filter by component") }).popup(.empty, 320);
    sheet.with(.{ .on = true }).search(.from("Search by name"), .from(f.search.get()), .init(scene, Scene.setTypeSearch));
    const rows = sheet.with(.{ .spacing = 2 }).scroll(14 * 26);
    const text = std.mem.trim(u8, f.search.get(), " ");
    var any = false;
    for (f.entities.types) |*x| {
        const name = x.name.slice();
        if (lib_view.ranking.of(x.label.slice(), text) == null and lib_view.ranking.of(name, text) == null) continue;
        any = true;
        const row = rows.with(.{ .key = x.name, .tip = x.help }).row();
        row.press(try lib_view.handlers.press(a, Scene.turnType, .{ scene, try a.dupe(u8, name) }));
        row.with(.{ .icon = iconOf(x) }).toggle(.from(x.label.slice()), f.ticked.contains(name), try lib_view.handlers.toggled(a, toggled, .{ scene, try a.dupe(u8, name) }));
        row.gap();
        row.with(.{ .tone = .quiet }).text(.from(units.say(a, "{d}", .{x.entities})));
    }
    if (!any) rows.with(.{ .tone = .quiet }).text(.from("No matches."));
    sheet.with(.{ .enabled = f.isOn(), .tip = .from("Show everything") }).button(.from("Clear"), try lib_view.handlers.press(a, Scene.turnType, .{ scene, "" }));
}

fn toggled(scene: *Scene, name: []const u8, _: bool) void {
    scene.turnType(name);
}

fn iconOf(x: *const W.ComponentType) skry.String {
    return if (x.icon.len > 0) x.icon else .from("component");
}
