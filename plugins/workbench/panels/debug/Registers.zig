//! Registers: the ones of the selected stopped thread.

const std = @import("std");
const Grid = @import("Grid.zig");
const described = @import("../../Described.zig");
const Shared = @import("../../Shared.zig");
const problem = @import("problem.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Registers = @This();

view: described.Described(Registers),
shared: *Shared,
grid: Grid,
seeing: problem.Seeing = .{},

pub fn open(x: *Registers, shared: *Shared) void {
    x.* = .{
        .view = undefined,
        .shared = shared,
        .grid = .init(shared),
    };
    x.view.open(shared, x, .{ .key = .from("registers"), .title = .from("Registers"), .icon = .from("cpu") });
}

pub fn close(x: *Registers) void {
    x.view.close();
    x.grid.deinit();
}

pub fn seen(x: *Registers) void {
    if (x.seeing.isNew(&x.shared.debugging)) x.view.changed();
}

pub fn build(x: *Registers, _: std.mem.Allocator, ui: Ui.View) !void {
    const d = &x.shared.debugging;
    problem.build(d, ui);
    const one = d.current() orelse return ui.with(.{ .padding = 8 }).row().with(.{ .grow = 1, .tone = .quiet }).text(.from("Stop a thread to see and change its registers."));
    x.grid.build(ui, &one.cpu, one);
}
