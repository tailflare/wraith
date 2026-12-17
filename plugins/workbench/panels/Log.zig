//! Wraith's log.

const std = @import("std");
const lines = @import("shared_log_lines");
const described = @import("../Described.zig");
const Shared = @import("../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Log = @This();

view: described.Described(Log),
log: W.Log,

/// Holds the last page's text while it's shown.
arena: std.heap.ArenaAllocator,

/// Where what hasn't been counted starts.
next: u64 = 0,

/// How many there have been since it was cleared, and how many of them errors.
count: u64 = 0,
errors: usize = 0,

/// Pages counted at once, so a long log's are over a few frames.
const pages = 8;

pub fn open(p: *Log, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .log = shared.api.log(),
        .arena = .init(shared.a),
    };
    p.view.open(shared, p, .{ .key = .from("log"), .title = .from("Log"), .icon = .from("scroll-text") });
}

pub fn close(p: *Log) void {
    p.view.close();
    p.arena.deinit();
}

/// Each frame, seen or not, as the status says how many errors there are.
pub fn follow(p: *Log) void {
    for (0..pages) |_| {
        const page = p.log.since(p.next);
        p.next = page.next;
        if (page.entries.slice().len == 0) break;
        p.count += page.entries.slice().len;
        for (page.entries.slice()) |*e| p.errors += @intFromBool(e.level == .err);
    }
    p.view.count(@intCast(p.count));
}

pub fn build(p: *Log, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.lines(p.log.limit(), .from("Messages from Wraith and its plugins show here."), .init(p, since), .init(p, cleared));
}

fn since(p: *Log, from: u64) Ui.LinesPage {
    return lines.since(&p.arena, p.log, from);
}

fn cleared(p: *Log) void {
    p.count = 0;
    p.errors = 0;
}
