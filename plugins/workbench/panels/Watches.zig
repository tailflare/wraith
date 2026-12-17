//! Watches: everything the workbench is watching, the hardware breakpoints sharing the CPU's four debug registers, and what the selected one found.

const std = @import("std");
const Debugging = @import("../Debugging.zig");
const Shared = @import("../Shared.zig");
const Watching = @import("../Watching.zig");
const Found = @import("../places/Found.zig");
const Uses = @import("../places/Uses.zig");
const units = @import("../units.zig");
const problem = @import("debug/problem.zig");
const described = @import("../Described.zig");
const handlers = @import("lib_view").handlers;
const listing = @import("Rows.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Watches = @This();

view: described.Described(Watches),
shared: *Shared,
rows: listing.Rows(Row),
found: Found,
seeing: problem.Seeing = .{},

/// How many ran when it was last built, and had a register.
was: [2]u64 = .{ 0, 0 },

/// How many debug registers there are.
const registers = 4;

const columns = [_]Ui.Column{
    .{ .title = .from("Where"), .part = 36, .digits = 12 },
    .{ .title = .from("Finds"), .part = 26, .digits = 9 },
    .{ .title = .from("Found"), .part = 12, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("State"), .part = 22, .digits = 8 },
    .{ .title = .from("Size"), .part = 10, .digits = 4, .@"align" = .right, .extra = true },
};

const Row = struct {
    key: u64,
    address: usize,
    where: []const u8,

    /// Null for a hardware breakpoint.
    what: ?Watching.For,
    on: bool,
    ousted: bool,

    /// Bytes, or 0 for one on an instruction.
    size: u32,

    /// Instructions or addresses, or a breakpoint's hits.
    found: u64,

    /// How long it's run, in seconds.
    lasted: f64,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.where,
            1 => switch (r.what orelse return "hardware breakpoint") {
                .writes => "writes to it",
                .reads => "reads of it",
                .used => "what it accesses",
            },
            2 => units.count(a, r.found),
            3 => if (r.what == null) (if (r.on) "on" else "off") else if (r.on) units.say(a, "for {d:.0} s", .{@floor(r.lasted)}) else if (r.ousted) "replaced" else "stopped",
            else => if (r.size == 0) "" else units.count(a, r.size),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        if (!r.on) return if (column == 0) .soft else .quiet;
        return switch (column) {
            0 => .plain,
            3 => .success,
            else => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0 => std.math.order(a.address, b.address),
            1 => std.math.order(a.nth(), b.nth()),
            2 => std.math.order(a.found, b.found),
            // Ones with a register first
            3 => std.math.order(@intFromBool(b.on), @intFromBool(a.on)),
            else => std.math.order(a.size, b.size),
        };
    }

    fn nth(r: Row) usize {
        return if (r.what) |what| @backingInt(what) else registers;
    }
};

pub fn open(x: *Watches, shared: *Shared) void {
    x.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 3 }),
        .found = .init(shared),
    };
    x.view.open(shared, x, .{ .key = .from("watches"), .title = .from("Watches"), .icon = .from("eye") });
}

pub fn close(x: *Watches) void {
    x.view.close();
    x.found.deinit();
    x.rows.deinit();
}

/// Checks running ones, even while it isn't visible.
pub fn follow(x: *Watches) void {
    const n = x.shared.watching.running();
    x.view.count(if (n > 0) n else null);
}

pub fn seen(x: *Watches) void {
    const now: [2]u64 = .{ x.shared.watching.running(), x.shared.api.watches().inUse() };
    if (x.seeing.isNew(&x.shared.debugging) or !std.meta.eql(x.was, now)) x.view.changed();
    x.was = now;
}

pub fn build(x: *Watches, a: std.mem.Allocator, ui: Ui.View) !void {
    const s = x.shared;
    problem.build(&s.debugging, ui);
    ui.live(described.often, .init(x, list));

    const running = s.watching.running();
    const used = s.api.watches().inUse();
    const ours = running + x.hardware();
    const others = if (used > ours) units.say(a, ", {d} by other plugins", .{used - ours}) else "";
    const corner = ui.corner();
    corner.with(.{ .tone = if (used == registers) .warning else .quiet }).text(.from(units.say(a, "{d} of {d} debug registers in use{s}", .{ used, registers, others })));
    corner.with(.{ .enabled = running > 0, .tip = .from("Keeps the results") }).button(.from("Stop all"), .init(x, stopAll));
}

/// Breakpoints that have a register.
fn hardware(x: *const Watches) usize {
    var n: usize = 0;
    for (x.shared.debugging.breakpoints) |*b| {
        if (b.options.kind == .hardware and b.options.on) n += 1;
    }
    return n;
}

/// The list, and next to it what the selected one has found.
fn list(x: *Watches, ui: Ui.View) void {
    x.rows.restart();
    x.take() catch {};
    const sides = ui.with(.{ .spacing = 6 }).row();
    const left = sides.with(.{ .key = .from("all"), .grow = 0.55 }).column();
    x.rows.table(left, "No watches. Right click memory and choose \"Find what writes this\" to start one.", .init(x, goTo)) catch {};
    x.commands(left) catch {};
    const row = x.rows.picked() orelse return;
    const one = x.shared.watching.find(row.what orelse return, row.address) orelse return;
    x.found.build(sides.with(.{ .key = .from("found"), .grow = 0.45 }).column(), one, row.key);
}

fn take(x: *Watches) !void {
    const s = x.shared;
    const a = x.rows.arena.allocator();
    for (s.watching.all.items) |one| {
        one.look();
        try x.rows.add(.{
            .key = listing.keyOf(.{ one.address, @backingInt(one.what) }),
            .address = one.address,
            .where = Uses.named(s, a, one.address),
            .what = one.what,
            .on = one.running,
            .ousted = one.ousted,
            .size = if (one.what == .used) 0 else one.watch.size(),
            .found = one.uses.len,
            .lasted = one.lasted(),
        });
    }
    for (s.debugging.breakpoints) |*b| if (b.options.kind == .hardware) try x.rows.add(.{
        .key = listing.keyOf(.{ b.address, b.id, @as(u8, registers) }),
        .address = b.address,
        .where = Uses.named(s, a, b.address),
        .what = null,
        .on = b.options.on,
        .ousted = false,
        .size = 0,
        .found = b.hits,
        .lasted = 0,
    });
}

/// Where it is, with the Inspector saying the same of it.
fn goTo(x: *Watches, key: u64) void {
    const row = x.rows.find(key) orelse return;
    x.shared.go = .{ .in = if (row.size == 0) .disassembly else .hex, .address = row.address, .size = @max(row.size, 1) };
}

fn spot(x: *Watches) ?Shared.Spot {
    const row = x.rows.picked() orelse return null;
    return .{ .address = row.address, .size = @max(row.size, 1) };
}

fn commands(x: *Watches, ui: Ui.View) !void {
    const a = x.rows.arena.allocator();
    const one = x.rows.picked();
    const has = one != null;
    const on = has and one.?.on;
    ui.with(.{ .enabled = has, .tip = .from(if (on) "Keeps the results" else "Clears the results. If all four are in use, the oldest watch stops") }).command(.from(if (on) "Stop" else "Start again"), x.shared.keys.panel.now.turn, try handlers.press(a, turn, .{ x, !on }));
    ui.with(.{ .enabled = has }).command(.from("Delete"), x.shared.keys.panel.now.delete, .init(x, delete));
    ui.line();
    ui.with(.{ .enabled = x.shared.watching.running() > 0, .tip = .from("Keeps the results") }).command(.from("Stop all"), .empty, .init(x, stopAll));
    ui.with(.{ .enabled = x.shared.watching.all.items.len > 0 }).command(.from("Delete all watches"), .empty, .init(x, deleteAll));
    ui.line();
    x.rows.copying(ui, x.shared.keys.panel.now.copy);
    ui.line();
    Shared.places(ui, has, x, spot);
}

/// Turns the selected ones on or off.
fn turn(x: *Watches, on: bool) void {
    const s = x.shared;
    for (x.rows.shown.items) |row| {
        if (!x.rows.picks.contains(row.key) or row.on == on) continue;
        const what = row.what orelse {
            for (s.debugging.breakpoints) |*b| if (b.address == row.address) {
                var options = b.options;
                options.on = on;
                s.debugging.set(row.address, options);
                break;
            };
            continue;
        };
        if (on) {
            s.watch(what, row.address, @max(row.size, 1));
            // What it finds is here too
            s.inspecting = false;
        } else if (s.watching.find(what, row.address)) |one| one.stop();
    }
}

fn delete(x: *Watches) void {
    const s = x.shared;
    for (x.rows.shown.items) |row| {
        if (!x.rows.picks.contains(row.key)) continue;
        const what = row.what orelse {
            s.debugging.remove(row.address);
            continue;
        };
        if (s.watching.find(what, row.address)) |one| s.watching.remove(one);
    }
}

fn deleteAll(x: *Watches) void {
    const all = &x.shared.watching.all;
    while (all.items.len > 0) x.shared.watching.remove(all.items[0]);
}

fn stopAll(x: *Watches) void {
    for (x.shared.watching.all.items) |one| one.stop();
}
