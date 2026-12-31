//! Shows paths as rows, with folders before files, and each file's tweaks after it.

const std = @import("std");
const placeIn = @import("shared_tweaks").placeIn;
const listing = @import("plugins_shared").Rows;
const W = @import("wraith").Wraith;

const Tree = @This();

pub const Row = struct {
    /// The path of a file, or of a folder without its last `/`. Points into one of the given paths. A tweak has its file's.
    path: []const u8,
    folder: bool = false,
    tweak: ?*const W.TweakInfo = null,
    depth: u32,

    /// It has contents, shown or not.
    folds: bool = false,

    pub fn key(r: Row) u64 {
        return if (r.tweak) |t| tweakKey(r.path, t.id.slice()) else pathKey(r.path, r.folder);
    }

    pub fn name(r: Row) []const u8 {
        return if (r.tweak) |t| t.title.slice() else std.fs.path.basenamePosix(r.path);
    }
};

pub fn pathKey(path: []const u8, folder: bool) u64 {
    return listing.keyOf(.{ path, if (folder) "/" else "" });
}

/// A group can be in several files.
pub fn tweakKey(path: []const u8, id: []const u8) u64 {
    return listing.keyOf(.{ path, ":", id });
}

pub const Folded = std.hash_map.Auto(u64, void);

a: std.mem.Allocator,
rows: std.ArrayList(Row) = .empty,

pub fn deinit(t: *Tree) void {
    t.rows.deinit(t.a);
}

/// `paths` use `/` and get sorted here. `tweaks` come after their group, and plugins' are skipped. Contents of `folded` ones are skipped.
pub fn build(t: *Tree, paths: [][]const u8, tweaks: []const W.TweakInfo, folded: *const Folded) error{OutOfMemory}!void {
    t.rows.clearRetainingCapacity();
    std.mem.sort([]const u8, paths, {}, before);
    var last: []const u8 = "";
    next: for (paths) |path| {
        var depth: u32 = 0;
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, path, at, '/')) |end| : (depth += 1) {
            const row: Row = .{ .path = path[0..end], .folder = true, .depth = depth, .folds = true };
            at = end + 1;
            if (!std.mem.startsWith(u8, last, path[0..at])) try t.rows.append(t.a, row);
            if (folded.contains(row.key())) {
                last = path;
                continue :next;
            }
        }
        last = path;
        const file = t.rows.items.len;
        try t.rows.append(t.a, .{ .path = path, .depth = depth });
        const shown = !folded.contains(pathKey(path, false));
        for (tweaks) |*one| if (one.plugin.len == 0 and placeIn(one, path) != null) {
            t.rows.items[file].folds = true;
            if (shown) try t.add(file, one, tweaks, folded);
        };
    }
}

/// Adds `one`, from the file in row `file`, unless its parent is folded.
fn add(t: *Tree, file: usize, one: *const W.TweakInfo, tweaks: []const W.TweakInfo, folded: *const Folded) error{OutOfMemory}!void {
    const path = t.rows.items[file].path;
    const in = for (file + 1..t.rows.items.len) |i| {
        if (std.mem.eql(u8, t.rows.items[i].tweak.?.id.slice(), one.parent.slice())) break i;
    } else for (tweaks) |*group| {
        // It exists, but its parent is folded
        if (std.mem.eql(u8, group.id.slice(), one.parent.slice()) and placeIn(group, path) != null) return;
    } else file;
    const parent = &t.rows.items[in];
    parent.folds = true;
    if (in != file and folded.contains(parent.key())) return;
    const depth = parent.depth + 1;
    try t.rows.append(t.a, .{ .path = parent.path, .tweak = one, .depth = depth });
}

/// Folders first at each step, then by name.
fn before(_: void, x: []const u8, y: []const u8) bool {
    var i = std.mem.splitScalar(u8, x, '/');
    var j = std.mem.splitScalar(u8, y, '/');
    while (true) {
        const p = i.next() orelse return j.next() != null;
        const q = j.next() orelse return false;
        const in_p = i.peek() != null;
        const in_q = j.peek() != null;
        if (in_p != in_q) return in_p;
        const o = listing.words(p, q);
        if (o != .eq) return o == .lt;
    }
}

const tests = struct {
    const testing = std.testing;

    test build {
        var t: Tree = .{ .a = testing.allocator };
        defer t.deinit();
        var folded: Folded = .empty;
        defer folded.deinit(testing.allocator);
        var paths = [_][]const u8{ "list.json", "types/car.skry", "scripts/laps.lua", "types/more/a.skry", "types/b.skry" };
        const all = [_][]const u8{ "scripts/", "scripts/laps.lua", "types/", "types/more/", "types/more/a.skry", "types/b.skry", "types/car.skry", "list.json" };
        try t.build(&paths, &.{}, &folded);
        try expect(&t, &all);
        try testing.expectEqual(2, t.rows.items[4].depth);
        try testing.expectEqualStrings("a.skry", t.rows.items[4].name());
        const types: Row = .{ .path = "types", .folder = true, .depth = 0 };
        try folded.put(testing.allocator, types.key(), {});
        try t.build(&paths, &.{}, &folded);
        try expect(&t, &.{ "scripts/", "scripts/laps.lua", "types/", "list.json" });
    }

    test "a file's tweaks are in it, and go as it or the group they're in is folded" {
        var t: Tree = .{ .a = testing.allocator };
        defer t.deinit();
        var folded: Folded = .empty;
        defer folded.deinit(testing.allocator);
        const a = "a.wrs";
        const tweaks = [_]W.TweakInfo{ info(a, "a.wrs/Fun", ""), info("b.wrs", "b.wrs/X", ""), info(a, "a.wrs/Fun/More", "a.wrs/Fun"), info(a, "a.wrs/Fun/More/Deep", "a.wrs/Fun/More"), info(a, "a.wrs/Last", "") };
        var paths = [_][]const u8{ "b.wrs", a };
        try t.build(&paths, &tweaks, &folded);
        const ids = [_][]const u8{ "", "a.wrs/Fun", "a.wrs/Fun/More", "a.wrs/Fun/More/Deep", "a.wrs/Last", "", "b.wrs/X" };
        for (ids, [_]u32{ 0, 1, 2, 3, 1, 0, 1 }, [_]bool{ true, true, true, false, false, true, false }, t.rows.items) |id, depth, folds, row| {
            try testing.expectEqualStrings(id, if (row.tweak) |x| x.id.slice() else "");
            try testing.expectEqual(depth, row.depth);
            try testing.expectEqual(folds, row.folds);
        }
        try folded.put(testing.allocator, tweakKey(a, "a.wrs/Fun"), {});
        try folded.put(testing.allocator, pathKey("b.wrs", false), {});
        try t.build(&paths, &tweaks, &folded);
        try testing.expectEqual(4, t.rows.items.len);
        try testing.expect(t.rows.items[1].folds and t.rows.items[3].folds);
    }

    test "a group in two files is in each, with what that has of it" {
        var t: Tree = .{ .a = testing.allocator };
        defer t.deinit();
        var folded: Folded = .empty;
        defer folded.deinit(testing.allocator);
        const a = "a.wrs";
        const b = "b.wrs";
        var both = info(a, "/Fun", "");
        both.places = .from(&[_]W.TweakPlace{ .{ .file = .from(a), .line = 1 }, .{ .file = .from(b), .line = 4 } });
        // The last one is in a group that isn't in its file
        const tweaks = [_]W.TweakInfo{ info(a, "/Top", ""), both, info(a, "a.wrs/Fun/X", "/Fun"), info(b, "b.wrs/Fun/Y", "/Fun"), info(b, "/Top/In", "/Top") };
        var paths = [_][]const u8{ a, b };
        for ([_][]const []const u8{
            &.{ "", "/Top", "/Fun", "a.wrs/Fun/X", "", "/Fun", "b.wrs/Fun/Y", "/Top/In" },
            &.{ "", "/Top", "/Fun", "a.wrs/Fun/X", "", "/Fun", "/Top/In" },
        }) |ids| {
            try t.build(&paths, &tweaks, &folded);
            try testing.expectEqual(ids.len, t.rows.items.len);
            for (ids, t.rows.items) |id, row| try testing.expectEqualStrings(id, if (row.tweak) |x| x.id.slice() else "");
            try testing.expectEqual(1, t.rows.items[t.rows.items.len - 1].depth);
            try folded.put(testing.allocator, tweakKey(b, "/Fun"), {});
        }
    }

    fn info(comptime file: []const u8, id: []const u8, parent: []const u8) W.TweakInfo {
        const places = comptime [_]W.TweakPlace{.{ .file = .from(file), .line = 1 }};
        return .{ .id = .from(id), .parent = .from(parent), .kind = .group, .title = .empty, .help = .empty, .plugin = .empty, .pluginTitle = .empty, .places = .from(&places), .key = .none, .isDefaultKey = true, .on = false, .isPartOn = false, .state = .off, .problem = .empty, .values = .empty };
    }

    fn expect(t: *const Tree, all: []const []const u8) !void {
        try testing.expectEqual(all.len, t.rows.items.len);
        for (all, t.rows.items) |want, row| {
            try testing.expectEqual(row.folder, std.mem.endsWith(u8, want, "/"));
            try testing.expectEqualStrings(std.mem.trimEnd(u8, want, "/"), row.path);
        }
    }
};

test {
    _ = tests;
}
