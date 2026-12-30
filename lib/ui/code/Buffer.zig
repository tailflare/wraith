//! An editable text buffer with a caret, selection and undo. Offsets are in bytes. Doesn't draw.

const std = @import("std");

const Buffer = @This();

/// Spaces a tab is, and an indent.
pub const tab_width = 4;
const indent: [tab_width]u8 = @splat(' ');

a: std.mem.Allocator,
text: std.ArrayList(u8) = .empty,

/// The caret, and the selection's other end.
cursor: u32 = 0,
anchor: u32 = 0,

/// Where each line starts.
lines: std.ArrayList(u32) = .empty,

/// Goes up with every change to the text.
changes: u32 = 0,

undo: std.ArrayList(Snapshot) = .empty,
redo: std.ArrayList(Snapshot) = .empty,

/// Whether the undo stacks are filled. Off if its owner handles undo.
undoes: bool = true,

/// The last edit's kind, so a run of typing is one undo step, and moves as another starts.
last: Edit = .none,
run: u32 = 0,

/// The column going up and down comes back to.
goal: ?u32 = null,

const Snapshot = struct { text: []u8, cursor: u32 };
pub const Edit = enum { none, typing, deleting, other };
pub const Range = struct { start: u32, end: u32 };

/// `set` it before anything else.
pub fn init(a: std.mem.Allocator) Buffer {
    return .{ .a = a };
}

pub fn deinit(b: *Buffer) void {
    b.text.deinit(b.a);
    b.lines.deinit(b.a);
    b.forget(&b.undo);
    b.forget(&b.redo);
    b.undo.deinit(b.a);
    b.redo.deinit(b.a);
}

fn forget(b: *Buffer, list: *std.ArrayList(Snapshot)) void {
    for (list.items) |s| b.a.free(s.text);
    list.clearRetainingCapacity();
}

/// `s` in place of everything, its undo gone, the caret where it was if that fits.
pub fn set(b: *Buffer, s: []const u8) error{OutOfMemory}!void {
    b.text.clearRetainingCapacity();
    try b.text.appendSlice(b.a, s);
    b.forget(&b.undo);
    b.forget(&b.redo);
    b.last = .none;
    b.cursor = @min(b.cursor, b.len());
    b.anchor = @min(b.anchor, b.len());
    try b.reindex();
}

/// `with` in place of `start..end`, with the caret and selection where they were in the rest.
pub fn edit(b: *Buffer, start: u32, end: u32, with: []const u8) error{OutOfMemory}!void {
    const more = @as(i64, @intCast(with.len)) - @as(i64, end - start);
    var ends = [_]u32{ b.cursor, b.anchor };
    for (&ends) |*at| {
        if (at.* >= end) at.* = @intCast(at.* + more) else if (at.* > start) at.* = start;
    }
    try b.replace(start, end, with, .other);
    b.cursor, b.anchor = ends;
}

/// Replaces the text with `s` as one edit, leaving the parts that match alone and keeping the caret in place.
pub fn take(b: *Buffer, s: []const u8) error{OutOfMemory}!void {
    const t = b.text.items;
    const least = @min(t.len, s.len);
    const start = std.mem.findDiff(u8, t, s) orelse return;
    var same: usize = 0;
    while (same < least - start and t[t.len - 1 - same] == s[s.len - 1 - same]) same += 1;
    try b.edit(@intCast(start), @intCast(t.len - same), s[start .. s.len - same]);
}

pub fn len(b: *const Buffer) u32 {
    return @intCast(b.text.items.len);
}

fn reindex(b: *Buffer) error{OutOfMemory}!void {
    b.changes +%= 1;
    b.lines.clearRetainingCapacity();
    try b.lines.append(b.a, 0);
    for (b.text.items, 0..) |ch, i| if (ch == '\n') try b.lines.append(b.a, @intCast(i + 1));
}

pub fn selection(b: *const Buffer) Range {
    return .{ .start = @min(b.cursor, b.anchor), .end = @max(b.cursor, b.anchor) };
}

pub fn selected(b: *const Buffer) []const u8 {
    const r = b.selection();
    return b.text.items[r.start..r.end];
}

/// The line `at` is on.
pub fn lineOf(b: *const Buffer, at: u32) u32 {
    var lo: usize = 0;
    var hi: usize = b.lines.items.len;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (b.lines.items[mid] <= at) lo = mid else hi = mid;
    }
    return @intCast(lo);
}

pub fn lineStart(b: *const Buffer, line: u32) u32 {
    return b.lines.items[line];
}

/// Where `line` ends, before its newline.
pub fn lineEnd(b: *const Buffer, line: u32) u32 {
    return if (line + 1 < b.lines.items.len) b.lines.items[line + 1] - 1 else b.len();
}

/// `at`'s column on its line, tabs to the next stop.
pub fn columnOf(b: *const Buffer, at: u32) u32 {
    const start = b.lineStart(b.lineOf(at));
    return columns(b.text.items[start..at]);
}

/// The offset on `line` nearest `column`.
pub fn atColumn(b: *const Buffer, line: u32, column: u32) u32 {
    const start = b.lineStart(line);
    const end = b.lineEnd(line);
    var col: u32 = 0;
    var i = start;
    while (i < end) {
        const next = nextChar(b.text.items, i);
        const w: u32 = if (b.text.items[i] == '\t') tab_width - col % tab_width else 1;
        if (col + w > column) return if (column - col > w / 2) next else i;
        col += w;
        i = next;
    }
    return end;
}

/// Before an edit of `kind`: a run of the same kind of typing or deleting is one undo step.
fn remember(b: *Buffer, kind: Edit) error{OutOfMemory}!void {
    defer b.last = kind;
    b.forget(&b.redo);
    if (kind == b.last and kind != .other) return;
    b.run +%= 1;
    if (!b.undoes) return;
    try b.undo.append(b.a, .{ .text = try b.a.dupe(u8, b.text.items), .cursor = b.cursor });
}

/// The next edit's another run.
pub fn rest(b: *Buffer) void {
    b.last = .none;
}

/// Nothing to undo or redo.
pub fn forgetAll(b: *Buffer) void {
    b.forget(&b.undo);
    b.forget(&b.redo);
    b.rest();
}

pub fn canUndo(b: *const Buffer) bool {
    return b.undo.items.len + b.redo.items.len > 0;
}

/// `with` in place of `start..end`, the caret after it.
pub fn replace(b: *Buffer, start: u32, end: u32, with: []const u8, kind: Edit) error{OutOfMemory}!void {
    try b.remember(kind);
    try b.text.replaceRange(b.a, start, end - start, with);
    b.cursor = start + @as(u32, @intCast(with.len));
    b.anchor = b.cursor;
    b.goal = null;
    try b.reindex();
}

/// In place of the selection.
pub fn insert(b: *Buffer, s: []const u8, kind: Edit) error{OutOfMemory}!void {
    const r = b.selection();
    try b.replace(r.start, r.end, s, if (r.start != r.end) .other else kind);
}

/// The selection, else the character or word before the caret.
pub fn backspace(b: *Buffer, word: bool) error{OutOfMemory}!void {
    const r = b.selection();
    if (r.start != r.end) return b.replace(r.start, r.end, "", .other);
    if (b.cursor == 0) return;
    const from = if (word) b.wordLeft(b.cursor) else prevChar(b.text.items, b.cursor);
    try b.replace(from, b.cursor, "", .deleting);
}

/// The selection, else the character or word after the caret.
pub fn delete(b: *Buffer, word: bool) error{OutOfMemory}!void {
    const r = b.selection();
    if (r.start != r.end) return b.replace(r.start, r.end, "", .other);
    if (b.cursor >= b.len()) return;
    const to = if (word) b.wordRight(b.cursor) else nextChar(b.text.items, b.cursor);
    try b.replace(b.cursor, to, "", .deleting);
}

/// A new line, indented as this one, and once more after an opening bracket.
pub fn newline(b: *Buffer) error{OutOfMemory}!void {
    const line = b.lineOf(b.selection().start);
    const start = b.lineStart(line);
    var i = start;
    while (i < b.len() and (b.text.items[i] == ' ' or b.text.items[i] == '\t')) i += 1;
    const at = b.selection().start;
    const opens = at > start and std.mem.findScalar(u8, "{([", b.text.items[at - 1]) != null;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(b.a);
    try buf.append(b.a, '\n');
    try buf.appendSlice(b.a, b.text.items[start..@min(i, at)]);
    if (opens) try buf.appendSlice(b.a, &indent);
    try b.insert(buf.items, .other);
}

/// Types `s`. A closing bracket that's first on its line is unindented by one.
pub fn typed(b: *Buffer, s: []const u8) error{OutOfMemory}!void {
    const at = b.cursor;
    const before = b.text.items[b.lineStart(b.lineOf(at))..at];
    const closes = s.len == 1 and std.mem.findScalar(u8, "})]", s[0]) != null;
    if (!closes or b.anchor != at or before.len < tab_width or std.mem.findNone(u8, before, " ") != null) return b.insert(s, .typing);
    try b.replace(at - tab_width, at, s, .typing);
}

/// Tab: indents the selected lines, or unindents with `out`. Without a selection, adds spaces to the next stop.
pub fn tab(b: *Buffer, out: bool) error{OutOfMemory}!void {
    const r = b.selection();
    const first = b.lineOf(r.start);
    const last = b.lineOf(if (r.end > r.start and r.end == b.lineStart(b.lineOf(r.end))) r.end - 1 else r.end);
    if (!out and first == last) {
        const col = b.columnOf(r.start);
        return b.insert(indent[0 .. tab_width - col % tab_width], .typing);
    }
    try b.remember(.other);
    var line = last + 1;
    var moved_cursor: i64 = 0;
    var moved_anchor: i64 = 0;
    while (line > first) {
        line -= 1;
        const start = b.lineStart(line);
        var change: i64 = 0;
        if (out) {
            var n: u32 = 0;
            while (n < tab_width and start + n < b.len() and b.text.items[start + n] == ' ') n += 1;
            if (n == 0 and start < b.len() and b.text.items[start] == '\t') n = 1;
            try b.text.replaceRange(b.a, start, n, "");
            change = -@as(i64, n);
        } else {
            try b.text.insertSlice(b.a, start, &indent);
            change = tab_width;
        }
        // A selection's end at a line's start stays put
        if (start < b.cursor) moved_cursor += @max(change, @as(i64, start) - @as(i64, b.cursor));
        if (start < b.anchor) moved_anchor += @max(change, @as(i64, start) - @as(i64, b.anchor));
    }
    b.cursor = @intCast(@as(i64, b.cursor) + moved_cursor);
    b.anchor = @intCast(@as(i64, b.anchor) + moved_anchor);
    try b.reindex();
}

/// The caret to `to`, selecting to there with `extend`.
pub fn move(b: *Buffer, to: u32, extend: bool) void {
    b.cursor = @min(to, b.len());
    if (!extend) b.anchor = b.cursor;
    b.last = .none;
}

pub fn left(b: *Buffer, word: bool, extend: bool) void {
    const r = b.selection();
    b.goal = null;
    if (!extend and r.start != r.end) return b.move(r.start, false);
    b.move(if (word) b.wordLeft(b.cursor) else prevChar(b.text.items, b.cursor), extend);
}

pub fn right(b: *Buffer, word: bool, extend: bool) void {
    const r = b.selection();
    b.goal = null;
    if (!extend and r.start != r.end) return b.move(r.end, false);
    b.move(if (word) b.wordRight(b.cursor) else nextChar(b.text.items, b.cursor), extend);
}

/// `by` lines down, up if negative, in the same column where there is one.
pub fn vertical(b: *Buffer, by: i32, extend: bool) void {
    const goal = b.goal orelse b.columnOf(b.cursor);
    const line: i64 = @as(i64, b.lineOf(b.cursor)) + by;
    const to = if (line < 0) 0 else if (line >= b.lines.items.len) b.len() else b.atColumn(@intCast(line), goal);
    b.move(to, extend);
    b.goal = goal;
}

/// The line's first non-space, or its start if the caret's there.
pub fn home(b: *Buffer, extend: bool) void {
    const start = b.lineStart(b.lineOf(b.cursor));
    var i = start;
    while (i < b.len() and (b.text.items[i] == ' ' or b.text.items[i] == '\t')) i += 1;
    b.goal = null;
    b.move(if (b.cursor == i) start else i, extend);
}

pub fn toEnd(b: *Buffer, extend: bool) void {
    b.goal = null;
    b.move(b.lineEnd(b.lineOf(b.cursor)), extend);
}

pub fn selectAll(b: *Buffer) void {
    b.anchor = 0;
    b.cursor = b.len();
}

/// The word around `at`, or the character there.
pub fn wordAt(b: *const Buffer, at: u32) Range {
    const t = b.text.items;
    var start = at;
    var stop = at;
    while (start > 0 and isWord(t[start - 1])) start -= 1;
    while (stop < t.len and isWord(t[stop])) stop += 1;
    if (start == stop and stop < t.len and t[stop] != '\n') stop = nextChar(t, stop);
    return .{ .start = start, .end = stop };
}

fn wordLeft(b: *const Buffer, from: u32) u32 {
    const t = b.text.items;
    var i = from;
    while (i > 0 and (t[i - 1] == ' ' or t[i - 1] == '\t')) i -= 1;
    if (i > 0 and isWord(t[i - 1])) {
        while (i > 0 and isWord(t[i - 1])) i -= 1;
    } else if (i > 0) i = prevChar(t, i);
    return i;
}

fn wordRight(b: *const Buffer, from: u32) u32 {
    const t = b.text.items;
    var i = from;
    if (i < t.len and isWord(t[i])) {
        while (i < t.len and isWord(t[i])) i += 1;
    } else if (i < t.len) i = nextChar(t, i);
    while (i < t.len and (t[i] == ' ' or t[i] == '\t')) i += 1;
    return i;
}

pub fn undoOnce(b: *Buffer) error{OutOfMemory}!void {
    try b.swap(&b.undo, &b.redo);
}

pub fn redoOnce(b: *Buffer) error{OutOfMemory}!void {
    try b.swap(&b.redo, &b.undo);
}

/// Restores the newest of `from`, and saves the current state to `to`.
fn swap(b: *Buffer, from: *std.ArrayList(Snapshot), to: *std.ArrayList(Snapshot)) error{OutOfMemory}!void {
    const s = from.pop() orelse return;
    defer b.a.free(s.text);
    try to.append(b.a, .{ .text = try b.a.dupe(u8, b.text.items), .cursor = b.cursor });
    b.text.clearRetainingCapacity();
    try b.text.appendSlice(b.a, s.text);
    b.cursor = @min(s.cursor, b.len());
    b.anchor = b.cursor;
    b.last = .none;
    b.goal = null;
    try b.reindex();
}

pub fn columns(s: []const u8) u32 {
    var col: u32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        col += if (s[i] == '\t') tab_width - col % tab_width else 1;
        i = nextChar(s, @intCast(i));
    }
    return col;
}

fn isWord(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80;
}

fn prevChar(t: []const u8, at: u32) u32 {
    if (at == 0) return 0;
    var i = at - 1;
    while (i > 0 and t[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

pub fn nextChar(t: []const u8, at: u32) u32 {
    if (at >= t.len) return @intCast(t.len);
    var i = at + 1;
    while (i < t.len and t[i] & 0xC0 == 0x80) i += 1;
    return i;
}

const tests = struct {
    const testing = std.testing;

    test "typing is one undo step, a newline another, and redo puts them back" {
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("ab");
        b.move(2, false);
        try b.insert("c", .typing);
        try b.insert("d", .typing);
        try b.newline();
        try testing.expectEqualStrings("abcd\n", b.text.items);
        try b.undoOnce();
        try testing.expectEqualStrings("abcd", b.text.items);
        try b.undoOnce();
        try testing.expectEqualStrings("ab", b.text.items);
        try b.redoOnce();
        try b.redoOnce();
        try testing.expectEqualStrings("abcd\n", b.text.items);
    }

    test "a rest ends a run, and one whose owner undoes it keeps nothing" {
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        b.undoes = false;
        try b.set("");
        try b.insert("a", .typing);
        const run = b.run;
        try b.insert("b", .typing);
        try testing.expectEqual(run, b.run);
        b.rest();
        try b.insert("c", .typing);
        try testing.expect(b.run != run);
        try testing.expect(!b.canUndo());
    }

    test "a new line keeps the indent, and adds one after a brace" {
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("    x {");
        b.move(b.len(), false);
        try b.newline();
        try testing.expectEqualStrings("    x {\n        ", b.text.items);
        try testing.expectEqual(b.len(), b.cursor);
    }

    test "a closing bracket goes out by one" {
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("x {\n    ");
        b.move(b.len(), false);
        try b.typed("}");
        try testing.expectEqualStrings("x {\n}", b.text.items);
        try b.typed("}");
        try testing.expectEqualStrings("x {\n}}", b.text.items);
    }

    test "tab indents selected lines, shift-tab takes them out, the selection kept" {
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("a\nb\nc");
        b.move(0, false);
        b.move(3, true);
        try b.tab(false);
        try testing.expectEqualStrings("    a\n    b\nc", b.text.items);
        try testing.expectEqualStrings("    a\n    b", b.selected());
        try b.tab(true);
        try testing.expectEqualStrings("a\nb\nc", b.text.items);
        // With no selection, spaces to the next stop
        b.move(1, false);
        try b.tab(false);
        try testing.expectEqualStrings("a   \nb\nc", b.text.items);
    }

    test "up and down keep the column, words are skipped whole, tabs count to their stop" {
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("hello world\nhi\nanother line");
        b.move(8, false);
        b.vertical(1, false);
        try testing.expectEqual(b.lineEnd(1), b.cursor);
        b.vertical(1, false);
        try testing.expectEqual(b.lineStart(2) + 8, b.cursor);
        b.move(0, false);
        b.right(true, false);
        try testing.expectEqual(6, b.cursor);
        try b.backspace(true);
        try testing.expectEqualStrings("world\nhi\nanother line", b.text.items);
        try b.set("\tx");
        try testing.expectEqual(4, b.columnOf(1));
        try testing.expectEqual(1, b.atColumn(0, 4));
        try testing.expectEqual(0, b.atColumn(0, 1));
    }

    test "what's changed outside is one edit, and the caret stays by what it was at" {
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("one two three");
        b.move(9, false);
        try b.take("one 2 three");
        try testing.expectEqualStrings("one 2 three", b.text.items);
        try testing.expectEqual(7, b.cursor);
        b.move(2, false);
        try b.take("one 2 three four");
        try testing.expectEqual(2, b.cursor);
        try b.take("one 2 three four");
        try b.undoOnce();
        try b.undoOnce();
        try testing.expectEqualStrings("one two three", b.text.items);
        try b.take("");
        try testing.expectEqual(0, b.cursor);
        try b.take("aa");
        try b.take("aaa");
        try testing.expectEqualStrings("aaa", b.text.items);
    }

    test "an outside change replaces the text and drops undo; multibyte steps whole" {
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("é!");
        b.move(b.len(), false);
        b.left(false, false);
        b.left(false, false);
        try testing.expectEqual(0, b.cursor);
        try b.delete(false);
        try testing.expectEqualStrings("!", b.text.items);
        try b.set("new");
        try b.undoOnce();
        try testing.expectEqualStrings("new", b.text.items);
    }
};

test {
    _ = tests;
}
