//! `Wraith.Bar`: every plugin's tiles, and whether it's open.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Docked = @import("../ui/Docked.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

const Bar = @This();

const Pressed = Tasks.Work;

a: std.mem.Allocator,
shown: os.atomic.Value(Shown) = .init(.none),

/// For the tiles and their text.
lock: os.sync.Mutex = .{},

/// By order, then as they came.
tiles: std.ArrayList(*Tile) = .empty,

last: u32 = 0,

/// Who opened it.
pub const Shown = enum(u8) {
    none,
    player,

    /// A plugin's window that opened, which it closes with.
    window,
};

/// Once no plugin's left.
pub fn deinit(b: *Bar) void {
    b.tiles.deinit(b.a);
}

pub fn toggle(b: *Bar) void {
    var now = b.shown.load(.monotonic);
    while (b.shown.cmpxchgWeak(now, if (now == .none) .player else .none, .monotonic, .monotonic)) |other| now = other;
}

/// Only if it's as `from`.
pub fn change(b: *Bar, from: Shown, to: Shown) void {
    _ = b.shown.cmpxchgStrong(from, to, .monotonic, .monotonic);
}

/// The tile's pressed, as a task of its plugin's.
pub fn press(s: *Bar, id: u32) void {
    const t = t: {
        s.lock.lock();
        defer s.lock.unlock();
        const t = for (s.tiles.items) |t| {
            if (t.id == id) break t;
        } else return;
        t.thing.ref();
        break :t t;
    };
    const served = t.thing.things.tasks.serve(t, struct {
        fn run(tile: *Tile) void {
            tile.pressed.call(.{});
            tile.thing.unref();
        }
    }.run);
    if (!served) t.thing.unref();
}

/// Brings one of its tool's other windows to the front.
pub fn raise(s: *Bar, id: u32, window: u32) void {
    const tool = t: {
        s.lock.lock();
        defer s.lock.unlock();
        const tool = for (s.tiles.items) |t| {
            if (t.id == id) break t.tool orelse return;
        } else return;
        // It outlasts its tile
        tool.thing.ref();
        break :t tool;
    };
    defer tool.thing.unref();
    tool.raise(window);
}

/// A `Wraith.Tile`.
pub const Tile = struct {
    thing: Things.Thing,
    host: *Bar,
    id: u32,
    tile: W.BarTile,
    state: Ui.TileState = .{},
    pressed: Things.Callback(Pressed),

    /// What it's the window of.
    tool: ?*Docked = null,

    /// The tool's others, in `windows_in`.
    windows: []const kit.Bar.Window = &.{},

    windows_in: std.heap.ArenaAllocator,

    /// `pressed` is still the caller's on an error.
    pub fn create(things: *Things, tile: W.BarTile, pressed: Pressed) error{ OutOfMemory, Closing }!*Tile {
        const s = &things.display.overlay.bar;
        const t = try s.a.create(Tile);
        errdefer s.a.destroy(t);
        const copy = try copied(s.a, tile);
        errdefer free(s.a, copy);
        // Its holder's reference, and the bar's
        t.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .host = s, .id = undefined, .tile = copy, .pressed = .init(things, pressed), .windows_in = .init(s.a) };
        errdefer t.pressed.forget();
        s.lock.lock();
        defer s.lock.unlock();
        try s.tiles.ensureUnusedCapacity(s.a, 1);
        try things.addProviding(&t.thing, .{ .kind = .tile, .name = copy.label.slice() });
        s.last +%= 1;
        t.id = s.last;
        s.place(t);
        return t;
    }

    fn copied(a: std.mem.Allocator, tile: W.BarTile) error{OutOfMemory}!W.BarTile {
        const label = try a.dupe(u8, tile.label.slice());
        errdefer a.free(label);
        return .{ .label = .from(label), .icon = .from(try a.dupe(u8, tile.icon.slice())), .order = tile.order, .whileOpen = tile.whileOpen };
    }

    fn free(a: std.mem.Allocator, tile: W.BarTile) void {
        a.free(tile.label.slice());
        a.free(tile.icon.slice());
    }

    pub fn set(t: *Tile, tile: W.BarTile) void {
        const s = t.host;
        const copy = copied(s.a, tile) catch return;
        s.lock.lock();
        defer s.lock.unlock();
        free(s.a, t.tile);
        const moved = copy.order != t.tile.order;
        t.tile = copy;
        if (!moved) return;
        _ = s.tiles.orderedRemove(std.mem.indexOfScalar(*Tile, s.tiles.items, t) orelse return);
        s.place(t);
    }

    pub fn setState(t: *Tile, state: Ui.TileState) void {
        const s = t.host;
        s.lock.lock();
        defer s.lock.unlock();
        t.state = state;
    }

    /// `tool` drops it before it goes.
    pub fn serve(t: *Tile, tool: *Docked) void {
        t.host.lock.lock();
        defer t.host.lock.unlock();
        t.tool = tool;
    }

    /// Copies them.
    pub fn setWindows(t: *Tile, windows: []const kit.Bar.Window) error{OutOfMemory}!void {
        const s = t.host;
        s.lock.lock();
        defer s.lock.unlock();
        t.windows = &.{};
        _ = t.windows_in.reset(.retain_capacity);
        const a = t.windows_in.allocator();
        const copy = try a.alloc(kit.Bar.Window, windows.len);
        for (copy, windows) |*to, x| to.* = .{ .id = x.id, .title = try a.dupe(u8, x.title) };
        t.windows = copy;
    }

    /// Null for its label's first letter.
    pub fn drawnIcon(t: *const Tile) ?u21 {
        return if (kit.icon.find(t.tile.icon.slice())) |x| x else null;
    }

    pub fn drop(t: *Tile) void {
        t.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const tile = t.as(Tile);
        const s = tile.host;
        {
            s.lock.lock();
            defer s.lock.unlock();
            _ = s.tiles.orderedRemove(std.mem.indexOfScalar(*Tile, s.tiles.items, tile).?);
        }
        tile.pressed.end();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const tile = t.as(Tile);
        const a = tile.host.a;
        free(a, tile.tile);
        tile.windows_in.deinit();
        a.destroy(tile);
    }
};

/// Inserts it after others with the same order. Space must already be reserved. Call with the lock held.
fn place(s: *Bar, t: *Tile) void {
    const i = for (s.tiles.items, 0..) |o, i| {
        if (o.tile.order > t.tile.order) break i;
    } else s.tiles.items.len;
    s.tiles.insertAssumeCapacity(i, t);
}

/// A plugin's `Things`, as its `Wraith.Bar`.
pub const Api = opaque {
    fn things(x: *Api) *Things {
        return @ptrCast(@alignCast(x));
    }

    pub fn add(x: *Api, tile: W.BarTile, pressed: Pressed) W.Tile {
        return .from(Tile.create(x.things(), tile, pressed) catch {
            pressed.drop();
            return .none;
        });
    }

    pub fn toggle(x: *Api) void {
        x.things().display.overlay.toggleBar();
    }

    pub fn isOpen(x: *Api) bool {
        const o = &x.things().display.overlay;
        return o.bar.shown.load(.monotonic) != .none and !o.hides.any();
    }
};
