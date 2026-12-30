//! An open file's text, with the editor it's typed in. The tool's thread's.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Source = @This();

a: std.mem.Allocator,
editor: Ui.Editor,

/// The text of `editor` from the last read, and where its lines start.
text: std.ArrayList(u8) = .empty,
lines: std.ArrayList(u32) = .empty,

/// Goes up when it's read.
changes: u32 = 0,

/// Coloured as what `path` is.
pub fn init(a: std.mem.Allocator, api: W.Api, path: []const u8, text: []const u8) !Source {
    const extension = std.fs.path.extension(path);
    const editor = api.editors().make(.{ .text = .from(text), .language = .from(if (extension.len > 0) extension[1..] else ""), .numbers = true, .undoes = false });
    if (editor.table == null) return error.Closing;
    var s: Source = .{ .a = a, .editor = editor };
    errdefer s.deinit();
    try s.set(text);
    return s;
}

pub fn deinit(s: *Source) void {
    s.editor.drop();
    s.text.deinit(s.a);
    s.lines.deinit(s.a);
}

fn set(s: *Source, text: []const u8) error{OutOfMemory}!void {
    try s.text.ensureTotalCapacity(s.a, text.len);
    try s.lines.ensureTotalCapacity(s.a, std.mem.count(u8, text, "\n") + 1);
    s.text.clearRetainingCapacity();
    s.text.appendSliceAssumeCapacity(text);
    s.lines.clearRetainingCapacity();
    s.lines.appendAssumeCapacity(0);
    for (text, 1..) |letter, at| if (letter == '\n') s.lines.appendAssumeCapacity(@intCast(at));
    s.changes +%= 1;
}

/// It's been typed in.
pub fn read(s: *Source) error{OutOfMemory}!void {
    try s.set(s.editor.text());
}

pub fn caret(s: *const Source) u32 {
    return s.editor.caret();
}

/// As if it was typed.
pub fn replace(s: *Source, start: u32, end: u32, with: []const u8) error{OutOfMemory}!void {
    s.editor.replace(.{ .start = start, .end = end }, with);
    try s.read();
}

/// Changes it to `to`, replacing only what differs, so the rest keeps its place.
pub fn take(s: *Source, to: []const u8) error{OutOfMemory}!void {
    const was = s.text.items;
    if (std.mem.eql(u8, was, to)) return;
    const start, const end = differs(was, to);
    try s.replace(@intCast(start), @intCast(was.len - end), to[start .. to.len - end]);
}

/// How much the two start and end the same, in whole letters.
fn differs(was: []const u8, to: []const u8) [2]usize {
    const least = @min(was.len, to.len);
    var start = std.mem.findDiff(u8, was, to) orelse least;
    while (start > 0 and ((start < was.len and isInside(was[start])) or (start < to.len and isInside(to[start])))) start -= 1;
    var end: usize = 0;
    while (end < least - start and was[was.len - 1 - end] == to[to.len - 1 - end]) end += 1;
    while (end > 0 and isInside(was[was.len - end])) end -= 1;
    return .{ start, end };
}

/// It's past the first byte of a letter.
fn isInside(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

/// Where the problem starts, and where it ends if it's the whole line, in bytes.
pub fn place(s: *const Source, p: W.FileProblem) Ui.TextRange {
    const line = @min(p.line -| 1, s.lines.items.len - 1);
    const start = s.lines.items[line];
    const end: u32 = if (line + 1 < s.lines.items.len) s.lines.items[line + 1] - 1 else @intCast(s.text.items.len);
    if (p.column > 0) {
        const at = @min(start + p.column - 1, end);
        return .{ .start = at, .end = at };
    }
    const in: u32 = @intCast(std.mem.findNone(u8, s.text.items[start..end], " \t") orelse 0);
    return .{ .start = start + in, .end = end };
}

const tests = struct {
    const testing = std.testing;

    test place {
        var s: Source = .{ .a = testing.allocator, .editor = .none };
        defer s.deinit();
        try s.set("one\n  two\n");
        const eql = testing.expectEqualDeep;
        try eql(Ui.TextRange{ .start = 6, .end = 9 }, s.place(.{ .file = .empty, .line = 2, .message = .empty }));
        try eql(Ui.TextRange{ .start = 7, .end = 7 }, s.place(.{ .file = .empty, .line = 2, .column = 4, .message = .empty }));
        try eql(Ui.TextRange{ .start = 10, .end = 10 }, s.place(.{ .file = .empty, .line = 99, .column = 4, .message = .empty }));
    }

    test differs {
        for ([_][4][]const u8{
            .{ "one two", "one 2 two", "one ", "two" },
            .{ "one", "one two", "one", "" },
            .{ "aaa", "aaaa", "aaa", "" },
            .{ "", "new", "", "" },
            .{ "a\u{e9}b", "a\u{ea}b", "a", "b" },
        }) |x| {
            const start, const end = differs(x[0], x[1]);
            try testing.expectEqualStrings(x[2], x[0][0..start]);
            try testing.expectEqualStrings(x[3], x[0][x[0].len - end ..]);
        }
    }
};

test {
    _ = tests;
}
