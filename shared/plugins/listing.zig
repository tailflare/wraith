//! How plugins are listed, in the overlay and the launcher.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const String = wraith.skry.String;

const Allocator = std.mem.Allocator;

pub fn find(all: []const W.PluginListing, id: []const u8) ?*const W.PluginListing {
    for (all) |*l| if (std.mem.eql(u8, l.id.slice(), id)) return l;
    return null;
}

/// Its title, or `id` if it isn't in `all`.
pub fn titleOf(all: []const W.PluginListing, id: []const u8) []const u8 {
    return if (find(all, id)) |l| l.manifest.plugin.title.slice() else id;
}

/// The one of `all`, a game's, that runs in place of `l`.
pub fn standIn(all: []const W.PluginListing, l: *const W.PluginListing) ?*const W.PluginListing {
    const id = l.id.slice();
    for (all) |*by| {
        if (by.off or by.disabled.optional() != null or by.otherLevel.get() != null or !(by.essential or by.installed.optional() != null)) continue;
        if (supersedes(by, id) and !supersedes(l, by.id.slice())) return by;
    }
    return null;
}

/// Why no game loads its installed version, if it's for another Wraith.
pub fn otherWraith(l: *const W.PluginListing) ?[]const u8 {
    const level = l.otherLevel.get() orelse return null;
    if (level > W.api_level) return "It needs a newer Wraith, so games don't load it.";
    return if (hasUpdate(l)) "For an older Wraith, so games don't load it till it's updated." else "For an older Wraith, so games don't load it.";
}

fn supersedes(l: *const W.PluginListing, id: []const u8) bool {
    return for (l.manifest.plugin.supersedes.slice()) |x| {
        if (std.mem.eql(u8, x.slice(), id)) break true;
    } else false;
}

/// Whether the catalog has a newer version than the one installed.
pub fn hasUpdate(l: *const W.PluginListing) bool {
    if (l.builtin or l.byHand) return false;
    const have = l.installed.optional() orelse return false;
    const now = std.SemanticVersion.parse(have) catch return !std.mem.eql(u8, have, l.manifest.plugin.version.slice());
    const next = std.SemanticVersion.parse(l.manifest.plugin.version.slice()) catch return false;
    return next.order(now) == .gt;
}

/// Where a plugin's listed, the first lowest.
pub const Rank = enum {
    essential,

    /// Featured, for some games or engines.
    featured,

    /// Featured, for every game.
    featured_any,

    some,
    any,
    library,
};

pub fn rankOf(l: *const W.PluginListing) Rank {
    if (l.manifest.plugin.library) return .library;
    if (l.essential) return .essential;
    const is_any = l.manifest.games.len == 0;
    for (l.tags.slice()) |t| if (std.mem.eql(u8, t.id.slice(), "featured")) return if (is_any) .featured_any else .featured;
    return if (is_any) .any else .some;
}

/// Whether `x` goes before `y`. Built-ins go last.
pub fn isBefore(_: void, x: W.PluginListing, y: W.PluginListing) bool {
    if (x.builtin != y.builtin) return y.builtin;
    return @backingInt(rankOf(&x)) < @backingInt(rankOf(&y));
}

/// `rankOf` the one called `id`. One that isn't listed, like a dev build, is for some games.
pub fn rankIn(all: []const W.PluginListing, id: []const u8) u8 {
    return @backingInt(if (find(all, id)) |l| rankOf(l) else Rank.some);
}

pub fn toneOf(t: W.TagTone) Ui.Tone {
    return switch (t) {
        .main => .main,
        .second => .second,
        .warning => .warning,
        .danger => .danger,
        else => .plain,
    };
}

/// Like "A, B and C".
pub fn joined(a: Allocator, names: []const []const u8) error{OutOfMemory}![]const u8 {
    if (names.len < 2) return if (names.len == 0) "" else names[0];
    return std.fmt.allocPrint(a, "{s} and {s}", .{ try std.mem.join(a, ", ", names[0 .. names.len - 1]), names[names.len - 1] });
}

/// What uninstalling `title` takes along, like "Granblue Relink relies on Granite and won't start without it, so it's uninstalled too."
pub fn takesAlong(a: Allocator, all: []const W.PluginListing, title: []const u8, needed_by: []const String) error{OutOfMemory}![]const u8 {
    const names = try a.alloc([]const u8, needed_by.len);
    for (needed_by, names) |id, *name| name.* = titleOf(all, id.slice());
    const one = names.len == 1;
    return std.fmt.allocPrint(a, "{s} {s} on {s} and won't start without it, so {s} uninstalled too.", .{ try joined(a, names), if (one) "relies" else "rely", title, if (one) "it's" else "they're" });
}

const tests = struct {
    const testing = std.testing;

    test "essentials are first, then featured, each for some games before every one, then libraries and built-ins" {
        const Made = struct {
            var games = [_]W.PluginGame{undefined};
            var featured = [_]W.PluginTag{.{ .id = .from("featured"), .title = .from("Featured"), .tone = .main }};

            fn of(id: []const u8, how: struct { essential: bool = false, featured: bool = false, any: bool = false, library: bool = false, builtin: bool = false }) W.PluginListing {
                var l: W.PluginListing = undefined;
                l.id = .from(id);
                l.essential = how.essential;
                l.builtin = how.builtin;
                l.tags = if (how.featured) .from(&featured) else .empty;
                l.manifest.games = if (how.any) .empty else .from(&games);
                l.manifest.plugin.library = how.library;
                return l;
            }
        };
        var all = [_]W.PluginListing{
            Made.of("shell", .{ .any = true, .builtin = true }),
            Made.of("library", .{ .any = true, .library = true, .featured = true }),
            Made.of("any", .{ .any = true }),
            Made.of("some", .{}),
            Made.of("featured_any", .{ .any = true, .featured = true }),
            Made.of("featured", .{ .featured = true }),
            Made.of("essential", .{ .essential = true, .featured = true }),
        };
        std.mem.sort(W.PluginListing, &all, {}, isBefore);
        for (all, [_][]const u8{ "essential", "featured", "featured_any", "some", "any", "library", "shell" }) |l, id| try testing.expectEqualStrings(id, l.id.slice());
        try testing.expectEqual(@backingInt(Rank.some), rankIn(&all, "missing"));
    }

    test "what goes along is said by name" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expectEqualStrings("", try joined(a, &.{}));
        try testing.expectEqualStrings("A, B and C", try joined(a, &.{ "A", "B", "C" }));
        try testing.expectEqualStrings("one relies on Granite and won't start without it, so it's uninstalled too.", try takesAlong(a, &.{}, "Granite", &.{.from("one")}));
        try testing.expectEqualStrings("one and two rely on Granite and won't start without it, so they're uninstalled too.", try takesAlong(a, &.{}, "Granite", &.{ .from("one"), .from("two") }));
    }
};

test {
    _ = tests;
}
