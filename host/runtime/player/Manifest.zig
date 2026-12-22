//! The project's `plugin.skry`. Changes keep the rest of the text as it is. Created when first needed.

const std = @import("std");
const builtin = @import("builtin");
const lang = @import("skry_lang");
const folders = @import("shared_plugins");
const Api = @import("shared_units");
const W = @import("wraith").Wraith;
const Project = @import("Project.zig");
const Text = @import("Syntax.zig").Text;

const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, NotAPlugin };

/// Null without a `plugin.skry`. All of it's `a`'s, for an arena.
pub fn read(a: Allocator, api: *const Api, project: *Project) error{OutOfMemory}!?folders.Read {
    const text = project.read(a, folders.file_name) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return try folders.parse(a, api, text);
}

pub const Change = union(enum) {
    title: []const u8,
    version: []const u8,

    /// The namespace of its plugin.
    name: []const u8,

    /// The paths of what runs with the game.
    wrs: []const []const u8,

    /// The plugins it needs.
    depends: []const W.Dependency,
};

/// Problems are written to `why`, with `a`, an arena. `exe` is the game's exe name.
pub fn change(a: Allocator, project: *Project, exe: []const u8, to: Change, why: *[]const u8) Error!void {
    const was = project.read(a, folders.file_name) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else try begin(a, project.title orelse std.fs.path.stem(exe), exe);
    const text = try changed(a, was, to, why);
    project.write(folders.file_name, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else unreachable;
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
    , .{ name, try quoted(a, title), try quoted(a, exe), name, if (builtin.cpu.arch == .x86) "x86" else "x64" });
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

fn changed(a: Allocator, source: []const u8, to: Change, why: *[]const u8) Error![]const u8 {
    var t: Text = .{ .a = a, .source = source };
    const ast = t.parse(source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => {
            why.* = try std.fmt.allocPrint(a, folders.file_name ++ ", {s}", .{t.why});
            return error.NotAPlugin;
        },
    };
    const item = pluginIn(ast.items) orelse {
        why.* = folders.file_name ++ " has no Wraith.Plugin constant";
        return error.NotAPlugin;
    };
    if (to == .name) return renamed(a, source, ast.items, to.name, why);
    const literal = item.kind.constant.value;
    if (literal.kind != .literal) {
        why.* = folders.file_name ++ "'s plugin has to be written with { }";
        return error.NotAPlugin;
    }
    const name = @tagName(to);
    const value = switch (to) {
        .title, .version => |x| try quoted(a, x),
        .wrs => |paths| try listed(a, try eachOf(a, paths, quoted)),
        .depends => |all| try listed(a, try eachOf(a, all, dependency)),
        .name => unreachable,
    };
    const fields = literal.kind.literal;
    for (fields, 0..) |f, i| {
        const key = f.key orelse continue;
        if (key.len != 1 or !std.mem.eql(u8, key[0].name, name)) continue;
        const end = endOf(source, f.value.at, if (i + 1 < fields.len) fields[i + 1].at else item.end);
        return std.mem.concat(a, u8, &.{ source[0..f.value.at], value, source[end..] });
    }
    if (fields.len == 0) return std.fmt.allocPrint(a, "{s}{{\n    {s}: {s},\n}}{s}", .{ source[0..literal.at], name, value, source[endOf(source, literal.at, item.end)..] });
    // After the last one, in its style
    const last = fields[fields.len - 1];
    const end = endOf(source, last.value.at, item.end);
    const comma = lang.lex.next(source, @intCast(end));
    const from = if (comma.tag == .comma) comma.end else end;
    const line = source[lineStart(source, last.at)..last.at];
    const alone = std.mem.trim(u8, line, " \t").len == 0;
    return std.fmt.allocPrint(a, "{s},{s}{s}{s}: {s}{s}{s}", .{ source[0..end], if (alone) "\n" else " ", if (alone) line else "", name, value, if (alone) "," else "", source[from..] });
}

/// `source` with its `namespace X;` named `to`.
fn renamed(a: Allocator, source: []const u8, items: []const lang.Ast.Item, to: []const u8, why: *[]const u8) Error![]const u8 {
    for (items) |item| if (item.kind == .namespace and item.kind.namespace.items == null) {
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

/// Each of `all` as `spell` writes it.
fn eachOf(a: Allocator, all: anytype, spell: fn (Allocator, std.meta.Elem(@TypeOf(all))) error{OutOfMemory}![]const u8) error{OutOfMemory}![]const []const u8 {
    const out = try a.alloc([]const u8, all.len);
    for (all, out) |x, *to| to.* = try spell(a, x);
    return out;
}

fn dependency(a: Allocator, d: W.Dependency) error{OutOfMemory}![]const u8 {
    const id = try quoted(a, d.id.slice());
    const min = d.min.optional() orelse return std.fmt.allocPrint(a, "{{ id: {s} }}", .{id});
    return std.fmt.allocPrint(a, "{{ id: {s}, min: {s} }}", .{ id, try quoted(a, min) });
}

/// Puts each value on its own line if there are several.
fn listed(a: Allocator, values: []const []const u8) error{OutOfMemory}![]const u8 {
    if (values.len == 0) return "{}";
    if (values.len == 1) return std.fmt.allocPrint(a, "{{ {s} }}", .{values[0]});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n");
    for (values) |x| try out.print(a, "        {s},\n", .{x});
    try out.appendSlice(a, "    }");
    return out.items;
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

const testing = std.testing;

test "its title and wrs are changed, and the rest left as it's written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const needs: Change = .{ .depends = &.{ .{ .id = .from("unity") }, .{ .id = .from("a.b"), .min = .from("1.2") } } };
    const two: Change = .{ .wrs = &.{ "a.lua", "more/b.wrs" } };
    const whole = "const plugin: Plugin = {\n    title: \"T\", // Its name\n    wrs: {\n        \"a.lua\",\n        \"more/b.wrs\",\n    },\n    summary: \"S\",\n};\n// The end\n";
    for ([_]struct { []const u8, Change, []const u8 }{
        .{ "const p: Plugin = { title: \"T\" };", .{ .title = "A \"b\"" }, "const p: Plugin = { title: \"A \\\"b\\\"\" };" },
        .{ "const p: Plugin = { title: \"T\" };", .{ .wrs = &.{"a.lua"} }, "const p: Plugin = { title: \"T\", wrs: { \"a.lua\" } };" },
        .{ "const p: Wraith.Plugin = {};", .{ .title = "T" }, "const p: Wraith.Plugin = {\n    title: \"T\",\n};" },
        .{ "const p: Plugin = {\n    title: \"T\"\n};", two, "const p: Plugin = {\n    title: \"T\",\n    wrs: {\n        \"a.lua\",\n        \"more/b.wrs\",\n    },\n};" },
        .{ "const plugin: Plugin = {\n    title: \"T\", // Its name\n    wrs: { \"old.lua\" },\n    summary: \"S\",\n};\n// The end\n", two, whole },
        .{ "const p: Plugin = {\n    title: \"T\",\n};", needs, "const p: Plugin = {\n    title: \"T\",\n    depends: {\n        { id: \"unity\" },\n        { id: \"a.b\", min: \"1.2\" },\n    },\n};" },
        .{ whole, .{ .wrs = &.{} }, "const plugin: Plugin = {\n    title: \"T\", // Its name\n    wrs: {},\n    summary: \"S\",\n};\n// The end\n" },
        .{ "namespace N {\n    const p: Plugin = { wrs: { \"a, }.lua\" }, title: \"T\" };\n}", .{ .wrs = &.{"b.lua"} }, "namespace N {\n    const p: Plugin = { wrs: { \"b.lua\" }, title: \"T\" };\n}" },
    }) |x| try testing.expectEqualStrings(x[2], try changed(a, x[0], x[1], &why));
    try testing.expectError(error.NotAPlugin, changed(a, "const p: i32 = 1;", two, &why));
    try testing.expectError(error.NotAPlugin, changed(a, "const p: Plugin = {", two, &why));
    try testing.expect(std.mem.startsWith(u8, why, "plugin.skry, line 1"));
}

test "one's made for the game it's in, with what's said of it" {
    var h: @import("Player.zig").Harness = undefined;
    try h.init();
    defer h.deinit();
    const project = &h.player.project;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var api: Api = try .init(testing.allocator);
    defer api.deinit();
    try testing.expectEqual(null, try read(a, &api, project));
    var why: []const u8 = "";
    try change(a, project, "2 swords.exe", .{ .wrs = &.{"a.lua"} }, &why);
    const d = (try read(a, &api, project)).?.ok;
    try testing.expectEqualStrings("g2swords", d.id);
    try testing.expectEqualStrings("0.0.0", d.version);
    try testing.expectEqualStrings("2 swords", d.plugin.title.slice());
    try testing.expectEqualStrings("a.lua", d.plugin.wrs.slice()[0].slice());
    try testing.expectEqualStrings("G2Swords", d.games[0].tags[0].name);
    try testing.expect(d.games[0].tags[0].is(.{ .exe = "2 Swords.exe" }));

    try change(a, project, "2 swords.exe", .{ .name = "Example.Swords" }, &why);
    try change(a, project, "2 swords.exe", .{ .version = "1.2" }, &why);
    try change(a, project, "2 swords.exe", .{ .title = "Swords" }, &why);
    const then = (try read(a, &api, project)).?.ok;
    try testing.expectEqualStrings("example.swords", then.id);
    try testing.expectEqualStrings("Swords", then.plugin.title.slice());
    try testing.expectEqualStrings("1.2", then.version);
    try testing.expectEqual(1, then.plugin.wrs.len);
}
