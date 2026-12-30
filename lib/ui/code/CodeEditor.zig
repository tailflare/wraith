//! A code editor: highlighting, line numbers, errors and find. The owner handles the file and any extra commands.

const std = @import("std");
const names = @import("lib_view").names;
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Menu = @import("../widgets/Menu.zig");
const Widgets = @import("../widgets/Widgets.zig");
const paint = @import("../draw/paint.zig");
const Colours = @import("Colours.zig");
const Completing = @import("Completing.zig");
const Finding = @import("Finding.zig");
const keys = @import("keys.zig");
const painting = @import("painting.zig");
const Rect = paint.Rect;

const CodeEditor = @This();

pub const Buffer = @import("Buffer.zig");
pub const Languages = @import("Languages.zig");

a: std.mem.Allocator,
buffer: Buffer,

/// Null for plain text.
colours: ?Colours = null,

finding: Finding,
completing: Completing,
read_only: bool = false,

/// In a part of something else, so it has no line numbers, nor room past its end.
small: bool = false,

/// The owner handles Enter, and calls `refuse` for a normal new line. Same for Up on the first line and Down on the last.
enters: bool = false,
steps: bool = false,

/// Escape was pressed as there was nothing here for it to end. Its owner's to take.
escaped: bool = false,

/// Where Enter was pressed, and which way it was stepped off, for its owner to take.
entered: ?u32 = null,
stepped: ?i32 = null,

/// Shown while it's empty. Its owner's.
hint: []const u8 = "",

/// Its problems, which the owner holds.
marks: []const Mark = &.{},

/// The widest line, in columns, as of `changes`.
widest: u32 = 0,
changes: ?u32 = null,

/// It's drawn with the keyboard next, and scrolled to the caret.
focus: bool = false,
follow: bool = false,

/// Whether it had the keyboard when last drawn.
active: bool = false,

/// Where the word at the caret starts on the screen.
word_at: Vec2f = .zero,

/// How many lines are across its height.
page: u32 = 1,

/// When the caret last moved, as it doesn't blink while it does, and its text was last changed.
moved: f64 = 0,
edited: f64 = 0,

/// Its menu's open, or was as it last had the keyboard.
asked: bool = false,

/// How long after the last letter a new undo step starts, in seconds.
const pause = 1;

pub const Mark = struct {
    /// In bytes. Nothing between them is the word there.
    start: u32,
    end: u32,
    level: enum { err, warn } = .err,
    said: []const u8,
};

/// Moves `marks` from where they were in `before`, if the text was edited since.
pub fn shift(all: []Mark, before: []const u8, now: []const u8) void {
    const least = @min(before.len, now.len);
    const start = std.mem.findDiff(u8, before, now) orelse return;
    var same: usize = 0;
    while (same < least - start and before[before.len - 1 - same] == now[now.len - 1 - same]) same += 1;
    const old_end = before.len - same;
    const new_end = now.len - same;
    for (all) |*m| {
        m.start = placed(m.start, start, old_end, new_end);
        m.end = placed(m.end, start, old_end, new_end);
    }
}

fn placed(at: u32, start: usize, old_end: usize, new_end: usize) u32 {
    if (at <= start) return at;
    // What it was on is gone
    if (at < old_end) return @intCast(@min(at, new_end));
    return @intCast(at - old_end + new_end);
}

/// In the language files called `path` are. `languages` has to outlast it.
pub fn init(a: std.mem.Allocator, languages: *Languages, path: []const u8, text: []const u8) error{OutOfMemory}!CodeEditor {
    var e: CodeEditor = .{ .a = a, .buffer = .init(a), .finding = .{ .a = a }, .completing = .{ .arena = .init(a) } };
    errdefer e.deinit();
    try e.buffer.set(text);
    e.setLanguage(languages, languages.of(path));
    return e;
}

/// Plain with none.
pub fn setLanguage(e: *CodeEditor, languages: *Languages, language: ?*const Languages.Language) void {
    if (e.colours) |*x| {
        if (x.language == language) return;
        x.deinit();
    }
    e.colours = if (language) |l| .init(e.a, languages, l) else null;
}

pub fn deinit(e: *CodeEditor) void {
    e.buffer.deinit();
    e.finding.deinit();
    e.completing.deinit();
    if (e.colours) |*x| x.deinit();
}

/// Picks `start` to `end`, scrolled to and with the keyboard.
pub fn show(e: *CodeEditor, start: u32, end: u32) void {
    e.buffer.move(start, false);
    e.buffer.move(end, true);
    e.focus = true;
    e.follow = true;
}

pub const line_h = painting.line_h;

/// The word the caret's in, dots too.
pub fn word(e: *const CodeEditor) []const u8 {
    const text = e.buffer.text.items;
    const at = names.around(text, e.buffer.cursor);
    return text[at[0]..at[1]];
}

/// `all` in place of that.
pub fn finish(e: *CodeEditor, all: []const u8) error{OutOfMemory}!void {
    const b = &e.buffer;
    const from, const to = names.around(b.text.items, b.cursor);
    b.move(@intCast(from), false);
    b.move(@intCast(to), true);
    try b.insert(all, .other);
    e.follow = true;
}

/// The height of all its text, plus the find box while that's open.
pub fn height(e: *const CodeEditor) f32 {
    const lines: f32 = @floatFromInt(e.buffer.lines.items.len);
    return lines * line_h + 8 + Widgets.scroll_w + if (e.finding.open) Finding.high else @as(f32, 0);
}

/// Enter, which wasn't used, is another line where it was pressed.
pub fn refuse(e: *CodeEditor, entered: u32) error{OutOfMemory}!void {
    const b = &e.buffer;
    e.follow = true;
    if (b.cursor == entered) return b.newline();
    const at = @min(entered, b.len());
    try b.edit(at, at, "\n");
}

/// Takes the chosen completion, or the first.
pub fn complete(e: *CodeEditor, at: usize) error{OutOfMemory}!void {
    try e.finish(e.completing.all[at].text);
    e.completing.close();
}

/// True as its text changes.
pub fn draw(e: *CodeEditor, w: *Widgets, id: [*:0]const u8, r: Rect) bool {
    const before = e.buffer.changes;
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    e.finding.follow(&e.buffer);
    e.measure();
    w.ground(r, w.theme.colors.well);
    if (r.w > 60 and r.h >= painting.line_h) {
        e.drawText(w, r);
        switch (e.finding.draw(w, r, &e.buffer)) {
            .none => {},
            .moved => e.follow = true,
            .closed => e.focus = true,
        }
    }
    return e.buffer.changes != before;
}

fn measure(e: *CodeEditor) void {
    const b = &e.buffer;
    if (e.changes == b.changes) return;
    e.changes = b.changes;
    e.widest = 0;
    for (0..b.lines.items.len) |i| {
        const line: u32 = @intCast(i);
        e.widest = @max(e.widest, Buffer.columns(b.text.items[b.lineStart(line)..b.lineEnd(line)]));
    }
}

fn drawText(e: *CodeEditor, w: *Widgets, r: Rect) void {
    const b = &e.buffer;
    defer e.offer(w);
    const s = w.scrollAs("text", r, c.ImGuiWindowFlags_HorizontalScrollbar | c.ImGuiWindowFlags_NoNavInputs);
    if (e.focus) c.ImGui_SetWindowFocus();
    e.focus = false;
    var at: painting.Where = .init(w, b, r, s.from, e.small);
    e.page = @max(@as(u32, @trunc(r.h / painting.line_h)), 2) - 1;

    const cursor = b.cursor;
    const changes = b.changes;
    e.hear(w, &at);
    const active = c.ImGui_IsWindowFocused(0) and !w.through;
    // Like ImGui's, it only undoes typing since it got the focus
    if (active and !e.active and !e.asked) b.forgetAll();
    if (active) e.asked = false;
    e.active = active;
    if (w.time - e.edited > pause) b.rest();
    if (e.active) {
        c.ImGui_SetNextFrameWantCaptureKeyboard(true);
        if (keys.hear(e) catch false) e.follow = true;
    }
    if (b.cursor != cursor) e.moved = w.time;
    if (b.changes != changes) e.edited = w.time;
    if (e.active and b.canUndo()) w.undoes = true;
    // Moved off the word, or it's not being typed in
    const completing = &e.completing;
    if ((b.cursor != cursor and b.changes == changes) or (!e.active and !completing.held)) completing.close();
    const word_at = at.of(b, @intCast(names.around(b.text.items, b.cursor)[0]));
    e.word_at = .{ .x = word_at.x, .y = word_at.y };
    e.measure();

    const lines = at.shown(b);
    if (e.colours) |*x| x.follow(b, lines[1]) catch {};
    painting.paint(e, w, &at, lines);
    if (e.active) c.wraith_typing(paint.im(at.of(b, b.cursor)), painting.line_h);
    if (e.follow) at.reveal(b);
    e.follow = false;
    s.closeBoth(w, at.size(b, e.widest));
}

/// What the word could be, over everything.
fn offer(e: *CodeEditor, w: *Widgets) void {
    const x = &e.completing;
    const picked = x.draw(w, e.word(), e.word_at, painting.line_h);
    if (x.held) e.asked = true;
    // It's the text's again once the mouse is done with them
    if (x.held and !c.ImGui_IsMouseDown(c.ImGuiMouseButton_Left)) e.focus = true;
    if (picked) |i| e.complete(i) catch {};
}

/// The mouse on its text.
fn hear(e: *CodeEditor, w: *Widgets, at: *const painting.Where) void {
    const b = &e.buffer;
    const r = at.r;
    const m = w.area("all", .{ .x = r.x, .y = r.y, .w = r.w - Widgets.scroll_w, .h = r.h - Widgets.scroll_w });
    if (m.over) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_TextInput);
    const on = at.on(b, m.at);
    if (m.doubled) {
        const whole = b.wordAt(on);
        b.move(whole.start, false);
        b.move(whole.end, true);
    } else if (m.pressed) {
        b.move(on, c.ImGui_GetIO().*.KeyShift);
    } else if (m.held and c.ImGui_GetMouseClickedCount(0) < 2 and c.ImGui_IsMouseDragging(0, 2)) {
        b.move(on, true);
        e.follow = true;
    }
    if (m.right) {
        const picked = b.selection();
        if (on < picked.start or on > picked.end or picked.start == picked.end) b.move(on, false);
    }
    if (m.pressed or m.right or m.held) b.goal = null;
}

/// Edit commands for its menu. Their keys only work while it has the keyboard.
pub fn commands(e: *CodeEditor, m: *Menu) void {
    if (m.doing == .keys) return;
    e.asked = true;
    keys.commands(e, m) catch {};
}

const tests = struct {
    test shift {
        var all = [_]Mark{ .{ .start = 1, .end = 2, .said = "" }, .{ .start = 4, .end = 4, .said = "" }, .{ .start = 8, .end = 10, .said = "" } };
        shift(&all, "ab cd ef gh", "ab cd\n ef gh");
        try std.testing.expectEqual(1, all[0].start);
        try std.testing.expectEqual(4, all[1].start);
        try std.testing.expectEqual(9, all[2].start);
        try std.testing.expectEqual(11, all[2].end);
        shift(&all, "ab cd\n ef gh", "gh");
        for (all) |m| try std.testing.expect(m.end <= 2);
    }

    test "a word's ended in place, and can be undone" {
        var languages: Languages = try .init(std.testing.allocator);
        defer languages.deinit();
        var e: CodeEditor = try .init(std.testing.allocator, &languages, "a.asm", "call Game.R\nret");
        defer e.deinit();
        try std.testing.expect(e.colours != null);
        e.buffer.move(11, false);
        try std.testing.expectEqualStrings("Game.R", e.word());
        try e.finish("Game.Run");
        try std.testing.expectEqualStrings("call Game.Run\nret", e.buffer.text.items);
        try std.testing.expectEqualStrings("Game.Run", e.word());
        try e.buffer.undoOnce();
        try std.testing.expectEqualStrings("call Game.R\nret", e.buffer.text.items);
    }
};

test {
    _ = tests;
    _ = Buffer;
    _ = Colours;
    _ = Completing;
    _ = Finding;
    _ = Languages;
    _ = @import("highlight.zig");
}
