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

/// Whether the catalog has a newer version than the one installed.
pub fn hasUpdate(l: *const W.PluginListing) bool {
    if (l.builtin or l.byHand) return false;
    const have = l.installed.optional() orelse return false;
    const now = std.SemanticVersion.parse(have) catch return !std.mem.eql(u8, have, l.manifest.plugin.version.slice());
    const next = std.SemanticVersion.parse(l.manifest.plugin.version.slice()) catch return false;
    return next.order(now) == .gt;
}

/// Where a plugin's listed: essentials first, those others need last.
pub fn rank(essential: bool, needed_by: usize) u2 {
    return if (essential) 0 else if (needed_by > 0) 2 else 1;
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

const testing = std.testing;

test "essentials are first, and what others need last" {
    try testing.expect(rank(true, 3) < rank(false, 0) and rank(false, 0) < rank(false, 1));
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
