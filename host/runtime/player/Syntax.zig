//! `Wraith.Syntax`: finds declarations in Skry text and edits them without changing the rest.

const std = @import("std");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const members = @import("members.zig");
const parts = @import("parts.zig");
const Answers = @import("../game/Answers.zig");
const Game = @import("../game/Game.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Ast = lang.Ast;
const Allocator = std.mem.Allocator;

/// A plugin's `Game`.
pub const Api = opaque {
    const Parts = skry.Result(W.SyntaxError, skry.ConstSlice(W.SyntaxPart));
    const Edit = skry.Result(W.SyntaxError, W.SyntaxEdit);

    pub fn around(x: *Api, text: []const u8, at: u32) Parts {
        var t = x.reading(text) catch |err| return .from(err);
        return .from(skry.ConstSlice(W.SyntaxPart).from(t.around(at) catch |err| return .from(x.explained(&t, err))));
    }

    pub fn setValue(x: *Api, text: []const u8, start: u32, value: W.SyntaxValue) Edit {
        return x.edit(text, start, .{ .value = value });
    }

    pub fn setAttribute(x: *Api, text: []const u8, start: u32, attribute: W.SyntaxAttribute) Edit {
        return x.edit(text, start, .{ .attribute = attribute });
    }

    pub fn removeAttribute(x: *Api, text: []const u8, start: u32, name: []const u8) Edit {
        return x.edit(text, start, .{ .remove = name });
    }

    pub fn inside(x: *Api, text: []const u8, start: ?u32) Parts {
        var t = x.reading(text) catch |err| return .from(err);
        return .from(skry.ConstSlice(W.SyntaxPart).from(parts.inside(&t, start) catch |err| return .from(x.explained(&t, err))));
    }

    pub fn add(x: *Api, text: []const u8, start: ?u32, declaration: []const u8) Edit {
        var t = x.reading(text) catch |err| return .from(err);
        return .from(parts.add(&t, start, declaration) catch |err| return .from(x.explained(&t, err)));
    }

    pub fn setName(x: *Api, text: []const u8, start: u32, to: []const u8) Edit {
        return x.changed(text, start, .{ .name = to });
    }

    pub fn setType(x: *Api, text: []const u8, start: u32, to: []const u8) Edit {
        return x.changed(text, start, .{ .type = to });
    }

    pub fn setDoc(x: *Api, text: []const u8, start: u32, doc: []const u8) Edit {
        return x.changed(text, start, .{ .doc = doc });
    }

    pub fn removeDeclaration(x: *Api, text: []const u8, start: u32) Edit {
        return x.changed(text, start, .remove);
    }

    pub fn addField(x: *Api, text: []const u8, of: []const u8, field: W.SyntaxField) Edit {
        return x.make(text, of, .{ .add = field });
    }

    pub fn setFieldType(x: *Api, text: []const u8, of: []const u8, field: []const u8, to: []const u8, next_at: ?u32) Edit {
        return x.make(text, of, .{ .retype = .{ .field = field, .to = to, .next_at = next_at } });
    }

    pub fn rename(x: *Api, text: []const u8, of: []const u8, name: []const u8, to: []const u8) Edit {
        return x.make(text, of, .{ .rename = .{ .name = name, .to = to } });
    }

    pub fn remove(x: *Api, text: []const u8, of: []const u8, name: []const u8, next_at: ?u32) Edit {
        return x.make(text, of, .{ .remove = .{ .name = name, .next_at = next_at } });
    }

    pub fn addMember(x: *Api, text: []const u8, of: []const u8, name: []const u8, value: []const u8) Edit {
        return x.make(text, of, .{ .add_member = .{ .name = name, .value = value } });
    }

    pub fn setMember(x: *Api, text: []const u8, of: []const u8, name: []const u8, value: []const u8) Edit {
        return x.make(text, of, .{ .set_member = .{ .name = name, .value = value } });
    }

    pub fn setSize(x: *Api, text: []const u8, of: []const u8, size: u32) Edit {
        return x.make(text, of, .{ .size = size });
    }

    pub fn addStruct(x: *Api, text: []const u8, of: []const u8, name: []const u8, size: u32) Edit {
        return x.make(text, of, .{ .add_struct = .{ .name = name, .size = size } });
    }

    fn changed(x: *Api, text: []const u8, start: u32, change: parts.Change) Edit {
        var t = x.reading(text) catch |err| return .from(err);
        return .from(parts.edit(&t, start, change) catch |err| return .from(x.explained(&t, err)));
    }

    fn make(x: *Api, text: []const u8, of: []const u8, change: members.Change) Edit {
        var t = x.reading(text) catch |err| return .from(err);
        return .from(members.edit(&t, of, change) catch |err| return .from(x.explained(&t, err)));
    }

    fn edit(x: *Api, text: []const u8, start: u32, change: Text.Change) Edit {
        var t = x.reading(text) catch |err| return .from(err);
        return .from(t.edit(start, change) catch |err| return .from(x.explained(&t, err)));
    }

    fn reading(x: *Api, text: []const u8) W.SyntaxError.Error!Text {
        return .{ .a = Answers.fresh() catch return rt.explain(x.game().runtime, error.Failed, "out of memory", .{}), .source = text };
    }

    fn explained(x: *Api, t: *const Text, err: Text.Error) W.SyntaxError.Error {
        const r = x.game().runtime;
        return switch (err) {
            error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
            error.Unreadable => rt.explain(r, error.Unreadable, "{s}", .{t.why}),
            error.NotFound => rt.explain(r, error.NotFound, "{s}", .{if (t.why.len > 0) t.why else "no match"}),
            error.InvalidValue => rt.explain(r, error.InvalidValue, "can't write that there: {s}", .{t.why}),
        };
    }

    fn game(x: *Api) *Game {
        return @ptrCast(@alignCast(x));
    }
};

/// Some Skry. What it gives is in `a`, for an arena, or `source`.
pub const Text = struct {
    a: Allocator,
    source: []const u8,

    /// The problem with the text, or with the edit.
    why: []const u8 = "",

    pub const Error = error{ OutOfMemory, Unreadable, NotFound, InvalidValue };
    const Change = union(enum) { value: W.SyntaxValue, attribute: W.SyntaxAttribute, remove: []const u8 };
    pub const Span = struct { start: u32, end: u32 };

    pub fn parse(t: *Text, source: []const u8) error{ OutOfMemory, Unreadable }!Ast {
        var d: lang.Diagnostic = undefined;
        return lang.parse(t.a, source, &d) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ParseFailed => {
                const at = lang.location(source, d.at);
                t.why = try std.fmt.allocPrint(t.a, "line {d}: {s}", .{ at.line, d.message });
                return error.Unreadable;
            },
        };
    }

    fn around(t: *Text, at: u32) Error![]const W.SyntaxPart {
        const ast = try t.parse(t.source);
        var out: std.ArrayList(W.SyntaxPart) = .empty;
        try t.enter(ast.items, "", at, &out);
        return out.items;
    }

    fn enter(t: *Text, items: []const Ast.Item, outer: []const u8, at: u32, out: *std.ArrayList(W.SyntaxPart)) error{OutOfMemory}!void {
        var in = outer;
        const depth = out.items.len;
        for (items) |*item| {
            if (item.kind == .namespace and item.kind.namespace.items == null) {
                // The rest of the file is inside it
                if (at < t.lineStart(item.at)) return;
                out.shrinkRetainingCapacity(depth);
                in = try t.join(outer, item.kind.namespace.name);
                var p = try t.part(item, .namespace, in);
                p.end = @intCast(t.source.len);
                try out.append(t.a, p);
                continue;
            }
            if (!t.covers(.{ .start = item.at, .end = item.end }, at)) continue;
            switch (item.kind) {
                .namespace => |n| {
                    const name = try t.join(in, n.name);
                    try out.append(t.a, try t.part(item, .namespace, name));
                    return t.enter(n.items.?, name, at, out);
                },
                .container => |x| {
                    const name = try t.join(in, x.name);
                    try out.append(t.a, try t.part(item, .type, name));
                    return t.enter(x.members, name, at, out);
                },
                .interface => |x| {
                    const name = try t.join(in, x.name);
                    try out.append(t.a, try t.part(item, .type, name));
                    return t.enter(x.members, name, at, out);
                },
                .attribute => |x| {
                    const name = try t.join(in, &.{x.name});
                    try out.append(t.a, try t.part(item, .type, name));
                    return t.enter(x.members, name, at, out);
                },
                .enumeration => |x| {
                    const name = try t.join(in, x.name);
                    try out.append(t.a, try t.part(item, .type, name));
                    for (x.members) |m| if (t.covers(.{ .start = m.at, .end = m.end }, at)) return out.append(t.a, .{
                        .kind = .member,
                        .name = .from(try t.join(name, &.{m.name})),
                        .doc = .from(m.doc orelse ""),
                        .start = m.at,
                        .end = m.end,
                        .attributes = .from(try t.attributes(m.attributes)),
                        .value = .none,
                    });
                    return;
                },
                .thin => |x| return out.append(t.a, try t.part(item, .type, try t.join(in, x.name))),
                .alias => |x| return out.append(t.a, try t.part(item, .type, try t.join(in, x.name))),
                .opaque_ => |x| {
                    const name = try t.join(in, x.name);
                    try out.append(t.a, try t.part(item, .type, name));
                    return t.enter(x.members, name, at, out);
                },
                .function => |x| return out.append(t.a, try t.part(item, .function, try t.join(in, x.name))),
                .field => |x| return out.append(t.a, try t.part(item, .field, try t.join(in, &.{x.name}))),
                .static => |x| return out.append(t.a, try t.part(item, .variable, try t.join(in, &.{x.name}))),
                .constant => |x| return out.append(t.a, try t.part(item, .constant, try t.join(in, &.{x.name}))),
                .code => |x| return out.append(t.a, try t.part(item, .code, x.language)),
                .use, .targets, .define => return,
            }
        }
    }

    /// Whether `at` is inside it, or next to it on its lines.
    fn covers(t: *const Text, span: Span, at: u32) bool {
        if (at < t.lineStart(span.start)) return false;
        if (at < span.end) return true;
        var end: usize = span.end;
        while (end < t.source.len and (t.source[end] == ',' or t.source[end] == ' ' or t.source[end] == '\t' or t.source[end] == '\r')) end += 1;
        // Stop at the next declaration on the line
        if (end < t.source.len and t.source[end] != '\n') return at == span.end;
        return at <= end;
    }

    /// `at`, or the start of its line if there's only space before it.
    fn lineStart(t: *const Text, at: u32) u32 {
        var start = at;
        while (start > 0 and (t.source[start - 1] == ' ' or t.source[start - 1] == '\t')) start -= 1;
        return if (start == 0 or t.source[start - 1] == '\n') start else at;
    }

    pub fn join(t: *const Text, outer: []const u8, name: Ast.Path) error{OutOfMemory}![]const u8 {
        const joined = try std.mem.join(t.a, ".", name);
        return if (outer.len == 0) joined else std.fmt.allocPrint(t.a, "{s}.{s}", .{ outer, joined });
    }

    pub fn part(t: *const Text, item: *const Ast.Item, kind: W.SyntaxKind, name: []const u8) error{OutOfMemory}!W.SyntaxPart {
        return .{
            .kind = kind,
            .name = .from(name),
            .doc = .from(item.doc orelse ""),
            .start = item.at,
            .end = item.end,
            .attributes = .from(try t.attributes(item.attributes)),
            .value = if (t.valueOf(item)) |v| .from(try t.written(v)) else .none,
            .type = .from(switch (item.kind) {
                inline .static, .field => |x| if (x.type) |is| t.source[is.at..is.end] else "",
                else => "",
            }),
        };
    }

    fn attributes(t: *const Text, all: []const Ast.Attribute) error{OutOfMemory}![]const W.SyntaxAttribute {
        const out = try t.a.alloc(W.SyntaxAttribute, all.len);
        for (all, out) |x, *to| {
            const args = x.args orelse &.{};
            const its = try t.a.alloc(W.SyntaxArgument, args.len);
            for (args, its, 0..) |arg, *one, i| {
                const end = if (i + 1 < args.len) args[i + 1].at else x.end - 1;
                const key = if (arg.key != null or arg.key_value != null) t.trimmed(.{ .start = arg.at, .end = arg.value.at }, ": \t\r\n") else null;
                one.* = .{
                    .name = .from(if (key) |k| t.source[k.start..k.end] else ""),
                    .value = try t.written(t.trimmed(.{ .start = arg.value.at, .end = end }, ", \t\r\n")),
                };
            }
            to.* = .{ .name = .from(try std.mem.join(t.a, ".", x.name)), .arguments = .from(its) };
        }
        return out;
    }

    fn trimmed(t: *const Text, span: Span, after: []const u8) Span {
        return .{ .start = span.start, .end = span.start + @as(u32, @intCast(std.mem.trimEnd(u8, t.source[span.start..span.end], after).len)) };
    }

    fn written(t: *const Text, span: Span) error{OutOfMemory}!W.SyntaxValue {
        const token = lang.lex.next(t.source, span.start);
        const quoted = token.tag == .string and token.start == span.start and token.end == span.end;
        const text = t.source[span.start..span.end];
        return .{ .text = .from(if (quoted) try lang.lex.unescaped(t.a, text[1 .. text.len - 1]) else text), .quoted = quoted };
    }

    /// The position of its default, after the `=`.
    fn valueOf(t: *const Text, item: *const Ast.Item) ?Span {
        const type_, const value = switch (item.kind) {
            .static => |x| .{ x.type orelse return null, x.default orelse return null },
            .field => |x| .{ x.type orelse return null, x.default orelse return null },
            else => return null,
        };
        var at = type_.end;
        // Past a bitfield's width, or its bits
        while (at < value.at) {
            const token = lang.lex.next(t.source, at);
            at = token.end;
            if (token.tag == .equal) break;
        } else return null;
        return t.trimmed(.{ .start = lang.lex.next(t.source, at).start, .end = item.end }, "; \t\r\n");
    }

    fn edit(t: *Text, start: u32, change: Change) Error!W.SyntaxEdit {
        const ast = try t.parse(t.source);
        const item = itemAt(ast.items, start) orelse return error.NotFound;
        const out = try switch (change) {
            .value => |v| t.putting(t.valueOf(item) orelse return error.NotFound, try spelled(t.a, v)),
            .attribute => |x| t.attributed(item, x),
            .remove => |name| t.without(item, name),
        };
        // The typed text could close it early
        const after = try std.mem.concat(t.a, u8, &.{ t.source[0..out.start], out.text.slice(), t.source[out.end..] });
        const then = t.parse(after) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
        if (then.items.len != ast.items.len or itemAt(then.items, start) == null) {
            t.why = "it's more than a value";
            return error.InvalidValue;
        }
        return out;
    }

    pub fn print(t: *const Text, comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(t.a, fmt, args);
    }

    pub fn putting(_: *const Text, span: Span, text: []const u8) W.SyntaxEdit {
        return .{ .start = span.start, .end = span.end, .text = .from(text) };
    }

    fn itemAt(items: []const Ast.Item, start: u32) ?*const Ast.Item {
        for (items) |*item| {
            if (item.at == start) return item;
            if (start < item.at or start >= item.end) continue;
            return itemAt(switch (item.kind) {
                .namespace => |x| x.items orelse continue,
                .container => |x| x.members,
                .interface => |x| x.members,
                .attribute => |x| x.members,
                else => return null,
            }, start);
        }
        return null;
    }

    fn named(item: *const Ast.Item, name: []const u8) ?usize {
        const short = last(name);
        for (item.attributes, 0..) |x, i| if (std.mem.eql(u8, x.name[x.name.len - 1], short)) return i;
        return null;
    }

    fn last(name: []const u8) []const u8 {
        return if (std.mem.findScalarLast(u8, name, '.')) |i| name[i + 1 ..] else name;
    }

    pub fn attributed(t: *const Text, item: *const Ast.Item, x: W.SyntaxAttribute) error{OutOfMemory}!W.SyntaxEdit {
        var out: std.ArrayList(u8) = .empty;
        const all = item.attributes;
        const at = named(item, x.name.slice());
        // It already has that name there
        try out.appendSlice(t.a, if (at) |i| try std.mem.join(t.a, ".", all[i].name) else x.name.slice());
        for (x.arguments.slice(), 0..) |arg, i| {
            try out.appendSlice(t.a, if (i == 0) "(" else ", ");
            if (arg.name.len > 0) try out.print(t.a, "{s}: ", .{arg.name.slice()});
            try out.appendSlice(t.a, try spelled(t.a, arg.value));
        }
        if (x.arguments.len > 0) try out.append(t.a, ')');
        if (at) |i| return t.putting(.{ .start = all[i].at, .end = all[i].end }, out.items);
        if (all.len > 0) return t.putting(.{ .start = all[all.len - 1].end, .end = all[all.len - 1].end }, try std.fmt.allocPrint(t.a, ", {s}", .{out.items}));
        // After its doc
        var token = lang.lex.next(t.source, item.at);
        while (token.tag == .doc) token = lang.lex.next(t.source, token.end);
        return t.putting(.{ .start = token.start, .end = token.start }, try std.fmt.allocPrint(t.a, "[{s}] ", .{out.items}));
    }

    /// Removes it with its comma, or with the brackets if it's the only one.
    fn without(t: *const Text, item: *const Ast.Item, name: []const u8) error{NotFound}!W.SyntaxEdit {
        const x = item.attributes[named(item, name) orelse return error.NotFound];
        const next = lang.lex.next(t.source, x.end);
        if (next.tag == .comma) return t.putting(.{ .start = x.at, .end = lang.lex.next(t.source, next.end).start }, "");
        var before: u32 = x.at;
        while (before > item.at and t.source[before - 1] != ',' and t.source[before - 1] != '[') before -= 1;
        if (before == item.at) return error.NotFound;
        if (t.source[before - 1] == ',') return t.putting(.{ .start = before - 1, .end = x.end }, "");
        return t.putting(.{ .start = before - 1, .end = lang.lex.next(t.source, next.end).start }, "");
    }

    pub fn spelled(a: Allocator, v: W.SyntaxValue) error{OutOfMemory}![]const u8 {
        const text = v.text.slice();
        if (!v.quoted) return a.dupe(u8, std.mem.trim(u8, text, " \t\r\n"));
        var out: std.ArrayList(u8) = .empty;
        try out.append(a, '"');
        for (text) |letter| switch (letter) {
            '"', '\\' => try out.appendSlice(a, &.{ '\\', letter }),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => try out.append(a, letter),
        };
        try out.append(a, '"');
        return out.items;
    }
};

const tests = struct {
    const testing = std.testing;

    const example =
        \\use Wraith;
        \\[Group("Fun")] namespace Fun {
        \\    /// How fast.
        \\    [Tweak] namespace Top {
        \\        [Label("Most"), Range(50, max: 400)] static most: f32 = 260;
        \\        static bare: string = "a \"b\"";
        \\        enum Who { player, rivals }
        \\        code lua {
        \\            x = 1
        \\        }
        \\    }
        \\}
        \\
    ;

    fn find(text: []const u8, what: []const u8) u32 {
        return @intCast(std.mem.find(u8, text, what).?);
    }

    test "what the cursor's in, the outermost first" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Text = .{ .a = arena.allocator(), .source = example };
        for ([_]struct { []const u8, []const []const u8 }{
            .{ "use", &.{} },
            .{ "[Group", &.{"Fun"} },
            .{ "/// How", &.{ "Fun", "Fun.Top" } },
            .{ "    [Tweak]", &.{ "Fun", "Fun.Top" } },
            .{ "260", &.{ "Fun", "Fun.Top", "Fun.Top.most" } },
            .{ "\n        static bare", &.{ "Fun", "Fun.Top", "Fun.Top.most" } },
            .{ "rivals", &.{ "Fun", "Fun.Top", "Fun.Top.Who", "Fun.Top.Who.rivals" } },
            .{ "x = 1", &.{ "Fun", "Fun.Top", "lua" } },
        }) |x| {
            errdefer std.debug.print("at {s}\n", .{x[0]});
            const found = try t.around(find(example, x[0]));
            try testing.expectEqual(x[1].len, found.len);
            for (x[1], found) |name, p| try testing.expectEqualStrings(name, p.name.slice());
        }
        const most = (try t.around(find(example, "260")))[2];
        try testing.expectEqualStrings("260", most.value.get().?.text.slice());
        const range = most.attributes.slice()[1].arguments.slice();
        try testing.expectEqualStrings("50", range[0].value.text.slice());
        try testing.expectEqualStrings("max", range[1].name.slice());
        try testing.expectEqualStrings("400", range[1].value.text.slice());
        const bare = (try t.around(find(example, "bare")))[2].value.get().?;
        try testing.expect(bare.quoted);
        try testing.expectEqualStrings("a \"b\"", bare.text.slice());

        t.source = "namespace A;\nstruct B { c: u8 = 1, d: u8 }\n";
        const c = try t.around(find(t.source, "1,"));
        try testing.expectEqual(3, c.len);
        try testing.expectEqualStrings("A.B.c", c[2].name.slice());
        try testing.expectEqualStrings("1", c[2].value.get().?.text.slice());

        t.source = "struct {";
        try testing.expectError(error.Unreadable, t.around(0));
        try testing.expect(t.why.len > 0);
    }

    test "an edit changes only what it's of" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const number = struct {
            fn of(text: []const u8) W.SyntaxValue {
                return .{ .text = .from(text) };
            }
        }.of;
        const label: W.SyntaxAttribute = .{ .name = .from("Label"), .arguments = .from(&[_]W.SyntaxArgument{.{ .value = .{ .text = .from("a \"b\""), .quoted = true } }}) };
        const range: W.SyntaxAttribute = .{ .name = .from("Range"), .arguments = .from(&[_]W.SyntaxArgument{.{ .name = .from("max"), .value = number("9") }}) };
        for ([_]struct { []const u8, Text.Change, []const u8 }{
            .{ "static a: i32 = 5;", .{ .value = number(" 6 ") }, "static a: i32 = 6;" },
            .{ "static a: i32 = 5;", .{ .attribute = label }, "[Label(\"a \\\"b\\\"\")] static a: i32 = 5;" },
            .{ "/// Doc\nstatic a: i32 = 5;", .{ .attribute = range }, "/// Doc\n[Range(max: 9)] static a: i32 = 5;" },
            .{ "[Wraith.Label(\"x\"), Step(5)] static a: i32 = 5;", .{ .attribute = label }, "[Wraith.Label(\"a \\\"b\\\"\"), Step(5)] static a: i32 = 5;" },
            .{ "[Step(5)] static a: i32 = 5;", .{ .attribute = range }, "[Step(5), Range(max: 9)] static a: i32 = 5;" },
            .{ "[Label(\"x\"), Step(5)] static a: i32 = 5;", .{ .remove = "Label" }, "[Step(5)] static a: i32 = 5;" },
            .{ "[Label(\"x\"), Step(5)] static a: i32 = 5;", .{ .remove = "Step" }, "[Label(\"x\")] static a: i32 = 5;" },
            .{ "[Step(5)] static a: i32 = 5;", .{ .remove = "Step" }, "static a: i32 = 5;" },
            .{ "/// Doc\n[Hidden]\n[Step(5)]\nstatic a: i32 = 5;", .{ .remove = "Step" }, "/// Doc\n[Hidden]\nstatic a: i32 = 5;" },
        }) |x| {
            var t: Text = .{ .a = a, .source = x[0] };
            const e = try t.edit(0, x[1]);
            try testing.expectEqualStrings(x[2], try std.mem.concat(a, u8, &.{ x[0][0..e.start], e.text.slice(), x[0][e.end..] }));
        }
        var t: Text = .{ .a = a, .source = "static a: i32 = 5;" };
        try testing.expectError(error.InvalidValue, t.edit(0, .{ .value = number("") }));
        try testing.expectError(error.InvalidValue, t.edit(0, .{ .value = number("5; static b: i32 = 1") }));
        try testing.expectError(error.NotFound, t.edit(0, .{ .remove = "Step" }));
        try testing.expectError(error.NotFound, t.edit(4, .{ .remove = "Step" }));
        // In a namespace
        t.source = example;
        const most = find(example, "[Label");
        try testing.expectEqual(find(example, "260"), (try t.edit(most, .{ .value = number("300") })).start);
    }
};

test {
    _ = tests;
    _ = members;
    _ = parts;
}
