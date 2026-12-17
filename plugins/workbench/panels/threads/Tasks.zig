//! What Wraith and its plugins run as tasks, and the last that were done, in the Threads panel.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Shared = @import("../../Shared.zig");
const listing = @import("../Rows.zig");
const units = @import("../../units.zig");

const Tasks = @This();

shared: *Shared,
rows: listing.Rows(Row),

const columns = [_]Ui.Column{
    .{ .title = .from("Task"), .part = 36, .digits = 10 },
    .{ .title = .from("Whose"), .part = 18, .digits = 8 },
    .{ .title = .from("State"), .part = 14, .digits = 8 },
    .{ .title = .from("For"), .part = 12, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Age"), .part = 12, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Started by"), .part = 30, .digits = 12, .extra = true },
    .{ .title = .from("Thread"), .part = 10, .digits = 6, .@"align" = .right, .extra = true },
};

pub const Row = struct {
    key: u64,
    name: []const u8,

    /// It's by its scope, rather than by the code that started it.
    named: bool,
    whose: []const u8,
    from: []const u8,
    is: W.TaskInfo,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.name,
            1 => r.whose,
            2 => r.state(),
            3 => if (r.is.state == .done) "" else units.time(a, r.is.since),
            4 => units.time(a, r.is.age),
            5 => r.from,
            else => if (r.is.thread == 0) "" else units.say(a, "{d}", .{r.is.thread}),
        };
    }

    fn state(r: Row) []const u8 {
        if (r.is.cancelled) return if (r.is.state == .done) "cancelled" else "stopping";
        return switch (r.is.state) {
            .ready => "ready",
            .running => "running",
            .waiting => "waiting",
            .done => "done",
            _ => "",
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        if (r.is.state == .done) return .quiet;
        return switch (column) {
            0 => if (r.named) .plain else .soft,
            1 => .second,
            2 => if (r.is.cancelled) .warning else if (r.is.state == .running) .plain else .soft,
            5 => .main,
            else => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.name, b.name),
            1 => listing.words(a.whose, b.whose),
            2 => listing.words(a.state(), b.state()),
            3 => std.math.order(a.is.since, b.is.since),
            4 => std.math.order(a.is.age, b.is.age),
            5 => listing.words(a.from, b.from),
            else => std.math.order(a.is.thread, b.is.thread),
        };
    }
};

pub fn init(shared: *Shared) Tasks {
    return .{ .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, null) };
}

pub fn deinit(x: *Tasks) void {
    x.rows.deinit();
}

pub fn build(x: *Tasks, ui: Ui.View) void {
    x.rows.restart();
    x.take() catch {};
    x.rows.table(ui, "No tasks yet.", .init(x, goTo)) catch {};

    const one = x.rows.picked();
    ui.with(.{ .enabled = one != null and one.?.is.state != .done and !one.?.is.cancelled, .tip = .from("Ask it to stop") }).command(.from("Cancel"), .empty, .init(x, cancel));
    ui.line();
    ui.with(.{ .enabled = one != null and one.?.is.from != 0 }).command(.from("Show caller"), .empty, .init(x, showPicked));
    ui.line();
    x.rows.copying(ui, x.shared.keys.panel.now.copy);
}

fn take(x: *Tasks) !void {
    const a = x.rows.arena.allocator();
    const all = try a.dupe(W.TaskInfo, x.shared.api.debugger().tasks().slice());
    // Valid until this thread asks for something else
    for (all) |*t| {
        t.plugin = .from(try a.dupe(u8, t.plugin.slice()));
        t.scope = .from(try a.dupe(u8, t.scope.slice()));
    }
    for (all) |t| {
        const name = t.scope.slice();
        const from = if (t.from == 0) "" else x.shared.code(a, t.from, false);
        try x.rows.add(.{
            .key = t.id,
            .name = if (name.len > 0) name else from,
            .named = name.len > 0,
            .whose = try x.rows.text(x.shared.titles.of(t.plugin.slice())),
            .from = from,
            .is = t,
        });
    }
}

fn goTo(x: *Tasks, key: u64) void {
    const row = x.rows.find(key) orelse return;
    if (row.is.from != 0) x.shared.go = .{ .in = .disassembly, .address = row.is.from };
}

fn showPicked(x: *Tasks) void {
    if (x.rows.picked()) |one| x.goTo(one.key);
}

fn cancel(x: *Tasks) void {
    if (x.rows.picked()) |one| x.shared.api.debugger().cancelTask(one.key);
}
