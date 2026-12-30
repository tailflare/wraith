//! What a plugin's id and version can be, for what doesn't read plugins too.

const std = @import("std");

/// An owner whose plugins are only for this PC. The site takes none of them.
pub const local = "local";

/// Its owner and its own name, like `example.free-cam`.
pub fn isId(id: []const u8) bool {
    return isPath(id) and std.mem.countScalar(u8, id, '.') == 1;
}

/// Lowercase words of letters and digits, joined by dots or dashes, like a feature's `posing.ik`.
pub fn isPath(id: []const u8) bool {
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

/// One with an owner who can publish it.
pub fn isPublic(id: []const u8) bool {
    return isId(id) and !std.mem.startsWith(u8, id, local ++ ".");
}

/// The id of one that says none, by its library's name in lower case. In `a`.
pub fn idOf(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    const lower = try std.ascii.allocLowerString(a, name);
    if (isId(lower)) return lower;
    defer a.free(lower);
    std.mem.replaceScalar(u8, lower, '.', '-');
    return std.mem.concat(a, u8, &.{ local ++ ".", lower });
}

/// An id for a plugin called `title` by `owner`, or `local`, like `example.fun-tools`. In `a`, empty without a title.
pub fn idFor(a: std.mem.Allocator, owner: []const u8, title: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try addWords(a, &out, owner);
    if (out.items.len == 0) try out.appendSlice(a, local);
    try out.append(a, '.');
    const at = out.items.len;
    try addWords(a, &out, title);
    if (out.items.len == at) out.clearRetainingCapacity();
    return out.toOwnedSlice(a);
}

/// `text`'s words in lower case, with dashes between them.
fn addWords(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    const at = out.items.len;
    var apart = false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            // As in Ann's
            if (c != '\'') apart = true;
            continue;
        }
        if (apart and out.items.len > at) try out.append(a, '-');
        try out.append(a, std.ascii.toLower(c));
        apart = false;
    }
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

const tests = struct {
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
        try testing.expect(isId("example.tools") and isId("example.free-cam2") and isId("local.x"));
        try testing.expect(isPublic("example.tools") and !isPublic("local.tools") and isPublic("locals.tools"));
        for ([_][]const u8{ "", "tools", "Example.x", ".x", "x.", "x..y", "x-.y", "x y.z", "x_y.z", "x.y.z" }) |id| {
            if (isId(id)) return error.TestUnexpectedResult;
        }
        try testing.expect(isPath("posing") and isPath("posing.ik.left-arm") and !isPath("posing.") and !isPath("Posing"));
    }

    test "an id is made of the owner and title, or the library's name" {
        const a = testing.allocator;
        for ([_][3][]const u8{ .{ "Ann", "Fun tools", "ann.fun-tools" }, .{ "", "2 swords!", "local.2-swords" }, .{ "Ann-B", "Bob's HUD", "ann-b.bobs-hud" }, .{ "Ann", "-", "" } }) |x| {
            const id = try idFor(a, x[0], x[1]);
            defer a.free(id);
            try testing.expectEqualStrings(x[2], id);
        }
        for ([_][2][]const u8{ .{ "Example.Tools", "example.tools" }, .{ "ExampleTools", "local.exampletools" }, .{ "Example.Tools.More", "local.example-tools-more" } }) |x| {
            const id = try idOf(a, x[0]);
            defer a.free(id);
            try testing.expectEqualStrings(x[1], id);
        }
    }
};

test {
    _ = tests;
}
