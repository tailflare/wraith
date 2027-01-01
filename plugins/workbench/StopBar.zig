//! Above the documents while a thread is stopped: where, why, and its next instruction.

const std = @import("std");
const handlers = @import("lib_view").handlers;
const tipped = @import("lib_view").keys.tipped;
const W = @import("wraith").Wraith;
const Debugging = @import("Debugging.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const StopBar = @This();

d: *Debugging,
arena: std.heap.ArenaAllocator,

pub fn deinit(x: *StopBar) void {
    x.arena.deinit();
}

/// Call each frame. Empty if no thread is stopped.
pub fn build(x: *StopBar, ui: Ui.View) void {
    _ = x.arena.reset(.retain_capacity);
    x.describe(x.arena.allocator(), ui) catch {};
}

fn describe(x: *StopBar, a: std.mem.Allocator, ui: Ui.View) !void {
    const d = x.d;
    const one = d.current() orelse return;
    const crashed = one.reason == .crash;
    const bar = ui.with(.{ .spacing = 6, .padding = 5 }).row();
    const where = bar.with(.{ .key = .from("where"), .grow = 1, .tip = .from("Show where") }).row();
    where.press(.init(x, show));
    where.with(.{ .tone = if (crashed) .danger else .warning, .grow = 1, .cut = true }).text(d.line(a, one));
    bar.with(.{ .key = .from("run"), .icon = .from("play"), .tone = .main, .enabled = d.can(.run), .marked = true, .tip = .from(try tipped(a, if (crashed) "Try the same thing again" else Debugging.run_tip, d.keys.run.slice())) }).button("Continue", .init(x, run));
    if (!crashed) inline for (Debugging.steps) |s| {
        bar.with(.{ .key = .from(s.label), .enabled = d.can(s.how), .marked = true, .tip = .from(try tipped(a, s.tip, @field(d.keys, s.key).slice())) }).button(s.label, try handlers.press(a, Debugging.go, .{ d, @as(W.ResumeHow, s.how) }));
    }
    bar.with(.{ .key = .from("skip"), .enabled = d.can(.skip), .marked = true, .tip = .from(try tipped(a, Debugging.skip_tip, d.keys.skip.slice())) }).button("Skip it", .init(x, skip));
    if (crashed) bar.with(.{ .key = .from("crash"), .tone = .danger, .enabled = d.can(.crash), .tip = .from(Debugging.crash_tip) }).button("Let it crash", .init(x, crash));
    if (d.stopped.len > 1) bar.with(.{ .key = .from("all"), .tip = .from("") }).button("Continue all threads", .init(d, Debugging.goAll));
}

fn show(x: *StopBar) void {
    x.d.shows = .code;
}

fn run(x: *StopBar) void {
    x.d.go(.run);
}

fn skip(x: *StopBar) void {
    x.d.go(.skip);
}

fn crash(x: *StopBar) void {
    x.d.go(.crash);
}
