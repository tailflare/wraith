//! Timings: what Wraith and its plugins spend time on, by the game's frames, each tool's frames, or the background.

const std = @import("std");
const rt = @import("skry_rt_zig");
const Shared = @import("../Shared.zig");
const Loops = @import("../Loops.zig");
const units = @import("plugins_shared").units;
const listing = @import("plugins_shared").Rows;
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Timings = @This();

const io = @import("shared_builtin").io;

view: described.Described(Timings),
shared: *Shared,
rows: listing.Rows(Row),

/// Each one's last figures, by key, and when they were read.
was: std.hash_map.Auto(u64, Was) = .empty,
at: f64 = 0,

/// What the rows are made from: each record's totals, the change since the last copy, and the seconds between.
taken: std.heap.ArenaAllocator,
all: []W.TimingUsage = &.{},
each: []Each = &.{},
seconds: f32 = 1,

/// Updates are paused.
paused: bool = false,

/// Shows ones that haven't run lately too.
idle: bool = false,

/// Top level rows after everyone's frames, measured per second as they're not part of a frame.
const Other = enum {
    background,

    /// In others' time here too.
    heaps,

    fn key(o: Other) u64 {
        return std.math.maxInt(u64) - @as(u64, @backingInt(o));
    }
};

/// What it had, and when it was last seen to run. Null if it hasn't been since it was first seen.
const Was = struct { calls: u64, total: u64, ran: ?f64 };

const game = "Game";

/// How long one stays after it stops running, in seconds.
const lately = 10;

/// The key of what the game's frames have that isn't ours.
const itself = std.math.maxInt(u64) - 2;

/// Per frame, except for rows per second, which say so.
const columns = [_]Ui.Column{
    .{ .title = .from("What"), .part = 34, .digits = 16 },
    .{ .title = .from("Kind"), .part = 10, .digits = 7 },
    .{ .title = .from("Whose"), .part = 13, .digits = 6 },
    .{ .title = .from("Time"), .part = 14, .digits = 10, .@"align" = .right, .down = true },
    .{ .title = .from("Self"), .part = 14, .digits = 10, .@"align" = .right, .down = true },
    .{ .title = .from("Share"), .part = 9, .down = true },
    .{ .title = .from("Calls"), .part = 12, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Each"), .part = 11, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Longest"), .part = 11, .digits = 9, .@"align" = .right, .down = true },
    .{ .title = .from("Since reset"), .part = 12, .digits = 9, .@"align" = .right, .down = true, .extra = true },
};

const Row = struct {
    key: u64,

    /// The key of its parent.
    under: u64,

    what: []const u8,
    kind: []const u8,
    whose: []const u8,

    /// Its position among the top level rows, which don't move.
    rank: usize = 0,

    by_second: bool = false,

    /// Since it was last reset.
    count: u64 = 0,
    each: u64 = 0,
    longest: u64 = 0,

    /// In each recent frame or second, in nanoseconds, and without what it called.
    calls: f32,
    time: f32,
    self: f32,

    /// Of the frame, or of everything per second. Null for top level rows.
    share: ?f32 = null,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.what,
            1 => r.kind,
            2 => r.whose,
            3 => r.rate(a, units.time(a, @round(r.time))),
            4 => r.rate(a, units.time(a, @round(r.self))),
            5 => if (r.share) |share| units.say(a, "{d:.0}%", .{100 * share}) else "",
            6 => r.rate(a, if (r.calls == 0) "0" else if (r.calls >= 10) units.count(a, @round(r.calls)) else units.say(a, "{d:.1}", .{r.calls})),
            7 => if (r.each == 0) "" else units.time(a, r.each),
            8 => if (r.longest == 0) "" else units.time(a, r.longest),
            else => if (r.count == 0) "" else units.count(a, r.count),
        };
    }

    fn rate(r: Row, a: std.mem.Allocator, said: []const u8) []const u8 {
        return if (r.by_second) units.say(a, "{s}/s", .{said}) else said;
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        if (r.under == 0 and column < 2) return if (column == 0) .main else .plain;
        return switch (column) {
            0 => .plain,
            1 => .quiet,
            2 => .second,
            3 => .main,
            else => .soft,
        };
    }

    pub fn part(r: Row, column: usize) ?f32 {
        return if (column == 5) r.share else null;
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.what, b.what),
            1 => listing.words(a.kind, b.kind),
            2 => listing.words(a.whose, b.whose),
            3, 5 => std.math.order(a.time, b.time),
            4 => std.math.order(a.self, b.self),
            6 => std.math.order(a.calls, b.calls),
            7 => std.math.order(a.each, b.each),
            8 => std.math.order(a.longest, b.longest),
            else => std.math.order(a.count, b.count),
        };
    }

    pub fn before(a: Row, b: Row, by: Ui.Sort) bool {
        if (a.under == 0 and b.under == 0) return a.rank < b.rank;
        return a.order(b, by.column) == @as(std.math.Order, if (by.down) .gt else .lt);
    }
};

pub fn open(p: *Timings, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .taken = .init(shared.a),
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 3, .down = true }),
    };
    p.view.open(shared, p, .{ .key = .from("timings"), .title = .from("Timings"), .icon = .from("timer") });
    for (std.enums.values(Other)) |o| p.rows.folded.put(shared.a, o.key(), {}) catch {};
}

pub fn close(p: *Timings) void {
    p.view.close();
    p.was.deinit(p.shared.a);
    p.rows.deinit();
    p.taken.deinit();
}

/// Calls are timed while it is.
pub fn seen(p: *Timings) void {
    if (!p.paused) p.shared.calls.want();
}

pub fn build(p: *Timings, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    const corner = ui.corner();
    corner.with(.{ .tip = .from("") }).button("Reset", .init(p, reset));
    corner.with(.{ .key = .from("pause"), .tone = if (p.paused) .main else .plain, .icon = .from(if (p.paused) "play" else "pause"), .tip = .from(if (p.paused) "Resume" else "Pause the figures") }).button(if (p.paused) "Resume" else "Pause", .init(p, pause));
    p.shared.keepsTiming(corner);
    p.rows.search(corner);
    p.rows.copying(ui, p.shared.keys.panel.now.copy);
    ui.line();
    ui.with(.{ .on = p.idle }).command("Show idle", &.{}, .init(p, turnIdle));
    ui.with(.{ .on = p.paused }).command("Pause", &.{}, .init(p, pause));
    ui.command("Reset", &.{}, .init(p, reset));
}

fn list(p: *Timings, ui: Ui.View) void {
    p.rows.restart();
    // While paused, the rows are only rebuilt
    if (!p.paused) p.take(p.shared.api.time().real()) catch {};
    p.make() catch {};
    p.rows.table(ui, "Nothing has run lately.", .none) catch {};
}

/// With no rows there, as they've its text.
fn take(p: *Timings, now: f64) !void {
    p.all = &.{};
    p.each = &.{};
    _ = p.taken.reset(.retain_capacity);
    const a = p.taken.allocator();
    const api = p.shared.api;
    // Valid until this thread takes another promise, so it's copied
    const all = try a.dupe(W.TimingUsage, (try rt.await(io, api.usage().figures())).timings.slice());
    for (all) |*t| {
        t.name = .from(try a.dupe(u8, t.name.slice()));
        t.owner = .from(try a.dupe(u8, t.owner.slice()));
    }
    const first = p.was.count() == 0;
    try p.was.ensureTotalCapacity(p.shared.a, @intCast(p.was.count() + all.len));
    const each = try a.alloc(Each, all.len);
    var by_id: std.hash_map.Auto(u32, usize) = .empty;
    for (all, each, 0..) |t, *x, i| {
        const key = keyOf(t);
        const slot = p.was.getOrPutAssumeCapacity(key);
        const was: Was = if (slot.found_existing) slot.value_ptr.* else .{ .calls = t.calls, .total = t.total, .ran = if (first) now else null };
        // They restart after a reset
        const calls = t.calls -| was.calls;
        slot.value_ptr.* = .{ .calls = t.calls, .total = t.total, .ran = if (calls > 0) now else was.ran };
        x.* = .{ .key = key, .calls = calls, .total = t.total -| was.total, .recent = if (slot.value_ptr.ran) |ran| now - ran < lately else false };
        x.self = x.total;
        if (t.id != 0) try by_id.put(a, t.id, i);
        // What it ran in is before it
        const in = if (t.within != 0) by_id.get(t.within) else null;
        x.in = in;
        x.top = if (in) |n| each[n].top else i;
        if (in) |n| each[n].self -|= x.total;
        if (x.recent) {
            var up = in;
            while (up) |n| : (up = each[n].in) each[n].recent = true;
        }
    }
    p.seconds = @floatCast(@max(now - p.at, 0.001));
    p.at = now;
    p.all = all;
    p.each = each;
}

fn make(p: *Timings) !void {
    const a = p.rows.arena.allocator();
    const all = p.all;
    const each = p.each;
    var tops: std.hash_map.Auto(usize, usize) = .empty;
    const loops = try a.dupe(W.FrameLoop, p.shared.loops.all());
    for (all, each, 0..) |t, x, i| if (t.kind == .frame) try tops.put(a, i, rank: {
        for (loops, 0..) |l, n| if (l.timing == x.key) break :rank n;
        break :rank loops.len;
    });
    var total: std.enums.EnumMap(Other, Row) = .{};
    for (all, each, 0..) |t, x, i| {
        if (!x.recent and !p.idle) continue;
        const top = all[x.top];
        const other = otherOf(top);
        const time: f32 = @floatFromInt(x.total);
        const per: f32 = if (other == null) @floatFromInt(@max(each[x.top].calls, 1)) else p.seconds;
        var row: Row = .{
            .key = x.key,
            .under = if (x.in) |n| each[n].key else if (other) |o| o.key() else 0,
            .what = named(t),
            .kind = kindOf(t.kind),
            // Its id, as a game plugin's title is the game's
            .whose = try p.rows.text(units.whose(t.owner.slice())),
            .by_second = other != null,
            .count = t.calls,
            .each = t.total / @max(t.calls, 1),
            .longest = t.longest,
            .calls = @as(f32, @floatFromInt(x.calls)) / per,
            .time = time / per,
            .self = @as(f32, @floatFromInt(x.self)) / per,
        };
        if (tops.get(i)) |rank| {
            row.rank = rank;
            row.what = for (loops) |l| {
                if (l.timing == x.key) break try p.rows.text(Loops.name(l));
            } else t.name.slice();
            row.kind = try std.fmt.allocPrint(a, "{d:.0} fps", .{@as(f32, @floatFromInt(x.calls)) / p.seconds});
            if (t.owner.len == 0) {
                row.whose = game;
                // All that isn't ours, which nothing times
                try p.rows.add(.{ .key = itself, .under = x.key, .what = game, .kind = "", .whose = game, .calls = row.calls, .time = row.self, .self = row.self, .share = if (x.total > 0) @as(f32, @floatFromInt(x.self)) / time else 0 });
            }
        } else if (other) |o| {
            if (x.top == i) {
                if (!total.contains(o)) total.put(o, .{ .key = o.key(), .under = 0, .what = if (o == .heaps) "Heaps" else "Background", .kind = "", .whose = "", .rank = loops.len + 1 + @intFromBool(o == .heaps), .by_second = true, .calls = 0, .time = 0, .self = 0 });
                const sum = total.getPtr(o).?;
                sum.time += row.time;
                sum.calls += row.calls;
            }
        } else if (each[x.top].total > 0) row.share = time / @as(f32, @floatFromInt(each[x.top].total));
        try p.rows.add(row);
    }
    for (p.rows.all.items) |*row| if (row.by_second) {
        const whole = total.get(if (row.under == Other.heaps.key()) .heaps else .background) orelse continue;
        if (whole.time > 0) row.share = row.time / whole.time;
    };
    var it = total.iterator();
    while (it.next()) |one| try p.rows.add(one.value.*);
}

/// Continues from now, skipping the pause, as hooks and heaps weren't timed all that time.
fn resumed(p: *Timings, now: f64) !void {
    for ((try rt.await(io, p.shared.api.usage().figures())).timings.slice()) |t| if (p.was.getPtr(keyOf(t))) |was| {
        if (was.ran) |*ran| ran.* += now - p.at;
        was.calls = t.calls;
        was.total = t.total;
    };
    p.at = now;
}

/// One since they were last taken.
const Each = struct {
    key: u64,
    calls: u64,
    total: u64,
    self: u64 = 0,
    recent: bool,

    /// What it ran in, and the top level row of that.
    in: ?usize = null,
    top: usize = 0,
};

/// Null for someone's frames.
fn otherOf(t: W.TimingUsage) ?Other {
    return switch (t.kind) {
        .frame => null,
        .heap => .heaps,
        else => .background,
    };
}

fn keyOf(t: W.TimingUsage) u64 {
    return if (t.id != 0) t.id else listing.keyOf(.{ @backingInt(t.kind), t.owner.slice(), t.name.slice() });
}

fn named(t: W.TimingUsage) []const u8 {
    return switch (t.kind) {
        .frame => "",
        .show => "Drawing",
        .tool => "Drawing",
        .task => if (t.name.len > 0) t.name.slice() else "tasks",
        .input => "input",
        else => t.name.slice(),
    };
}

fn kindOf(kind: W.TimingKind) []const u8 {
    return switch (kind) {
        .frame => "frame",
        .show => "display",
        .scope => "scope",
        .task => "tasks",
        .plugin => "plugin",
        .phase => "phase",
        .input => "input",
        .tool => "tool",
        .hook => "hook",
        .heap => "heap",
        _ => "",
    };
}

fn pause(p: *Timings) void {
    p.paused = !p.paused;
    if (!p.paused) p.resumed(p.shared.api.time().real()) catch {};
}

fn turnIdle(p: *Timings) void {
    p.idle = !p.idle;
}

fn reset(p: *Timings) void {
    rt.await(io, p.shared.api.usage().resetTimings()) catch return;
    p.was.clearRetainingCapacity();
    p.paused = false;
}
