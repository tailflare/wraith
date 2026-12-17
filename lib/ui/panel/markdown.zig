//! `View.markdown`, from wraith1's: headings, paragraphs, quotes, bullets, tables, code fences and links, enough for readmes
//! and licences. Built from the view's own controls. Links are whole lines or cells, others show as their text.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const Tree = @import("Tree.zig");

pub const Opened = Tree.Given("markdown", 2);
const Clicked = Tree.Given("link", 2);

/// Into `ui`. `a` lasts as long as the build, as its links hold `opened`.
pub fn build(ui: Ui.View, a: std.mem.Allocator, text: []const u8, opened: Opened) error{OutOfMemory}!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var paragraph: std.ArrayList(u8) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const plain_line = !(line.len == 0 or std.mem.startsWith(u8, line, "#") or std.mem.startsWith(u8, line, "```") or line[0] == '>' or bulletText(line) != null or line[0] == '|' or wholeLink(line) != null or isUrl(line));
        if (plain_line) {
            // Lines run on into one paragraph, as markdown has them
            if (paragraph.items.len > 0) try paragraph.append(a, ' ');
            try strip(a, &paragraph, std.mem.trim(u8, line, " "));
            continue;
        }
        if (paragraph.items.len > 0) {
            ui.text(.from(paragraph.items));
            paragraph = .empty;
        }
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "```")) {
            try code(ui, a, &lines);
        } else if (line[0] == '>') {
            try quote(ui, a, line, &lines, opened);
        } else if (std.mem.startsWith(u8, line, "# ")) {
            ui.title(.from(try stripped(a, line[2..])));
        } else if (headingText(line)) |h| {
            ui.with(.{ .size = if (h.level > 2) .small else .usual }).heading(.from(try stripped(a, h.text)));
        } else if (bulletText(line)) |b| {
            const r = ui.with(.{ .top = true }).row();
            r.with(.{ .tone = .quiet }).text(.from("•"));
            try inline_(r.with(.{ .grow = 1 }), a, b, opened);
        } else if (line[0] == '|') {
            try table(ui, a, line, &lines, opened);
        } else {
            try inline_(ui, a, line, opened);
        }
    }
    if (paragraph.items.len > 0) ui.text(.from(paragraph.items));
}

/// The lines up to the closing fence, as they are.
fn code(ui: Ui.View, a: std.mem.Allocator, lines: *std.mem.SplitIterator(u8, .scalar)) error{OutOfMemory}!void {
    var all: std.ArrayList(u8) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "```")) break;
        if (all.items.len > 0) try all.append(a, '\n');
        try all.appendSlice(a, line);
    }
    ui.box().with(.{ .size = .small }).text(.from(all.items));
}

/// `first` and the `>` lines after it, in a box as markdown of their own.
fn quote(ui: Ui.View, a: std.mem.Allocator, first: []const u8, lines: *std.mem.SplitIterator(u8, .scalar), opened: Opened) error{OutOfMemory}!void {
    var inner: std.ArrayList(u8) = .empty;
    var line = first;
    while (true) {
        try inner.appendSlice(a, std.mem.trimStart(u8, line[1..], " "));
        const next = std.mem.trimEnd(u8, lines.peek() orelse break, "\r");
        if (next.len == 0 or next[0] != '>') break;
        _ = lines.next();
        try inner.append(a, '\n');
        line = next;
    }
    try build(ui.box(), a, inner.items, opened);
}

/// Its header row is `first`, the rest come from `lines` while they start with `|`.
fn table(ui: Ui.View, a: std.mem.Allocator, first: []const u8, lines: *std.mem.SplitIterator(u8, .scalar), opened: Opened) error{OutOfMemory}!void {
    const box = ui.box();
    var columns: usize = 0;
    const head = box.row();
    var header = cells(first);
    while (header.next()) |h| : (columns += 1) head.with(.{ .grow = 1, .size = .small }).heading(.from(try stripped(a, h)));
    while (lines.peek()) |next| {
        const line = std.mem.trimEnd(u8, next, "\r");
        if (line.len == 0 or line[0] != '|') break;
        _ = lines.next();
        if (isRule(line)) continue;
        const r = box.with(.{ .top = true }).row();
        var it = cells(line);
        var column: usize = 0;
        while (it.next()) |cell| : (column += 1) {
            if (column == columns) break;
            try inline_(r.with(.{ .grow = 1 }), a, cell, opened);
        }
        // Short rows keep the columns lined up
        while (column < columns) : (column += 1) r.with(.{ .grow = 1 }).text(.empty);
    }
}

/// A link if it's only that, else its text.
fn inline_(ui: Ui.View, a: std.mem.Allocator, text: []const u8, opened: Opened) error{OutOfMemory}!void {
    if (wholeLink(text)) |l| return link(ui, a, try stripped(a, l.text), l.url, opened);
    if (isUrl(text)) return link(ui, a, text, text, opened);
    ui.text(.from(try stripped(a, text)));
}

fn link(ui: Ui.View, a: std.mem.Allocator, text: []const u8, url: []const u8, opened: Opened) error{OutOfMemory}!void {
    const To = struct {
        opened: Opened,
        url: []const u8,

        fn call(to: *const @This()) void {
            to.opened.call(.{skry.String.from(to.url)});
        }
    };
    const to = try a.create(To);
    to.* = .{ .opened = opened, .url = url };
    ui.with(.{ .tip = .from(url) }).link(.from(text), Clicked.init(to, To.call));
}

const Heading = struct { level: usize, text: []const u8 };

/// `## a` to `#### a`.
fn headingText(line: []const u8) ?Heading {
    const level = std.mem.indexOfNone(u8, line, "#") orelse return null;
    if (level < 2 or level > 6 or line[level] != ' ') return null;
    return .{ .level = level, .text = line[level + 1 ..] };
}

/// `- a` or `* a`.
fn bulletText(line: []const u8) ?[]const u8 {
    if (line.len < 3 or line[1] != ' ' or (line[0] != '-' and line[0] != '*')) return null;
    return line[2..];
}

const Cells = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    fn next(s: *Cells) ?[]const u8 {
        return std.mem.trim(u8, s.it.next() orelse return null, " ");
    }
};

/// `| a | b |` as `a` and `b`.
fn cells(row: []const u8) Cells {
    return .{ .it = std.mem.splitScalar(u8, std.mem.trim(u8, row, " |"), '|') };
}

/// `|---|:--|`.
fn isRule(row: []const u8) bool {
    for (row) |ch| if (ch != '|' and ch != '-' and ch != ':' and ch != ' ') return false;
    return true;
}

const Link = struct { text: []const u8, url: []const u8 };

/// Text that's just `[text](url)`.
fn wholeLink(text: []const u8) ?Link {
    if (text.len < 4 or text[0] != '[' or text[text.len - 1] != ')') return null;
    const mid = std.mem.indexOf(u8, text, "](") orelse return null;
    if (std.mem.indexOfScalar(u8, text[mid + 2 ..], ' ') != null) return null;
    return .{ .text = text[1..mid], .url = text[mid + 2 .. text.len - 1] };
}

fn isUrl(line: []const u8) bool {
    return (std.mem.startsWith(u8, line, "https://") or std.mem.startsWith(u8, line, "http://")) and
        std.mem.indexOfScalar(u8, line, ' ') == null;
}

fn stripped(a: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try strip(a, &out, line);
    return out.items;
}

/// Links as their text, emphasis and backticks dropped, onto `out`.
fn strip(a: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '[') if (std.mem.indexOfPos(u8, line, i, "](")) |mid| if (std.mem.indexOfScalarPos(u8, line, mid, ')')) |end| {
            try out.appendSlice(a, line[i + 1 .. mid]);
            i = end + 1;
            continue;
        };
        if (std.mem.startsWith(u8, line[i..], "**") or std.mem.startsWith(u8, line[i..], "__")) {
            i += 2;
            continue;
        }
        if (line[i] != '`') try out.append(a, line[i]);
        i += 1;
    }
}

const testing = std.testing;

test "cells, rules and links" {
    var it = cells("| [Lua](https://example.com/lua) | MIT | runs Lua plugins |");
    const l = wholeLink(it.next().?).?;
    try testing.expectEqualStrings("Lua", l.text);
    try testing.expectEqualStrings("https://example.com/lua", l.url);
    try testing.expectEqualStrings("MIT", it.next().?);
    try testing.expectEqualStrings("runs Lua plugins", it.next().?);
    try testing.expect(it.next() == null);
    try testing.expect(wholeLink("MIT") == null);
    try testing.expect(wholeLink("[a](b) and [c](d)") == null);
    try testing.expect(isRule("|---|:--|"));
    try testing.expect(!isRule("| a |"));
    try testing.expect(isUrl("https://example.com/a"));
    try testing.expect(!isUrl("see https://example.com for more"));
    try testing.expectEqualStrings("b", bulletText("- b").?);
    try testing.expectEqualStrings("Notes", headingText("### Notes").?.text);
    try testing.expectEqual(3, headingText("### Notes").?.level);
    try testing.expect(headingText("#hashtag") == null);
}

test "strip drops links' targets and emphasis" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("see docs, now", try stripped(arena.allocator(), "see [docs](https://example.com), **now**"));
    try testing.expectEqualStrings("a b", try stripped(arena.allocator(), "`a` b"));
}
