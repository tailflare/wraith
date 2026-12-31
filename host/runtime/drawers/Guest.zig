//! A `Wraith.Guest`, by its host plugin's `Things`.

const std = @import("std");
const wraith = @import("wraith");
const Relay = @import("Relay.zig");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Guest = @This();

thing: Things.Thing,

const Build = @typeInfo(@TypeOf(W.Guest.build)).@"fn".param_types[2].?;

pub fn make(things: *Things) error{ OutOfMemory, Closing }!*Guest {
    const a = things.display.drawers.a;
    const g = try a.create(Guest);
    errdefer a.destroy(g);
    g.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy } };
    try things.add(&g.thing);
    return g;
}

pub fn build(g: *Guest, ui: Ui.View, run: Build) void {
    defer run.drop();
    const things = g.thing.things;
    var call: Relay.Call = .init(&things.display.drawers, null, things);
    defer call.deinit();
    call.guest = g;
    const view = call.view(ui);
    if (view.table != null) run.call(.{view});
}

pub fn drop(g: *Guest) void {
    g.thing.drop();
}

fn end(t: *Things.Thing) void {
    t.things.display.drawers.leaveGuest(t.as(Guest));
}

fn destroy(t: *Things.Thing) void {
    const g = t.as(Guest);
    t.things.display.drawers.a.destroy(g);
}
