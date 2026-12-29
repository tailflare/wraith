//! The Log window: what Wraith and its plugins write. Its lines are asked for on the render thread.

const std = @import("std");
const atomic = @import("lib_atomic");
const lines = @import("shared_log_lines");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Log = @This();

pub const options: W.PanelOptions = .{ .key = .from("log"), .title = .from("Log"), .icon = .from("scroll-text"), .size = .{ .width = 760, .height = 420 }, .least = .{ .width = 320, .height = 160 }, .flush = true, .order = 200 };

log: W.Log,

/// Holds the last page's text while it's shown.
arena: std.heap.ArenaAllocator,

/// Where what the player hasn't seen starts.
unseen: atomic.Value(usize) = .init(0),

pub fn deinit(x: *Log) void {
    x.arena.deinit();
}

pub fn build(x: *Log, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.lines(x.log.limit(), "Messages from Wraith and its plugins show here.", .init(x, since), .none);
}

fn since(x: *Log, from: u64) Ui.LinesPage {
    const page = lines.since(&x.arena, x.log, from);
    x.unseen.store(@intCast(page.next), .monotonic);
    return page;
}

/// Marks its tile once there's a warning or error the player hasn't seen. Only while it's closed.
pub fn look(x: *Log, panel: W.OverlayPanel) void {
    const page = x.log.since(x.unseen.load(.monotonic));
    x.unseen.store(@intCast(page.next), .monotonic);
    for (page.entries.slice()) |*e| if (e.level == .err or e.level == .warn) return panel.notify();
}
