//! Splits a line of code into coloured spans. Only goes by looks: a capital means a type, and a bracket after a name means a function.

const std = @import("std");
const Languages = @import("Languages.zig");
const Language = Languages.Language;
const Text = Languages.Text;

pub const Kind = enum { plain, comment, string, escape, number, constant, keyword, operator, type, function, attribute, punctuation };

pub const Span = struct { end: u32, kind: Kind };

/// What a line starts inside: a string or comment from an earlier line, and any around it.
pub const State = struct {
    all: [deepest]Inside = @splat(.{}),
    len: u8 = 0,

    /// Set for code embedded in another language's.
    within: ?Within = null,

    /// Past this, code in a string is as the string.
    const deepest = 8;

    fn top(s: *State) ?*Inside {
        return if (s.len == 0) null else &s.all[s.len - 1];
    }

    fn push(s: *State, i: Inside) void {
        s.all[s.len] = i;
        s.len += 1;
    }

    fn pop(s: *State) void {
        s.len -= 1;
        s.all[s.len] = .{};
    }
};

const Within = struct {
    /// Null if there's no file for it, so it's plain.
    language: ?*const Language,

    /// How far in the line it started on is. It ends at the first `}` as far in, or less.
    indent: u32,
};

const Inside = struct {
    what: enum { string, comment, code } = .string,

    /// The string or comment it's in, or that its code is in.
    text: ?*const Text = null,

    /// How many of its `fill` it has, or how many brackets are open in its code.
    count: u32 = 0,
};

/// Writes `text`'s spans to `out` and returns the state for the next line. No newline in `text`. `all` has the languages for embedded code.
pub fn line(a: std.mem.Allocator, all: *Languages, language: *const Language, text: []const u8, from: State, out: *std.ArrayList(Span)) error{OutOfMemory}!State {
    out.clearRetainingCapacity();
    var state = from;
    const indent: u32 = @intCast(std.mem.findNone(u8, text, " \t") orelse text.len);
    if (state.within) |x| {
        if (indent == text.len or text[indent] != '}' or indent > x.indent) {
            state = try part(a, x.language, text, 0, state, out);
            state.within = x;
            return state;
        }
        state = .{};
    }
    var s: Scanner = .{ .a = a, .all = all, .l = language, .text = text, .state = state, .out = out };
    while (s.at < text.len) {
        const in = s.state.top();
        if (in == null or in.?.what == .code) try s.code() else try s.inside(in.?);
        const x = s.begins orelse continue;
        s.begins = null;
        // One that ends on its line does at its last `}`
        const end = std.mem.findScalarLast(u8, text, '}') orelse 0;
        if (end >= s.at) {
            _ = try part(a, x, text[0..end], s.at, .{}, out);
            s.at = end;
        } else if (std.mem.trim(u8, s.rest(), " \t\r").len == 0) {
            try s.add(s.rest().len, .plain);
            return .{ .within = .{ .language = x, .indent = indent } };
        }
    }
    return s.over();
}

/// All of `text` from `at`, in `language`.
fn part(a: std.mem.Allocator, language: ?*const Language, text: []const u8, at: usize, state: State, out: *std.ArrayList(Span)) error{OutOfMemory}!State {
    const l = language orelse {
        if (text.len > at) try out.append(a, .{ .end = @intCast(text.len), .kind = .plain });
        return .{};
    };
    var s: Scanner = .{ .a = a, .all = null, .l = l, .text = text, .at = at, .state = state, .out = out };
    while (s.at < text.len) {
        const in = s.state.top();
        if (in == null or in.?.what == .code) try s.code() else try s.inside(in.?);
    }
    return s.over();
}

const Scanner = struct {
    a: std.mem.Allocator,

    /// Null in embedded code.
    all: ?*Languages,

    l: *const Language,
    text: []const u8,
    at: usize = 0,
    state: State,
    out: *std.ArrayList(Span),

    /// What was before, past any space.
    before: enum { start, value, dot, type, attribute, other } = .start,

    /// Brackets open in this line, and how many were as its attributes began.
    open: u32 = 0,
    attributes: ?u32 = null,

    /// The line ended in `\`, so a string continues.
    escaped_end: bool = false,

    /// The last word was `code`, or a language's name with its code after it.
    said_code: bool = false,
    names: ??*const Language = null,

    /// It's past the brace that starts code, in this.
    begins: ??*const Language = null,

    /// The state for the next line. Anything that ends with its line is closed, along with what's in it.
    fn over(s: *Scanner) State {
        for (s.state.all[0..s.state.len], 0..) |i, n| {
            if (i.what != .string or i.text.?.lines or s.escaped_end) continue;
            while (s.state.len > n) s.state.pop();
            break;
        }
        return s.state;
    }

    fn add(s: *Scanner, len: usize, kind: Kind) error{OutOfMemory}!void {
        if (len == 0) return;
        s.at += len;
        const all = s.out.items;
        if (all.len > 0 and all[all.len - 1].kind == kind) {
            all[all.len - 1].end = @intCast(s.at);
        } else try s.out.append(s.a, .{ .end = @intCast(s.at), .kind = kind });
    }

    fn rest(s: *const Scanner) []const u8 {
        return s.text[s.at..];
    }

    /// Scans to the end of a string or comment, or past an escape or the start of code in it.
    fn inside(s: *Scanner, in: *Inside) error{OutOfMemory}!void {
        const kind: Kind = if (in.what == .comment) .comment else .string;
        const t = s.rest();
        const text = in.text.?;
        for (0..t.len) |i| {
            const r = t[i..];
            for (text.escapes) |e| if (std.mem.startsWith(u8, r, e)) {
                try s.add(i, kind);
                if (e.len == 1 and r.len == 1) s.escaped_end = true;
                return s.add(if (e.len == 1) escapeLen(r) else e.len, .escape);
            };
            if (text.code) |c| if (std.mem.startsWith(u8, r, c[0]) and s.state.len < State.deepest) {
                try s.add(i, kind);
                try s.add(c[0].len, .escape);
                s.state.push(.{ .what = .code, .text = text });
                s.before = .other;
                return;
            };
            if (endLen(text, in.count, r)) |n| {
                try s.add(i + n, kind);
                s.state.pop();
                if (in.what != .comment) s.before = .value;
                return;
            }
        }
        try s.add(t.len, kind);
    }

    fn code(s: *Scanner) error{OutOfMemory}!void {
        const t = s.rest();
        const c = t[0];
        const is = &s.l.is;
        if (std.ascii.isWhitespace(c)) return s.add(1, .plain);
        for (is.comments) |*x| if (beginLen(x, t)) |n| {
            if (x.end == null or s.state.len == State.deepest) return s.add(t.len, .comment);
            try s.add(n, .comment);
            return s.state.push(.{ .what = .comment, .text = x, .count = @intCast(n - x.begin.len) });
        };
        if (s.before == .start and is.directives.len > 0 and std.mem.startsWith(u8, t, is.directives)) {
            s.before = .other;
            return s.add(is.directives.len + wordLen(t[is.directives.len..], ""), .keyword);
        }
        if (s.state.len < State.deepest) for (is.strings) |*x| if (beginLen(x, t)) |n| {
            if (is.named.len > 0) if (quotedLen(x, t)) |all| if (startsPast(t[all..], is.named)) {
                s.before = .value;
                return s.add(all, .attribute);
            };
            try s.add(n, .string);
            return s.state.push(.{ .text = x, .count = @intCast(n - x.begin.len) });
        };
        if (std.ascii.isDigit(c) or (c == '.' and t.len > 1 and std.ascii.isDigit(t[1]) and s.before != .value)) {
            s.before = .value;
            return s.add(numberLen(t), .number);
        }
        const n = wordLen(t, is.letters);
        if (n > 0) return s.word(t[0..n]);
        if (is.regexes and c == '/' and s.before != .value) if (regexLen(t)) |r| {
            s.before = .value;
            return s.add(r, .string);
        };
        try s.sign(t);
    }

    fn word(s: *Scanner, name: []const u8) error{OutOfMemory}!void {
        const is = &s.l.is;
        const before = s.before;
        const next = std.mem.trimStart(u8, s.text[s.at + name.len ..], " \t");
        const named = is.named.len > 0 and std.mem.startsWith(u8, next, is.named);
        const after_code = s.said_code;
        s.said_code = false;
        if (is.code) if (s.all) |all| if (std.mem.startsWith(u8, next, "{") and before != .type and before != .dot) {
            const of = all.named(name);
            if (of != null or after_code) {
                s.names = of;
                s.before = .other;
                return s.add(name.len, .keyword);
            }
        };
        const first = is.instructions and before == .start;
        if (first and std.mem.startsWith(u8, next, ":")) return s.add(name.len, .function);
        s.before = .value;
        // A name that's also a keyword is still a name
        if (before != .dot and !named) if (Languages.wordOf(s.l, name)) |k| {
            s.said_code = std.mem.eql(u8, name, "code");
            if (k == .keyword) s.before = if (first) .start else if (s.l.types_after.contains(name)) .type else .other;
            return s.add(name.len, k);
        };
        if (first) return s.add(name.len, .keyword);
        const capital = std.ascii.isUpper(name[0]);
        const kind: Kind = if (before == .attribute and (s.attributes == null or (next.len > 0 and std.mem.findScalar(u8, "(],", next[0]) != null)))
            .attribute
        else if (before == .type)
            .type
        else if (std.mem.startsWith(u8, pastTypes(next), "("))
            .function
        else if (capital and before != .dot and !named and (is.capitals == .types or (is.capitals == .some and isTypeBefore(next))))
            .type
        else
            .plain;
        try s.add(name.len, kind);
    }

    fn sign(s: *Scanner, t: []const u8) error{OutOfMemory}!void {
        const c = t[0];
        if (c == '{') s.begins = s.names;
        s.names = null;
        if (s.state.top()) |in| {
            const end = in.text.?.code.?[1];
            if (in.count == 0 and std.mem.startsWith(u8, t, end)) {
                try s.add(end.len, .escape);
                return s.state.pop();
            }
            if (opens(c)) in.count += 1;
            if (closes(c)) in.count -|= 1;
        }
        const before = s.before;
        s.before = if (closes(c)) .value else .other;
        if (c == ':' and before == .start and s.l.is.instructions) s.before = .start;
        if (c == '.') s.before = if (std.mem.startsWith(u8, t, "..")) .other else .dot;

        const attributes = s.l.is.attributes;
        if (attributes.len > 0 and before != .value and std.mem.startsWith(u8, t, attributes)) {
            if (std.mem.eql(u8, attributes, "[")) s.attributes = s.open + 1;
            s.before = .attribute;
        } else if (c == ',' and s.attributes == s.open) s.before = .attribute;
        // After `:` it's a base type, unless it's `a ? b : c`
        if (c == ':' and s.l.is.capitals == .some and std.mem.findScalar(u8, s.text[0..s.at], '?') == null) s.before = .type;

        if (opens(c)) s.open += 1;
        if (closes(c)) {
            if (s.attributes == s.open) {
                s.attributes = null;
                // What they're on is next, as at a line's start
                s.before = .other;
            }
            s.open -|= 1;
        }
        try s.add(1, if (std.mem.findScalar(u8, "()[]{},;:.", c) != null) .punctuation else .operator);
    }
};

fn opens(c: u8) bool {
    return c == '(' or c == '[' or c == '{';
}

fn closes(c: u8) bool {
    return c == ')' or c == ']' or c == '}';
}

fn run(t: []const u8, c: u8) usize {
    return std.mem.findNone(u8, t, &.{c}) orelse t.len;
}

fn startsPast(t: []const u8, what: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, t, " \t"), what);
}

/// How long what starts `x` is, or null if it's not at `t`.
fn beginLen(x: *const Text, t: []const u8) ?usize {
    const fill = x.fill orelse return if (std.mem.startsWith(u8, t, x.begin)) x.begin.len else null;
    const last = x.begin.len - 1;
    if (!std.mem.startsWith(u8, t, x.begin[0..last])) return null;
    const n = last + run(t[last..], fill[0]);
    return if (n < t.len and t[n] == x.begin[last]) n + 1 else null;
}

fn endLen(x: *const Text, count: u32, t: []const u8) ?usize {
    const end = x.end orelse return null;
    if (t[0] != end[0]) return null;
    const n = if (x.fill) |f| run(t[1..], f[0]) else 0;
    return if (n == count and std.mem.startsWith(u8, t[1 + n ..], end[1..])) n + end.len else null;
}

/// All of a string that ends in its line.
fn quotedLen(x: *const Text, t: []const u8) ?usize {
    var i = x.begin.len;
    while (i < t.len) : (i += 1) {
        if (t[i] == '\\') i += 1 else if (endLen(x, 0, t[i..])) |n| return i + n;
    }
    return null;
}

fn isLetter(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

fn wordLen(t: []const u8, letters: []const u8) usize {
    for (t, 0..) |c, i| if (!isLetter(c) and std.mem.findScalar(u8, letters, c) == null) return i;
    return t.len;
}

fn numberLen(t: []const u8) usize {
    const hex = std.ascii.startsWithIgnoreCase(t, "0x");
    var i: usize = 1;
    while (i < t.len) : (i += 1) {
        if (isLetter(t[i])) continue;
        if (t[i] == '.' and i + 1 < t.len and std.ascii.isDigit(t[i + 1])) continue;
        if (!hex and (t[i] == '+' or t[i] == '-') and (t[i - 1] == 'e' or t[i - 1] == 'E')) continue;
        break;
    }
    return i;
}

/// A `\` and the character after it.
fn escapeLen(t: []const u8) usize {
    if (t.len < 2) return 1;
    const most: usize, const digits: []const u8 = switch (t[1]) {
        'x' => .{ 4, "0123456789abcdefABCDEF" },
        'u' => if (t.len > 2 and t[2] == '{') return (std.mem.findScalar(u8, t, '}') orelse 2) + 1 else .{ 6, "0123456789abcdefABCDEF" },
        '0'...'9' => .{ 4, "0123456789" },
        else => .{ 2, "" },
    };
    var i: usize = 2;
    while (i < t.len and i < most and std.mem.findScalar(u8, digits, t[i]) != null) i += 1;
    // The whole character, if it's more than a byte
    while (i < t.len and t[i] & 0xc0 == 0x80) i += 1;
    return i;
}

/// `/a[/]b/g`, or null if it's a slash to divide by.
fn regexLen(t: []const u8) ?usize {
    var i: usize = 1;
    var set = false;
    while (i < t.len) : (i += 1) switch (t[i]) {
        '\\' => i += 1,
        '[' => set = true,
        ']' => set = false,
        '/' => if (!set) return i + 1 + wordLen(t[i + 1 ..], ""),
        else => {},
    };
    return null;
}

/// What's after `<int, List<T>>`, if that's next.
fn pastTypes(next: []const u8) []const u8 {
    if (next.len == 0 or next[0] != '<') return next;
    var open: usize = 0;
    for (next, 0..) |c, i| switch (c) {
        '<' => open += 1,
        '>' => {
            open -= 1;
            if (open == 0) return next[i + 1 ..];
        },
        ' ', ',', '.', '[', ']', '?' => {},
        else => if (!isLetter(c)) return next,
    };
    return next;
}

/// It's a type if it has type arguments or a name after it.
fn isTypeBefore(next: []const u8) bool {
    if (next.len == 0) return false;
    return switch (next[0]) {
        '<', '>', '.' => true,
        '[' => std.mem.startsWith(u8, next, "[]") or std.mem.startsWith(u8, next, "[,"),
        '?' => std.mem.findScalar(u8, next, ':') == null,
        else => isLetter(next[0]) and !std.mem.startsWith(u8, next, "is ") and !std.mem.startsWith(u8, next, "as "),
    };
}

const tests = struct {
    const testing = std.testing;

    /// Checks each of `text`'s lines comes to the letters under it, one for each kind.
    fn expect(path: []const u8, comptime text: []const u8) !void {
        const letters = "._\"en#koTf@,";
        const a = testing.allocator;
        var all: Languages = try .init(a);
        defer all.deinit();
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(a);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(a);
        var state: State = .{};
        var bad = false;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |x| {
            const want = it.next().?;
            state = try line(a, &all, all.of(path).?, x, state, &spans);
            got.clearRetainingCapacity();
            for (spans.items) |s| try got.appendNTimes(a, letters[@backingInt(s.kind)], s.end - got.items.len);
            if (std.mem.eql(u8, want, got.items)) continue;
            std.debug.print("{s}\n{s}\n{s} is wanted\n", .{ x, got.items, want });
            bad = true;
        }
        try testing.expect(!bad);
        try testing.expectEqual(0, state.len);
    }

    test "Skry" {
        try expect("a.skry",
            \\/// A car.
            \\__________
            \\[Size(0x40), Plain]
            \\,@@@@,nnnn,,.@@@@@,
            \\struct Car { speed: f32, next: ?*Car }
            \\kkkkkk.TTT.,......,.TTT,.....,.ooTTT.,
            \\fn steer(angle: f64, type: [Wheel; 4]) bool;
            \\kk.fffff,.....,.TTT,.....,.,TTTTT,.n,,.TTTT,
            \\[Export("a.dll!b\n")] static gear: u8;
            \\,@@@@@@,""""""""ee",,.kkkkkk.....,.TT,
        );
    }

    test "Lua" {
        try expect("a.lua",
            \\local t = [==[ a
            \\kkkkk...o.""""""
            \\ ]] still
            \\"""""""""
            \\]==] -- done
            \\""""._______
            \\return print("x\n", 0x10 .. t[1])
            \\kkkkkk.fffff,""ee",.nnnn.,,..,n,,
            \\--[[ a
            \\______
            \\]] mob:hurt('a\
            \\__....,ffff,""e
            \\b')
            \\"",
        );
    }

    test "JavaScript, with code in a string" {
        try expect("a.js",
            \\const a = `x ${f({b: 1}) + `${2}`} y
            \\kkkkk...o."""eef,,.,.n,,.o."eene"e""
            \\` / 2; /* on
            \\".o.n,._____
            \\ and */ function go(n) { return n / 2 / 1 }
            \\_______.kkkkkkkk.ff,.,.,.kkkkkk...o.n.o.n.,
            \\if (/a[/]b/g.test(s)) new Map().go('q
            \\kk.,"""""""",ffff,.,,.kkk.TTT,,,ff,""
            \\let x
            \\kkk..
        );
    }

    test "assembly" {
        try expect("a.asm",
            \\@again: LOCK xadd DWORD ptr fs:[rax+8*RCX-10h], r8d ; more
            \\ffffff,.kkkk.kkkk.TTTTT.kkk.##,,###ono###onnn,,.###.______
            \\original
            \\kkkkkkkk
            \\call kernel32.dll!Sleep // it
            \\kkkk...................._____
            \\  vaddps zmm1{k1}{z}, zmm2, [game.exe+0x10]
            \\..kkkkkk.####,##,,.,,.####,.,........onnnn,
            \\x: db "a;b", x"12 FF"
            \\f,.TT.""""",.""""""""
            \\dd (float)1.5
            \\TT.,TTTTT,nnn
            \\fld st(0)
            \\kkk.##,n,
            \\jmp @again
            \\kkk.......
        );
    }

    test "others' code in Skry's" {
        try expect("a.wrs",
            \\[Key("F5")] namespace A;
            \\,@@@,"""",,.kkkkkkkkk.T,
            \\code js { let a = {}; } // it
            \\kkkk.kk.,.kkk...o.,,,.,._____
            \\fn f(a: i32 = 2) void lua {
            \\kk.f,.,.TTT.o.n,.TTTT.kkk.,
            \\    if a then -- b
            \\....kk...kkkk.____
            \\    }
            \\....,
            \\    x = [[
            \\......o.""
            \\}
            \\,
            \\code bytes {
            \\kkkk.kkkkk.,
            \\  if "a
            \\.......
            \\}
            \\,
            \\struct js { code: i32 }
            \\kkkkkk.TT.,.....,.TTT.,
        );
    }

    test "C#" {
        try expect("a.cs",
            \\public sealed class Mob : Thing {
            \\kkkkkk.kkkkkk.kkkkk.TTT.,.TTTTT.,
            \\    [Range(1, 2)] string Name => $"{hp} {{of\t{Max()}";
            \\....,@@@@@,n,.n,,.TTTTTT......oo.""e..e"ee""eeefff,,e",
            \\    #if DEBUG
            \\....kkk......
            \\    async Task<int> Go() => await Get<int>(@"c:\x""", 1.5f); /* on
            \\....kkkkk.TTTToTTTo.ff,,.oo.kkkkk.fffoTTTo,""""""ee",.nnnn,,._____
            \\ */ a = $$"""{b} {{c}}
            \\___...o."""""""""ee.ee
            \\""";
            \\""",
        );
    }

    test "Slang and HLSL" {
        try expect("a.slang",
            \\#include "tint.slang"
            \\kkkkkkkk.""""""""""""
            \\[shader("pixel")] float4 psMain(Car car, float2 uv : TEXCOORD0) : SV_Target {
            \\,@@@@@@,""""""",,.TTTTTT.ffffff,TTT....,.TTTTTT....,.TTTTTTTTT,.,.TTTTTTTTT.,
            \\    return tex.Sample(wrap, uv).xyzz * 0.5f; /* it
            \\....kkkkkk....,ffffff,....,...,,.....o.nnnn,._____
            \\ is */ let m = mul(World, float4x4(1));
            \\______.kkk...o.fff,.....,.TTTTTTTT,n,,,
            \\}
            \\,
        );
        try expect("a.hlsl",
            \\cbuffer Frame : register(b0) { row_major float4x4 view; };
            \\kkkkkkk.TTTTT.,.kkkkkkkk,..,.,.kkkkkkkkk.TTTTTTTT.....,.,,
            \\Texture2D<float4> tex;
            \\TTTTTTTTToTTTTTTo....,
            \\[numthreads(8, 8, 1)]
            \\,@@@@@@@@@@,n,.n,.n,,
            \\struct Car { float4 at : SV_Position; };
            \\kkkkkk.TTT.,.TTTTTT....,.TTTTTTTTTTT,.,,
        );
    }

    test "JSON" {
        try expect("a.json",
            \\{ "name": "a\n", "on": [true, 1.5e-3] }
            \\,.@@@@@@,.""ee",.@@@@,.,####,.nnnnnn,.,
        );
    }

    test "what's not finished ends with its line, unless it goes on" {
        const a = testing.allocator;
        var all: Languages = try .init(a);
        defer all.deinit();
        const js = all.of("a.js").?;
        const cs = all.of("a.cs").?;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(a);
        try testing.expectEqual(0, (try line(a, &all, cs, "x = $\"{a + \"b", .{}, &spans)).len);
        try testing.expectEqual(1, (try line(a, &all, cs, "x = @\"a", .{}, &spans)).len);
        try testing.expectEqual(2, (try line(a, &all, js, "x = `${a", .{}, &spans)).len);
        // Nested too deep
        var state: State = .{};
        for (0..20) |_| state = try line(a, &all, js, "`${/*", state, &spans);
        try testing.expect(state.len <= State.deepest);
    }

    test "any text at all" {
        const a = testing.allocator;
        var all: Languages = try .init(a);
        defer all.deinit();
        var random: std.Random.DefaultPrng = .init(1);
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(a);
        const words = [_][]const u8{ "code ", "js {", "lua {", "x {" };
        const letters = "\"'`$@{}[]()=\\/*-#:.,<>u{x0aA \xc3\xa9";
        for (all.all.items) |l| {
            var state: State = .{};
            for (0..5000) |_| {
                var buf: [40]u8 = undefined;
                const text = buf[0..random.random().uintAtMost(usize, buf.len)];
                for (text) |*c| c.* = letters[random.random().uintLessThan(usize, letters.len)];
                if (text.len > 10 and random.random().boolean()) {
                    const word = words[random.random().uintLessThan(usize, words.len)];
                    @memcpy(text[0..word.len], word);
                }
                state = try line(a, &all, l, text, state, &spans);
                try testing.expectEqual(text.len, if (spans.items.len == 0) 0 else spans.items[spans.items.len - 1].end);
            }
        }
    }
};

test {
    _ = tests;
}
