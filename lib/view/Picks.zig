//! The selected rows of a table, by key, so they survive sorting, filtering and changes.

const std = @import("std");

const Picks = @This();

a: std.mem.Allocator,
keys: std.hash_map.Auto(u64, void) = .empty,

/// Where a range starts, and where the keyboard is.
from: ?u64 = null,
at: ?u64 = null,

/// Goes up when the selection changes.
version: u32 = 0,

pub fn deinit(p: *Picks) void {
    p.keys.deinit(p.a);
}

pub fn has(p: *const Picks, key: u64) bool {
    return p.keys.contains(key);
}

/// Whether any of `shown` is.
pub fn any(p: *const Picks, shown: []const u64) bool {
    for (shown) |k| if (p.has(k)) return true;
    return false;
}

pub fn clear(p: *Picks) void {
    if (p.keys.count() > 0) p.version +%= 1;
    p.keys.clearRetainingCapacity();
}

/// Out of memory, it's left unpicked.
fn add(p: *Picks, key: u64) void {
    p.keys.put(p.a, key, {}) catch return;
    p.version +%= 1;
}

/// Just this one.
pub fn one(p: *Picks, key: u64) void {
    p.clear();
    p.add(key);
    p.from = key;
    p.at = key;
}

/// Selects only these, with the last one as clicked.
pub fn these(p: *Picks, keys: []const u64) void {
    p.clear();
    for (keys) |key| p.add(key);
    p.from = if (keys.len > 0) keys[keys.len - 1] else null;
    p.at = p.from;
}

/// Whether it's all of `keys`, each of which is there once, and no others.
pub fn are(p: *const Picks, keys: []const u64) bool {
    if (keys.len != p.keys.count()) return false;
    for (keys) |key| if (!p.has(key)) return false;
    return true;
}

/// Row `i` of `shown` was clicked: selects only it, adds it with `more`, or selects from the last one with `range`.
pub fn click(p: *Picks, shown: []const u64, i: usize, more: bool, range: bool) void {
    const key = shown[i];
    if (range) if (p.from) |from| if (std.mem.findScalar(u64, shown, from)) |start| {
        if (!more) p.clear();
        for (shown[@min(start, i) .. @max(start, i) + 1]) |k| p.add(k);
        p.at = key;
        return;
    };
    if (!more) return p.one(key);
    if (p.keys.remove(key)) p.version +%= 1 else p.add(key);
    p.from = key;
    p.at = key;
}

/// Moves the keyboard by `by` rows, and returns the row it's on.
pub fn move(p: *Picks, shown: []const u64, by: isize, range: bool) ?usize {
    if (shown.len == 0) return null;
    const last: isize = @intCast(shown.len - 1);
    const now = if (p.at) |k| std.mem.findScalar(u64, shown, k) else null;
    const to: usize = if (now) |i| @intCast(std.math.clamp(@as(isize, @intCast(i)) +| by, 0, last)) else if (by > 0) 0 else @intCast(last);
    p.click(shown, to, false, range);
    return to;
}

pub fn all(p: *Picks, shown: []const u64) void {
    for (shown) |k| p.add(k);
}

const tests = struct {
    test "clicked alone, with more and in ranges, following their rows" {
        var p: Picks = .{ .a = std.testing.allocator };
        defer p.deinit();
        const shown = [_]u64{ 10, 20, 30, 40, 50 };
        p.click(&shown, 1, false, false);
        p.click(&shown, 3, true, false);
        try std.testing.expect(p.has(20) and !p.has(30) and p.has(40));
        p.click(&shown, 3, true, false);
        try std.testing.expect(!p.has(40));
        p.click(&shown, 1, false, false);
        p.click(&shown, 3, false, true);
        try std.testing.expectEqual(3, p.keys.count());
        // Sorted the other way, a range still starts where it did
        const other = [_]u64{ 50, 40, 30, 20, 10 };
        p.click(&other, 4, false, true);
        try std.testing.expect(p.has(10) and p.has(20) and p.keys.count() == 2);
        // Where it started has gone
        p.click(&.{ 30, 40 }, 1, false, true);
        try std.testing.expect(p.has(40) and p.keys.count() == 1);
    }

    test "moved by the keyboard" {
        var p: Picks = .{ .a = std.testing.allocator };
        defer p.deinit();
        const shown = [_]u64{ 10, 20, 30, 40, 50 };
        try std.testing.expectEqual(0, p.move(&shown, 1, false));
        try std.testing.expectEqual(2, p.move(&shown, 2, true));
        try std.testing.expectEqual(3, p.keys.count());
        try std.testing.expectEqual(4, p.move(&shown, std.math.maxInt(isize), false));
        try std.testing.expectEqual(1, p.keys.count());
        try std.testing.expectEqual(null, p.move(&.{}, 1, false));
    }
};

test {
    _ = tests;
}
