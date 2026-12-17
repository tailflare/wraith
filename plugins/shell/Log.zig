//! The Log window: what Wraith and its plugins write. Its lines are asked for on the render thread.

const std = @import("std");
const lines = @import("shared_log_lines");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Log = @This();

pub const options: W.PanelOptions = .{ .key = .from("log"), .title = .from("Log"), .icon = .from("scroll-text"), .size = .{ .width = 760, .height = 420 }, .least = .{ .width = 320, .height = 160 }, .flush = true, .order = 200, .developer = true };

log: W.Log,

/// Holds the last page's text while it's shown.
arena: std.heap.ArenaAllocator,

pub fn deinit(x: *Log) void {
    x.arena.deinit();
}

pub fn build(x: *Log, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.lines(x.log.limit(), .from("Messages from Wraith and its plugins show here."), .init(x, since), .none);
}

fn since(x: *Log, from: u64) Ui.LinesPage {
    return lines.since(&x.arena, x.log, from);
}
