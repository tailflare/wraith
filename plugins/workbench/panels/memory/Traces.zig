//! Where the selected heaps allocate while tracing is on, with the call stack of the selected place.

const std = @import("std");
const Rates = @import("../../Rates.zig");
const rt = @import("skry_rt_zig");
const Shared = @import("../../Shared.zig");
const place = @import("place.zig");
const units = @import("../../units.zig");
const listing = @import("../Rows.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const StringPool = @import("lib_memory").StringPool;

const Traces = @This();

const io = std.Io.Threaded.global_single_threaded.io();
const log = std.log.scoped(.memory);

const Asked = Skry.Promise(skry.Slice(W.HeapTrace));

shared: *Shared,
rows: listing.Rows(Row),

/// The calls in them all, as most are in many.
places: StringPool,

/// Ticked by the player.
on: bool = false,

/// The selected heaps, from `begin` to `settle`, and their hash.
wanted: std.ArrayList(W.HeapName) = .empty,
hash: u64 = 0,

/// The hash of the traced ones, and their names.
traced: ?u64 = null,
name: std.ArrayList(u8) = .empty,

/// The request in progress. The first one reads from disk, so don't wait for it.
asked: ?Asked = null,

/// There's been an answer since the heaps were selected.
answered: bool = false,

/// The allocations of each row, by key.
rates: Rates,

pub const tip = "Records where the selected heaps allocate from. This is slow";

const columns = [_]Ui.Column{
    .{ .title = .from("Allocated in"), .part = 46, .digits = 14 },
    .{ .title = .from("Now"), .part = 18, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Blocks"), .part = 16, .digits = 5, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Allocs/s"), .part = 18, .digits = 4, .@"align" = .right, .down = true },
    .{ .title = .from("Allocs"), .part = 18, .digits = 6, .@"align" = .right, .down = true },
};

const Row = struct {
    key: u64,
    frames: []const []const u8,

    /// The call that asked for it.
    where: []const u8,
    heap: []const u8,
    now: u64,
    blocks: u64,
    second: f32,
    allocs: u64,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.where,
            1 => units.size(a, r.now),
            2 => units.count(a, r.blocks),
            3 => units.say(a, "{d:.0}", .{r.second}),
            else => units.count(a, r.allocs),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .main,
            1 => .plain,
            3 => if (r.second >= 60) .warning else .soft,
            else => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.where, b.where),
            1 => std.math.order(a.now, b.now),
            2 => std.math.order(a.blocks, b.blocks),
            3 => std.math.order(a.second, b.second),
            else => std.math.order(a.allocs, b.allocs),
        };
    }
};

pub fn init(shared: *Shared) Traces {
    return .{ .shared = shared, .places = .init(shared.a), .rates = .init(shared.a), .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 4, .down = true }) };
}

pub fn deinit(t: *Traces) void {
    t.stop();
    const a = t.shared.a;
    t.wanted.deinit(a);
    t.name.deinit(a);
    t.rates.deinit();
    t.rows.deinit();
    t.places.deinit();
}

/// Call `begin`, `add` each selected heap, then `settle`.
pub fn begin(t: *Traces) void {
    t.wanted.clearRetainingCapacity();
    t.hash = 0;
}

/// `owner` and `heap` must last until `settle`.
pub fn add(t: *Traces, owner: []const u8, heap: []const u8) !void {
    try t.wanted.append(t.shared.a, .{ .owner = .from(owner), .name = .from(heap) });
    // The same in whatever order they come, which is how they're sorted
    t.hash +%= listing.keyOf(.{ owner, heap });
}

/// They're called `name` together.
pub fn settle(t: *Traces, name: []const u8) !void {
    if (!t.on) return t.stop();
    if (t.traced == t.hash) return;
    t.stop();
    t.name.clearRetainingCapacity();
    try t.name.appendSlice(t.shared.a, name);
    t.traced = t.hash;
    t.shared.api.usage().trace(.from(t.wanted.items)).drop();
}

fn stop(t: *Traces) void {
    if (t.asked) |p| p.drop();
    t.asked = null;
    if (t.traced == null) return;
    t.traced = null;
    t.answered = false;
    t.shared.api.usage().trace(.empty).drop();
    t.rates.clear();
    t.rows.restart();
    t.places.deinit();
    t.places = .init(t.shared.a);
}

pub fn setOn(t: *Traces, on: bool) void {
    t.on = on;
}

pub fn toggle(t: *Traces) void {
    t.on = !t.on;
}

pub fn build(t: *Traces, ui: Ui.View, now: u64) void {
    if (t.traced == null or t.wanted.items.len == 0) return ui.with(.{ .padding = 8 }).row().with(.{ .grow = 1, .tone = .quiet }).text(.from("Select heaps to see where they allocate from."));
    t.look(now) catch {};
    t.rows.table(ui, if (t.answered) "No allocations yet." else "Reading symbols...", .none) catch {};
    const any = t.rows.all.items.len > 0;
    const one = t.rows.picked();
    ui.with(.{ .enabled = any }).command(.from(if (one != null) "Copy trace" else "Copy all traces"), t.shared.keys.panel.now.copy, .init(t, copyThem));
    ui.with(.{ .enabled = any }).command(.from(if (one != null) "Log trace" else "Log traces"), .empty, .init(t, write));
    if (one) |row| t.calls(ui, row) catch {};
}

const call_columns = [_]Ui.Column{
    .{ .part = 60, .sorts = false },
    .{ .part = 40, .@"align" = .right, .sorts = false },
};

/// The call stack, innermost first, starting at the named place. Calls before it are the allocator's.
fn calls(t: *Traces, ui: Ui.View, row: Row) !void {
    if (row.frames.len == 0) return;
    const keys = try t.rows.arena.allocator().alloc(u64, row.frames.len);
    for (keys, 0..) |*key, i| key.* = listing.keyOf(.{ row.key, i });
    const table = ui.with(.{ .key = .from("calls"), .size = .small }).tableOf(.from(@as([]const Ui.Column, &call_columns)), .from(@as([]const u64, keys)), .init(t, call));
    table.show(.from(&[_]u64{keys[place.of(row.frames)]}));
}

fn call(t: *Traces, ui: Ui.View, i: u64) void {
    const row = t.rows.picked() orelse return;
    if (i >= row.frames.len) return;
    const f: place.Frame = .read(row.frames[@intCast(i)]);
    const where = place.of(row.frames);
    ui.with(.{ .tone = if (i == where) .main else if (i < where) .quiet else .soft }).text(.from(f.function));
    ui.with(.{ .tone = .quiet }).text(.from(f.at));
}

fn ask(t: *Traces) void {
    t.asked = t.shared.api.usage().traces();
    if (t.asked.?.table == null) t.asked = null;
}

/// Takes the answer, and asks again for the next time.
fn look(t: *Traces, now: u64) !void {
    const asked = t.asked orelse return t.ask();
    if (!asked.settled()) return;
    t.asked = null;
    defer t.ask();
    t.rows.restart();
    t.rates.begin(now);
    const found = (try rt.await(io, asked)).slice();
    t.answered = true;
    const a = t.rows.arena.allocator();
    for (found) |one| {
        const frames = try a.alloc([]const u8, one.frames.len);
        var h: std.hash.Wyhash = .init(0);
        for ([_][]const u8{ one.heap.owner.slice(), one.heap.name.slice() }) |part| h.update(part);
        for (frames, one.frames.slice()) |*to, frame| {
            to.* = try t.places.intern(frame.slice());
            h.update(to.*);
        }
        const f: place.Frame = if (frames.len > 0) .read(frames[place.of(frames)]) else .{ .function = "?" };
        try t.rows.add(.{
            .key = h.final(),
            .frames = frames,
            .where = if (f.at.len > 0) try std.fmt.allocPrint(a, "{s} {s}", .{ f.at, f.function }) else f.function,
            .heap = try t.rows.text(one.heap.name.slice()),
            .now = one.liveBytes,
            .blocks = one.liveAllocs,
            .second = try t.rates.of(h.final(), one.allocs),
            .allocs = one.allocs,
        });
    }
}

/// The selected rows, or all.
fn wants(t: *const Traces, row: Row) bool {
    return t.rows.picked() == null or t.rows.picks.contains(row.key);
}

/// Each with the calls that led to it.
fn copyThem(t: *Traces) void {
    t.copy() catch {};
}

fn copy(t: *Traces) !void {
    var out: std.Io.Writer.Allocating = .init(t.shared.a);
    defer out.deinit();
    var said: std.heap.ArenaAllocator = .init(t.shared.a);
    defer said.deinit();
    for (t.rows.shown.items) |row| if (t.wants(row)) {
        try out.writer.print("{d} allocations, {s} now, from {s} {s}\n", .{ row.allocs, units.size(said.allocator(), row.now), t.name.items, row.heap });
        for (row.frames) |frame| try out.writer.print("  {s}\n", .{frame});
    };
    t.shared.copy(out.written());
}

fn write(t: *Traces) void {
    var said: std.heap.ArenaAllocator = .init(t.shared.a);
    defer said.deinit();
    for (t.rows.shown.items) |row| if (t.wants(row)) {
        log.info("{d} allocations, {s} now, from {s} {s}", .{ row.allocs, units.size(said.allocator(), row.now), t.name.items, row.heap });
        for (row.frames) |frame| log.info("  {s}", .{frame});
    };
}

test {
    _ = place;
}
