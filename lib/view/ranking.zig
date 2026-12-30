//! Matches names against a search, and ranks them.

const std = @import("std");

/// The most `of` gives.
pub const worst = 4;

/// How well `name` fits, 0 the best, or null if it hasn't each of the words in `text`.
pub fn of(name: []const u8, text: []const u8) ?u32 {
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    const first = it.next() orelse return 0;
    while (it.next()) |word| if (std.ascii.findIgnoreCase(name, word) == null) return null;
    var from = std.ascii.findIgnoreCase(name, first) orelse return null;
    if (name.len == first.len) return 0;
    const last = if (std.mem.findLastAny(u8, name, "./:\\")) |i| i + 1 else 0;
    if (std.ascii.startsWithIgnoreCase(name[last..], first)) return if (name.len - last == first.len) 1 else 2;
    while (true) {
        if (startsWord(name, from)) return 3;
        from += 1 + (std.ascii.findIgnoreCase(name[from + 1 ..], first) orelse return worst);
    }
}

fn startsWord(name: []const u8, i: usize) bool {
    if (i == 0 or !std.ascii.isAlphanumeric(name[i - 1])) return true;
    return std.ascii.isUpper(name[i]) and !std.ascii.isUpper(name[i - 1]);
}

const tests = struct {
    const testing = std.testing;

    test "the nearer a name is to what's typed, the sooner it comes" {
        const order = [_][]const u8{ "player", "Game.Player", "Game.PlayerState", "Game.OldPlayer.health", "Game.multiplayer" };
        for (order, 0..) |name, i| try testing.expectEqual(@as(u32, @intCast(i)), of(name, "player"));
        try testing.expectEqual(null, of("Game.Boss", "player"));
    }

    test "every word has to be there, in any order" {
        try testing.expect(of("Game.Player:Heal", "heal game") != null);
        try testing.expectEqual(null, of("Game.Player:Heal", "heal boss"));
        try testing.expectEqual(0, of("anything", ""));
    }
};

test {
    _ = tests;
}
