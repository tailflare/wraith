//! Memory: the process's total, what Wraith and each plugin use, and where the selected ones allocate.

const std = @import("std");
const rt = @import("skry_rt_zig");
const Shared = @import("../../Shared.zig");
const Rates = @import("../../Rates.zig");
const Traces = @import("Traces.zig");
const described = @import("../../Described.zig");
const units = @import("plugins_shared").units;
const listing = @import("plugins_shared").Rows;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Memory = @This();

const io = @import("shared_builtin").io;

view: described.Described(Memory),
shared: *Shared,
rows: listing.Rows(Row),
traces: Traces,

/// Each heap's allocations, by its key.
rates: Rates,

/// Every heap there is, by owner, in the rows' arena.
heaps: []const W.HeapUsage = &.{},

const columns = [_]Ui.Column{
    .{ .title = .from("Heap"), .part = 26, .digits = 18 },
    .{ .title = .from("Now"), .part = 13, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Peak"), .part = 13, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Blocks"), .part = 11, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("Allocs/s"), .part = 14, .digits = 4, .@"align" = .right, .down = true },
    .{ .title = .from("Allocs"), .part = 12, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Frees"), .part = 12, .digits = 6, .@"align" = .right, .down = true },
};

const Figures = struct {
    now: u64 = 0,
    peak: u64 = 0,
    blocks: u64 = 0,

    /// Allocations.
    second: f32 = 0,
    allocs: u64 = 0,

    fn plus(a: Figures, b: Figures) Figures {
        return .{ .now = a.now + b.now, .peak = a.peak + b.peak, .blocks = a.blocks + b.blocks, .second = a.second + b.second, .allocs = a.allocs + b.allocs };
    }
};

const Row = struct {
    key: u64,

    /// The process's and all of Wraith's are first, by their keys.
    what: enum { process, all, owner, heap },
    name: []const u8,
    is: Figures,

    /// Its owner's id, and its name if it's a heap.
    owner: []const u8 = "",
    heap: []const u8 = "",

    /// Its owner's, which it stays under however they're sorted.
    group: Group = .{ .name = "", .is = .{} },

    const Group = struct { name: []const u8, is: Figures };

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        const counted = r.what != .process;
        return switch (column) {
            0 => if (r.what == .heap) units.say(a, "  {s}", .{r.name}) else r.name,
            1 => units.size(a, r.is.now),
            2 => if (r.is.peak > 0) units.size(a, r.is.peak) else "",
            3 => if (counted) units.count(a, r.is.blocks) else "",
            4 => if (counted) units.say(a, "{d:.0}", .{r.is.second}) else "",
            5 => if (counted) units.count(a, r.is.allocs) else "",
            else => if (counted) units.count(a, r.is.allocs -| r.is.blocks) else "",
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => if (r.what == .heap) .second else .plain,
            1 => .main,
            4 => if (r.is.second >= 60) .warning else .soft,
            else => .soft,
        };
    }

    /// The whole's first, then each owner's together.
    pub fn before(a: Row, b: Row, sort: Ui.Sort) bool {
        if (a.whole() or b.whole()) return a.whole() and (!b.whole() or a.key < b.key);
        const wanted: std.math.Order = if (sort.down) .gt else .lt;
        const apart = listing.words(a.group.name, b.group.name);
        if (apart != .eq) {
            const by = order(a.group, b.group, sort.column);
            return if (by == .eq) apart == .lt else by == wanted;
        }
        if (a.what != b.what) return a.what == .owner;
        return order(Group{ .name = a.name, .is = a.is }, .{ .name = b.name, .is = b.is }, sort.column) == wanted;
    }

    fn whole(r: Row) bool {
        return r.what == .process or r.what == .all;
    }

    fn order(a: Group, b: Group, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.name, b.name),
            1 => std.math.order(a.is.now, b.is.now),
            2 => std.math.order(a.is.peak, b.is.peak),
            3 => std.math.order(a.is.blocks, b.is.blocks),
            4 => std.math.order(a.is.second, b.is.second),
            5 => std.math.order(a.is.allocs, b.is.allocs),
            else => std.math.order(a.is.allocs -| a.is.blocks, b.is.allocs -| b.is.blocks),
        };
    }
};

pub fn open(p: *Memory, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 1, .down = true }),
        .traces = .init(shared),
        .rates = .init(shared.a),
    };
    p.view.open(shared, p, .{ .key = .from("memory"), .title = .from("Memory"), .icon = .from("memory-stick") });
}

pub fn close(p: *Memory) void {
    p.view.close();
    p.traces.deinit();
    p.rates.deinit();
    p.rows.deinit();
}

pub fn build(p: *Memory, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    const corner = ui.corner();
    corner.with(.{ .tip = .from(Traces.tip) }).toggle("Trace", p.traces.on, .init(&p.traces, Traces.setOn));
    p.rows.search(corner);
    ui.with(.{ .on = p.traces.on, .tip = .from(Traces.tip) }).command("Trace", &.{}, .init(&p.traces, Traces.toggle));
}

fn list(p: *Memory, ui: Ui.View) void {
    const now = units.nanos(p.shared.api);
    p.rows.restart();
    p.rates.begin(now);
    p.take() catch {};
    const sides = ui.with(.{ .spacing = 6 }).row();
    const heaps = sides.with(.{ .key = .from("heaps"), .grow = 0.57 }).column();
    p.rows.table(heaps, "", .none) catch {};
    p.rows.copying(heaps, p.shared.keys.panel.now.copy);
    p.follow() catch {};
    if (p.traces.on) p.traces.build(sides.with(.{ .key = .from("traces"), .grow = 0.43 }).column(), now);
}

/// Traces the selected heaps, or all of an owner's. Call once they're sorted.
fn follow(p: *Memory) !void {
    var first: ?Row = null;
    var count: usize = 0;
    p.traces.begin();
    for (p.rows.shown.items) |row| {
        if (row.whole() or !p.rows.picks.contains(row.key)) continue;
        if (first == null) first = row;
        count += 1;
        if (row.what == .heap) {
            try p.traces.add(row.owner, row.heap);
            continue;
        }
        // Filtered out too, and the only heap of its owner
        for (p.heaps) |h| if (std.mem.eql(u8, h.owner.slice(), row.owner)) try p.traces.add(row.owner, h.name.slice());
    }
    const a = p.rows.arena.allocator();
    const name = if (first) |one| (if (count > 1) units.say(a, "{d} heaps", .{count}) else if (one.what == .heap) units.say(a, "{s} {s}", .{ one.group.name, one.name }) else one.name) else "";
    try p.traces.settle(name);
}

fn take(p: *Memory) !void {
    const a = p.rows.arena.allocator();
    p.heaps = &.{};
    const found = try rt.await(io, p.shared.api.usage().figures());
    const process = found.process;
    // Valid until this thread takes another promise, so it's copied
    const heaps = try a.dupe(W.HeapUsage, found.heaps.slice());
    for (heaps) |*h| {
        h.owner = .from(try p.rows.text(h.owner.slice()));
        h.name = .from(try p.rows.text(h.name.slice()));
    }
    try p.rows.add(.{ .key = 0, .what = .process, .name = "Game, total", .is = .{ .now = process.workingSet, .peak = process.peakWorkingSet } });
    try p.rows.add(.{ .key = 1, .what = .process, .name = "Game, private", .is = .{ .now = process.privateBytes } });
    try p.rows.add(.{ .key = 2, .what = .all, .name = "Wraith and plugins", .is = .{} });
    std.mem.sort(W.HeapUsage, heaps, {}, struct {
        fn less(_: void, x: W.HeapUsage, y: W.HeapUsage) bool {
            return std.mem.lessThan(u8, x.owner.slice(), y.owner.slice());
        }
    }.less);
    p.heaps = heaps;
    var whole: Figures = .{};
    var i: usize = 0;
    while (i < heaps.len) {
        const owner = heaps[i].owner.slice();
        const from = p.rows.all.items.len;
        const title = try p.rows.text(units.whose(owner));
        var sum: Figures = .{};
        try p.rows.add(.{ .key = 0, .what = .owner, .name = title, .is = .{} });
        while (i < heaps.len and std.mem.eql(u8, heaps[i].owner.slice(), owner)) : (i += 1) {
            const h = heaps[i];
            const key = listing.keyOf(.{ owner, h.name.slice() });
            const is: Figures = .{ .now = h.liveBytes, .peak = h.peakBytes, .blocks = h.liveAllocs, .second = try p.rates.of(key, h.allocs), .allocs = h.allocs };
            sum = sum.plus(is);
            try p.rows.add(.{ .key = key, .what = .heap, .name = if (h.name.slice().len == 0) "main" else h.name.slice(), .is = is, .owner = owner, .heap = h.name.slice() });
        }
        whole = whole.plus(sum);
        const all = p.rows.all.items;
        all[from] = .{ .key = listing.keyOf(.{owner}), .what = .owner, .name = title, .is = sum, .owner = owner };
        for (all[from..]) |*r| r.group = .{ .name = title, .is = sum };
        // One heap is its owner's line
        if (all.len == from + 2) _ = p.rows.all.pop();
    }
    p.rows.all.items[2].is = whole;
}

const tests = struct {
    test "each owner's heaps stay under it" {
        const owner = struct {
            fn row(name: []const u8, group: []const u8, sum: u64, what: @FieldType(Row, "what"), now: u64) Row {
                return .{ .key = 0, .what = what, .name = name, .is = .{ .now = now }, .group = .{ .name = group, .is = .{ .now = sum } } };
            }
        }.row;
        var all = [_]Row{ owner("small", "A", 30, .heap, 10), owner("B", "B", 50, .owner, 50), owner("big", "A", 30, .heap, 20), owner("A", "A", 30, .owner, 30), owner("game", "", 0, .process, 1) };
        std.mem.sort(Row, &all, Ui.Sort{ .column = 1, .down = true }, struct {
            fn less(by: Ui.Sort, a: Row, b: Row) bool {
                return a.before(b, by);
            }
        }.less);
        for (all, [_][]const u8{ "game", "B", "A", "big", "small" }) |r, name| try std.testing.expectEqualStrings(name, r.name);
    }
};

test {
    _ = tests;
    _ = Rates;
    _ = Traces;
}
