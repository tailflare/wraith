//! Every thread of the game's process, in the Threads panel.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Rates = @import("../../Rates.zig");
const Shared = @import("../../Shared.zig");
const listing = @import("../Rows.zig");
const units = @import("../../units.zig");

const Running = @This();

shared: *Shared,
rows: listing.Rows(Row),

/// How long each has run, by its id.
rates: Rates,

const columns = [_]Ui.Column{
    .{ .title = .from("Thread"), .part = 34, .digits = 10 },
    .{ .title = .from("Whose"), .part = 18, .digits = 8 },
    .{ .title = .from("State"), .part = 11, .digits = 7 },
    .{ .title = .from("CPU"), .part = 9, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("Id"), .part = 10, .digits = 6, .@"align" = .right },
    .{ .title = .from("Started in"), .part = 30, .digits = 12, .extra = true },
    .{ .title = .from("CPU time"), .part = 12, .digits = 8, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Age"), .part = 12, .digits = 8, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Priority"), .part = 9, .digits = 4, .@"align" = .right, .down = true, .extra = true },
};

const State = enum { stopped, held, running, idle };

pub const Row = struct {
    /// Its id.
    key: u64,
    name: []const u8,

    /// It's called that, rather than by the code it started in.
    named: bool,
    whose: []const u8,
    state: State,

    /// Of one CPU, lately.
    share: f32,
    starts: []const u8,
    is: W.ThreadInfo,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.name,
            1 => r.whose,
            2 => @tagName(r.state),
            3 => if (r.share == 0) "" else units.say(a, "{d:.1}%", .{100 * r.share}),
            4 => units.say(a, "{d}", .{r.key}),
            5 => r.starts,
            6 => units.time(a, r.is.cpu),
            7 => units.time(a, r.is.milliseconds *| std.time.ns_per_ms),
            else => units.say(a, "{d}", .{r.is.priority}),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => if (r.named) .plain else .soft,
            1 => .second,
            2 => switch (r.state) {
                .stopped, .held => .warning,
                .running => .plain,
                .idle => .quiet,
            },
            5 => .main,
            else => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.name, b.name),
            1 => listing.words(a.whose, b.whose),
            2 => std.math.order(@backingInt(a.state), @backingInt(b.state)),
            3 => std.math.order(a.share, b.share),
            4 => std.math.order(a.key, b.key),
            5 => listing.words(a.starts, b.starts),
            6 => std.math.order(a.is.cpu, b.is.cpu),
            7 => std.math.order(a.is.milliseconds, b.is.milliseconds),
            else => std.math.order(a.is.priority, b.is.priority),
        };
    }
};

pub fn init(shared: *Shared) Running {
    return .{ .shared = shared, .rates = .init(shared.a), .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 3, .down = true }) };
}

pub fn deinit(x: *Running) void {
    x.rates.deinit();
    x.rows.deinit();
}

pub fn build(x: *Running, ui: Ui.View) void {
    x.rows.restart();
    x.rates.begin(units.nanos(x.shared.api));
    x.take() catch {};
    x.rows.table(ui, "Can't read the threads.", .init(x, goTo)) catch {};

    const one = x.rows.picked();
    ui.with(.{ .enabled = one != null and !one.?.is.wraiths, .tip = .from("Pauses the thread. Others waiting on it will pause too") }).command(.from(if (one != null and one.?.is.held) "Resume" else "Pause"), .empty, .init(x, hold));
    ui.line();
    ui.with(.{ .enabled = one != null }).command(.from("Show current code"), .empty, .init(x, showPicked));
    ui.with(.{ .enabled = one != null and one.?.is.start != 0 }).command(.from("Show start"), .empty, .init(x, showStart));
    ui.line();
    x.rows.copying(ui, x.shared.keys.panel.now.copy);
}

fn take(x: *Running) !void {
    const api = x.shared.api;
    const a = x.rows.arena.allocator();
    const all = try a.dupe(W.ThreadInfo, api.debugger().threads().slice());
    // Valid until this thread asks for something else
    for (all) |*t| t.name = .from(try a.dupe(u8, t.name.slice()));
    const main = api.memory().main().base;
    for (all) |t| {
        const ran = try x.rates.of(t.id, t.cpu);
        const name = t.name.slice();
        const starts = if (t.start == 0) "" else x.shared.code(a, t.start, false);
        try x.rows.add(.{
            .key = t.id,
            .name = if (name.len > 0) name else starts,
            .named = name.len > 0,
            .whose = try x.whose(a, &t, main),
            .state = if (x.isStopped(t.id)) .stopped else if (t.held) .held else if (ran > 0) .running else .idle,
            .share = ran / std.time.ns_per_s,
            .starts = starts,
            .is = t,
        });
    }
}

fn isStopped(x: *const Running, id: u32) bool {
    for (x.shared.debugging.stopped) |*t| if (t.thread == id) return true;
    return false;
}

/// By the module it started in.
fn whose(x: *const Running, a: std.mem.Allocator, t: *const W.ThreadInfo, main: usize) ![]const u8 {
    if (t.wraiths) return "Wraith";
    const in = x.shared.api.memory().moduleAt(t.start).get() catch return "";
    return if (in.base == main) "Game" else a.dupe(u8, in.name.slice());
}

fn goTo(x: *Running, key: u64) void {
    const now = x.shared.api.debugger().callStack(@intCast(key)).slice();
    if (now.len > 0) x.shared.go = .{ .in = .disassembly, .address = now[0] };
}

fn showPicked(x: *Running) void {
    if (x.rows.picked()) |one| x.goTo(one.key);
}

fn showStart(x: *Running) void {
    if (x.rows.picked()) |one| x.shared.go = .{ .in = .disassembly, .address = one.is.start };
}

fn hold(x: *Running) void {
    if (x.rows.picked()) |one| x.shared.debugging.hold(@intCast(one.key), !one.is.held);
}
