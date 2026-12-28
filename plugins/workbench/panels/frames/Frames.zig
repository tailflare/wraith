//! Frames: frame times for the game or a tool, live and since the last reset, with a histogram, a count and how the game reads the time.

const std = @import("std");
const graph = @import("graph.zig");
const spread = @import("spread.zig");
const Shared = @import("../../Shared.zig");
const described = @import("../../Described.zig");
const listing = @import("../Rows.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const Frames = @This();

view: described.Described(Frames),
shared: *Shared,
rows: listing.Rows(Row),
points: graph.Points = .empty,

/// How the game reads the time, as `Time.clocks` has them, worked out with the rows.
clocks: std.ArrayList(Reads) = .empty,

/// How many of the game's frames there had been then.
frames: u64 = 0,

/// What it was built with.
was: Looks = .{},

const Looks = struct {
    /// Whose.
    timing: ?u32 = null,

    any: bool = false,
    window: f64 = 0,
    hitch: f64 = 0,
};

const Reads = struct {
    clock: W.Clock,
    hooked: bool = false,
    reads: u64 = 0,
    each_frame: f64 = 0,
};

/// Of its titles and two rows.
const table_height = 62;

const columns = columns: {
    var out: [Figure.all.len + 1]Ui.Column = undefined;
    out[0] = .{ .title = .from("ms"), .part = 8, .digits = 7, .sorts = false };
    for (out[1..], Figure.all) |*to, f| to.* = .{ .title = .from(f.title), .part = 8, .digits = f.digits, .@"align" = .right, .sorts = false };
    break :columns out;
};

const Figure = struct {
    title: [:0]const u8,
    unit: enum { fps, ms, count },
    digits: u8 = 5,

    const all = [_]Figure{
        .{ .title = "fps", .unit = .fps, .digits = 3 },
        .{ .title = "Average", .unit = .ms },
        .{ .title = "Median", .unit = .ms },
        .{ .title = "95%", .unit = .ms },
        .{ .title = "99%", .unit = .ms },
        .{ .title = "Fastest", .unit = .ms },
        .{ .title = "Slowest", .unit = .ms, .digits = 6 },
        .{ .title = "1% low", .unit = .fps },
        .{ .title = "0.1% low", .unit = .fps },
        .{ .title = "Hitches", .unit = .count },
        .{ .title = "Frames", .unit = .count },
    };
};

const Row = struct {
    key: u64,
    name: []const u8,
    hitched: bool = false,

    /// As in `Figure.all`. Null if there's none.
    figures: [Figure.all.len]?f64,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        if (column == 0) return r.name;
        const value = r.figures[column - 1] orelse return "";
        return switch (Figure.all[column - 1].unit) {
            .fps => units.say(a, "{d:.0}", .{value}),
            .ms => units.say(a, "{d:.2}", .{value}),
            .count => units.count(a, @round(value)),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .soft,
            1 => .main,
            7, 10 => if (r.hitched) .warning else .plain,
            else => .plain,
        };
    }

    /// Keeps their original order.
    pub fn order(a: Row, b: Row, _: usize) std.math.Order {
        return std.math.order(a.key, b.key);
    }
};

pub fn open(p: *Frames, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, null),
    };
    p.view.open(shared, p, .{ .key = .from("frames"), .title = .from("Frames"), .icon = .from("chart-line") });
}

pub fn close(p: *Frames) void {
    p.view.close();
    p.points.deinit(p.shared.a);
    p.rows.deinit();
    p.clocks.deinit(p.shared.a);
}

pub fn seen(p: *Frames) void {
    const loop = p.shared.loops.now() orelse return;
    const stats = loop.frames.stats();
    const now: Looks = .{ .timing = loop.timing, .any = stats.frames > 0, .window = stats.windowLimit, .hitch = stats.hitchFactor };
    if (!std.meta.eql(p.was, now)) p.view.changed();
    p.was = now;
}

pub fn build(p: *Frames, a: std.mem.Allocator, ui: Ui.View) !void {
    const loop = p.shared.loops.now() orelse return;
    const stats = loop.frames.stats();
    const corner = ui.corner();
    try p.shared.loops.choose(&p.shared.titles, a, corner);
    corner.with(.{ .tone = .quiet }).text("over the last");
    corner.with(.{ .key = .from("window"), .width = 72, .marked = true, .tip = .from("Drag, or [[key:Ctrl+MouseLeft]] to type") }).number("", stats.windowLimit, .{ .min = 0.5, .max = 60, .step = 0.5, .unit = .from(" s") }, .init(p, setWindow));
    corner.with(.{ .tone = .quiet }).text("a hitch is");
    corner.with(.{ .key = .from("hitch"), .width = 64, .marked = true, .tip = .from("How many times longer than usual. Drag, or [[key:Ctrl+MouseLeft]] to type") }).number("", stats.hitchFactor, .{ .min = 1.2, .max = 10, .step = 0.1, .unit = .from("x") }, .init(p, setHitch));
    corner.with(.{ .tip = .from("Clears the figures") }).button("Reset", .init(p, reset));

    if (stats.frames == 0) return ui.with(.{ .padding = 8 }).row().with(.{ .grow = 1, .tone = .quiet }).text(if (loop.owner.len == 0) "The game hasn't drawn a frame yet." else "No frames yet.");
    const graphs = ui.with(.{ .padding = 10, .spacing = 24 }).row();
    graphs.with(.{ .key = .from("times"), .grow = 0.64 }).canvas(0, .init(p, drawTimes));
    graphs.with(.{ .key = .from("spread"), .grow = 0.36 }).canvas(0, .init(p, drawSpread));
    ui.live(described.often, .init(p, figures));

    p.rows.copying(ui, p.shared.keys.panel.now.copy);
    ui.line();
    ui.command("Reset", &.{}, .init(p, reset));
}

fn drawTimes(p: *Frames, d: Ui.Draw, size: Vec2f) void {
    const frames = (p.shared.loops.now() orelse return).frames;
    const stats = frames.stats();
    graph.draw(d, p.shared.a, size, .{
        .times = frames.times(),
        .window = stats.windowLimit,
        .hitch = stats.p50 * stats.hitchFactor,
        .most = stats.longest,
    }, &p.points);
}

fn drawSpread(p: *Frames, d: Ui.Draw, size: Vec2f) void {
    const frames = (p.shared.loops.now() orelse return).frames;
    const stats = frames.stats();
    spread.draw(d, size, frames.times(), stats);
}

/// The numbers, only as tall as needed, so the graphs get the rest.
fn figures(p: *Frames, ui: Ui.View) void {
    const loop = p.shared.loops.now() orelse return;
    p.rows.restart();
    p.take(loop.frames.stats()) catch {};
    p.rows.table(ui.scroll(table_height), "", .none) catch {};
    const a = p.rows.arena.allocator();
    const is_game = loop.owner.len == 0;
    const counts: Line = .start(ui, "Since Wraith started");
    counts.add(units.count(a, loop.frames.count()), "frames");
    if (is_game) counts.add(units.count(a, p.shared.api.phases().rounds(W.Game)), "ticks");
    counts.add(units.count(a, loop.messages), "window messages");
    if (!is_game) return;
    const reads: Line = .start(ui, "Clock reads per frame");
    for (p.clocks.items) |one| reads.add(if (!one.hooked) "Not hooked" else if (one.each_frame < 10) units.say(a, "{d:.1}", .{one.each_frame}) else units.count(a, @round(one.each_frame)), switch (one.clock) {
        .counter => "QueryPerformanceCounter",
        .ticks => "GetTickCount",
        .multimedia => "timeGetTime",
        .sleep => "Sleep",
        _ => "",
    });
}

/// Numbers in a row, each followed by its label.
const Line = struct {
    ui: Ui.View,

    fn start(ui: Ui.View, title: []const u8) Line {
        const row = ui.with(.{ .key = .from(title), .spacing = 12, .padding = 4 }).flow();
        row.with(.{ .size = .small, .tone = .quiet }).text(title);
        return .{ .ui = row };
    }

    fn add(l: Line, figure: []const u8, name: []const u8) void {
        const one = l.ui.with(.{ .spacing = 6 }).row();
        one.with(.{ .size = .small }).text(figure);
        one.with(.{ .size = .small, .tone = .quiet }).text(name);
    }
};

fn take(p: *Frames, s: W.FrameStats) !void {
    try p.takeClocks();
    const hitches: f64 = @floatFromInt(s.hitches);
    try p.rows.add(.{
        .key = 0,
        .name = "Recent",
        .hitched = s.hitches > 0,
        .figures = .{ s.fps, s.average, s.p50, s.p95, s.p99, s.shortest, s.longest, s.low1, s.low01, hitches, @floatFromInt(s.frames) },
    });
    try p.rows.add(.{
        .key = 1,
        .name = "Overall",
        .figures = .{ if (s.totalAverage > 0) 1000 / s.totalAverage else 0, s.totalAverage, null, null, null, s.totalShortest, s.totalLongest, null, null, null, @floatFromInt(s.totalFrames) },
    });
}

fn takeClocks(p: *Frames) !void {
    const time = p.shared.api.time();
    const now = time.frames().count();
    const passed: f64 = @floatFromInt(@max(now -| p.frames, 1));
    p.frames = now;
    const all = time.clocks();
    while (p.clocks.items.len < all.len) {
        const new = all[p.clocks.items.len];
        try p.clocks.append(p.shared.a, .{ .clock = new.clock, .reads = new.reads });
    }
    for (p.clocks.items[0..all.len], all) |*to, info| {
        const more: f64 = @floatFromInt(info.reads -| to.reads);
        to.* = .{ .clock = info.clock, .hooked = info.isHooked, .reads = info.reads, .each_frame = more / passed };
    }
}

fn setWindow(p: *Frames, to: f64) void {
    const frames = (p.shared.loops.now() orelse return).frames;
    frames.tune(@floatCast(to), frames.stats().hitchFactor);
}

fn setHitch(p: *Frames, to: f64) void {
    const frames = (p.shared.loops.now() orelse return).frames;
    frames.tune(frames.stats().windowLimit, @floatCast(to));
}

fn reset(p: *Frames) void {
    (p.shared.loops.now() orelse return).frames.reset();
}
