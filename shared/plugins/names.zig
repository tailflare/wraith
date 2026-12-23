//! What a plugin's id and version can be, for what doesn't read plugins too.

const std = @import("std");

/// Lowercase words of letters and digits, joined by dots or dashes, like `example.free-cam`.
pub fn isId(id: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, id, ".-");
    var words: usize = 0;
    while (it.next()) |word| : (words += 1) {
        for (word) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c)) return false;
    }
    // Tokenizing skips empty words, so the separators are counted too
    var separators: usize = 0;
    for (id) |c| separators += @intFromBool(c == '.' or c == '-');
    return words > 0 and separators == words - 1 and id[0] != '.' and id[0] != '-';
}

/// One anyone can publish, with no dots. Only the built-ins have them, as they're part of Wraith, like `wraith.studio`.
pub fn isPublic(id: []const u8) bool {
    return isId(id) and std.mem.findScalar(u8, id, '.') == null;
}

/// `1.2.0`, or `1.2` or `1`: up to three numbers joined by dots.
pub fn isVersion(text: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '.');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == 3 or part.len == 0) return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Whether version `have` is older than `min`, a missing part counting as 0.
pub fn older(have: []const u8, min: []const u8) bool {
    var h = std.mem.splitScalar(u8, have, '.');
    var m = std.mem.splitScalar(u8, min, '.');
    while (true) {
        const hp = h.next();
        const mp = m.next() orelse return false;
        const hn = std.fmt.parseInt(u64, hp orelse "0", 10) catch 0;
        const mn = std.fmt.parseInt(u64, mp, 10) catch 0;
        if (hn != mn) return hn < mn;
    }
}

/// A library's name for a plugin called `title` by `author`, like `ExampleTools`, in `a`. Empty without letters or digits.
pub fn nameFor(a: std.mem.Allocator, author: []const u8, title: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for ([_][]const u8{ author, title }) |text| {
        var starts = true;
        for (text) |c| {
            if (!std.ascii.isAlphanumeric(c)) {
                // As in Ann's
                if (c != '\'') starts = true;
                continue;
            }
            if (out.items.len == 0 and std.ascii.isDigit(c)) try out.append(a, 'P');
            try out.append(a, if (starts) std.ascii.toUpper(c) else c);
            starts = false;
        }
    }
    return out.toOwnedSlice(a);
}

const testing = std.testing;

test "a name is made of the author and title" {
    for ([_][3][]const u8{ .{ "ann", "Fun tools", "AnnFunTools" }, .{ "", "2 swords", "P2Swords" }, .{ "Ann", "Bob's HUD", "AnnBobsHUD" }, .{ "", "-", "" } }) |x| {
        const name = try nameFor(testing.allocator, x[0], x[1]);
        defer testing.allocator.free(name);
        try testing.expectEqualStrings(x[2], name);
    }
}

test "versions" {
    try testing.expect(older("1.2", "1.10"));
    try testing.expect(!older("1.10", "1.2"));
    try testing.expect(!older("1.2", "1.2.0"));
    try testing.expect(older("1", "1.0.1"));
    try testing.expect(isVersion("1") and isVersion("1.2.0"));
    try testing.expect(!isVersion("1.2.0.0") and !isVersion("1..2") and !isVersion("v1") and !isVersion(""));
}

test "ids" {
    try testing.expect(isId("example.tools") and isId("example.free-cam2") and isId("x"));
    try testing.expect(isPublic("example-tools") and !isPublic("example.tools") and !isPublic("Example"));
    for ([_][]const u8{ "", "Example", ".x", "x.", "x..y", "x-.y", "x y", "x_y" }) |id| {
        if (isId(id)) return error.TestUnexpectedResult;
    }
}
