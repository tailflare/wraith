//! `Wraith.Bar`: every plugin's tiles, and which of the bars are open.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

const Bar = @This();

const Pressed = Tasks.Work;
const AskFacts = @typeInfo(@TypeOf(W.Bar.addFacts)).@"fn".param_types[1].?;

a: std.mem.Allocator,
shown: os.atomic.Value(Shown) = .init(.none),

/// For the tiles and their text.
lock: os.sync.Mutex = .{},

/// By order, then as they came.
tiles: std.ArrayList(*Tile) = .empty,

last: u32 = 0,

/// The developer bar's stats in the order added, and their last values.
sources: std.ArrayList(*Facts) = .empty,

facts: std.ArrayList(Ui.Fact) = .empty,

/// Which are open.
pub const Shown = enum(u8) {
    none,
    main,
    both,

    pub fn toggled(b: Shown) Shown {
        return if (b == .none) .main else .none;
    }

    pub fn developerToggled(b: Shown) Shown {
        return if (b == .both) .none else .both;
    }
};

/// Once no plugin's left.
pub fn deinit(b: *Bar) void {
    b.tiles.deinit(b.a);
    b.sources.deinit(b.a);
    b.facts.deinit(b.a);
}

pub fn change(b: *Bar, comptime to: fn (Shown) Shown) void {
    var now = b.shown.load(.monotonic);
    while (b.shown.cmpxchgWeak(now, to(now), .monotonic, .monotonic)) |other| now = other;
}

/// Opens `which` if none is.
pub fn openWith(b: *Bar, which: Shown) void {
    _ = b.shown.cmpxchgStrong(.none, which, .monotonic, .monotonic);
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

/// Valid until the next call. Render thread only, with the lock held.
pub fn factsNow(b: *Bar) ![]const Ui.Fact {
    b.facts.clearRetainingCapacity();
    for (b.sources.items) |x| {
        var now: []const Ui.Fact = &.{};
        x.askFor(&now);
        try b.facts.appendSlice(b.a, now);
    }
    return b.facts.items;
}

/// A plugin's hold on stats.
const Facts = struct {
    thing: Things.Thing,
    host: *Bar,
    ask: Things.Callback(AskFacts),

    /// `ask` is still the caller's on an error.
    fn create(things: *Things, ask: AskFacts) error{ OutOfMemory, Closing }!*Facts {
        const b = &things.display.overlay.bar;
        const x = try b.a.create(Facts);
        errdefer b.a.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .host = b, .ask = .init(things, ask) };
        errdefer x.ask.forget();
        b.lock.lock();
        defer b.lock.unlock();
        try b.sources.ensureUnusedCapacity(b.a, 1);
        try things.add(&x.thing);
        b.sources.appendAssumeCapacity(x);
        return x;
    }

    /// Empty once it has ended. Valid until the next call, or until it's dropped, which takes the lock.
    fn askFor(x: *Facts, out: *[]const Ui.Fact) void {
        if (!x.ask.enter()) return;
        const C = struct { of: *Facts, out: *[]const Ui.Fact };
        x.thing.things.tasks.runInGame(C{ .of = x, .out = out }, struct {
            fn run(c: C) void {
                c.out.* = c.of.ask.invoke(.{});
                c.of.ask.leave();
            }
        }.run);
    }

    pub fn drop(x: *Facts) void {
        x.thing.drop();
    }

    fn of(t: *Things.Thing) *Facts {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const x = of(t);
        {
            x.host.lock.lock();
            defer x.host.lock.unlock();
            _ = x.host.sources.orderedRemove(std.mem.findScalar(*Facts, x.host.sources.items, x).?);
        }
        x.ask.end();
    }

    fn destroy(t: *Things.Thing) void {
        const x = of(t);
        x.host.a.destroy(x);
    }
};

/// A `Wraith.Tile`.
pub const Tile = struct {
    thing: Things.Thing,
    host: *Bar,
    id: u32,
    tile: W.BarTile,
    state: Ui.TileState = .{},
    pressed: Things.Callback(Pressed),

    /// `pressed` is still the caller's on an error.
    fn create(things: *Things, tile: W.BarTile, pressed: Pressed) error{ OutOfMemory, Closing }!*Tile {
        const s = &things.display.overlay.bar;
        const t = try s.a.create(Tile);
        errdefer s.a.destroy(t);
        const copy = try copied(s.a, tile);
        errdefer free(s.a, copy);
        // Its holder's reference, and the bar's
        t.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .host = s, .id = undefined, .tile = copy, .pressed = .init(things, pressed) };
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
        return .{ .label = .from(label), .icon = .from(try a.dupe(u8, tile.icon.slice())), .order = tile.order, .developer = tile.developer };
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

    /// Null for its label's first letter.
    pub fn drawnIcon(t: *const Tile) ?u21 {
        return if (kit.icon.find(t.tile.icon.slice())) |x| x else null;
    }

    pub fn drop(t: *Tile) void {
        t.thing.drop();
    }

    fn of(t: *Things.Thing) *Tile {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const tile = of(t);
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
        const tile = of(t);
        const a = tile.host.a;
        free(a, tile.tile);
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

    pub fn addFacts(x: *Api, ask: AskFacts) wraith.Skry.Owned {
        return .from(Facts.create(x.things(), ask) catch {
            ask.drop();
            return .none;
        });
    }

    pub fn isOpen(x: *Api) bool {
        const o = &x.things().display.overlay;
        return o.bar.shown.load(.monotonic) != .none and !o.hides.any();
    }
};
