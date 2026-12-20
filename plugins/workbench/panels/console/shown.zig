//! Draws a `Transcript`, and handles the mouse on it.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const Code = @import("../../places/Code.zig");
const Span = @import("../../places/Span.zig");
const Transcript = @import("Transcript.zig");
const Value = @import("Value.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const faded = Code.faded;

const row_h = 18;
const pad = 10;

/// The width before text for its marker, and the indent of each level.
const mark_w = 14;

const Drawing = struct {
    code: Code,
    colors: Ui.Colors,

    /// Without the scroll bar.
    wide: f32,
    high: f32,
};

/// Shows `none` when empty. Returns code that was double clicked, to edit and run again. Lasts until the next block.
pub fn draw(t: *Transcript, d: Ui.Draw, size: Vec2f, none: []const u8) ?[]const u8 {
    if (size.x < 4 * pad or size.y < row_h) return null;
    const g: Drawing = .{ .code = .of(d), .colors = d.colors(), .wide = size.x - Span.wide, .high = size.y };
    t.lay(@trunc(@max(g.wide - 2 * pad - mark_w, 0) / g.code.char)) catch {};
    const area = d.area(0, .{}, .{ .x = g.wide, .y = g.high });
    scroll(t, d, g, area);
    var again: ?[]const u8 = null;
    const over = hear(t, g, area, &again);
    const start: usize = @trunc(t.top / row_h);
    const end = @min(start + @as(usize, @trunc(g.high / row_h)) + 2, t.rows.items.len);
    for (@min(start, end)..end) |i| drawRow(t, g, @as(f32, @floatFromInt(i)) * row_h - t.top, i, over == i);
    if (t.rows.items.len == 0) _ = d.text(.{ .x = pad, .y = 8 }, .from(none), .{ .color = g.colors.dim, .room = size.x - 2 * pad, .fit = .wrap });
    if (!t.following) newest(t, d, g);
    return again;
}

/// Stays at the newest row as more arrive, unless it's scrolled back.
fn scroll(t: *Transcript, d: Ui.Draw, g: Drawing, area: Ui.Area) void {
    const all = @as(f32, @floatFromInt(t.rows.items.len)) * row_h;
    const most = @max(all - g.high, 0);
    if (t.following) t.top = most else t.top -= @as(f32, @floatFromInt(t.gone)) * row_h;
    t.gone = 0;
    var by = area.wheel * Span.wheel_rows * row_h;
    if (area.held) by += area.edge;
    if (d.focused()) {
        if (d.pressed(fixed("PageUp"))) by -= g.high - row_h;
        if (d.pressed(fixed("PageDown"))) by += g.high - row_h;
        if (d.pressed(fixed("Home"))) by -= all;
    }
    if (by != 0) to(t, t.top + by, most);
    if (most > 0) if (d.scrollbar(1, .{ .x = g.wide, .y = 0 }, .{ .x = Span.wide, .y = g.high }, t.top, g.high, all).get()) |there| to(t, @floatCast(there), most);
    t.top = std.math.clamp(t.top, 0, most);
}

fn to(t: *Transcript, top: f32, most: f32) void {
    t.top = std.math.clamp(top, 0, most);
    t.following = t.top >= most - 1;
}

fn newest(t: *Transcript, d: Ui.Draw, g: Drawing) void {
    const size: Vec2f = .{ .x = 84, .y = 24 };
    const at: Vec2f = .{ .x = g.wide - size.x - 8, .y = g.high - size.y - 8 };
    const grab = d.grabIn(2, at, size);
    const color = if (grab.hovered) g.colors.accent else g.colors.text;
    d.rect(at, size, g.colors.card, 0, 0);
    d.rect(at, size, if (grab.hovered) g.colors.accent else g.colors.lineStrong, 0, 1);
    d.icon(.from("arrow-down"), .{ .x = at.x + 15, .y = at.y + size.y / 2 }, 12, color);
    const style: Ui.TextStyle = .{ .size = 13, .color = color };
    _ = d.text(.{ .x = at.x + 27, .y = at.y + (size.y - d.measure(.from("Newest"), style).y) / 2 }, .from("Newest"), style);
    if (grab.pressed) t.following = true;
}

/// Where the contents at `depth` start, after their marker.
fn textAt(depth: u16) f32 {
    return pad + mark_w * (1 + @as(f32, @floatFromInt(depth)));
}

fn drawRow(t: *Transcript, g: Drawing, y: f32, i: usize, over: bool) void {
    const d = g.code.d;
    const colors = &g.colors;
    const row = t.rows.items[i];
    const b = t.blocks.items[row.block];
    const picked = t.picks.has(t.first + row.block);
    const wrong = b.kind == .raised or (b.kind == .log and b.level == .err);
    const at: Vec2f = .{ .x = 0, .y = y };
    const size: Vec2f = .{ .x = g.wide, .y = row_h };
    if (picked) d.rect(at, size, colors.selected, 0, 0) else if (wrong) d.rect(at, size, faded(colors.danger, 0.1), 0, 0) else if (b.kind == .code) d.rect(at, size, faded(colors.second, 0.06), 0, 0);
    if (over and !picked) d.rect(at, size, faded(colors.second, 0.08), 0, 0);
    if (picked) d.rect(at, .{ .x = 2, .y = row_h }, colors.accent, 0, 0);
    var right = g.wide - pad;
    if (b.kind == .code and (i == 0 or t.rows.items[i - 1].block != row.block)) {
        _ = g.code.say(pad, y, row_h, colors.accent, ">");
        // Where it ran, if that isn't plain
        if (t.mixed) {
            var tag: Ui.TextStyle = .{ .size = 12, .color = colors.dim, .fit = .cut };
            const all = d.measure(.from(b.from.title), tag);
            tag.room = @min(@ceil(all.x) + 1, g.wide / 3);
            _ = d.text(.{ .x = right - tag.room, .y = y + (row_h - all.y) / 2 }, .from(b.from.title), tag);
            right -= tag.room + 8;
        }
    }
    switch (row.what) {
        .text => |text| {
            const color = switch (b.kind) {
                .code => colors.text,
                .raised => colors.dangerLight,
                .note, .values => colors.dim,
                .log => switch (b.level) {
                    .err => colors.dangerLight,
                    .warn => colors.warn,
                    .debug => colors.soft,
                    .trace => colors.dim,
                    else => colors.text,
                },
            };
            _ = part(g, y, textAt(0), right, color, b.text[text.start..][0..text.len]);
        },
        .instead => |said| _ = part(g, y, textAt(said.depth), right, if (said.wrong) colors.dangerLight else colors.dim, said.text),
        .value => |value| {
            if (value.of.follow(b.arena.allocator(), t.shared)) t.stale = true;
            drawValue(g, y, value.of, textAt(value.depth), right, over);
        },
    }
}

fn drawValue(g: Drawing, y: f32, v: *const Value, from: f32, right: f32, over: bool) void {
    const colors = &g.colors;
    if (v.id != 0) g.code.d.icon(.from(if (v.open) "chevron-down" else "chevron-right"), .{ .x = from - mark_w + 6, .y = y + row_h / 2 }, 12, if (over) colors.text else colors.dim);
    var x = from;
    if (v.name.len > 0) {
        x = part(g, y, x, right, colors.secondLight, v.name);
        x = part(g, y, x, right, colors.dim, " = ");
    }
    if (v.text.len == 0) {
        _ = part(g, y, x, right, colors.accentLight, v.kind);
        return;
    }
    x = part(g, y, x, right, if (isNumber(v.text)) colors.third else colors.text, v.text);
    _ = part(g, y, x + 10, right, colors.dim, v.kind);
}

fn isNumber(text: []const u8) bool {
    const digits = if (std.mem.startsWith(u8, text, "-")) text[1..] else text;
    return digits.len > 0 and std.ascii.isDigit(digits[0]);
}

/// Draws part of a row from `x`, cut short at `right`. Returns where the next goes.
fn part(g: Drawing, y: f32, x: f32, right: f32, color: u32, text: []const u8) f32 {
    if (x >= right) return x;
    const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    return g.code.sayIn(x, y, row_h, right - x, color, line);
}

/// The mouse on its rows, giving the one under it.
fn hear(t: *Transcript, g: Drawing, m: Ui.Area, again: *?[]const u8) ?usize {
    const y = std.math.clamp(m.at.y, 0, g.high - 1) + t.top;
    const i: usize = @trunc(y / row_h);
    if (i >= t.rows.items.len) {
        if (m.pressed) t.picks.clear();
        if (m.right) t.on = null;
        return null;
    }
    const row = t.rows.items[i];
    const b = t.blocks.items[row.block];
    const key = t.first + row.block;
    if (m.right) {
        t.on = if (row.what == .value) row.what.value.of else null;
        if (!t.picks.has(key)) t.picks.one(key);
    }
    if (m.pressed and row.what == .value and row.what.value.of.id != 0) {
        const from = textAt(row.what.value.depth);
        const on_arrow = m.at.x >= from - mark_w - 4 and m.at.x < from;
        if (on_arrow or m.doubled) {
            t.toggle(b, row.what.value.of);
            return i;
        }
    }
    if (m.doubled and b.kind == .code) again.* = b.text;
    const which = std.sort.lowerBound(u64, t.keys.items, key, order);
    if (m.pressed) t.picks.click(t.keys.items, which, m.ctrl, m.shift) else if (m.held and !m.ctrl and t.picks.at != key) t.picks.click(t.keys.items, which, false, true);
    return if (m.over) i else null;
}

fn order(key: u64, with: u64) std.math.Order {
    return std.math.order(key, with);
}
