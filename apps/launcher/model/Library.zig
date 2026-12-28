//! Which of the games installed are shown, and in what order.

const std = @import("std");
const W = @import("wraith").Wraith;
const Model = @import("Model.zig");
const words = @import("words.zig");

const Library = @This();

m: *Model,
find: std.ArrayList(u8) = .empty,
only_running: bool = false,
store: Facet = .{ .any = "ANY STORE", .of = storeOf },
engine: Facet = .{ .any = "ANY ENGINE", .of = engineOf },

pub const Label = struct { id: []const u8, label: []const u8 };

/// The library's filters.
pub const Facet = struct {
    any: []const u8,
    of: *const fn (g: *const W.Install) Label,

    /// Empty for any.
    chosen: std.ArrayList(u8) = .empty,

    pub fn has(f: *const Facet, g: *const W.Install) bool {
        return f.chosen.items.len == 0 or std.mem.eql(u8, f.of(g).id, f.chosen.items);
    }
};

pub fn storeOf(g: *const W.Install) Label {
    return if (g.added) .{ .id = "added", .label = "ADDED" } else .{ .id = g.store.slice(), .label = g.store.slice() };
}

const no_engine = "none";

fn engineOf(g: *const W.Install) Label {
    return if (g.engine.get()) |e| .{ .id = e.id.slice(), .label = e.label.slice() } else .{ .id = no_engine, .label = "UNKNOWN ENGINE" };
}

pub fn deinit(l: *Library) void {
    l.find.deinit(l.m.a);
    l.store.chosen.deinit(l.m.a);
    l.engine.chosen.deinit(l.m.a);
}

/// Whether only some of them are shown, however many that is.
pub fn isPicky(l: *const Library) bool {
    return l.only_running or l.store.chosen.items.len > 0 or l.engine.chosen.items.len > 0;
}

/// Games whose name or id matches the search, optionally only running ones.
pub fn matching(l: *const Library, a: std.mem.Allocator) ![]const *const W.Install {
    const typed = std.mem.trim(u8, l.find.items, " ");
    var out: std.ArrayList(*const W.Install) = .empty;
    for (l.m.games.items) |*g| {
        if (l.only_running and l.m.sessionOf(g.id.slice()) == null) continue;
        if (typed.len > 0 and std.ascii.findIgnoreCase(words.nameOf(g), typed) == null and std.ascii.findIgnoreCase(g.id.slice(), typed) == null) continue;
        try out.append(a, g);
    }
    return out.items;
}

/// How many of `found` each filter matches, in order.
pub fn picked(l: *const Library, a: std.mem.Allocator, found: []const *const W.Install) ![]const *const W.Install {
    var out: std.ArrayList(*const W.Install) = .empty;
    for (found) |g| if (l.store.has(g) and l.engine.has(g)) try out.append(a, g);
    std.mem.sort(*const W.Install, out.items, l, before);
    return out.items;
}

/// What games can have for `f`, by its label but with no engine last. Any is first, with no id.
pub fn labelsOf(l: *const Library, a: std.mem.Allocator, f: *const Facet) ![]const Label {
    var all: std.array_hash_map.String(Label) = .empty;
    for (l.m.games.items) |*g| {
        const of = f.of(g);
        const slot = try all.getOrPut(a, of.id);
        if (!slot.found_existing) slot.value_ptr.* = .{ .id = of.id, .label = try std.ascii.allocUpperString(a, of.label) };
    }
    // Keep an active filter listed after its last game is gone
    if (f.chosen.items.len > 0 and !all.contains(f.chosen.items)) {
        const id = try a.dupe(u8, f.chosen.items);
        try all.put(a, id, .{ .id = id, .label = try std.ascii.allocUpperString(a, id) });
    }
    std.mem.sort(Label, all.values(), {}, struct {
        fn less(_: void, x: Label, y: Label) bool {
            const last = std.mem.eql(u8, x.id, no_engine);
            if (last != std.mem.eql(u8, y.id, no_engine)) return !last;
            return std.mem.order(u8, x.label, y.label) == .lt;
        }
    }.less);
    return std.mem.concat(a, Label, &.{ &.{.{ .id = "", .label = f.any }}, all.values() });
}

/// Ties sort by name, and games without a value go last.
fn before(l: *const Library, x: *const W.Install, y: *const W.Install) bool {
    const first: std.math.Order = switch (l.m.prefs.saved.sort) {
        .name => .eq,
        .store => std.ascii.orderIgnoreCase(storeOf(x).label, storeOf(y).label),
        .engine => order: {
            const e = x.engine.get() orelse break :order if (y.engine.get() != null) .gt else .eq;
            const f = y.engine.get() orelse break :order .lt;
            break :order std.ascii.orderIgnoreCase(e.label.slice(), f.label.slice());
        },
        .recent => order: {
            const live = l.m.sessionOf(x.id.slice()) != null;
            if (live != (l.m.sessionOf(y.id.slice()) != null)) break :order if (live) .lt else .gt;
            break :order std.math.order(y.lastPlayed.get() orelse 0, x.lastPlayed.get() orelse 0);
        },
    };
    return switch (first) {
        .eq => words.orderNames(words.nameOf(x), words.nameOf(y)) == .lt,
        else => first == .lt,
    };
}

// What the player does

pub fn setFind(l: *Library, text: []const u8) void {
    l.m.write(&l.find, text);
}

/// Without a search or filters.
pub fn showAll(l: *Library) void {
    l.setFind("");
    l.clear();
}

pub fn clear(l: *Library) void {
    l.only_running = false;
    l.store.chosen.clearRetainingCapacity();
    l.engine.chosen.clearRetainingCapacity();
}

pub fn flipRunning(l: *Library) void {
    l.only_running = !l.only_running;
}

/// By its id in `labelsOf`.
pub fn choose(l: *Library, f: *Facet, id: []const u8) void {
    l.m.write(&f.chosen, id);
}
