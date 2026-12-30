//! Where the player leaves each window and tool, for every game or only this one. Saved in `Chosen`. Any thread.

const std = @import("std");
const os = @import("lib_os");
const Chosen = @import("../player/Chosen.zig");

const Places = @This();

/// How many times they've all been put back, which each window follows.
resets: os.atomic.Value(u32) = .init(0),

const layouts = "windows";
const scopes = "windowScopes";

/// Forgets every layout, for each window to be as it first was.
pub fn reset(p: *Places, chosen: *Chosen) void {
    for ([_][]const u8{ layouts, scopes }) |part| chosen.forget(part);
    _ = p.resets.fetchAdd(1, .release);
}

/// One window's or tool's. `T` is its layout.
pub const Named = struct {
    places: *Places,
    chosen: *Chosen,
    plugin: []const u8,
    key: []const u8,

    pub fn copy(n: Named, a: std.mem.Allocator) error{OutOfMemory}!Named {
        const plugin = try a.dupe(u8, n.plugin);
        errdefer a.free(plugin);
        return .{ .places = n.places, .chosen = n.chosen, .plugin = plugin, .key = try a.dupe(u8, n.key) };
    }

    pub fn free(n: Named, a: std.mem.Allocator) void {
        a.free(n.plugin);
        a.free(n.key);
    }

    /// Whether this game has its own.
    pub fn inGame(n: *const Named) bool {
        const text = (n.chosen.read(n.chosen.a, .{ .in = .all, .path = &.{ scopes, n.plugin, n.key } }) catch return false) orelse return false;
        defer n.chosen.a.free(text);
        return std.mem.eql(u8, text, "\"game\"");
    }

    /// Where it goes in this game, allocated with `a`. Null for where it first is.
    pub fn read(n: *const Named, a: std.mem.Allocator, T: type) ?T {
        if (n.inGame()) if (n.readIn(a, T, .game)) |found| return found;
        return n.readIn(a, T, .all);
    }

    fn readIn(n: *const Named, a: std.mem.Allocator, T: type, in: Chosen.For) ?T {
        const text = (n.chosen.read(a, .{ .in = in, .path = &.{ layouts, n.plugin, n.key } }) catch return null) orelse return null;
        return std.json.parseFromSliceLeaky(T, a, text, .{ .ignore_unknown_fields = true }) catch null;
    }

    pub fn save(n: *const Named, layout: anytype) void {
        n.saveIn(if (n.inGame()) .game else .all, layout);
    }

    fn saveIn(n: *const Named, in: Chosen.For, layout: anytype) void {
        const a = n.chosen.a;
        const text = std.json.Stringify.valueAlloc(a, layout, .{}) catch return;
        defer a.free(text);
        n.chosen.write(.{ .in = in, .path = &.{ layouts, n.plugin, n.key } }, text) catch {};
    }

    /// Between every game's and this one's, which starts as `now`. True if it goes elsewhere, which `read` has.
    pub fn flip(n: *const Named, now: anytype) bool {
        const to_game = !n.inGame();
        n.chosen.write(.{ .in = .all, .path = &.{ scopes, n.plugin, n.key } }, if (to_game) "\"game\"" else null) catch return false;
        if (!to_game) return true;
        const text = (n.chosen.read(n.chosen.a, .{ .in = .game, .path = &.{ layouts, n.plugin, n.key } }) catch return false) orelse {
            n.saveIn(.game, now);
            return false;
        };
        n.chosen.a.free(text);
        return true;
    }
};

const tests = struct {
    test "one's for every game till it's flipped, each keeps its own, and they're all put back" {
        const testing = std.testing;
        const Fibers = @import("host_fibers").Fibers;
        const Log = @import("shared_log");
        var fibers: Fibers = undefined;
        try fibers.init(testing.allocator, .{ .workers = 1, .stack = 1 << 20 });
        defer fibers.deinit();
        var log: Log = .init(testing.allocator);
        defer log.deinit();
        var chosen: Chosen = .{ .a = testing.allocator, .fibers = &fibers, .log = &log };
        defer chosen.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var places: Places = .{};
        const n: Named = .{ .places = &places, .chosen = &chosen, .plugin = "example.a", .key = "window" };
        const other: Named = .{ .places = &places, .chosen = &chosen, .plugin = "example.a", .key = "other" };
        const At = struct { x: i32 };
        try testing.expectEqual(null, n.read(a, At));
        n.save(At{ .x = 1 });
        try testing.expectEqual(1, n.read(a, At).?.x);
        try testing.expectEqual(null, other.read(a, At));

        try testing.expect(!n.flip(At{ .x = 1 }));
        try testing.expect(n.inGame() and !other.inGame());
        n.save(At{ .x = 2 });
        try testing.expect(n.flip(At{ .x = 2 }));
        try testing.expectEqual(1, n.read(a, At).?.x);
        try testing.expect(n.flip(At{ .x = 1 }));
        try testing.expectEqual(2, n.read(a, At).?.x);

        places.reset(&chosen);
        try testing.expectEqual(1, places.resets.load(.acquire));
        try testing.expect(!n.inGame());
        try testing.expectEqual(null, n.read(a, At));
    }
};

test {
    _ = tests;
}
