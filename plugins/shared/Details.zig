//! What a tool's Details panel shows: more about what's picked where the tool was last used, or what it's pinned to. The tool has the panel, by `options`.

const std = @import("std");
const Page = @import("Page.zig");
const Tabs = @import("Tabs.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Details = @This();

pub const options: W.DockPanelOptions = .{ .key = .from("details"), .title = .from("Details"), .icon = .from("sliders-horizontal") };

a: std.mem.Allocator,

/// For what's in the game, and for an asset.
entity_tabs: Tabs,
asset_tabs: Tabs,

/// What there is to show, the last used at the end.
all: std.ArrayList(One) = .empty,

/// The one it stays on.
pinned: ?*anyopaque = null,

/// The one it was last built for, and its `moves` then.
built: ?*anyopaque = null,
moves: u64 = 0,
arena: std.heap.ArenaAllocator,

/// A page with something picked in it. Exists until `gone`.
pub const One = struct {
    ctx: *anyopaque,
    page: *Page,

    /// Builds it, each frame it's visible, with memory that lasts until the next.
    build: *const fn (ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) anyerror!void,

    /// Changes when it needs rebuilding, for what isn't to be built each frame.
    moves: ?*const fn (ctx: *anyopaque) u64 = null,

    /// Its commands there, if it has any.
    commands: ?*const fn (ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) anyerror!void = null,
};

pub fn init(a: std.mem.Allocator, tool: W.Tool) Details {
    return .{ .a = a, .entity_tabs = .init(a, tool), .asset_tabs = .init(a, tool), .arena = .init(a) };
}

pub fn deinit(d: *Details) void {
    d.entity_tabs.deinit();
    d.asset_tabs.deinit();
    d.all.deinit(d.a);
    d.arena.deinit();
}

/// Its page is the one in use.
pub fn show(d: *Details, one: One) void {
    const all = d.all.items;
    if (all.len > 0 and all[all.len - 1].ctx == one.ctx) return;
    d.gone(one.ctx);
    d.all.append(d.a, one) catch {};
}

/// There's nothing more to say of it.
pub fn gone(d: *Details, ctx: *const anyopaque) void {
    for (d.all.items, 0..) |one, i| if (one.ctx == ctx) {
        _ = d.all.orderedRemove(i);
        return;
    };
}

/// Call each frame it's visible. Whether it has to be built again.
pub fn follow(d: *Details) bool {
    const one = d.shown();
    const now = if (one) |x| x.ctx else null;
    const moves = if (one) |x| if (x.moves) |func| func(x.ctx) else 0 else 0;
    defer d.moves = moves;
    return now != d.built or moves != d.moves;
}

/// `a` lasts until the next build.
pub fn build(d: *Details, a: std.mem.Allocator, ui: Ui.View) !void {
    const x = d.shown();
    d.built = if (x) |one| one.ctx else null;
    const one = x orelse return ui.with(.{ .padding = 10 }).column().with(.{ .tone = .quiet }).text("Select something to see more about it.");
    const corner = ui.corner();
    corner.with(.{ .tone = .soft, .cut = true }).text(one.page.title);
    corner.with(.{ .key = .from("pin"), .icon = .from("pin"), .tone = .quiet, .on = d.pinned != null, .tip = .from(pin_tip) }).button("", .init(d, turn));

    // One's isn't taken for another's
    const in = ui.with(.{ .key = .from(std.mem.asBytes(&d.built)), .padding = 10, .spacing = 6 }).column();
    // Each shows its current state while it's visible
    if (one.moves == null) in.live(1, .init(d, describe)) else d.describe(in);

    if (one.commands) |its| {
        try its(one.ctx, a, ui);
        ui.line();
    }
    ui.with(.{ .on = d.pinned != null, .tip = .from(pin_tip) }).command("Pin", &.{}, .init(d, turn));
    ui.command("Show source", &.{}, .init(d, showIt));
}

const pin_tip = "Keep showing this";

fn describe(d: *Details, ui: Ui.View) void {
    const one = d.shown() orelse return;
    if (one.ctx != d.built) return;
    _ = d.arena.reset(.retain_capacity);
    one.build(one.ctx, d.arena.allocator(), ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

fn shown(d: *Details) ?One {
    const all = d.all.items;
    if (d.pinned) |ctx| for (all) |one| if (one.ctx == ctx) return one;
    d.pinned = null;
    return if (all.len > 0) all[all.len - 1] else null;
}

fn turn(d: *Details) void {
    const one = d.shown() orelse return;
    d.pinned = if (d.pinned == null) one.ctx else null;
}

fn showIt(d: *Details) void {
    if (d.shown()) |one| one.page.focus();
}

const tests = struct {
    fn nothing(_: *anyopaque, _: std.mem.Allocator, _: Ui.View) !void {}

    test "the last used is shown, or the pinned one till it's gone" {
        const a = std.testing.allocator;
        const none: Tabs = .{ .a = a, .details = .none, .arena = .init(a) };
        var d: Details = .{ .a = a, .entity_tabs = none, .asset_tabs = none, .arena = .init(a) };
        defer d.deinit();
        var pages = [_]Page{ .{ .key = "a", .title = "A", .icon = "", .document = false }, .{ .key = "b", .title = "B", .icon = "", .document = false } };
        for (&pages) |*page| d.show(.{ .ctx = page, .page = page, .build = nothing });
        try std.testing.expectEqual(&pages[1], d.shown().?.page);
        d.show(.{ .ctx = &pages[0], .page = &pages[0], .build = nothing });
        try std.testing.expectEqual(2, d.all.items.len);
        d.turn();
        d.show(.{ .ctx = &pages[1], .page = &pages[1], .build = nothing });
        try std.testing.expectEqual(&pages[0], d.shown().?.page);
        d.gone(&pages[0]);
        try std.testing.expectEqual(&pages[1], d.shown().?.page);
    }
};

test {
    _ = tests;
}
