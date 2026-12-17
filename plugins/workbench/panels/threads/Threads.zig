//! Threads: the process's threads, or Wraith's tasks, with details of the selected one.

const std = @import("std");
const CallStack = @import("../debug/CallStack.zig");
const Grid = @import("../debug/Grid.zig");
const Running = @import("Running.zig");
const Tasks = @import("Tasks.zig");
const problem = @import("../debug/problem.zig");
const described = @import("../../Described.zig");
const Shared = @import("../../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Threads = @This();

view: described.Described(Threads),
shared: *Shared,
running: Running,
tasks: Tasks,
stack: CallStack,
grid: Grid,
shows: enum { threads, tasks } = .threads,
beside: enum { stack, registers } = .stack,
seeing: problem.Seeing = .{},

pub fn open(p: *Threads, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .running = .init(shared),
        .tasks = .init(shared),
        .stack = .init(shared),
        .grid = .init(shared),
    };
    p.view.open(shared, p, .{ .key = .from("threads"), .title = .from("Threads"), .icon = .from("list-tree") });
}

pub fn close(p: *Threads) void {
    p.view.close();
    p.grid.deinit();
    p.stack.deinit();
    p.tasks.deinit();
    p.running.deinit();
}

pub fn seen(p: *Threads) void {
    if (p.seeing.isNew(&p.shared.debugging)) p.view.changed();
}

pub fn build(p: *Threads, _: std.mem.Allocator, ui: Ui.View) !void {
    problem.build(&p.shared.debugging, ui);
    ui.live(described.often, .init(p, list));
    const corner = ui.corner();
    switch (p.shows) {
        .threads => p.running.rows.search(corner),
        .tasks => p.tasks.rows.search(corner),
    }
    corner.with(.{ .on = p.shows == .threads, .tip = .from("Every thread in the process") }).button(.from("Threads"), .init(p, set("shows", .threads)));
    corner.with(.{ .on = p.shows == .tasks, .tip = .from("Tasks from Wraith and its plugins") }).button(.from("Tasks"), .init(p, set("shows", .tasks)));
}

fn set(comptime what: []const u8, comptime to: @FieldType(Threads, what)) fn (*Threads) void {
    return struct {
        fn f(p: *Threads) void {
            @field(p, what) = to;
        }
    }.f;
}

fn list(p: *Threads, ui: Ui.View) void {
    const sides = ui.with(.{ .spacing = 6 }).row();
    const left = sides.with(.{ .key = .from(@tagName(p.shows)), .grow = 0.6 }).column();
    switch (p.shows) {
        .threads => p.running.build(left),
        .tasks => p.tasks.build(left),
    }
    const one = p.whose() orelse return;
    const right = sides.with(.{ .key = .from("beside"), .grow = 0.4 }).column();
    if (p.shows == .tasks) return p.stack.build(right, one);
    const tools = right.toolbar();
    tools.with(.{ .on = p.beside == .stack }).button(.from("Call stack"), .init(p, set("beside", .stack)));
    tools.with(.{ .on = p.beside == .registers }).button(.from("Registers"), .init(p, set("beside", .registers)));
    if (p.beside == .stack) return p.stack.build(right, one);
    const cpu = p.shared.api.debugger().registers(one.thread).get() orelse return right.with(.{ .padding = 8 }).row().with(.{ .grow = 1, .tone = .quiet }).text(.from(CallStack.no_thread));
    p.grid.build(right, &cpu, null);
}

/// The selected one, or null. A running task has its thread's.
fn whose(p: *const Threads) ?CallStack.Whose {
    if (p.shows == .threads) return .{ .thread = @intCast((p.running.rows.picked() orelse return null).key) };
    const one = p.tasks.rows.picked() orelse return null;
    return if (one.is.state == .running and one.is.thread != 0) .{ .thread = one.is.thread } else .{ .task = one.key };
}
