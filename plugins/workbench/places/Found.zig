//! A watch's results as a table: the instructions using some memory, or the memory an instruction uses.

const std = @import("std");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const Shared = @import("../Shared.zig");
const Facts = @import("plugins_shared").Facts;
const Uses = @import("Uses.zig");
const Watching = @import("../Watching.zig");
const listing = @import("plugins_shared").Rows;
const units = @import("plugins_shared").units;

const Found = @This();

shared: *Shared,
rows: listing.Rows(Row),

/// The key of the watch shown, and the row last gone to.
of: u64 = 0,
at: ?u64 = null,

const writers = users("Wrote");
const readers = users("Read");

const accessed = [_]Ui.Column{
    .{ .title = .from("Address"), .part = 40 },
    .{ .title = .from("Does"), .part = 22, .digits = 8 },
    .{ .title = .from("Times"), .part = 16, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Now"), .part = 22, .digits = 7, .@"align" = .right, .sorts = false },
};

fn users(comptime did: []const u8) [3]Ui.Column {
    return .{
        .{ .title = .from("Code"), .part = 56 },
        .{ .title = .from("Times"), .part = 18, .digits = 6, .@"align" = .right, .down = true },
        .{ .title = .from(did), .part = 26, .digits = 7, .@"align" = .right, .sorts = false },
    };
}

const Row = struct {
    /// The instruction's address, or the memory's if listing that.
    key: u64,
    shared: *Shared,
    use: W.WatchUse,
    name: []const u8,

    /// The rows are memory an instruction uses.
    used: bool,

    const What = enum { name, does, times, value };

    fn what(r: Row, column: usize) What {
        return if (r.used) @fromBackingInt(@intCast(column)) else ([_]What{ .name, .times, .value })[column];
    }

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (r.what(column)) {
            .name => r.name,
            .does => units.say(a, "{s} {d}", .{ if (!r.use.writes) "reads" else if (r.use.reads) "changes" else "writes", r.use.size }),
            .times => units.count(a, r.use.times),
            .value => if (r.used) Uses.valueOf(r.shared, a, null, false, r.shared.api.memory().readAvailable(r.use.address, @min(r.use.size, 8), .live)) else Uses.valueOf(r.shared, a, null, false, std.mem.asBytes(&r.use.value)[0..@min(r.use.size, 8)]),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (r.what(column)) {
            .name => .main,
            .does => .quiet,
            .times, .value => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (a.what(column)) {
            .name => std.math.order(a.key, b.key),
            .times => std.math.order(a.use.times, b.use.times),
            .does, .value => std.mem.order(u8, &.{ @intFromBool(a.use.writes), @intFromBool(a.use.reads), @truncate(a.use.size) }, &.{ @intFromBool(b.use.writes), @intFromBool(b.use.reads), @truncate(b.use.size) }),
        };
    }
};

pub fn init(shared: *Shared) Found {
    return .{ .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &accessed, null) };
}

pub fn deinit(x: *Found) void {
    x.rows.deinit();
}

/// `key` must stay the same while `one` lives.
pub fn build(x: *Found, ui: Ui.View, one: *Watching.One, key: u64) void {
    if (x.of != key) {
        x.of = key;
        x.at = null;
        x.rows.picks.clearRetainingCapacity();
        x.rows.columns = switch (one.what) {
            .used => &accessed,
            .writes => &writers,
            .reads => &readers,
        };
        x.rows.sort = null;
    }
    x.rows.restart();
    x.take(one) catch {};
    const a = x.rows.arena.allocator();
    const notes = ui.with(.{ .key = .from("notes") }).column();
    const failed = &x.shared.watch_problem;
    if (failed.address == one.address and failed.text.get().len > 0) notes.with(.{ .tone = .danger }).text(failed.text.get());
    if (one.missed > 0) notes.with(.{ .tone = .warning }).text(units.say(a, "missed {s} uses, they came too fast", .{units.count(a, one.missed)}));
    if (one.ousted) notes.with(.{ .tone = .quiet }).text("Stopped to make room. The CPU has four debug registers.");
    x.rows.table(ui.with(.{ .key = .from(std.mem.asBytes(&x.of)) }).column(), if (one.what == .used) "Not run yet" else "Nothing yet", .init(x, goTo)) catch {};

    // Selecting one goes to it, by click or keyboard
    const at: ?u64 = if (x.rows.picked()) |row| row.key else null;
    if (at != null and at != x.at) x.goTo(at.?);
    x.at = at;
    x.rows.copying(ui, x.shared.keys.panel.now.copy);
}

fn take(x: *Found, one: *Watching.One) !void {
    one.look();
    const a = x.rows.arena.allocator();
    for (one.uses) |use| {
        if (one.what == .used) {
            try x.rows.add(.{ .key = use.address, .shared = x.shared, .use = use, .used = true, .name = Uses.named(x.shared, a, use.address) });
            continue;
        }
        // Without its address, use the next instruction's
        const at = use.instruction.get();
        const key = at orelse Uses.ipOf(&use.cpu);
        const name = Uses.named(x.shared, a, key);
        try x.rows.add(.{ .key = key, .shared = x.shared, .use = use, .used = false, .name = if (at == null) units.say(a, "before {s}", .{name}) else name });
    }
}

fn goTo(x: *Found, key: u64) void {
    const row = x.rows.find(key) orelse return;
    const go: Facts.Go = if (row.used) .{ .hex = .{ .address = row.use.address, .size = row.use.size } } else .{ .code = @intCast(key) };
    x.shared.goTo(go);
}
