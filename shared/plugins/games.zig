//! Reads `targets` from `.skry`: the games and their `Wraith.Exes`, `GameId` or `Engine`. Only parsed, so files with errors work.

const std = @import("std");
const lang = @import("skry_lang");
const W = @import("wraith").Wraith;
const features = @import("features.zig");
const Ast = lang.Ast;
const Allocator = std.mem.Allocator;

/// A family: games sharing types, at places of their own.
pub const Set = struct {
    name: []const u8,
    tags: []const Tag,
};

pub const Tag = struct {
    name: []const u8,
    platforms: lang.Unit.Platforms,

    /// What the game runs as, like `game.exe`.
    exes: []const []const u8 = &.{},

    /// Store ids, like `steam-1245620`.
    ids: []const []const u8 = &.{},

    /// Every game using this engine.
    engine: ?W.GameEngine = null,
    listed: features.Listed = .{},

    /// The most certain source it gives, or null if it doesn't say.
    pub fn by(t: Tag) ?By {
        return if (t.exes.len > 0) .exe else if (t.ids.len > 0) .id else if (t.engine != null) .engine else null;
    }

    /// Only by the surest, as a game's exes can be tags of their own that share its id.
    pub fn is(t: Tag, here: Here) bool {
        switch (t.by() orelse return false) {
            .exe => for (t.exes) |x| if (std.ascii.eqlIgnoreCase(x, here.exe)) return true,
            .id => for (t.ids) |x| for (here.ids) |id| if (std.ascii.eqlIgnoreCase(x, id)) return true,
            .engine => return t.engine == here.engine,
        }
        return false;
    }
};

/// The surest first.
pub const By = enum { exe, id, engine };

/// The running game.
pub const Here = struct {
    /// Like `game.exe`.
    exe: []const u8 = "",
    ids: []const []const u8 = &.{},
    engine: ?W.GameEngine = null,
};

/// The games `source` declares, in `a`, an arena. None if it doesn't parse.
pub fn in(a: Allocator, source: []const u8) error{OutOfMemory}![]const Set {
    return named(a, source, .{});
}

/// As `in`, with their features' names in full by `names`.
pub fn named(a: Allocator, source: []const u8, names: features.Names) error{OutOfMemory}![]const Set {
    if (std.mem.indexOf(u8, source, "targets") == null) return &.{};
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const ast = lang.parse(arena.allocator(), source, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var out: std.ArrayList(Set) = .empty;
    try collect(a, ast.items, names, &out);
    return out.items;
}

fn collect(a: Allocator, items: []const Ast.Item, names: features.Names, out: *std.ArrayList(Set)) error{OutOfMemory}!void {
    for (items) |item| switch (item.kind) {
        .namespace => |n| try collect(a, n.items orelse continue, names, out),
        .targets => |t| {
            const tags = try a.alloc(Tag, t.tags.len);
            for (t.tags, tags) |from, *to| to.* = .{ .name = try a.dupe(u8, from.name), .platforms = platformsOf(from), .exes = try textsOf(a, from.attributes, "Exes"), .ids = try textsOf(a, from.attributes, "GameId"), .engine = engineOf(from.attributes), .listed = try .in(a, from.attributes, names) };
            try out.append(a, .{ .name = try a.dupe(u8, t.name), .tags = tags });
        },
        else => {},
    };
}

fn platformsOf(tag: Ast.Targets.Tag) lang.Unit.Platforms {
    if (tag.platforms.len == 0) return .full;
    var out: lang.Unit.Platforms = .empty;
    for (tag.platforms) |p| out.setUnion(lang.platformsNamed(p.name) orelse continue);
    return out;
}

fn engineOf(attributes: []const Ast.Attribute) ?W.GameEngine {
    for (attributes) |x| {
        const args = x.args orelse continue;
        if (!std.mem.eql(u8, x.name[x.name.len - 1], "Engine") or args.len != 1 or args[0].value.kind != .path) continue;
        const path = args[0].value.kind.path;
        return std.meta.stringToEnum(W.GameEngine, path[path.len - 1]);
    }
    return null;
}

/// What the attribute called `name` lists, one or more.
fn textsOf(a: Allocator, attributes: []const Ast.Attribute, name: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (attributes) |x| {
        if (!std.mem.eql(u8, x.name[x.name.len - 1], name)) continue;
        for (x.args orelse continue) |arg| switch (arg.value.kind) {
            .string => |s| try out.append(a, try lang.lex.unescaped(a, s)),
            .literal => |list| for (list) |one| if (one.value.kind == .string) try out.append(a, try lang.lex.unescaped(a, one.value.kind.string)),
            else => {},
        };
    }
    return out.items;
}

/// `source` with its `targets` blanked out, so positions stay the same.
pub fn without(a: Allocator, source: []const u8) error{OutOfMemory}![]const u8 {
    const out = try a.dupe(u8, source);
    const ast = lang.parse(a, source, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else out;
    blank(out, ast.items);
    return out;
}

fn blank(text: []u8, items: []const Ast.Item) void {
    for (items) |item| switch (item.kind) {
        .namespace => |n| blank(text, n.items orelse continue),
        .targets => for (text[item.at..item.end]) |*c| {
            if (c.* != '\n') c.* = ' ';
        },
        else => {},
    };
}

const testing = std.testing;

test "families in a file, with what else is in it unknown, and none in one that's wrong" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\namespace Trails {
        \\    targets Trails { [Exes("kai.exe")] Kai: x64, [Wraith.Exes({ "a.exe", "b.exe" })] Cs2: { windows-x86, linux-x64 }, Any }
        \\    static s: Unknown;
        \\}
    ;
    const sets = try in(a, source);
    try testing.expectEqual(1, sets.len);
    const tags = sets[0].tags;
    try testing.expectEqualStrings("Kai", tags[0].name);
    try testing.expect(tags[0].is(.{ .exe = "KAI.exe" }) and !tags[0].is(.{ .exe = "a.exe" }));
    try testing.expect(tags[0].platforms.contains(.windows_x64) and !tags[0].platforms.contains(.windows_x86));
    try testing.expect(tags[1].is(.{ .exe = "b.exe" }) and tags[1].platforms.contains(.windows_x86));
    try testing.expectEqual(0, tags[2].exes.len);
    try testing.expectEqual(0, (try in(a, "targets Trails { Kai")).len);
    const rest = try without(a, source);
    try testing.expectEqual(source.len, rest.len);
    try testing.expectEqual(0, (try in(a, rest)).len);
    try testing.expect(std.mem.indexOf(u8, rest, "static s: Unknown;") != null);
}

test "a tag's game, by its exe, else its id, else its engine" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tags = (try in(arena.allocator(),
        \\targets G {
        \\    [GameId("steam-1"), Exes("a.exe")] Exe,
        \\    [Wraith.GameId({ "steam-1", "gog-2" })] Id,
        \\    [Engine(unity), Without(A.B)] Made,
        \\    [Engine(nothing)] Unknown,
        \\}
    ))[0].tags;
    const here: Here = .{ .exe = "b.exe", .ids = &.{ "steam-1", "x" }, .engine = .unity };
    try testing.expect(!tags[0].is(here) and tags[0].is(.{ .exe = "a.exe" }));
    try testing.expect(tags[1].is(here) and !tags[1].is(.{ .ids = &.{"steam-2"} }));
    try testing.expect(tags[2].is(here) and !tags[2].is(.{ .engine = .unreal }) and !tags[2].is(.{}));
    try testing.expectEqualStrings("A.B", tags[2].listed.without[0]);
    try testing.expect(tags[3].by() == null and !tags[3].is(.{}));
}
