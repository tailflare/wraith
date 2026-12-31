//! The panel for `Shared.details`.

const std = @import("std");
const Described = @import("../Described.zig").Described;
const Shared = @import("../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Details = @This();

view: Described(Details),
shared: *Shared,

pub fn open(p: *Details, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared };
    p.view.open(shared, p, Shared.Details.options);
}

pub fn close(p: *Details) void {
    p.view.close();
}

pub fn seen(p: *Details) void {
    if (p.shared.details.follow()) p.view.changed();
}

pub fn build(p: *Details, a: std.mem.Allocator, ui: Ui.View) !void {
    try p.shared.details.build(a, ui);
}
