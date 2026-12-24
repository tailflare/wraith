//! Phases: each of the game's pipelines' phases in the order they last ran, who provides them, and what plugins run before, on and after each.

const std = @import("std");
const Rates = @import("../Rates.zig");
const Shared = @import("../Shared.zig");
const units = @import("../units.zig");
const listing = @import("Rows.zig");
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Phases = @This();

view: described.Described(Phases),
shared: *Shared,
rows: listing.Rows(Row),

/// Each pipeline's rounds, by its key.
rates: Rates,

const columns = [_]Ui.Column{
    .{ .title = .from("What"), .part = 30, .digits = 16 },
    .{ .title = .from("When"), .part = 30, .digits = 14 },
    .{ .title = .from("Starts"), .part = 12, .digits = 8, .@"align" = .right },
    .{ .title = .from("Takes"), .part = 12, .digits = 8, .@"align" = .right },
    .{ .title = .from("Runs"), .part = 12, .digits = 8, .@"align" = .right },
    .{ .title = .from("Type"), .part = 60, .digits = 20, .extra = true },
};

const Row = struct {
    key: u64,

    /// The key of its pipeline or phase.
    under: u64 = 0,
    kind: enum { pipeline, phase, work },
    what: []const u8,
    when: []const u8,
    is_provided: bool = false,

    /// In milliseconds. Null for what has none.
    starts: ?f64 = null,
    takes: ?f64 = null,
    runs: []const u8,
    help: []const u8 = "",

    /// Where it is of all of them, which is how they run.
    at: usize = 0,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.what,
            1 => r.when,
            2 => if (r.starts) |x| units.say(a, "{d:.2} ms", .{x}) else "",
            3 => if (r.takes) |x| units.say(a, "{d:.2} ms", .{x}) else "",
            4 => r.runs,
            else => r.help,
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => switch (r.kind) {
                .pipeline => .main,
                .phase => if (r.takes == null) .quiet else .plain,
                .work => .second,
            },
            1 => if (r.is_provided) .second else .quiet,
            else => .soft,
        };
    }

    /// They're only ever in the order they run.
    pub fn before(a: Row, b: Row, _: Ui.Sort) bool {
        return a.at < b.at;
    }
};

pub fn open(p: *Phases, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, null), .rates = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("phases"), .title = .from("Phases"), .icon = .from("layers") });
}

pub fn close(p: *Phases) void {
    p.view.close();
    p.rows.deinit();
    p.rates.deinit();
}

pub fn build(p: *Phases, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    p.rows.search(ui.corner());
    p.rows.copying(ui, p.shared.keys.panel.now.copy);
}

fn list(p: *Phases, ui: Ui.View) void {
    p.rows.restart();
    p.take() catch {};
    p.rows.table(ui, "", .none) catch {};
}

fn take(p: *Phases) !void {
    const a = p.rows.arena.allocator();
    p.rates.begin(units.nanos(p.shared.api));
    for (p.shared.api.phases().pipelines()) |*l| {
        const pipeline = listing.keyOf(.{l.name.slice()});
        try p.add(.{
            .key = pipeline,
            .kind = .pipeline,
            .what = try named(a, l.name.slice()),
            .when = if (l.atOnce > 1) units.say(a, "Up to {d} at once", .{l.atOnce}) else try placed(a, l.before.slice(), l.after.slice(), ""),
            .runs = if (l.rounds == 0) "Never" else units.say(a, "{d:.0}/s", .{try p.rates.of(pipeline, l.rounds)}),
            .help = try a.dupe(u8, l.help.slice()),
        });
        for (l.phases.slice()) |*one| {
            const phase = listing.keyOf(.{one.name.slice()});
            const provider = one.provider.slice();
            const has_run = one.runs > 0;
            const place = try placed(a, one.before.slice(), one.after.slice(), one.until.slice());
            try p.add(.{
                .key = phase,
                .under = pipeline,
                .kind = .phase,
                .what = try named(a, one.name.slice()),
                .when = if (provider.len > 0) units.say(a, "from {s}", .{p.shared.titles.of(provider)}) else if (place.len == 0 and has_run) "from Wraith" else place,
                .is_provided = provider.len > 0,
                .starts = if (has_run) one.at else null,
                .takes = if (has_run) one.took else null,
                .runs = if (has_run) units.count(a, one.runs) else "Never",
                .help = try a.dupe(u8, one.help.slice()),
            });
            for (one.work.slice()) |work| {
                const title = p.shared.titles.of(work.plugin.slice());
                try p.add(.{
                    .key = listing.keyOf(.{ one.name.slice(), work.plugin.slice(), @backingInt(work.when) }),
                    .under = phase,
                    .kind = .work,
                    .what = if (work.count == 1) try a.dupe(u8, title) else units.say(a, "{s}, {d} of them", .{ title, work.count }),
                    .when = switch (work.when) {
                        .before => "Before",
                        .on => "At start",
                        .after => "After",
                        _ => "",
                    },
                    .takes = work.took,
                    .runs = "",
                });
            }
        }
    }
}

fn add(p: *Phases, row: Row) !void {
    var it = row;
    it.at = p.rows.all.items.len;
    try p.rows.add(it);
}

/// Its declared position.
fn placed(a: std.mem.Allocator, before: []const u8, after: []const u8, until: []const u8) ![]const u8 {
    const till = if (until.len > 0) units.say(a, ", until {s}", .{short(until)}) else "";
    if (before.len > 0) return units.say(a, "Before {s}{s}", .{ short(before), till });
    return if (after.len > 0) units.say(a, "After {s}{s}", .{ short(after), till }) else "";
}

fn named(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    return a.dupe(u8, short(name));
}

/// Wraith's without its name.
fn short(name: []const u8) []const u8 {
    return std.mem.cutPrefix(u8, name, "Wraith.") orelse name;
}
