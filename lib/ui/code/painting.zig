//! How a file's text looks.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Kind = @import("highlight.zig").Kind;
const draw = @import("../draw/paint.zig");
const Theme = @import("../draw/Theme.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Buffer = @import("Buffer.zig");
const CodeEditor = @import("CodeEditor.zig");
const Color = draw.Color;
const Rect = draw.Rect;
const fade = draw.fade;

const text_size = 12;
pub const line_h = 18;

/// Where its text is within the visible part.
pub const Where = struct {
    r: Rect,

    /// Where its first line starts, past the line numbers.
    text: Vec2f,

    /// How wide the line numbers and a letter are.
    numbers: f32,
    letter: f32,
    small: bool,

    pub fn init(w: *const Widgets, b: *const Buffer, r: Rect, from: Vec2f, small: bool) Where {
        const letter = w.mono(text_size).width("0");
        const digits: f32 = @floatFromInt(@max(std.math.log10_int(b.lines.items.len) + 1, 3));
        const numbers = if (small) 8 else @ceil((digits + 2) * letter);
        return .{ .r = r, .text = .{ .x = from.x + numbers, .y = from.y + 4 }, .numbers = numbers, .letter = letter, .small = small };
    }

    /// The lines that are seen, from the first to past the last.
    pub fn shown(p: *const Where, b: *const Buffer) [2]u32 {
        const all: u32 = @intCast(b.lines.items.len);
        const first: u32 = @trunc(@max(p.r.y - p.text.y, 0) / line_h);
        return .{ @min(first, all), @min(first + @as(u32, @trunc(p.r.h / line_h)) + 2, all) };
    }

    pub fn top(p: *const Where, line: u32) f32 {
        return p.text.y + @as(f32, @floatFromInt(line)) * line_h;
    }

    pub fn left(p: *const Where, column: u32) f32 {
        return p.text.x + @as(f32, @floatFromInt(column)) * p.letter;
    }

    /// The caret's top, at `at`.
    pub fn of(p: *const Where, b: *const Buffer, at: u32) Vec2f {
        return .{ .x = p.left(b.columnOf(at)), .y = p.top(b.lineOf(at)) };
    }

    /// What the mouse is on.
    pub fn on(p: *const Where, b: *const Buffer, mouse: Vec2f) u32 {
        const last: f32 = @floatFromInt(b.lines.items.len - 1);
        const line: u32 = @trunc(std.math.clamp((mouse.y - p.text.y) / line_h, 0, last));
        return b.atColumn(line, @round(@max((mouse.x - p.text.x) / p.letter, 0)));
    }

    /// Scrolls to the caret, as little as it takes.
    pub fn reveal(p: *const Where, b: *const Buffer) void {
        const at = p.of(b, b.cursor);
        const high = p.r.h - Widgets.scroll_w;
        const y = at.y - p.r.y;
        if (y < 0) c.ImGui_SetScrollY(c.ImGui_GetScrollY() + y - 4) else if (y + line_h > high) c.ImGui_SetScrollY(c.ImGui_GetScrollY() + y + line_h - high);
        const x = at.x - p.r.x;
        const wide = p.r.w - Widgets.scroll_w - 2 * p.letter;
        if (x < p.numbers) c.ImGui_SetScrollX(@max(c.ImGui_GetScrollX() + x - p.numbers - 4 * p.letter, 0)) else if (x > wide) c.ImGui_SetScrollX(c.ImGui_GetScrollX() + x - wide);
    }

    /// With room past its end, as there is in other editors, unless it's small.
    pub fn size(p: *const Where, b: *const Buffer, widest: u32) Vec2f {
        return .{
            .x = p.numbers + @as(f32, @floatFromInt(widest + 4)) * p.letter,
            .y = @as(f32, @floatFromInt(b.lines.items.len)) * line_h + if (p.small) 8 else @max(p.r.h - 4 * line_h, 0),
        };
    }
};

fn colorOf(t: *const Theme.Code, kind: Kind) Color {
    return switch (kind) {
        inline else => |k| @field(t, @tagName(k)),
    };
}

pub fn paint(e: *const CodeEditor, w: *Widgets, at: *const Where, lines: [2]u32) void {
    const b = &e.buffer;
    const t = &w.theme.colors;
    const r = at.r;
    const picked = b.selection();
    const on = b.lineOf(b.cursor);
    w.p.clip(.{ .x = r.x + at.numbers - 4, .y = r.y, .w = @max(r.w - at.numbers + 4, 0), .h = r.h });
    if (e.active and picked.start == picked.end) w.p.fill(.{ .x = r.x, .y = at.top(on), .w = r.w, .h = line_h }, fade(t.second, 0.08));
    for (lines[0]..lines[1]) |i| {
        const line: u32 = @intCast(i);
        // Include the newline, if it's selected
        if (picked.start < picked.end and picked.start <= b.lineEnd(line) and picked.end >= b.lineStart(line)) {
            over(b, w, at, line, picked, fade(t.hot, if (e.active) 0.45 else 0.25), if (picked.end > b.lineEnd(line)) 1 else 0);
        }
        found(e, w, at, line);
        text(e, w, at, line);
    }
    marks(e, w, at, lines);
    if (b.len() == 0 and e.hint.len > 0) w.p.textIn(w.marked(w.body(13).in(t.dim)), .{ .x = at.text.x, .y = at.top(0), .w = @max(r.right() - at.text.x, 1), .h = line_h }, .left, e.hint);
    if (e.active and @mod(w.time - e.moved, 1.06) < 0.53) {
        const to = at.of(b, b.cursor);
        w.p.fill(.{ .x = @round(to.x) - 1, .y = to.y + 1, .w = 2, .h = line_h - 2 }, t.accent);
    }
    w.p.unclip();
    if (at.small) return;

    const style = w.mono(text_size);
    for (lines[0]..lines[1]) |i| {
        var buf: [12]u8 = undefined;
        const number = std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch continue;
        w.p.textIn(style.in(if (i == on) t.soft else t.mute), .{ .x = r.x, .y = at.top(@intCast(i)), .w = at.numbers - at.letter, .h = line_h }, .right, number);
    }
}

/// Fills the part of `range` on `line`, plus `more` letters past it.
fn over(b: *const Buffer, w: *Widgets, at: *const Where, line: u32, range: Buffer.Range, color: Color, more: f32) void {
    const start = b.lineStart(line);
    const end = b.lineEnd(line);
    const from = at.left(Buffer.columns(b.text.items[start..std.math.clamp(range.start, start, end)]));
    const to = at.left(Buffer.columns(b.text.items[start..std.math.clamp(range.end, start, end)])) + more * at.letter;
    w.p.fill(.{ .x = from, .y = at.top(line), .w = to - from, .h = line_h }, color);
}

fn found(e: *const CodeEditor, w: *Widgets, at: *const Where, line: u32) void {
    const b = &e.buffer;
    const all = e.finding.found.items;
    const len: u32 = @intCast(e.finding.text.get().len);
    if (!e.finding.open) return;
    var i = std.sort.lowerBound(u32, all, b.lineStart(line), struct {
        fn f(x: u32, y: u32) std.math.Order {
            return std.math.order(x, y);
        }
    }.f);
    while (i < all.len and all[i] < b.lineEnd(line)) : (i += 1) over(b, w, at, line, .{ .start = all[i], .end = all[i] + len }, fade(w.theme.colors.warn, 0.3), 0);
}

/// Each span's letters, as many together as are a column each.
fn text(e: *const CodeEditor, w: *Widgets, at: *const Where, line: u32) void {
    const b = &e.buffer;
    const all = b.text.items[b.lineStart(line)..b.lineEnd(line)];
    const spans = if (e.colours) |*x| x.of(line) else &.{};
    const style = w.mono(text_size);
    const y = at.top(line) + (line_h - style.height()) / 2;
    const right = at.r.right();
    var column: u32 = 0;
    var span: usize = 0;
    var i: u32 = 0;
    while (i < all.len) {
        const x = at.left(column);
        if (x > right) return;
        while (span < spans.len and spans[span].end <= i) span += 1;
        const end: u32 = if (span < spans.len) @min(spans[span].end, @as(u32, @intCast(all.len))) else @intCast(all.len);
        if (all[i] == '\t') {
            column += Buffer.tab_width - column % Buffer.tab_width;
            i += 1;
            continue;
        }
        var to = i;
        while (to < end and all[to] != '\t' and all[to] < 0x80) to += 1;
        // Other characters may be wider, so each is placed by itself
        if (to == i) to = Buffer.nextChar(all, i);
        const kind: Kind = if (span < spans.len) spans[span].kind else .plain;
        _ = w.p.text(style.in(colorOf(&w.theme.code, kind)), x, y, all[i..to]);
        column += Buffer.columns(all[i..to]);
        i = to;
    }
}

/// Wavy lines under problems, with tooltips.
fn marks(e: *const CodeEditor, w: *Widgets, at: *const Where, lines: [2]u32) void {
    const b = &e.buffer;
    const mouse = c.ImGui_GetIO().*.MousePos;
    const hovered = c.ImGui_IsWindowHovered(c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem);
    for (e.marks) |m| {
        const start = @min(m.start, b.len());
        const range: Buffer.Range = if (m.end > m.start) .{ .start = start, .end = @min(m.end, b.len()) } else b.wordAt(start);
        const color = if (m.level == .err) w.theme.colors.danger else w.theme.colors.warn;
        const first = @max(b.lineOf(range.start), lines[0]);
        const last = @min(b.lineOf(range.end) + 1, lines[1]);
        for (first..@max(first, last)) |i| {
            const line: u32 = @intCast(i);
            const from = b.lineStart(line);
            const x0 = at.left(Buffer.columns(b.text.items[from..std.math.clamp(range.start, from, b.lineEnd(line))]));
            const x1 = @max(at.left(Buffer.columns(b.text.items[from..std.math.clamp(range.end, from, b.lineEnd(line))])), x0 + at.letter);
            const y = at.top(line) + line_h - 3;
            var x = x0;
            var up = true;
            while (x < x1) : (up = !up) {
                const to = @min(x + 2, x1);
                w.p.line(.{ .x = x, .y = if (up) y + 2 else y }, .{ .x = to, .y = if (up) y else y + 2 }, color, 1);
                x = to;
            }
            if (hovered and mouse.x >= x0 and mouse.x <= x1 and mouse.y >= at.top(line) and mouse.y < at.top(line) + line_h) w.tip(m.said);
        }
    }
}
