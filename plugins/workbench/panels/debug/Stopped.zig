//! Stopped: the stopped threads and the selected one's details. Its commands are also above documents and in the Debug menu.

const std = @import("std");
const CallStack = @import("CallStack.zig");
const Threads = @import("Threads.zig");
const problem = @import("problem.zig");
const described = @import("../../Described.zig");
const Shared = @import("../../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Stopped = @This();

view: described.Described(Stopped),
shared: *Shared,
threads: Threads,
stack: CallStack,
seeing: problem.Seeing = .{},

pub fn open(p: *Stopped, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .threads = .init(shared),
        .stack = .init(shared),
    };
    p.view.open(shared, p, .{ .key = .from("stopped"), .title = .from("Stopped"), .icon = .from("octagon-pause") });
}

pub fn close(p: *Stopped) void {
    p.view.close();
    p.threads.deinit();
    p.stack.deinit();
}

/// While it isn't seen too.
pub fn follow(p: *Stopped) void {
    const n = p.shared.debugging.stopped.len;
    p.view.count(if (n > 0) n else null);
}

pub fn seen(p: *Stopped) void {
    if (p.seeing.isNew(&p.shared.debugging)) p.view.changed();
}

pub fn build(p: *Stopped, a: std.mem.Allocator, ui: Ui.View) !void {
    problem.build(&p.shared.debugging, ui);
    const sides = ui.with(.{ .spacing = 6 }).row();
    const threads = sides.with(.{ .key = .from("threads"), .grow = 0.6 }).column();
    threads.live(described.often, .init(&p.threads, Threads.build));
    try p.threads.commands(a, threads);
    // The stack's nothing's while nothing's stopped
    if (p.shared.debugging.any()) sides.with(.{ .key = .from("stack"), .grow = 0.4 }).column().live(described.often, .init(p, listStack));
}

fn listStack(p: *Stopped, ui: Ui.View) void {
    p.stack.build(ui.column(), .stopped);
}
