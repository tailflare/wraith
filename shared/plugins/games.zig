//! Reads `targets` from `.skry`: the games and their `Wraith.Exes`, `GameId` or `Engine`. Only parsed, so files with errors work.

const std = @import("std");
const lang = @import("skry_lang");
const W = @import("wraith").Wraith;
const Ast = lang.Ast;
const Allocator = std.mem.Allocator;

/// A family: games sharing types, each with other addresses.
pub const Set = struct {
    name: []const u8,
    tags: []const Tag,
};

pub const Tag = struct {
    name: []const u8,
    platforms: lang.Unit.Platforms,

    /// The tag before it that it's built on.
    base: ?u32 = null,

    /// What the game runs as, like `game.exe`.
    exes: []const []const u8 = &.{},

    /// Store ids, like `steam.1245620`.
    ids: []const []const u8 = &.{},

    /// Its game's engine, like `unity`. With no game, every game on it.
    engine: ?[]const u8 = null,

    /// What its `Depends` lists, for this game only.
    depends: []const W.Dependency = &.{},

    /// What its `Features` and `Without` list, for this game only.
    features: []const []const u8 = &.{},
    without: []const []const u8 = &.{},

    /// What its `Packed` says, if it is, like `auto` or `a.dll!B`.
    packed_until: ?[]const u8 = null,

    start_with_proxy: bool = false,

    /// Whether it names nothing to tell its game by.
    pub fn namesNothing(t: Tag) bool {
        return t.exes.len == 0 and t.ids.len == 0 and t.engine == null;
    }

    /// Whether it's for every game using its engine.
    pub fn forEngine(t: Tag) bool {
        return t.engine != null and t.exes.len == 0 and t.ids.len == 0;
    }

    /// How it matches the game at `here`. A store id is what counts. An exe tells apart tags that share an id, and matches by itself only a copy no id matches.
    pub fn match(t: Tag, here: Here) ?Match {
        const exe = here.exe.len > 0 and for (t.exes) |x| {
            if (std.ascii.eqlIgnoreCase(x, here.exe)) break true;
        } else false;
        for (t.ids) |x| for (here.ids) |id| if (std.ascii.eqlIgnoreCase(x, id)) return if (exe) .id_and_exe else .id;
        if (exe) return .exe;
        if (!t.forEngine()) return null;
        return if (std.ascii.eqlIgnoreCase(t.engine.?, here.engine orelse return null)) .engine else null;
    }

    pub fn is(t: Tag, here: Here) bool {
        return t.match(here) != null;
    }
};

/// Whether a plugin declaring `sets` is for the game at `here`. One declaring none is for every game.
pub fn fits(sets: []const Set, here: Here) bool {
    if (sets.len == 0) return true;
    for (sets) |set| for (set.tags) |t| if (t.is(here)) return true;
    return false;
}

/// How a tag matches a game, the best first.
pub const Match = enum { id_and_exe, id, exe, engine };

/// The running game.
pub const Here = struct {
    /// Like `game.exe`.
    exe: []const u8 = "",

    ids: []const []const u8 = &.{},
    engine: ?[]const u8 = null,
};

/// The engine a tag naming the game at `here` says it uses.
pub fn statedEngine(tags: []const Tag, here: Here) ?[]const u8 {
    for (tags) |t| if (t.engine != null and !t.forEngine() and t.match(here) != null) return t.engine;
    return null;
}

/// The games `source` declares, in `a`, an arena. None if it doesn't parse. `temp` is for parsing.
pub fn in(a: Allocator, temp: Allocator, source: []const u8) error{OutOfMemory}![]const Set {
    if (std.mem.indexOf(u8, source, "targets") == null) return &.{};
    var arena: std.heap.ArenaAllocator = .init(temp);
    defer arena.deinit();
    const ast = lang.parse(arena.allocator(), source, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var out: std.ArrayList(Set) = .empty;
    try collect(a, ast.items, &out);
    return out.items;
}

fn collect(a: Allocator, items: []const Ast.Item, out: *std.ArrayList(Set)) error{OutOfMemory}!void {
    for (items) |item| switch (item.kind) {
        .namespace => |n| try collect(a, n.items orelse continue, out),
        .targets => |t| {
            const tags = try a.alloc(Tag, t.tags.len);
            for (t.tags, tags) |from, *to| {
                const attributes = try std.mem.concat(a, Ast.Attribute, &.{ from.attributes, from.inherited });
                defer a.free(attributes);
                to.* = .{ .name = try a.dupe(u8, from.name), .platforms = platformsOf(from), .base = from.base, .exes = try textsOf(a, attributes, "Exes"), .ids = try textsOf(a, attributes, "GameId"), .engine = try engineOf(a, attributes), .depends = try dependsIn(a, attributes), .features = try textsOf(a, attributes, "Features"), .without = try textsOf(a, attributes, "Without"), .packed_until = try packedIn(a, attributes), .start_with_proxy = says(attributes, "StartWithProxy") };
            }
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

/// `Engine(unity)` as `unity`, and `Engine({ custom: "FDK" })` as `FDK`.
fn engineOf(a: Allocator, attributes: []const Ast.Attribute) error{OutOfMemory}!?[]const u8 {
    for (attributes) |x| {
        const args = x.args orelse continue;
        if (!std.mem.eql(u8, x.name[x.name.len - 1], "Engine") or args.len != 1) continue;
        switch (args[0].value.kind) {
            .path => |path| {
                const e = std.meta.stringToEnum(W.GameEngineKind, path[path.len - 1]) orelse return null;
                return if (e == .custom) null else @tagName(e);
            },
            .literal => |list| {
                if (list.len != 1 or list[0].value.kind != .string) return null;
                const key = list[0].key orelse return null;
                if (!std.mem.eql(u8, key[0].name, "custom")) return null;
                const name = try lang.lex.unescaped(a, list[0].value.kind.string);
                return if (name.len > 0) name else null;
            },
            else => return null,
        }
    }
    return null;
}

/// `Depends("example.tools@1.0")` as `example.tools`, 1.0 or newer.
fn dependsIn(a: Allocator, attributes: []const Ast.Attribute) error{OutOfMemory}![]const W.Dependency {
    const all = try textsOf(a, attributes, "Depends");
    const out = try a.alloc(W.Dependency, all.len);
    for (all, out) |text, *to| {
        const at = std.mem.findScalar(u8, text, '@');
        to.* = .{ .id = .from(text[0 .. at orelse text.len]), .min = .from(if (at) |i| text[i + 1 ..] else null) };
    }
    return out;
}

/// `d` as `Depends` has it.
pub fn dependencyText(a: Allocator, d: W.Dependency) error{OutOfMemory}![]const u8 {
    return if (d.min.optional()) |min| std.mem.concat(a, u8, &.{ d.id.slice(), "@", min }) else a.dupe(u8, d.id.slice());
}

/// `Packed` as `auto`, `Packed(steam)` as `steam`, and `Packed({ call: "a.dll!B" })` as `a.dll!B`.
fn says(attributes: []const Ast.Attribute, name: []const u8) bool {
    for (attributes) |x| if (std.mem.eql(u8, x.name[x.name.len - 1], name)) return true;
    return false;
}

fn packedIn(a: Allocator, attributes: []const Ast.Attribute) error{OutOfMemory}!?[]const u8 {
    for (attributes) |x| {
        if (!std.mem.eql(u8, x.name[x.name.len - 1], "Packed")) continue;
        const args = x.args orelse return "auto";
        if (args.len != 1) return "auto";
        switch (args[0].value.kind) {
            .path => |path| return try a.dupe(u8, path[path.len - 1]),
            .literal => |list| if (list.len == 1 and list[0].value.kind == .string) return try lang.lex.unescaped(a, list[0].value.kind.string),
            else => {},
        }
        return "auto";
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

const tests = struct {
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
        const sets = try in(a, testing.allocator, source);
        try testing.expectEqual(1, sets.len);
        const tags = sets[0].tags;
        try testing.expectEqualStrings("Kai", tags[0].name);
        try testing.expect(tags[0].is(.{ .exe = "KAI.exe" }) and !tags[0].is(.{ .exe = "a.exe" }));
        try testing.expect(tags[0].platforms.contains(.windows_x64) and !tags[0].platforms.contains(.windows_x86));
        try testing.expect(tags[1].is(.{ .exe = "b.exe" }) and tags[1].platforms.contains(.windows_x86));
        try testing.expectEqual(0, tags[2].exes.len);
        try testing.expectEqual(0, (try in(a, testing.allocator, "targets Trails { Kai")).len);
        const rest = try without(a, source);
        try testing.expectEqual(source.len, rest.len);
        try testing.expectEqual(0, (try in(a, testing.allocator, rest)).len);
        try testing.expect(std.mem.indexOf(u8, rest, "static s: Unknown;") != null);
    }

    test "a tag built on another has what it doesn't say itself" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const tags = (try in(arena.allocator(), testing.allocator, "targets G { [Packed, StartWithProxy, GameId(\"steam.1\"), Exes(\"a.exe\")] One: x64, [Exes(\"b.exe\")] Other: One, Last, [Packed(steam)] Steams, [Packed({ call: \"a.dll!B\" })] Calls }"))[0].tags;
        for (tags, [_]?[]const u8{ "auto", "auto", null, "steam", "a.dll!B" }) |t, want| try testing.expectEqualDeep(want, t.packed_until);
        try testing.expect(tags[0].start_with_proxy and tags[1].start_with_proxy and !tags[2].start_with_proxy);
        try testing.expectEqual(0, tags[1].base.?);
        try testing.expectEqual(.id_and_exe, tags[1].match(.{ .exe = "b.exe", .ids = &.{"steam.1"} }).?);
        try testing.expectEqual(.id, tags[0].match(.{ .exe = "b.exe", .ids = &.{"steam.1"} }).?);
        try testing.expect(tags[1].platforms.contains(.windows_x64) and !tags[1].platforms.contains(.windows_x86));
    }

    test "a tag's game, by its id, else its exe, else its engine" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const tags = (try in(arena.allocator(), testing.allocator,
            \\targets G {
            \\    [GameId("steam.1"), Exes("a.exe")] Exe,
            \\    [Wraith.GameId({ "steam.1", "gog.2" })] Id,
            \\    [Engine(unity), Without("example.b"), Depends({ "unity@1.0", "granite" })] Made,
            \\    [Engine(nothing)] Unknown,
            \\    [Engine({ custom: "FDK" })] Fdk,
            \\    [GameId("steam.3"), Engine({ custom: "FDK" })] Kai,
            \\}
        ))[0].tags;
        const here: Here = .{ .exe = "b.exe", .ids = &.{ "steam.1", "x" }, .engine = "unity" };
        try testing.expectEqual(.id, tags[0].match(here));
        try testing.expectEqual(.id_and_exe, tags[0].match(.{ .exe = "A.exe", .ids = &.{"steam.1"} }));
        try testing.expectEqual(.exe, tags[0].match(.{ .exe = "a.exe", .ids = &.{"steam.2"} }));
        try testing.expectEqual(null, tags[0].match(.{ .exe = "b.exe", .ids = &.{"steam.2"} }));
        try testing.expectEqual(.id, tags[1].match(here));
        try testing.expect(!tags[1].is(.{ .ids = &.{"steam.2"} }));
        try testing.expectEqual(.engine, tags[2].match(here));
        try testing.expect(!tags[2].is(.{ .engine = "unreal" }) and !tags[2].is(.{}));
        try testing.expectEqualStrings("example.b", tags[2].without[0]);
        try testing.expectEqual(2, tags[2].depends.len);
        try testing.expectEqualStrings("unity", tags[2].depends[0].id.slice());
        try testing.expectEqualStrings("unity@1.0", try dependencyText(arena.allocator(), tags[2].depends[0]));
        try testing.expectEqualStrings("granite", try dependencyText(arena.allocator(), tags[2].depends[1]));
        try testing.expect(tags[3].namesNothing() and !tags[3].is(.{}));
        // A tag with no game matches every game on its engine
        try testing.expectEqualStrings("FDK", statedEngine(tags, .{ .ids = &.{"steam.3"} }).?);
        try testing.expectEqual(null, statedEngine(tags, .{ .ids = &.{"steam.1"} }));
        try testing.expectEqual(.engine, tags[4].match(.{ .engine = "fdk" }));
        try testing.expectEqual(null, tags[5].match(.{ .ids = &.{"steam.4"}, .engine = "FDK" }));
    }
};

test {
    _ = tests;
}
