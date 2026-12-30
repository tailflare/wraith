//! The project's `plugin.skry`. Changes keep the rest of the text as it is. Created when first needed.

const std = @import("std");
const builtin = @import("builtin");
const lang = @import("skry_lang");
const folders = @import("shared_plugins");
const Api = @import("shared_units");
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const Project = @import("Project.zig");
const Text = @import("Syntax.zig").Text;

const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, NotAPlugin };

/// Null without a `plugin.skry`. All of it's `a`'s, for an arena.
pub fn read(a: Allocator, api: *const Api, project: *Project) error{OutOfMemory}!?folders.Read {
    const text = project.read(a, folders.file_name) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return try folders.parse(a, a, api, text);
}

pub const Change = union(enum) {
    /// All but its namespace.
    plugin: *const W.Plugin,

    /// The namespace of its plugin.
    name: []const u8,

    /// The games it's for.
    games: []const W.PluginGame,
};

/// Problems are written to `why`, with `a`, an arena. `exe` is the game's exe name. Changes nothing if it'd be wrong after.
pub fn change(a: Allocator, api: *const Api, project: *Project, exe: []const u8, to: Change, why: *[]const u8) Error!void {
    const was = project.read(a, folders.file_name) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else try begin(a, project.title orelse std.fs.path.stem(exe), exe);
    const text = switch (to) {
        .plugin => |x| try saying(a, api, was, x, why),
        .name => |x| try renamed(a, was, x, why),
        .games => |x| try aimed(a, was, x, why),
    };
    _ = try valid(a, api, text, why);
    project.write(folders.file_name, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else unreachable;
}

fn valid(a: Allocator, api: *const Api, text: []const u8, why: *[]const u8) Error!folders.Definition {
    switch (try folders.parse(a, a, api, text)) {
        .ok => |d| return d,
        .bad => |p| {
            why.* = try std.fmt.allocPrint(a, "{f}", .{p});
            return error.NotAPlugin;
        },
    }
}

/// One for the game called `title`, and no other.
fn begin(a: Allocator, title: []const u8, exe: []const u8) error{OutOfMemory}![]const u8 {
    const name = try nameOf(a, title);
    return std.fmt.allocPrint(a,
        \\namespace {s};
        \\use Wraith;
        \\
        \\const plugin: Plugin = {{
        \\    title: {s},
        \\    version: "0.0.0",
        \\}};
        \\
        \\targets Game {{ [Exes({s})] {s}: {s} }}
        \\
    , .{ name, try quoted(a, title), try quoted(a, exe), name, if (builtin.cpu.arch == .x86) "windows-x86" else "windows-x64" });
}

/// A Skry name from the title, with each word capitalized.
fn nameOf(a: Allocator, title: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var starts = true;
    for (title) |letter| {
        defer starts = !std.ascii.isAlphanumeric(letter);
        if (!std.ascii.isAlphanumeric(letter)) continue;
        if (out.items.len == 0 and std.ascii.isDigit(letter)) try out.append(a, 'G');
        try out.append(a, if (starts) std.ascii.toUpper(letter) else letter);
    }
    return if (out.items.len > 0) out.items else "Mine";
}

fn quoted(a: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return Text.spelled(a, .{ .text = .from(text), .quoted = true });
}

fn parsed(a: Allocator, source: []const u8, why: *[]const u8) Error!lang.Ast {
    var t: Text = .{ .a = a, .source = source };
    return t.parse(source) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unreadable => {
            why.* = try std.fmt.allocPrint(a, folders.file_name ++ ", {s}", .{t.why});
            return error.NotAPlugin;
        },
    };
}

/// `source` with its plugin being `to`, written only where it isn't.
fn saying(a: Allocator, api: *const Api, source: []const u8, to: *const W.Plugin, why: *[]const u8) Error![]const u8 {
    const now = (try valid(a, api, source, why)).plugin;
    var out = source;
    inline for (@typeInfo(W.Plugin).@"struct".field_names) |name| {
        const was = try spell(a, @field(now, name));
        const is = try spell(a, @field(to, name));
        const same = if (was == null or is == null) was == null and is == null else std.mem.eql(u8, was.?, is.?);
        if (!same) out = try put(a, out, name, is, why);
    }
    return out;
}

/// `x` as Skry has it, or null for nothing, like empty text.
fn spell(a: Allocator, x: anytype) error{OutOfMemory}!?[]const u8 {
    const T = @TypeOf(x);
    if (T == skry.String) return if (x.len == 0) null else try quoted(a, x.slice());
    if (T == bool) return if (x) "true" else "false";
    if (@typeInfo(T) == .@"enum") return @tagName(x);
    if (@hasDecl(T, "get")) return if (x.get()) |some| try spell(a, some) else null;
    var parts: std.ArrayList([]const u8) = .empty;
    if (@hasDecl(T, "slice")) {
        for (x.slice()) |one| try parts.append(a, try spell(a, one) orelse "\"\"");
        return try listed(a, parts.items, "    ");
    }
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (try spell(a, @field(x, name))) |value| try parts.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ name, value }));
    }
    return try std.fmt.allocPrint(a, "{{ {s} }}", .{try std.mem.join(a, ", ", parts.items)});
}

/// `source` with its plugin's field `name` as `value`, or without it.
fn put(a: Allocator, source: []const u8, name: []const u8, value: ?[]const u8, why: *[]const u8) Error![]const u8 {
    const ast = try parsed(a, source, why);
    const item = pluginIn(ast.items) orelse {
        why.* = folders.file_name ++ " has no Wraith.Plugin constant";
        return error.NotAPlugin;
    };
    const literal = item.kind.constant.value;
    if (literal.kind != .literal) {
        why.* = folders.file_name ++ "'s plugin has to be written with { }";
        return error.NotAPlugin;
    }
    const fields = literal.kind.literal;
    for (fields, 0..) |f, i| {
        const key = f.key orelse continue;
        if (key.len != 1 or !std.mem.eql(u8, key[0].name, name)) continue;
        const end = endOf(source, f.value.at, if (i + 1 < fields.len) fields[i + 1].at else item.end);
        if (value) |x| return std.mem.concat(a, u8, &.{ source[0..f.value.at], x, source[end..] });
        const start = lineStart(source, f.at);
        const comma = lang.lex.next(source, @intCast(end));
        const after = if (comma.tag == .comma) comma.end else end;
        const line_end = if (std.mem.findScalarPos(u8, source, after, '\n')) |at| at + 1 else source.len;
        // The rest of the line is nothing or a comment
        const alone = std.mem.trim(u8, source[start..f.at], " \t").len == 0 and lang.lex.next(source, @intCast(after)).start >= line_end;
        if (alone) return std.mem.concat(a, u8, &.{ source[0..start], source[line_end..] });
        if (i + 1 < fields.len) return std.mem.concat(a, u8, &.{ source[0..f.at], source[fields[i + 1].at..] });
        const from = if (i > 0) endOf(source, fields[i - 1].value.at, f.at) else f.at;
        return std.mem.concat(a, u8, &.{ source[0..from], source[after..] });
    }
    const x = value orelse return source;
    if (fields.len == 0) return std.fmt.allocPrint(a, "{s}{{\n    {s}: {s},\n}}{s}", .{ source[0..literal.at], name, x, source[endOf(source, literal.at, item.end)..] });
    // After the last one, in its style
    const last = fields[fields.len - 1];
    const end = endOf(source, last.value.at, item.end);
    const comma = lang.lex.next(source, @intCast(end));
    const from = if (comma.tag == .comma) comma.end else end;
    const line = source[lineStart(source, last.at)..last.at];
    const alone = std.mem.trim(u8, line, " \t").len == 0;
    return std.fmt.allocPrint(a, "{s},{s}{s}{s}: {s}{s}{s}", .{ source[0..end], if (alone) "\n" else " ", if (alone) line else "", name, x, if (alone) "," else "", source[from..] });
}

/// `source` with its `namespace X;` named `to`.
fn renamed(a: Allocator, source: []const u8, to: []const u8, why: *[]const u8) Error![]const u8 {
    for ((try parsed(a, source, why)).items) |item| if (item.kind == .namespace and item.kind.namespace.items == null) {
        var token = lang.lex.next(source, item.at);
        while (!std.mem.eql(u8, token.text(source), "namespace")) token = lang.lex.next(source, token.end);
        const from = lang.lex.next(source, token.end).start;
        var end = from;
        while (true) {
            const next = lang.lex.next(source, end);
            if (next.tag == .semicolon or next.tag == .eof) break;
            end = next.end;
        }
        return std.mem.concat(a, u8, &.{ source[0..from], to, source[end..] });
    };
    why.* = folders.file_name ++ " needs a namespace line to be renamed";
    return error.NotAPlugin;
}

/// Puts each value on its own line, further in than `indent`, if there are several.
fn listed(a: Allocator, values: []const []const u8, indent: []const u8) error{OutOfMemory}![]const u8 {
    if (values.len == 0) return "{}";
    if (values.len == 1) return std.fmt.allocPrint(a, "{{ {s} }}", .{values[0]});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n");
    for (values) |x| try out.print(a, "{s}    {s},\n", .{ indent, x });
    try out.print(a, "{s}}}", .{indent});
    return out.items;
}

// Its games

/// `source` for the games `to`, with those that are the same left as they're written. New ones go in its first family.
fn aimed(a: Allocator, source: []const u8, to: []const W.PluginGame, why: *[]const u8) Error![]const u8 {
    const ast = try parsed(a, source, why);
    var items: std.ArrayList(*const lang.Ast.Item) = .empty;
    try targetsIn(a, ast.items, &items);
    // In the same order
    const sets = try folders.games.in(a, a, source);
    const written = try a.alloc(std.ArrayList([]const u8), @max(items.items.len, 1));
    @memset(written, .empty);
    const all = try folders.Manifest.gamesOf(a, sets);
    for (to) |*g| {
        const Was = struct { is: *const W.PluginGame, tag: lang.Ast.Targets.Tag, text: []const u8 };
        const i, const was: ?Was = find: {
            var n: usize = 0;
            for (sets, items.items, 0..) |set, item, i| for (item.kind.targets.tags, 0..) |tag, at| {
                defer n += 1;
                if (std.mem.eql(u8, tag.name, g.name.slice()) and std.mem.eql(u8, set.name, g.family.slice())) break :find .{ i, .{ .is = &all[n], .tag = tag, .text = tagText(source, item, at) } };
            };
            for (sets, 0..) |set, i| if (std.mem.eql(u8, set.name, g.family.slice())) break :find .{ i, null };
            break :find .{ 0, null };
        };
        try written[i].append(a, if (was) |x| (if (isSame(x.is, g)) x.text else try std.mem.concat(a, u8, &.{ said(x.text), try tagOf(a, x.tag.name, g, if (isAlike(x.is.platforms.slice(), g.platforms.slice())) (if (x.tag.base) |b| &.{.{ .at = 0, .name = items.items[i].kind.targets.tags[b].name }} else x.tag.platforms) else null) })) else try tagOf(a, try nameOf(a, g.name.slice()), g, null));
    }
    if (items.items.len == 0) {
        if (to.len == 0) return source;
        return std.fmt.allocPrint(a, "{s}\n\ntargets Game {s}\n", .{ std.mem.trimEnd(u8, source, " \t\r\n"), try listed(a, written[0].items, "") });
    }
    var out = source;
    // From the last, so the places of those before stay right
    var i = items.items.len;
    while (i > 0) {
        i -= 1;
        const item = items.items[i];
        const now = written[i].items;
        const tags = item.kind.targets.tags;
        const is_same = now.len == tags.len and for (now, 0..) |x, at| {
            if (!std.mem.eql(u8, x, tagText(source, item, at))) break false;
        } else true;
        if (is_same) continue;
        if (now.len == 0) {
            const rest = std.mem.trimStart(u8, out[item.end..], "\r\n");
            out = try std.mem.concat(a, u8, &.{ out[0..item.at], rest });
            continue;
        }
        var brace = lang.lex.next(source, item.at);
        while (brace.tag != .l_brace) brace = lang.lex.next(source, brace.end);
        out = try std.mem.concat(a, u8, &.{ out[0..brace.start], try listed(a, now, ""), out[item.end..] });
    }
    return out;
}

/// Tag `at` of `item` as it's written, from the comments and attributes before it.
fn tagText(source: []const u8, item: *const lang.Ast.Item, at: usize) []const u8 {
    const tags = item.kind.targets.tags;
    var from: usize = undefined;
    if (at == 0) {
        var brace = lang.lex.next(source, item.at);
        while (brace.tag != .l_brace) brace = lang.lex.next(source, brace.end);
        from = brace.end;
    } else from = lang.lex.next(source, tags[at - 1].end).end;
    return std.mem.trimStart(u8, source[from..tags[at].end], " \t\r\n");
}

/// The comments that start `text`, a tag's.
fn said(text: []const u8) []const u8 {
    var token = lang.lex.next(text, 0);
    while (token.tag == .doc) token = lang.lex.next(text, token.end);
    return text[0..token.start];
}

fn targetsIn(a: Allocator, items: []const lang.Ast.Item, out: *std.ArrayList(*const lang.Ast.Item)) error{OutOfMemory}!void {
    for (items) |*item| switch (item.kind) {
        .namespace => |n| try targetsIn(a, n.items orelse continue, out),
        .targets => try out.append(a, item),
        else => {},
    };
}

fn isSame(x: *const W.PluginGame, y: *const W.PluginGame) bool {
    inline for (.{ "platforms", "exes", "ids", "features", "without" }) |name| if (!isAlike(@field(x, name).slice(), @field(y, name).slice())) return false;
    if (x.depends.len != y.depends.len or !std.mem.eql(u8, x.packedUntil.slice(), y.packedUntil.slice()) or x.startWithProxy != y.startWithProxy) return false;
    for (x.depends.slice(), y.depends.slice()) |d, e| if (!std.mem.eql(u8, d.id.slice(), e.id.slice()) or !std.mem.eql(u8, d.min.slice(), e.min.slice())) return false;
    return std.mem.eql(u8, x.engine.slice(), y.engine.slice());
}

fn isAlike(x: []const skry.String, y: []const skry.String) bool {
    if (x.len != y.len) return false;
    for (x, y) |one, other| if (!std.mem.eql(u8, one.slice(), other.slice())) return false;
    return true;
}

/// `g` as a tag called `name`. `platforms` is how they or its base were written, if they're the same.
fn tagOf(a: Allocator, name: []const u8, g: *const W.PluginGame, platforms: ?[]const lang.Ast.Targets.Platform) error{OutOfMemory}![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    const until = g.packedUntil.slice();
    if (until.len > 0) try all.append(a, if (std.mem.eql(u8, until, "auto"))
        "Packed"
    else if (std.meta.stringToEnum(W.PackedUntilKind, until) != null)
        try std.fmt.allocPrint(a, "Packed({s})", .{until})
    else
        try std.fmt.allocPrint(a, "Packed({{ call: {s} }})", .{try quoted(a, until)}));
    if (g.startWithProxy) try all.append(a, "StartWithProxy");
    const depends = try a.alloc(skry.String, g.depends.len);
    for (g.depends.slice(), depends) |d, *to| to.* = .from(try folders.games.dependencyText(a, d));
    for ([_][]const u8{ "GameId", "Exes", "Depends", "Features", "Without" }, [_][]const skry.String{ g.ids.slice(), g.exes.slice(), depends, g.features.slice(), g.without.slice() }) |attribute, values| {
        var each: std.ArrayList([]const u8) = .empty;
        for (values) |x| if (x.len > 0) try each.append(a, try quoted(a, x.slice()));
        if (each.items.len == 0) continue;
        const one = try std.mem.join(a, ", ", each.items);
        try all.append(a, if (each.items.len == 1) try std.fmt.allocPrint(a, "{s}({s})", .{ attribute, one }) else try std.fmt.allocPrint(a, "{s}({{ {s} }})", .{ attribute, one }));
    }
    const engine = g.engine.slice();
    if (engine.len > 0) {
        const known = if (std.meta.stringToEnum(W.GameEngineKind, engine)) |e| e != .custom else false;
        try all.append(a, if (known) try std.fmt.allocPrint(a, "Engine({s})", .{engine}) else try std.fmt.allocPrint(a, "Engine({{ custom: {s} }})", .{try quoted(a, engine)}));
    }
    var on: std.ArrayList([]const u8) = .empty;
    if (platforms) |some| {
        for (some) |p| try on.append(a, p.name);
    } else for (g.platforms.slice()) |p| if (p.len > 0) try on.append(a, p.slice());
    const platform = switch (on.items.len) {
        0 => "",
        1 => try std.fmt.allocPrint(a, ": {s}", .{on.items[0]}),
        else => try std.fmt.allocPrint(a, ": {{ {s} }}", .{try std.mem.join(a, ", ", on.items)}),
    };
    const attributes = if (all.items.len > 0) try std.fmt.allocPrint(a, "[{s}] ", .{try std.mem.join(a, ", ", all.items)}) else "";
    return std.mem.concat(a, u8, &.{ attributes, name, platform });
}

/// The end of the value that starts at `at`, which is before `limit`.
fn endOf(source: []const u8, at: u32, limit: u32) usize {
    var depth: usize = 0;
    var token = lang.lex.next(source, at);
    while (token.start < limit) : (token = lang.lex.next(source, token.end)) {
        switch (token.tag) {
            .l_brace, .l_paren => depth += 1,
            .r_brace, .r_paren => depth -= 1,
            else => {},
        }
        if (depth == 0) switch (lang.lex.next(source, token.end).tag) {
            .comma, .r_brace, .semicolon => return token.end,
            else => {},
        };
    }
    return limit;
}

fn lineStart(source: []const u8, at: u32) usize {
    return if (std.mem.findScalarLast(u8, source[0..at], '\n')) |i| i + 1 else 0;
}

fn pluginIn(items: []const lang.Ast.Item) ?*const lang.Ast.Item {
    for (items) |*item| switch (item.kind) {
        .namespace => |n| if (pluginIn(n.items orelse continue)) |x| return x,
        .constant => |x| if (x.type.kind == .name) {
            const path = x.type.kind.name.path;
            if (std.mem.eql(u8, path[path.len - 1], "Plugin")) return item;
        },
        else => {},
    };
    return null;
}

const tests = struct {
    const testing = std.testing;

    const Test = struct {
        arena: std.heap.ArenaAllocator,
        api: Api,

        fn init() !Test {
            return .{ .arena = .init(testing.allocator), .api = try .init(testing.allocator) };
        }

        fn deinit(t: *Test) void {
            t.api.deinit();
            t.arena.deinit();
        }
    };

    test "only what differs is written, and the rest left as it is" {
        var t: Test = try .init();
        defer t.deinit();
        const a = t.arena.allocator();
        var why: []const u8 = "";
        const needs = [_]W.Dependency{ .{ .id = .from("unity") }, .{ .id = .from("ab"), .min = .from("1.2") } };
        const files = [_]skry.String{ .from("a.lua"), .from("more/b.wrs") };
        const head = "namespace X;\nuse Wraith;\n";
        for ([_]struct { []const u8, []const u8, []const u8, ?[]const u8 }{
            .{ "const p: Plugin = { title: \"T\" };", "title", "const p: Plugin = { title: \"A \\\"b\\\"\" };", try quoted(a, "A \"b\"") },
            .{ "const p: Wraith.Plugin = {};", "title", "const p: Wraith.Plugin = {\n    title: \"T\",\n};", "\"T\"" },
            .{ "const p: Plugin = {\n    title: \"T\"\n};", "wrs", "const p: Plugin = {\n    title: \"T\",\n    wrs: {\n        \"a.lua\",\n        \"more/b.wrs\",\n    },\n};", try spell(a, skry.Slice(skry.String).from(@constCast(&files))) },
            .{ "const p: Plugin = {\n    title: \"T\",\n};", "depends", "const p: Plugin = {\n    title: \"T\",\n    depends: {\n        { id: \"unity\" },\n        { id: \"ab\", min: \"1.2\" },\n    },\n};", try spell(a, skry.Slice(W.Dependency).from(@constCast(&needs))) },
            .{ "const p: Plugin = {\n    title: \"T\",\n    summary: \"S\", // Its\n};", "summary", "const p: Plugin = {\n    title: \"T\",\n};", null },
            .{ "const p: Plugin = { title: \"T\", summary: \"S\" };", "summary", "const p: Plugin = { title: \"T\" };", null },
            .{ "const p: Plugin = { summary: \"S\", title: \"T\" };", "summary", "const p: Plugin = { title: \"T\" };", null },
            .{ "const p: Plugin = { title: \"T\" };", "summary", "const p: Plugin = { title: \"T\" };", null },
            .{ "namespace N {\n    const p: Plugin = { wrs: { \"a, }.lua\" }, title: \"T\" };\n}", "wrs", "namespace N {\n    const p: Plugin = { wrs: { \"b.lua\" }, title: \"T\" };\n}", "{ \"b.lua\" }" },
        }) |x| try testing.expectEqualStrings(x[2], try put(a, x[0], x[1], x[3], &why));

        const whole = head ++ "const plugin: Plugin = {\n    title: \"T\", // Its name\n    version: \"1\",\n    wrs: { \"old.lua\" },\n    summary: \"S\",\n};\n// The end\n";
        var plugin = (try valid(a, &t.api, whole, &why)).plugin.*;
        try testing.expectEqualStrings(whole, try saying(a, &t.api, whole, &plugin, &why));
        plugin.wrs = .empty;
        plugin.author = .from("Ann");
        plugin.dotnet = .from(W.DotnetCode{ .x64 = .from("a.dll"), .ifNone = .wait });
        const then = try saying(a, &t.api, whole, &plugin, &why);
        try testing.expect(std.mem.indexOf(u8, then, "title: \"T\", // Its name\n    version: \"1\",\n    wrs: {},\n") != null);
        const again = (try valid(a, &t.api, then, &why)).plugin;
        try testing.expectEqualStrings("Ann", again.author.slice());
        try testing.expectEqual(.wait, again.dotnet.get().?.ifNone);

        try testing.expectError(error.NotAPlugin, saying(a, &t.api, head ++ "const p: i32 = 1;", &plugin, &why));
        try testing.expectError(error.NotAPlugin, saying(a, &t.api, "const p: Plugin = {", &plugin, &why));
        try testing.expect(std.mem.startsWith(u8, why, "plugin.skry"));
    }

    test "its games are changed, added and taken out, and the rest of them left as written" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var why: []const u8 = "";
        const source = "namespace X;\ntargets Trails {\n    /// The first\n    [Exes(\"kai.exe\")]\n    Kai: x64,\n    [Wraith.GameId(\"steam.2\"), Without(\"wraith.posing\")] Cs2: { windows-x86, linux-x64 },\n}\nstruct A {}\n";
        const now = try folders.Manifest.gamesOf(a, try folders.games.in(a, a, source));
        try testing.expectEqual(2, now.len);
        try testing.expectEqualStrings("Trails", now[0].family.slice());
        try testing.expectEqualStrings(source, try aimed(a, source, now, &why));

        var exes = [_]skry.String{ .from("a.exe"), .from("b.exe") };
        now[1].exes = .from(&exes);
        const more = std.mem.zeroInit(W.PluginGame, .{ .name = skry.String.from("2 swords"), .engine = skry.String.from("FDK") });
        const then = try aimed(a, source, &.{ now[0], now[1], more }, &why);
        var needs = [_]W.Dependency{ .{ .id = .from("fdk"), .min = .from("1.0") }, .{ .id = .from("ab") } };
        var needing = now[0];
        needing.depends = .from(&needs);
        try testing.expect(std.mem.indexOf(u8, try aimed(a, source, &.{ needing, now[1] }, &why), "[Exes(\"kai.exe\"), Depends({ \"fdk@1.0\", \"ab\" })]") != null);
        try testing.expect(std.mem.indexOf(u8, then, "    /// The first\n    [Exes(\"kai.exe\")]\n    Kai: x64,\n") != null);
        try testing.expect(std.mem.indexOf(u8, then, "[GameId(\"steam.2\"), Exes({ \"a.exe\", \"b.exe\" }), Without(\"wraith.posing\")] Cs2: { windows-x86, linux-x64 },") != null);
        try testing.expect(std.mem.indexOf(u8, then, "[Engine({ custom: \"FDK\" })] G2Swords,\n}\nstruct A {}") != null);
        var packed_one = now[0];
        for ([_][]const u8{ "auto", "steam", "a.dll!B" }, [_][]const u8{ "[Packed, Exes(\"kai.exe\")]", "[Packed(steam), Exes(\"kai.exe\")]", "[Packed({ call: \"a.dll!B\" }), Exes(\"kai.exe\")]" }) |until, want| {
            packed_one.packedUntil = .from(until);
            try testing.expect(std.mem.indexOf(u8, try aimed(a, source, &.{ packed_one, now[1] }, &why), want) != null);
        }
        var by_proxy = now[0];
        by_proxy.startWithProxy = true;
        try testing.expect(std.mem.indexOf(u8, try aimed(a, source, &.{ by_proxy, now[1] }, &why), "[StartWithProxy, Exes(\"kai.exe\")]") != null);
        now[0].exes = .from(&exes);
        try testing.expect(std.mem.indexOf(u8, try aimed(a, source, now, &why), "    /// The first\n    [Exes({ \"a.exe\", \"b.exe\" })] Kai: x64,\n") != null);
        const read_back = try folders.games.in(a, a, then);
        try testing.expectEqual(3, read_back[0].tags.len);
        try testing.expect(read_back[0].tags[2].forEngine());

        try testing.expectEqualStrings("namespace X;\nstruct A {}\n", try aimed(a, source, &.{}, &why));
        try testing.expectEqualStrings("namespace X;\n\ntargets Game { [Engine({ custom: \"FDK\" })] G2Swords }\n", try aimed(a, "namespace X;\n", &.{more}, &why));
    }

    test "one's made for the game it's in, with what's said of it" {
        var h: @import("Player.zig").Harness = undefined;
        try h.init();
        defer h.deinit();
        const project = &h.player.project;
        var t: Test = try .init();
        defer t.deinit();
        const a = t.arena.allocator();
        const api = &t.api;
        try testing.expectEqual(null, try read(a, api, project));
        var why: []const u8 = "";
        const files = [_]skry.String{.from("a.lua")};
        var plugin: W.Plugin = .{ .title = .from("2 swords"), .version = .from("0.0.0"), .wrs = .from(@constCast(&files)) };
        try change(a, api, project, "2 swords.exe", .{ .plugin = &plugin }, &why);
        const d = (try read(a, api, project)).?.ok;
        try testing.expectEqualStrings("local.g2swords", d.id);
        try testing.expectEqualStrings("2 swords", d.plugin.title.slice());
        try testing.expectEqualStrings("a.lua", d.plugin.wrs.slice()[0].slice());
        try testing.expectEqualStrings("G2Swords", d.games[0].tags[0].name);
        try testing.expect(d.games[0].tags[0].is(.{ .exe = "2 Swords.exe" }));

        try change(a, api, project, "2 swords.exe", .{ .name = "Example.Swords" }, &why);
        plugin.version = .from("1.2");
        try change(a, api, project, "2 swords.exe", .{ .plugin = &plugin }, &why);
        try change(a, api, project, "2 swords.exe", .{ .games = &.{} }, &why);
        const then = (try read(a, api, project)).?.ok;
        try testing.expectEqualStrings("example.swords", then.id);
        try testing.expectEqualStrings("1.2", then.version);
        try testing.expectEqual(0, then.games.len);

        // One that's wrong changes nothing
        plugin.version = .from("new");
        try testing.expectError(error.NotAPlugin, change(a, api, project, "2 swords.exe", .{ .plugin = &plugin }, &why));
        try testing.expect(std.mem.indexOf(u8, why, "new") != null);
        try testing.expectError(error.NotAPlugin, change(a, api, project, "2 swords.exe", .{ .name = "Not a name" }, &why));
        try testing.expectEqualStrings("1.2", (try read(a, api, project)).?.ok.version);
    }
};

test {
    _ = tests;
}
