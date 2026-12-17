//! Sessions: every console and script running code. Open one in the Console, interrupt it or stop it.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const lib_view = @import("lib_view");
const Shared = @import("../Shared.zig");
const units = @import("../units.zig");
const listing = @import("Rows.zig");
const handlers = lib_view.handlers;
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Sessions = @This();

view: described.Described(Sessions),
shared: *Shared,
rows: listing.Rows(Row),

const columns = [_]Ui.Column{
    .{ .title = .from("Session"), .part = 40, .digits = 12 },
    .{ .title = .from("Kind"), .part = 16, .digits = 7 },
    .{ .title = .from("Language"), .part = 18, .digits = 8 },
    .{ .title = .from("State"), .part = 18, .digits = 8 },
};

const Row = struct {
    key: u64,
    id: []const u8,
    title: []const u8,
    language: []const u8,
    kind: enum { console, file, plugin },
    state: W.ScriptState,
    running: u32,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.title,
            1 => @tagName(r.kind),
            2 => r.language,
            else => switch (r.state) {
                .starting => "starting",
                .stopping => "stopping",
                else => if (r.running == 0) "idle" else if (r.running == 1) "running" else units.say(a, "running {d}", .{r.running}),
            },
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .plain,
            3 => if (r.state == .stopping) .warning else if (r.running > 0) .success else .quiet,
            else => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.title, b.title),
            1 => std.math.order(@backingInt(a.kind), @backingInt(b.kind)),
            2 => listing.words(a.language, b.language),
            // The ones running the most first
            else => std.math.order(b.running, a.running),
        };
    }

    /// A plugin's stops with its plugin.
    fn stops(r: Row) bool {
        return r.kind != .plugin and r.state != .stopping;
    }
};

pub fn open(x: *Sessions, shared: *Shared) void {
    x.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 1 }),
    };
    x.view.open(shared, x, .{ .key = .from("sessions"), .title = .from("Sessions"), .icon = .from("activity") });
}

pub fn close(x: *Sessions) void {
    x.view.close();
    x.rows.deinit();
}

pub fn build(x: *Sessions, a: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(x, list));
    const corner = ui.corner();
    x.rows.search(corner);
    const stops = x.any(Row.stops);
    corner.with(.{ .key = .from("stop"), .tone = .danger, .icon = .from("square"), .enabled = stops, .tip = .from("Stop these and undo what they did in the game") }).button(.empty, .init(x, stop));

    const one = x.rows.picked();
    ui.with(.{ .enabled = one != null and one.?.state == .running, .tip = .from("") }).command(.from("Open in the Console"), fixed("Enter"), .init(x, goOnPicked));
    ui.with(.{ .enabled = x.any(runs), .tip = .from("Stop the current code with an error") }).command(.from("Interrupt"), .empty, .init(x, interrupt));
    ui.with(.{ .enabled = stops, .tip = .from("Stop these and undo what they did in the game. A plugin's session stops its plugin too") }).command(.from("Stop"), x.shared.keys.panel.now.delete, .init(x, stop));
    ui.line();
    // The list is only valid until the next call into Wraith
    for (x.shared.api.scripts().languages().slice()) |l| {
        const id = try a.dupe(u8, l.id.slice());
        ui.with(.{ .tip = .from("An empty script for the console") }).command(.from(@import("console/Scripts.zig").newLabel(a, l)), .empty, try handlers.press(a, start, .{ x, id }));
    }
    ui.line();
    x.rows.copying(ui, x.shared.keys.panel.now.copy);
}

fn list(x: *Sessions, ui: Ui.View) void {
    x.rows.restart();
    x.take() catch {};
    x.rows.table(ui, "No sessions. Run something in the Console to start one.", .init(x, goOn)) catch {};
}

fn take(x: *Sessions) !void {
    for (x.shared.api.scripts().list().slice()) |info| try x.rows.add(.{
        .key = listing.keyOf(.{info.id.slice()}),
        .id = try x.rows.text(info.id.slice()),
        .title = try x.rows.text(info.title.slice()),
        .language = try x.rows.text(info.language.slice()),
        .kind = if (info.console) .console else if (info.path.len > 0) .file else .plugin,
        .state = info.state,
        .running = info.running,
    });
}

/// In the Console.
fn goOn(x: *Sessions, key: u64) void {
    const row = x.rows.find(key) orelse return;
    if (row.state == .running) x.shared.console = .{ .script = row.id };
}

fn goOnPicked(x: *Sessions) void {
    if (x.rows.picked()) |one| x.goOn(one.key);
}

fn start(x: *Sessions, language: []const u8) void {
    x.shared.console = .{ .new = language };
}

fn any(x: *const Sessions, comptime is: fn (Row) bool) bool {
    for (x.rows.shown.items) |row| if (x.rows.picks.contains(row.key) and is(row)) return true;
    return false;
}

fn runs(row: Row) bool {
    return row.running > 0;
}

fn stop(x: *Sessions) void {
    for (x.rows.shown.items) |row| {
        if (x.rows.picks.contains(row.key) and row.stops()) _ = x.shared.api.scripts().end(.from(row.id));
    }
}

fn interrupt(x: *Sessions) void {
    for (x.rows.shown.items) |row| if (x.rows.picks.contains(row.key)) x.shared.api.scripts().interrupt(.from(row.id));
}
