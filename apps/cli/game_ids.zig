//! `wraith update-game-ids`: gives each tag in a `plugin.skry` every id the site has for its games.

const std = @import("std");
const lang = @import("skry_lang");
const core = @import("shared_core");
const catalog = @import("shared_catalog");
const plugins = @import("shared_plugins");
const installing = @import("shared_install");
const stores = @import("shared_games").stores;
const Sdk = @import("sdk.zig");
const Ast = lang.Ast;
const Allocator = std.mem.Allocator;

/// Updates each plugin in the folder given, or the current one. False if any failed.
pub fn run(s: Sdk, args: []const []const u8) !bool {
    if (args.len > 1 or (args.len == 1 and std.mem.startsWith(u8, args[0], "-"))) return error.Usage;
    const given = if (args.len == 1) args[0] else ".";
    const folder = std.Io.Dir.cwd().realPathFileAlloc(s.io, given, s.a) catch |err| {
        try s.wrong.print("{s} can't be read: {t}\n", .{ given, err });
        return false;
    };
    const found = try s.projectsIn(folder);
    if (found.len == 0) {
        try s.wrong.print("{s} has no " ++ plugins.file_name ++ ", nor any folder in it\n", .{folder});
        return false;
    }
    const roots = try core.Roots.ofUser(s.a);
    var why: installing.Why = .{ .a = s.a };
    const c = catalog.get(s.a, s.api, s.io, .{}, try roots.catalog(s.a), &why) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try s.wrong.print("The site's games can't be read: {s}\n", .{why.text});
        return false;
    };
    if (c.offline) |reason| try s.wrong.print("Using the games saved last, as {s}\n", .{reason});
    var good = true;
    for (found) |f| {
        const path = try std.fs.path.join(s.a, &.{ f.folder, plugins.file_name });
        const source = try std.Io.Dir.cwd().readFileAlloc(s.io, path, s.a, .unlimited);
        const ast = lang.parse(s.a, source, null) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try s.wrong.print("{s} can't be parsed\n", .{path});
            good = false;
            continue;
        };
        var edits: std.ArrayList(Edit) = .empty;
        try collect(s.a, source, ast.items, c.games, &edits);
        if (edits.items.len == 0) {
            try s.out.print("{s} has them all\n", .{path});
            continue;
        }
        try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = try applied(s.a, source, edits.items) });
        try s.out.print("{s}\n", .{path});
        for (edits.items) |e| try s.out.print("  {s}: {s}\n", .{ e.tag, e.text });
    }
    return good;
}

/// New text for a tag's `GameId`, from `at` to `end`.
const Edit = struct { tag: []const u8, at: u32, end: u32, text: []const u8 };

fn collect(a: Allocator, source: []const u8, items: []const Ast.Item, index: []const u8, out: *std.ArrayList(Edit)) error{OutOfMemory}!void {
    for (items) |item| switch (item.kind) {
        .namespace => |n| try collect(a, source, n.items orelse continue, index, out),
        .targets => |t| for (t.tags) |tag| for (tag.attributes) |x| {
            if (!std.mem.eql(u8, x.name[x.name.len - 1], "GameId")) continue;
            const listed = try textsIn(a, x) orelse continue;
            const ids = try stores.catalog.allIds(a, index, listed);
            if (same(listed, ids)) continue;
            // As it's written, up to its arguments
            const name = source[x.at..x.end];
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(a, name[0 .. (std.mem.findScalar(u8, name, '(') orelse continue) + 1]);
            for (ids, 0..) |id, i| try text.print(a, "{s}\"{f}\"", .{ if (i > 0) ", " else "", std.zig.fmtString(id) });
            try text.append(a, ')');
            try out.append(a, .{ .tag = tag.name, .at = x.at, .end = x.end, .text = text.items });
        },
        else => {},
    };
}

/// The ids `x` lists, or null if any isn't text.
fn textsIn(a: Allocator, x: Ast.Attribute) error{OutOfMemory}!?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (x.args orelse return null) |arg| switch (arg.value.kind) {
        .string => |s| try out.append(a, try lang.lex.unescaped(a, s)),
        .literal => |list| for (list) |one| {
            if (one.value.kind != .string) return null;
            try out.append(a, try lang.lex.unescaped(a, one.value.kind.string));
        },
        else => return null,
    };
    return out.items;
}

fn same(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |one, other| if (!std.mem.eql(u8, one, other)) return false;
    return true;
}

fn applied(a: Allocator, source: []const u8, edits: []const Edit) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (edits) |e| {
        try out.appendSlice(a, source[at..e.at]);
        try out.appendSlice(a, e.text);
        at = e.end;
    }
    try out.appendSlice(a, source[at..]);
    return out.items;
}

const tests = struct {
    const testing = std.testing;

    test "a tag gets every id of its games, slugs first, and nothing else changes" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const index =
            \\{"games":{"kai":{},"far":{}},"ids":{"kai":"kai","old-kai":"kai","steam.1":"kai","gog.7":"kai","epic.ab":"kai","far":"far","steam.2":"far"}}
        ;
        const source =
            \\namespace Tools {
            \\    targets Games {
            \\        // The first
            \\        [Engine({ custom: "fdk" }), GameId("steam.1"), Exes("kai.exe")]
            \\        Kai: windows-x64,
            \\        [Wraith.GameId({ "steam.99", "old-kai", "steam.2" })] Both,
            \\        [GameId("steam.99")] Unknown,
            \\        [GameId("far", "steam.2")] Done,
            \\    }
            \\}
        ;
        const wanted =
            \\namespace Tools {
            \\    targets Games {
            \\        // The first
            \\        [Engine({ custom: "fdk" }), GameId("kai", "epic.ab", "gog.7", "steam.1"), Exes("kai.exe")]
            \\        Kai: windows-x64,
            \\        [Wraith.GameId("far", "kai", "epic.ab", "gog.7", "steam.1", "steam.2", "steam.99")] Both,
            \\        [GameId("steam.99")] Unknown,
            \\        [GameId("far", "steam.2")] Done,
            \\    }
            \\}
        ;
        var edits: std.ArrayList(Edit) = .empty;
        try collect(a, source, (try lang.parse(a, source, null)).items, index, &edits);
        try testing.expectEqualStrings(wanted, try applied(a, source, edits.items));

        // Again changes nothing
        var more: std.ArrayList(Edit) = .empty;
        try collect(a, wanted, (try lang.parse(a, wanted, null)).items, index, &more);
        try testing.expectEqual(0, more.items.len);
    }
};

test {
    _ = tests;
}
