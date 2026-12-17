//! Inspector: details of what's selected in the last used page, or the pinned one. Pages provide them through `Shared.inspect`.

const std = @import("std");
const Described = @import("../Described.zig").Described;
const Shared = @import("../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Inspector = @This();

view: Described(Inspector),
shared: *Shared,

/// The one it stays on.
pinned: ?*anyopaque = null,

/// The one it was last built for, and its `moves` then.
built: ?*anyopaque = null,
moves: u64 = 0,
arena: std.heap.ArenaAllocator,

pub fn open(p: *Inspector, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .arena = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("inspector"), .title = .from("Inspector"), .icon = .from("sliders-horizontal") });
}

pub fn close(p: *Inspector) void {
    p.view.close();
    p.arena.deinit();
}

/// Handles edits to the last thing shown before switching to the next, like a field losing focus.
pub fn seen(p: *Inspector) void {
    const one = p.shown();
    const now = if (one) |x| x.ctx else null;
    const moves = if (one) |x| if (x.moves) |func| func(x.ctx) else 0 else 0;
    if (now != p.built or moves != p.moves) p.view.changed();
    p.moves = moves;
}

pub fn build(p: *Inspector, a: std.mem.Allocator, ui: Ui.View) !void {
    const x = p.shown();
    p.built = if (x) |one| one.ctx else null;
    const one = x orelse return ui.with(.{ .tone = .quiet }).text(.from("Select something to see more about it."));
    const corner = ui.corner();
    corner.with(.{ .tone = .soft, .cut = true }).text(.from(one.page.title));
    corner.with(.{ .key = .from("pin"), .icon = .from("pin"), .tone = .quiet, .on = p.pinned != null, .tip = .from(pin_tip) }).button(.empty, .init(p, turn));

    // One's isn't taken for another's
    const in = ui.with(.{ .key = .from(std.mem.asBytes(&p.built)), .padding = 10, .spacing = 6 }).column();
    // Each shows its current state while it's visible
    if (one.moves == null) in.live(1, .init(p, describe)) else p.describe(in);

    if (one.commands) |its| {
        try its(one.ctx, a, ui);
        ui.line();
    }
    ui.with(.{ .on = p.pinned != null, .tip = .from(pin_tip) }).command(.from("Pin"), .empty, .init(p, turn));
    ui.command(.from("Show source"), .empty, .init(p, showIt));
}

const pin_tip = "Keep showing this";

fn describe(p: *Inspector, ui: Ui.View) void {
    const one = p.shown() orelse return;
    if (one.ctx != p.built) return;
    _ = p.arena.reset(.retain_capacity);
    one.build(one.ctx, p.arena.allocator(), ui) catch ui.with(.{ .tone = .danger }).text(.from("Out of memory."));
}

fn shown(p: *Inspector) ?Shared.Inspected {
    const all = p.shared.inspected.items;
    if (p.pinned) |ctx| for (all) |one| if (one.ctx == ctx) return one;
    p.pinned = null;
    return if (all.len > 0) all[all.len - 1] else null;
}

fn turn(p: *Inspector) void {
    const one = p.shown() orelse return;
    p.pinned = if (p.pinned == null) one.ctx else null;
}

fn showIt(p: *Inspector) void {
    if (p.shown()) |one| p.shared.raise = one.page;
}
