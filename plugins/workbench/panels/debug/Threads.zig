//! The list of stopped threads. The selected one's call stack and registers are shown.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Debugging = @import("../../Debugging.zig");
const Shared = @import("../../Shared.zig");
const listing = @import("plugins_shared").Rows;
const units = @import("plugins_shared").units;

const Threads = @This();

shared: *Shared,
rows: listing.Rows(Row),

/// The selected thread when it was last built.
was: u32 = 0,

const columns = [_]Ui.Column{
    .{ .part = 5, .digits = 2, .sorts = false },
    .{ .title = .from("Thread"), .part = 26, .digits = 8 },
    .{ .title = .from("Where"), .part = 42, .digits = 12 },
    .{ .title = .from("Why"), .part = 32, .digits = 12 },
    .{ .title = .from("For"), .part = 16, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Id"), .part = 14, .digits = 6, .@"align" = .right, .extra = true },
    .{ .title = .from("Stopped"), .part = 20, .digits = 10, .extra = true },
};

const Row = struct {
    /// Its id.
    key: u64,

    name: []const u8,
    address: usize,
    where: []const u8,
    why: []const u8,
    mode: W.StopMode,
    milliseconds: u64,
    crashed: bool,
    picked: bool,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => "",
            1 => r.name,
            2 => r.where,
            3 => r.why,
            4 => units.say(a, "{d} s", .{r.milliseconds / 1000}),
            5 => units.say(a, "{d}", .{r.key}),
            else => if (r.mode == .all) "everything" else "its thread",
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .warning,
            1, 2 => .plain,
            3 => if (r.crashed) .danger else .warning,
            else => .soft,
        };
    }

    pub fn icon(r: Row, column: usize) []const u8 {
        return if (column == 0 and r.picked) "play" else "";
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0, 1 => listing.words(a.name, b.name),
            2 => std.math.order(a.address, b.address),
            3 => listing.words(a.why, b.why),
            4 => std.math.order(a.milliseconds, b.milliseconds),
            5 => std.math.order(a.key, b.key),
            else => std.math.order(@backingInt(a.mode), @backingInt(b.mode)),
        };
    }
};

pub fn init(shared: *Shared) Threads {
    return .{ .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, null) };
}

pub fn deinit(x: *Threads) void {
    x.rows.deinit();
}

pub fn build(x: *Threads, ui: Ui.View) void {
    const d = &x.shared.debugging;
    const now: u64 = if (x.rows.picked()) |row| row.key else 0;
    const picked: u32 = if (d.current()) |one| one.thread else 0;
    if (picked != x.was) {
        if (picked != 0) x.rows.pick(picked) else x.rows.picks.clearRetainingCapacity();
        x.was = picked;
    } else if (d.any() and now != 0 and now != picked) {
        x.was = @intCast(now);
        d.pick(x.was);
        d.shows = .code;
        x.rows.pick(now);
    }
    x.rows.restart();
    x.take() catch {};
    x.rows.table(ui, "No stopped threads. Threads stop at breakpoints and crashes.", .init(x, goTo)) catch {};
}

/// Commands for the selected one, in `a`.
pub fn commands(x: *Threads, a: std.mem.Allocator, ui: Ui.View) !void {
    const d = &x.shared.debugging;
    try d.describe(a, ui, false);
    ui.line();
    x.rows.copying(ui, x.shared.keys.panel.now.copy);
    ui.with(.{ .enabled = d.any() }).command("Copy address", x.shared.keys.panel.now.copyAddress.slice(), .init(x, copyAddress));
    ui.line();
    Shared.places(ui, d.any(), x, spot);
}

fn goTo(x: *Threads, key: u64) void {
    if (x.rows.find(key)) |row| x.shared.go = .{ .in = .disassembly, .address = row.address };
}

fn spot(x: *Threads) ?Shared.Spot {
    return .{ .address = Debugging.ipOf(&(x.shared.debugging.current() orelse return null).cpu) };
}

fn copyAddress(x: *Threads) void {
    if (x.spot()) |at| x.shared.copyAddress(at.address);
}

fn take(x: *Threads) !void {
    const d = &x.shared.debugging;
    const a = x.rows.arena.allocator();
    const picked = if (d.current()) |one| one.thread else 0;
    for (d.stopped) |*t| {
        const address = Debugging.ipOf(&t.cpu);
        try x.rows.add(.{
            .key = t.thread,
            .name = try x.rows.text(Debugging.called(a, t)),
            .address = address,
            .where = d.where(a, address),
            .why = Debugging.why(a, t),
            .mode = t.mode,
            .milliseconds = t.milliseconds,
            .crashed = t.reason == .crash,
            .picked = t.thread == picked,
        });
    }
}
