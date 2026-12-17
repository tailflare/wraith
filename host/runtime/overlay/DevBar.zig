//! The developer bar: tools, figures and windows. On the render thread.

const std = @import("std");
const kit = @import("lib_ui");
const Bar = @import("Bar.zig");
const W = @import("wraith").Wraith;
const Viewports = @import("../ui/Viewports.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Rect = kit.paint.Rect;

const DevBar = @This();

a: std.mem.Allocator,
api: W.Api,

/// The overlay's own, and which of the system's they're in once they're off the game.
pages: *kit.Windows,
viewports: *Viewports,
bar: kit.DevBar = .{},

// The bar's items and their ids, made each frame
windows: std.ArrayList(kit.DevBar.Window) = .empty,
targets: std.ArrayList(Target) = .empty,

const Target = union(enum) {
    /// One of the overlay's.
    frame: *kit.Windows.Frame,

    /// The system's, by its `HWND`.
    window: usize,
};

/// Something was done to `target`.
pub const Pressed = union(enum) {
    tile: u32,
    window: struct { target: Target, what: kit.DevBar.Pressed.What },
};

pub fn deinit(d: *DevBar) void {
    d.windows.deinit(d.a);
    d.targets.deinit(d.a);
}

/// Draws the bar. `bar`'s lock must be held, for its tiles and figures.
pub fn draw(d: *DevBar, w: *kit.Widgets, all: Rect, tools: []const kit.Bar.Tile, bar: *Bar, place: Ui.DevBarPlace, show: bool) !?Pressed {
    if (!show and d.bar.base.isGone()) return null;
    try d.list(bar.tiles.items);
    const facts = try bar.factsNow();
    const pressed = d.bar.draw(w, all, .{ .tiles = tools, .windows = d.windows.items, .facts = facts, .place = place, .show = show }) orelse return null;
    return switch (pressed) {
        .tile => |id| .{ .tile = id },
        .window => |x| .{ .window = .{ .target = d.targets.items[x.which], .what = x.what } },
    };
}

/// Once nothing's being drawn.
pub fn act(d: *DevBar, target: Target, what: kit.DevBar.Pressed.What) void {
    switch (target) {
        .frame => |f| switch (what) {
            .focus => d.pages.open(f.page()) catch {},
            .minimize => {},
            .close => d.pages.closeAll(f),
        },
        .window => |handle| _ = d.api.windows().act(handle, switch (what) {
            .focus => .focus,
            .minimize => .minimize,
            .close => .close,
        }),
    }
}

/// The overlay's windows first, then the rest, oldest first. The text lasts for this frame.
fn list(d: *DevBar, tiles: []const *Bar.Tile) !void {
    d.windows.clearRetainingCapacity();
    d.targets.clearRetainingCapacity();
    const frames = d.pages.frames.items;
    const others = d.api.windows().shown().slice();
    try d.windows.ensureTotalCapacity(d.a, frames.len + others.len);
    try d.targets.ensureTotalCapacity(d.a, frames.len + others.len);
    for (frames) |f| {
        const page = f.page();
        // They're in the order they're in front of each other
        var i = d.targets.items.len;
        while (i > 0 and d.targets.items[i - 1].frame.id > f.id) i -= 1;
        d.targets.insertAssumeCapacity(i, .{ .frame = f });
        d.windows.insertAssumeCapacity(i, .{ .key = f.id, .title = page.title, .icon = page.of.icon, .focused = d.pages.used == f });
    }
    for (others) |*one| {
        // The overlay's own windows
        if (d.viewports.isOurs(one.handle)) continue;
        d.targets.appendAssumeCapacity(.{ .window = one.handle });
        d.windows.appendAssumeCapacity(.{
            .key = one.handle,
            .title = one.title.slice(),
            .icon = iconOf(tiles, one.plugin.slice()),
            .focused = one.focused,
            .minimized = one.minimized,
            .minimizes = true,
        });
    }
}

fn iconOf(tiles: []const *Bar.Tile, plugin: []const u8) ?u21 {
    for (tiles) |t| if (std.mem.eql(u8, t.thing.things.id, plugin)) return t.drawnIcon();
    return null;
}
