//! A menu of which asset types to list. Each starts as its plugin says until the player changes it, and others are on.

const std = @import("std");
const lib_view = @import("lib_view");
const copied = @import("lib_memory").copied;
const Browser = @import("Browser.zig");
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Types = @This();

shared: *Shared,
arena: std.heap.ArenaAllocator,

/// From the last update, and the names of the disabled ones.
all: []const W.AssetTypeInfo = &.{},
off: std.ArrayList(skry.String) = .empty,

/// Types the player changed, by name, and whether they're on.
turned: std.array_hash_map.String(bool) = .empty,

/// Searches the names in the list.
search: lib_view.Text = .{},

pub fn init(shared: *Shared) Types {
    return .{ .shared = shared, .arena = .init(shared.a) };
}

pub fn deinit(t: *Types) void {
    t.reset();
    t.turned.deinit(t.shared.a);
    t.off.deinit(t.shared.a);
    t.search.deinit();
    t.arena.deinit();
}

/// The current types.
pub fn take(t: *Types) !void {
    t.all = &.{};
    t.off.clearRetainingCapacity();
    _ = t.arena.reset(.retain_capacity);
    t.all = (try copied(t.arena.allocator(), t.shared.api.assets().types())).slice();
    try t.arrange();
}

fn arrange(t: *Types) !void {
    t.off.clearRetainingCapacity();
    for (t.all) |*x| if (!t.isOn(x)) try t.off.append(t.shared.a, x.name);
}

/// For `AssetQuery`. Valid until the next update or change.
pub fn without(t: *const Types) skry.ConstSlice(skry.String) {
    return .from(t.off.items);
}

fn isOn(t: *const Types, x: *const W.AssetTypeInfo) bool {
    return t.turned.get(x.name.slice()) orelse x.isShown;
}

pub fn turn(t: *Types, name: []const u8, on: bool) !void {
    if (t.turned.getPtr(name)) |is| {
        is.* = on;
    } else {
        const copy = try t.shared.a.dupe(u8, name);
        errdefer t.shared.a.free(copy);
        try t.turned.put(t.shared.a, copy, on);
    }
    try t.arrange();
}

pub fn turnAll(t: *Types, on: bool) !void {
    for (t.all) |*x| try t.turn(x.name.slice(), on);
}

/// As the plugins say.
pub fn reset(t: *Types) void {
    for (t.turned.keys()) |name| t.shared.a.free(name);
    t.turned.clearRetainingCapacity();
    t.arrange() catch {};
}

/// The button in `bar`, highlighted when any type is off. `a` lasts until the next build, and `browser` is told of changes.
pub fn put(t: *const Types, a: std.mem.Allocator, bar: Ui.View, browser: *Browser) !void {
    const sheet = bar.with(.{ .key = .from("types"), .icon = .from("ellipsis"), .on = t.off.items.len > 0, .tip = .from("Filter by type") }).popup(.empty, 320);
    sheet.with(.{ .on = true }).search(.from("Search by name"), .from(t.search.get()), .init(browser, Browser.setTypeSearch));
    const rows = sheet.with(.{ .spacing = 2 }).scroll(14 * 26);
    const text = std.mem.trim(u8, t.search.get(), " ");
    var any = false;
    for (t.all) |*x| {
        const label = if (x.name.len == 0) "Unknown" else units.say(a, ".{s}", .{x.name.slice()});
        if (lib_view.ranking.of(label, text) == null and lib_view.ranking.of(x.label.slice(), text) == null) continue;
        any = true;
        const name = try a.dupe(u8, x.name.slice());
        const on = t.isOn(x);
        const row = rows.with(.{ .key = .from(units.say(a, "type {s}", .{name})), .tip = if (x.isHandled) .from(try a.dupe(u8, x.label.slice())) else .empty }).row();
        row.press(try lib_view.handlers.press(a, Browser.turnType, .{ browser, name, !on }));
        row.with(.{ .icon = iconOf(x) }).toggle(.from(label), on, try lib_view.handlers.toggled(a, Browser.turnType, .{ browser, name }));
        row.gap();
        row.with(.{ .tone = .quiet }).text(.from(units.count(a, x.count)));
    }
    if (!any) rows.with(.{ .tone = .quiet }).text(.from("No matches."));
    const last = sheet.with(.{ .key = .from("every"), .spacing = 6 }).row();
    last.button(.from("All"), try lib_view.handlers.press(a, Browser.turnAllTypes, .{ browser, true }));
    last.button(.from("None"), try lib_view.handlers.press(a, Browser.turnAllTypes, .{ browser, false }));
    last.with(.{ .enabled = t.turned.count() > 0, .tip = .from("Reset") }).button(.from("Reset"), .init(browser, Browser.resetTypes));
}

fn iconOf(x: *const W.AssetTypeInfo) skry.String {
    return if (x.icon.len > 0) x.icon else .from("file");
}
