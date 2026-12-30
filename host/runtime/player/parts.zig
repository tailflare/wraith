//! Edits a declaration by where it starts, or adds one to a namespace or file.

const std = @import("std");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const layout = @import("members.zig");
const Text = @import("Syntax.zig").Text;
const W = wraith.Wraith;
const Ast = lang.Ast;
const Error = Text.Error;

pub const Change = union(enum) {
    name: []const u8,
    type: []const u8,
    doc: []const u8,
    remove,
};

/// Declarations beside each other, and the full name of what they're in.
const Scope = struct { items: []const Ast.Item, outer: []const u8 };
const Found = struct { item: *const Ast.Item, scope: Scope };

/// What's directly in the namespace at `start`, or in the file.
pub fn inside(t: *Text, start: ?u32) Error![]const W.SyntaxPart {
    const ast = try t.parse(t.source);
    const in, _ = try scopeOf(t, ast.items, start);
    var out: std.ArrayList(W.SyntaxPart) = .empty;
    for (in.items) |*item| {
        const kind, const name = switch (item.kind) {
            .use, .targets, .define => continue,
            .code => |x| .{ W.SyntaxKind.code, x.language },
            else => .{ kindOf(item), try t.join(in.outer, &.{nameOf(item).?}) },
        };
        try out.append(t.a, try t.part(item, kind, name));
    }
    return out.items;
}

pub fn edit(t: *Text, start: u32, change: Change) Error!W.SyntaxEdit {
    const ast = try t.parse(t.source);
    const item = (try find(t, .{ .items = ast.items, .outer = "" }, start) orelse return missing(t, "nothing starts there")).item;
    const out = switch (change) {
        .name => |to| try rename(t, item, to),
        .type => |to| t.putting(.{ .start = (try typeOf(t, item)).at, .end = (try typeOf(t, item)).end }, trimmed(to)),
        .doc => |to| try document(t, item, to),
        .remove => try remove(t, item),
    };
    const then = try after(t, out);
    const gone = if (change == .remove) 1 + countOf(item) else 0;
    if (countAll(then.items) != countAll(ast.items) - gone) return invalid(t);
    if (change == .remove) return out;
    const now = (try find(t, .{ .items = then.items, .outer = "" }, start) orelse return invalid(t)).item;
    switch (change) {
        .name => |to| if (!std.mem.eql(u8, nameOf(now).?, trimmed(to)) or pathLen(now) != pathLen(item)) return invalid(t),
        .type => |to| {
            const is = try typeOf(t, now);
            if (is.end - is.at != trimmed(to).len) return invalid(t);
        },
        else => {},
    }
    return out;
}

/// Adds `declaration` to the namespace at `start`, or to the file. Values go before code.
pub fn add(t: *Text, start: ?u32, declaration: []const u8) Error!W.SyntaxEdit {
    const written = trimmed(declaration);
    const alone = t.parse(written) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
    if (alone.items.len != 1) return invalid(t);
    const ast = try t.parse(t.source);
    const in, const holder = try scopeOf(t, ast.items, start);
    const out = try place(t, in.items, holder, written, alone.items[0].kind == .static);
    if (countAll((try after(t, out)).items) != countAll(ast.items) + countAll(alone.items)) return invalid(t);
    return out;
}

fn place(t: *Text, items: []const Ast.Item, holder: ?*const Ast.Item, written: []const u8, is_value: bool) error{OutOfMemory}!W.SyntaxEdit {
    if (is_value) {
        var last: ?*const Ast.Item = null;
        var first: ?*const Ast.Item = null;
        for (items) |*one| switch (one.kind) {
            .static => last = one,
            .use, .targets, .define => {},
            else => if (first == null) {
                first = one;
            },
        };
        if (last) |x| if (layout.startsLine(t.source, x.at)) {
            const margin = layout.marginAt(t.source, x.at);
            const at = pastNote(t.source, x.end);
            return t.putting(.{ .start = at, .end = at }, try t.print("\n{s}{s}", .{ margin, try indented(t, written, margin) }));
        };
        if (last == null) if (first) |x| if (layout.startsLine(t.source, x.at)) {
            const margin = layout.marginAt(t.source, x.at);
            return t.putting(.{ .start = x.at, .end = x.at }, try t.print("{s}\n\n{s}", .{ try indented(t, written, margin), margin }));
        };
    }
    const close: u32 = if (holder) |x| x.end - 1 else @intCast(t.source.len);
    const end: u32 = @intCast(std.mem.trimEnd(u8, t.source[0..close], " \t\r\n").len);
    const span: Text.Span = .{ .start = end, .end = close };
    const x = holder orelse return t.putting(span, try t.print("{s}{s}\n", .{ if (end > 0) "\n\n" else "", written }));
    const outer = layout.marginAt(t.source, x.at);
    const margin = try t.print("{s}    ", .{outer});
    return t.putting(span, try t.print("{s}{s}{s}\n{s}", .{ if (items.len > 0) "\n\n" else "\n", margin, try indented(t, written, margin), outer }));
}

/// Past `at` and a comment after it on its line.
fn pastNote(source: []const u8, at: u32) u32 {
    const line = source[at .. std.mem.findScalarPos(u8, source, at, '\n') orelse source.len];
    const rest = std.mem.trim(u8, line, " \t\r");
    return if (std.mem.startsWith(u8, rest, "//")) at + @as(u32, @intCast(std.mem.trimEnd(u8, line, " \t\r").len)) else at;
}

/// With `margin` before each line but the first.
fn indented(t: *Text, text: []const u8, margin: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var is_first = true;
    while (lines.next()) |line| : (is_first = false) {
        if (!is_first) try out.append(t.a, '\n');
        if (!is_first and trimmed(line).len > 0) try out.appendSlice(t.a, margin);
        try out.appendSlice(t.a, line);
    }
    return out.items;
}

fn rename(t: *Text, item: *const Ast.Item, to: []const u8) Error!W.SyntaxEdit {
    const name = nameOf(item) orelse return missing(t, "it has no name");
    const at: u32 = @intCast(@intFromPtr(name.ptr) - @intFromPtr(t.source.ptr));
    return t.putting(.{ .start = at, .end = at + @as(u32, @intCast(name.len)) }, trimmed(to));
}

fn typeOf(t: *Text, item: *const Ast.Item) Error!*const Ast.Type {
    return switch (item.kind) {
        .static => |x| x.type,
        .field => |x| x.type,
        else => null,
    } orelse missing(t, "it has no type");
}

fn document(t: *Text, item: *const Ast.Item, to: []const u8) Error!W.SyntaxEdit {
    var token = lang.lex.next(t.source, item.at);
    while (token.tag == .doc) token = lang.lex.next(t.source, token.end);
    var out: std.ArrayList(u8) = .empty;
    const text = trimmed(to);
    if (text.len > 0) {
        const margin = if (layout.startsLine(t.source, item.at)) layout.marginAt(t.source, item.at) else "";
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const said = std.mem.trimEnd(u8, line, " \t\r");
            try out.print(t.a, "///{s}{s}\n{s}", .{ if (said.len > 0) " " else "", said, margin });
        }
    }
    return t.putting(.{ .start = item.at, .end = token.start }, out.items);
}

fn remove(t: *Text, item: *const Ast.Item) Error!W.SyntaxEdit {
    if (item.kind == .namespace and item.kind.namespace.items == null) return missing(t, "the rest of the file is in it");
    var span = layout.withComma(t.source, .{ .start = item.at, .end = item.end });
    // Not leaving two blank lines, or one before a `}`
    const above = t.source[0..span.start];
    const below = t.source[span.end..];
    const next = std.mem.trimStart(u8, below, " \t\r");
    if (std.mem.endsWith(u8, above, "\n\n") and (next.len == 0 or next[0] == '\n' or next[0] == '}')) span.start -= 1;
    return t.putting(span, "");
}

/// What the text is with `e` made.
fn after(t: *Text, e: W.SyntaxEdit) Error!Ast {
    const text = try std.mem.concat(t.a, u8, &.{ t.source[0..e.start], e.text.slice(), t.source[e.end..] });
    return t.parse(text) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
}

/// The one at `start`'s, with it if it has braces, or the file's.
fn scopeOf(t: *Text, items: []const Ast.Item, start: ?u32) Error!struct { Scope, ?*const Ast.Item } {
    const file: Scope = .{ .items = items, .outer = "" };
    const at = start orelse {
        var in = file;
        for (items, 1..) |*item, next| if (isRest(item)) {
            in = .{ .items = items[next..], .outer = try t.join("", item.kind.namespace.name) };
        };
        return .{ in, null };
    };
    const found = try find(t, file, at) orelse return missing(t, "nothing starts there");
    if (found.item.kind != .namespace) return missing(t, "it isn't a namespace");
    const n = found.item.kind.namespace;
    const outer = try t.join(found.scope.outer, n.name);
    if (n.items) |its| return .{ .{ .items = its, .outer = outer }, found.item };
    const next = (@intFromPtr(found.item) - @intFromPtr(items.ptr)) / @sizeOf(Ast.Item) + 1;
    return .{ .{ .items = items[next..], .outer = outer }, null };
}

fn find(t: *const Text, in: Scope, start: u32) error{OutOfMemory}!?Found {
    var outer = in.outer;
    for (in.items) |*item| {
        if (item.at == start) return .{ .item = item, .scope = .{ .items = in.items, .outer = outer } };
        if (isRest(item)) {
            outer = try t.join(in.outer, item.kind.namespace.name);
            continue;
        }
        if (start < item.at or start >= item.end) continue;
        const its, const path: Ast.Path = switch (item.kind) {
            .namespace => |x| .{ x.items.?, x.name },
            .container => |x| .{ x.members, x.name },
            else => return null,
        };
        return find(t, .{ .items = its, .outer = try t.join(outer, path) }, start);
    }
    return null;
}

/// It's `namespace X;`, for the rest of the file.
fn isRest(item: *const Ast.Item) bool {
    return item.kind == .namespace and item.kind.namespace.items == null;
}

fn kindOf(item: *const Ast.Item) W.SyntaxKind {
    return switch (item.kind) {
        .namespace => .namespace,
        .function => .function,
        .field => .field,
        .static => .variable,
        .constant => .constant,
        else => .type,
    };
}

/// The last word of it.
fn nameOf(item: *const Ast.Item) ?[]const u8 {
    return switch (item.kind) {
        .use, .targets, .define, .code => null,
        .attribute => |x| x.name,
        .constant => |x| x.name,
        .field => |x| x.name,
        .static => |x| x.name,
        inline else => |x| x.name[x.name.len - 1],
    };
}

fn pathLen(item: *const Ast.Item) usize {
    return switch (item.kind) {
        .use, .targets, .define, .code, .attribute, .constant, .field, .static => 1,
        inline else => |x| x.name.len,
    };
}

fn countAll(items: []const Ast.Item) usize {
    var n = items.len;
    for (items) |*one| n += countOf(one);
    return n;
}

/// How many are in it.
fn countOf(item: *const Ast.Item) usize {
    return switch (item.kind) {
        .namespace => |x| countAll(x.items orelse &.{}),
        .container => |x| countAll(x.members),
        .interface => |x| countAll(x.members),
        else => 0,
    };
}

fn missing(t: *Text, why: []const u8) error{NotFound} {
    t.why = why;
    return error.NotFound;
}

fn invalid(t: *Text) error{InvalidValue} {
    t.why = "it's more than one thing";
    return error.InvalidValue;
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

const tests = struct {
    const testing = std.testing;

    const fun =
        \\use Wraith;
        \\
        \\[Group("Fun")]
        \\namespace Fun {
        \\    /// How fast.
        \\    [Tweak("Top")]
        \\    namespace Top {
        \\        [Range(1, 9)] static most: f32 = 2; // times
        \\
        \\        [Inject("game.exe+0x10")]
        \\        code asm {
        \\            nop
        \\        }
        \\    }
        \\}
        \\
    ;

    fn startOf(source: []const u8, what: []const u8) u32 {
        return @intCast(std.mem.find(u8, source, what).?);
    }

    fn expectMade(source: []const u8, e: Error!W.SyntaxEdit, t: *const Text, want: []const u8) !void {
        const x = e catch |err| {
            std.debug.print("{t}: {s}\n", .{ err, t.why });
            return err;
        };
        const got = try std.mem.concat(testing.allocator, u8, &.{ source[0..x.start], x.text.slice(), source[x.end..] });
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }

    test inside {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Text = .{ .a = arena.allocator(), .source = fun };
        const top = try inside(&t, null);
        try testing.expectEqual(1, top.len);
        const tweaks = try inside(&t, top[0].start);
        try testing.expectEqualStrings("Fun.Top", tweaks[0].name.slice());
        try testing.expectEqualStrings("How fast.", tweaks[0].doc.slice());
        const its = try inside(&t, tweaks[0].start);
        try testing.expectEqual(2, its.len);
        try testing.expectEqualStrings("Fun.Top.most", its[0].name.slice());
        try testing.expectEqualStrings("f32", its[0].type.slice());
        try testing.expectEqual(W.SyntaxKind.code, its[1].kind);
        try testing.expectError(error.NotFound, inside(&t, its[0].start));

        t.source = "namespace A;\nstatic b: i32 = 1;\n";
        for ([_]?u32{ null, 0 }) |start| {
            const rest = try inside(&t, start);
            try testing.expectEqual(1, rest.len);
            try testing.expectEqualStrings("A.b", rest[0].name.slice());
        }
    }

    test "values go before code, and the rest last" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Text = .{ .a = arena.allocator(), .source = fun };
        const line = "static most: f32 = 2; // times\n";
        const cut = startOf(fun, line) + line.len;
        try expectMade(fun, add(&t, startOf(fun, "/// How"), "static least: i32 = 1;"), &t, try t.print("{s}        static least: i32 = 1;\n{s}", .{ fun[0..cut], fun[cut..] }));
        const close = startOf(fun, "\n}\n");
        try expectMade(fun, add(&t, startOf(fun, "[Group"), "[Tweak(\"B\")]\nnamespace B {\n    code lua {\n        x()\n    }\n}"), &t, try std.mem.concat(t.a, u8, &.{
            fun[0..close],
            \\
            \\
            \\    [Tweak("B")]
            \\    namespace B {
            \\        code lua {
            \\            x()
            \\        }
            \\    }
            \\}
            \\
        }));
        try expectMade(fun, add(&t, null, "namespace C {}"), &t, fun ++ "\nnamespace C {}\n");
        t.source = "";
        try expectMade("", add(&t, null, "namespace C {}"), &t, "namespace C {}\n");
        t.source = "namespace C {}";
        try expectMade(t.source, add(&t, 0, "static a: i32 = 1;"), &t, "namespace C {\n    static a: i32 = 1;\n}");
        t.source = "namespace C {\n    code lua {\n        x()\n    }\n}";
        try expectMade(t.source, add(&t, 0, "static a: i32 = 1;"), &t, "namespace C {\n    static a: i32 = 1;\n\n    code lua {\n        x()\n    }\n}");
    }

    test "names, types and docs change, and nothing else" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const one = "/// Old\n/// doc\nstatic a: i32 = 5;";
        for ([_]struct { []const u8, Change, []const u8 }{
            .{ one, .{ .name = "b" }, "/// Old\n/// doc\nstatic b: i32 = 5;" },
            .{ one, .{ .type = "*Enemy" }, "/// Old\n/// doc\nstatic a: *Enemy = 5;" },
            .{ one, .{ .doc = "New\n\nmore" }, "/// New\n///\n/// more\nstatic a: i32 = 5;" },
            .{ one, .{ .doc = "" }, "static a: i32 = 5;" },
            .{ "    namespace A {}", .{ .doc = "x" }, "    /// x\n    namespace A {}" },
            .{ "namespace A.B {}", .{ .name = "C" }, "namespace A.C {}" },
        }) |x| {
            var t: Text = .{ .a = arena.allocator(), .source = x[0] };
            try expectMade(x[0], edit(&t, @intCast(std.mem.findNone(u8, x[0], " ").?), x[1]), &t, x[2]);
        }
    }

    test "what's removed takes its lines" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Text = .{ .a = arena.allocator(), .source = fun };
        try expectMade(fun, edit(&t, startOf(fun, "/// How"), .remove), &t, "use Wraith;\n\n[Group(\"Fun\")]\nnamespace Fun {\n}\n");
        const code = startOf(fun, "\n        [Inject");
        try expectMade(fun, edit(&t, startOf(fun, "[Inject"), .remove), &t, try t.print("{s}    }}\n}}\n", .{fun[0..code]}));
    }

    test "text that's more than it should be is refused" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Text = .{ .a = arena.allocator(), .source = fun };
        const most = startOf(fun, "[Range");
        for ([_]Change{ .{ .name = "a b" }, .{ .name = "" }, .{ .name = "a: i32; static b" }, .{ .type = "i32 = 4" }, .{ .type = "" }, .{ .type = "i32; static b: i32" } }) |x| {
            t.why = "";
            try testing.expectError(error.InvalidValue, edit(&t, most, x));
            try testing.expect(t.why.len > 0);
        }
        for ([_][]const u8{ "", "static a: i32 = 1; static b: i32 = 1;", "static a: i32 = 1; }", "a" }) |x| try testing.expectError(error.InvalidValue, add(&t, null, x));
        try testing.expectError(error.NotFound, edit(&t, startOf(fun, "[Inject"), .{ .name = "x" }));
        try testing.expectError(error.NotFound, edit(&t, startOf(fun, "[Inject"), .{ .type = "x" }));
        try testing.expectError(error.NotFound, add(&t, most, "static a: i32 = 1;"));
    }
};

test {
    _ = tests;
}
