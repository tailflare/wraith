//! The top of Studio's details: what's selected and its actions. Window thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const Commands = @import("Commands.zig");
const Details = @import("Details.zig");
const Strip = @import("plugins_shared").Strip;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Numbers = @This();

of: *Details,
picks: []const W.Pick,

/// The picks' entities, once each.
tops: []const W.EntityId,

arena: std.heap.ArenaAllocator,

/// The new owner must `drop` it.
pub fn make(of: *Details) !*Numbers {
    const x = try of.numbers.take();
    errdefer of.numbers.give(x);
    const a = x.arena.allocator();
    x.of = of;
    x.picks = try a.dupe(W.Pick, of.picks);
    x.tops = try a.dupe(W.EntityId, of.tops);
    return x;
}

pub fn drop(x: *Numbers) void {
    x.of.numbers.give(x);
}

fn pinCameras(x: *Numbers) void {
    x.of.camera.flights.togglePin(x.tops);
}

fn resetCameras(x: *Numbers) void {
    x.of.camera.flights.reset(x.tops);
    x.of.steps.did("Reset camera");
}

pub fn build(x: *Numbers, ui: Ui.View) void {
    x.describe(ui) catch |err| std.log.warn("can't show the selection: {t}", .{err});
}

fn describe(x: *Numbers, ui: Ui.View) !void {
    const p = x.of;
    const is_any = x.picks.len > 0;
    const has_place = p.hasPlace();
    _ = p.commands.look();
    const actions = &p.commands.actions;
    const what = actions.top(ui, .{ .name = p.who, .kind = p.what, .is_none = !is_any, .has_place = has_place, .can_reset = !p.is_cameras }).kind;
    _ = p.said.reset(.retain_capacity);
    if (has_place) what.with(.{ .key = .from("focus"), .enabled = is_any, .icon = .from("locate"), .marked = true, .tip = .from(try lib_view.keys.tipped(p.said.allocator(), "Orbit", p.commands.keys.now.orbit.slice())) }).button("", .init(p.commands, Commands.focus));
    if (p.is_cameras) {
        const pinned = p.camera.flights.pinned(x.tops);
        what.with(.{ .key = .from("pin"), .icon = .from("pin"), .on = pinned orelse false, .enabled = pinned != null, .tip = .from(Strip.pin_tip) }).button("", .init(x, pinCameras));
        what.with(.{ .key = .from("reset"), .icon = .from("rotate-ccw"), .enabled = p.camera.flights.canReset(x.tops), .tip = .from(Strip.reset_tip) }).button("", .init(x, resetCameras));
    }
    actions.deselect(what, is_any);
}
