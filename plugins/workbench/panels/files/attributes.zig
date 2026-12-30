//! A declaration's attributes, default and doc as text, and the edits that change them.

const std = @import("std");
const W = @import("wraith").Wraith;

pub const Which = enum { doc, start, label, least, most, step, unit, choices, title, mode, key, children, at, size, expect };

pub const Error = W.SyntaxError.Error || error{ OutOfMemory, NotANumber };

/// Where one's an argument.
const Place = struct { of: []const u8, name: []const u8, at: usize = 0, quoted: bool = false };

fn placeOf(part: *const W.SyntaxPart, which: Which) Place {
    return switch (which) {
        .doc, .start => unreachable,
        .label => .{ .of = "Label", .name = "text", .quoted = true },
        .least => .{ .of = "Range", .name = "min" },
        .most => .{ .of = "Range", .name = "max", .at = 1 },
        .step => .{ .of = "Step", .name = "by" },
        .unit => .{ .of = "Unit", .name = "text", .quoted = true },
        .choices => .{ .of = "Choices", .name = "list" },
        .title => .{ .of = kindOf(part) orelse "Tweak", .name = "title", .quoted = true },
        .mode => .{ .of = "Tweak", .name = "mode", .at = 1 },
        .key => .{ .of = "Key", .name = "chords", .quoted = true },
        .children => .{ .of = "Children", .name = "follow" },
        .at => .{ .of = patchOf(part) orelse "Patch", .name = "at" },
        .size => .{ .of = "Patch", .name = "size", .at = 1 },
        .expect => .{ .of = "Patch", .name = "expect", .at = 2, .quoted = true },
    };
}

fn firstOf(part: *const W.SyntaxPart, names: []const []const u8) ?[]const u8 {
    for (names) |name| if (find(part, name) != null) return name;
    return null;
}

/// `Tweak` or `Group`.
pub fn kindOf(part: *const W.SyntaxPart) ?[]const u8 {
    return firstOf(part, &.{ "Tweak", "Group" });
}

/// `Patch` or `Inject`.
pub fn patchOf(part: *const W.SyntaxPart) ?[]const u8 {
    return firstOf(part, &.{ "Patch", "Inject" });
}

pub fn find(part: *const W.SyntaxPart, name: []const u8) ?*const W.SyntaxAttribute {
    for (part.attributes.slice()) |*one| if (std.mem.eql(u8, shortOf(one.name.slice()), name)) return one;
    return null;
}

pub fn shortOf(name: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, name, '.')) |i| name[i + 1 ..] else name;
}

/// By its name, or by its place if it has none.
fn argumentOf(part: *const W.SyntaxPart, p: Place) ?*const W.SyntaxArgument {
    const all = (find(part, p.of) orelse return null).arguments.slice();
    for (all) |*one| if (std.mem.eql(u8, one.name.slice(), p.name)) return one;
    return if (p.at < all.len and all[p.at].name.len == 0) &all[p.at] else null;
}

/// As it's typed over, or empty if it's missing. In `a` or `part`.
pub fn now(a: std.mem.Allocator, part: *const W.SyntaxPart, which: Which) error{OutOfMemory}![]const u8 {
    switch (which) {
        .doc => return part.doc.slice(),
        .start => return if (part.value.get()) |v| v.text.slice() else "",
        else => {},
    }
    const text = (argumentOf(part, placeOf(part, which)) orelse return "").value.text.slice();
    return if (which == .choices) listed(a, text) else text;
}

/// What makes `which` be `to`, or null if it is already. In `a`, or good until the next.
pub fn edit(a: std.mem.Allocator, syntax: W.Syntax, text: []const u8, part: *const W.SyntaxPart, which: Which, to: []const u8) Error!?W.SyntaxEdit {
    if (std.mem.eql(u8, to, try now(a, part, which))) return null;
    switch (which) {
        .doc => return try syntax.setDoc(text, part.start, to),
        .start => return try syntax.setValue(text, part.start, .{ .text = .from(to), .quoted = (part.value.get() orelse return null).quoted }),
        .least, .most, .step, .size => if (to.len > 0 and !isNumber(to)) return error.NotANumber,
        else => {},
    }
    const p = placeOf(part, which);
    const value: ?W.SyntaxValue = if (to.len == 0) null else switch (which) {
        .at => place(to),
        .choices => .{ .text = .from(try list(a, to)) },
        else => .{ .text = .from(to), .quoted = p.quoted },
    };
    const all = try arguments(a, part, p, value);
    // Without any it says nothing, but for what makes it a tweak
    if (all.len == 0 and which != .title and which != .mode) return if (find(part, p.of) == null) null else try syntax.removeAttribute(text, part.start, p.of);
    return try syntax.setAttribute(text, part.start, .{ .name = .from(p.of), .arguments = .from(all) });
}

/// Its attribute's, with `value` at `p`.
fn arguments(a: std.mem.Allocator, part: *const W.SyntaxPart, p: Place, value: ?W.SyntaxValue) error{OutOfMemory}![]const W.SyntaxArgument {
    var out: std.ArrayList(W.SyntaxArgument) = .empty;
    const was = argumentOf(part, p);
    var gone = false;
    if (find(part, p.of)) |x| for (x.arguments.slice(), 0..) |*one, i| {
        var its = one.*;
        if (one == was) {
            its.value = value orelse {
                gone = true;
                continue;
            };
        } else if (gone and its.name.len == 0) {
            // What's after one that's gone isn't at its own place
            its.name = .from(nameAt(p.of, i));
        }
        try out.append(a, its);
    };
    if (was == null) if (value) |v| try out.append(a, .{ .name = .from(if (p.at == out.items.len and !anyNamed(out.items)) "" else p.name), .value = v });
    return out.items;
}

fn anyNamed(all: []const W.SyntaxArgument) bool {
    for (all) |*one| if (one.name.len > 0) return true;
    return false;
}

fn nameAt(of: []const u8, i: usize) []const u8 {
    if (std.mem.eql(u8, of, "Range")) return "max";
    if (std.mem.eql(u8, of, "Tweak")) return "mode";
    return if (i == 1) "size" else "expect";
}

/// An address is text, like `game.exe+0x10`, unless it's a signature, like `Sig("48 8B")`.
fn place(to: []const u8) W.SyntaxValue {
    const open = std.mem.findNone(u8, to, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_.") orelse to.len;
    const is_code = to[0] == '"' or (open > 0 and open < to.len and to[open] == '(' and to[to.len - 1] == ')');
    return .{ .text = .from(to), .quoted = !is_code };
}

/// `{ "a", "b" }` as `a, b`, or as it is if that can't be read back.
fn listed(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const inner = trimmed(if (text.len > 1 and text[0] == '{' and text[text.len - 1] == '}') text[1 .. text.len - 1] else return text);
    if (std.mem.findScalar(u8, inner, '\\') != null) return text;
    var out: std.ArrayList(u8) = .empty;
    var rest = inner;
    while (rest.len > 0) {
        if (rest[0] != '"') return text;
        const end = std.mem.findScalarPos(u8, rest, 1, '"') orelse return text;
        const one = rest[1..end];
        if (one.len == 0 or std.mem.findScalar(u8, one, ',') != null or trimmed(one).len != one.len) return text;
        if (out.items.len > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, one);
        rest = std.mem.trimStart(u8, rest[end + 1 ..], ", \t\r\n");
    }
    return out.items;
}

/// The other way.
fn list(a: std.mem.Allocator, to: []const u8) error{OutOfMemory}![]const u8 {
    if (to[0] == '{') return to;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    var parts = std.mem.splitScalar(u8, to, ',');
    while (parts.next()) |one| if (trimmed(one).len > 0) {
        try out.appendSlice(a, if (out.items.len > 1) ", \"" else " \"");
        for (trimmed(one)) |letter| {
            if (letter == '"' or letter == '\\') try out.append(a, '\\');
            try out.append(a, letter);
        }
        try out.append(a, '"');
    };
    try out.appendSlice(a, " }");
    return out.items;
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

pub fn isNumber(text: []const u8) bool {
    if (std.fmt.parseFloat(f64, text)) |n| return std.math.isFinite(n) else |_| {}
    _ = std.fmt.parseInt(i128, text, 0) catch return false;
    return true;
}

const tests = struct {
    const testing = std.testing;

    fn arg(name: []const u8, text: []const u8) W.SyntaxArgument {
        return .{ .name = .from(name), .value = .{ .text = .from(text) } };
    }

    fn having(attribute: *const W.SyntaxAttribute) W.SyntaxPart {
        return .{ .kind = .variable, .name = .from("A.b"), .doc = .empty, .start = 0, .end = 0, .attributes = .from(attribute[0..1]), .value = .none };
    }

    test now {
        const eql = testing.expectEqualStrings;
        const a = testing.allocator;
        const both: W.SyntaxAttribute = .{ .name = .from("Wraith.Range"), .arguments = .from(&[_]W.SyntaxArgument{ arg("", "5"), arg("", "9") }) };
        var part = having(&both);
        try eql("5", try now(a, &part, .least));
        try eql("9", try now(a, &part, .most));
        try eql("", try now(a, &part, .step));
        const most: W.SyntaxAttribute = .{ .name = .from("Range"), .arguments = .from(&[_]W.SyntaxArgument{arg("max", "9")}) };
        part = having(&most);
        try eql("", try now(a, &part, .least));
        try eql("9", try now(a, &part, .most));
    }

    test arguments {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const patch: W.SyntaxAttribute = .{ .name = .from("Patch"), .arguments = .from(&[_]W.SyntaxArgument{ arg("", "x"), arg("", "5"), arg("", "76") }) };
        var part = having(&patch);
        // One that's gone leaves the next with its name
        const without = try arguments(a, &part, placeOf(&part, .size), null);
        try testing.expectEqual(2, without.len);
        try testing.expectEqualStrings("expect", without[1].name.slice());
        const other = try arguments(a, &part, placeOf(&part, .at), place("y"));
        try testing.expectEqualStrings("y", other[0].value.text.slice());
        try testing.expectEqual(3, other.len);
        const bare: W.SyntaxAttribute = .{ .name = .from("Patch"), .arguments = .from(&[_]W.SyntaxArgument{arg("", "x")}) };
        part = having(&bare);
        const more = try arguments(a, &part, placeOf(&part, .expect), .{ .text = .from("76"), .quoted = true });
        try testing.expectEqualStrings("expect", more[1].name.slice());
        const tweak: W.SyntaxAttribute = .{ .name = .from("Tweak"), .arguments = .from(&[_]W.SyntaxArgument{ arg("", "Heal"), arg("", "once") }) };
        part = having(&tweak);
        try testing.expectEqualStrings("once", try now(a, &part, .mode));
        const untitled = try arguments(a, &part, placeOf(&part, .title), null);
        try testing.expectEqualStrings("mode", untitled[0].name.slice());
    }

    test place {
        for ([_]struct { []const u8, bool }{ .{ "game.exe+0x10", true }, .{ "(kai.hp)+8", true }, .{ "Sig(\"48 8B\", Rip)", false }, .{ "\"x\"", false }, .{ "[player.base]+0x10", true } }) |x| try testing.expectEqual(x[1], place(x[0]).quoted);
    }

    test listed {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expectEqualStrings("5: Five, Six", try listed(a, "{ \"5: Five\", \"Six\" }"));
        try testing.expectEqualStrings("{ \"5: Five\", \"Six\" }", try list(a, "5: Five,  Six,"));
        // A comma in one would split it
        try testing.expectEqualStrings("{ \"a, b\" }", try listed(a, "{ \"a, b\" }"));
        try testing.expectEqualStrings("{ \"a, b\" }", try list(a, "{ \"a, b\" }"));
    }
};

test {
    _ = tests;
}
