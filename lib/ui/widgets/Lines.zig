//! A log view: follows new lines, wraps, filters and lets text be selected and copied. Holds a copy of the newest ones.

const std = @import("std");
const c = @import("lib_imgui").c;
const os = @import("lib_os");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("lib_math").Vec2f;
const paint = @import("../draw/paint.zig");
const wrap = @import("lib_view").wrap;
const Following = @import("Following.zig");
const Menu = @import("Menu.zig");
const Picks = @import("lib_view").Picks;
const Tools = @import("Tools.zig");
const Widgets = @import("Widgets.zig");
const fixed = @import("lib_view").keys.fixed;
const Rect = paint.Rect;
const fade = paint.fade;

const Lines = @This();

/// The worst first.
pub const Level = enum { err, warn, info, debug, trace };

/// A line to add. Its text is copied.
pub const New = struct {
    level: Level = .info,

    /// Milliseconds, of which the time of day is shown.
    at: i64,

    /// Who wrote it, or empty.
    from: []const u8 = "",

    text: []const u8,

    pub fn of(line: *const Ui.Line) New {
        return .{
            .level = switch (line.level) {
                .err => .err,
                .warn => .warn,
                .debug => .debug,
                .trace => .trace,
                else => .info,
            },
            .at = os.time.localOf(line.at),
            .from = line.from.slice(),
            .text = line.text.slice(),
        };
    }
};

const Line = struct {
    level: Level,
    at: i64,

    /// The parts of `text`: the source, then the message.
    start: usize,
    from: u32,
    len: u32,
};

/// As much of a line as is across, by which it is in `all`.
const Row = struct { line: u32, start: u32, len: u32 };

a: std.mem.Allocator,
all: std.ArrayList(Line) = .empty,
text: std.ArrayList(u8) = .empty,

/// The key of the first of `all`, with the rest's after it.
first: u64 = 0,

/// How many errors have been added since it was cleared.
errors: usize = 0,

/// The most letters that who a line's from has.
widest: usize = 0,

// The visible lines
filter: Widgets.Text = .{},

/// By where it is in `levels`.
level: usize = @backingInt(Level.trace),

times: bool = true,
wraps: bool = true,

/// The visible lines' keys and rows, computed for `laid` of `all` at `across` letters wide.
keys: std.ArrayList(u64) = .empty,
rows: std.ArrayList(Row) = .empty,
laid: usize = 0,
across: usize = 0,

/// They're to be laid out again.
stale: bool = false,

picks: Picks,

following: Following = .{},

/// Where it was right clicked.
menu: Vec2f = .{},

/// Bytes of them there are at most. Past it the oldest go, an eighth of it at once.
limit: usize = 1 << 20,

const size = 12;
const row_h = 18;
const pad = 10;

/// Letters that who it's from has, at most, and that the time has.
const from_most = 16;
const time_w = 13;

/// The same for its level.
const level_w = 6;

/// How many letters a message needs before the time is hidden, then its level, then its source.
const least = 24;

pub const levels = [_][]const u8{ "Errors", "Warnings", "Info", "Debug", "All" };

pub fn init(a: std.mem.Allocator) Lines {
    return .{ .a = a, .picks = .{ .a = a } };
}

pub fn deinit(l: *Lines) void {
    l.all.deinit(l.a);
    l.text.deinit(l.a);
    l.filter.deinit();
    l.keys.deinit(l.a);
    l.rows.deinit(l.a);
    l.picks.deinit();
}

/// Out of memory, it's lost.
pub fn add(l: *Lines, new: New) void {
    l.tryAdd(new) catch {};
}

fn tryAdd(l: *Lines, new: New) !void {
    const from = new.from;
    const text = new.text;
    if (l.bytes() + @sizeOf(Line) + from.len + text.len > l.limit) l.forget();
    try l.text.ensureUnusedCapacity(l.a, from.len + text.len);
    try l.all.append(l.a, .{ .level = new.level, .at = new.at, .start = l.text.items.len, .from = @intCast(from.len), .len = @intCast(text.len) });
    l.text.appendSliceAssumeCapacity(from);
    l.text.appendSliceAssumeCapacity(text);
    if (new.level == .err) l.errors += 1;
    const letters = @min(wrap.count(from), from_most);
    if (letters <= l.widest) return;
    l.widest = letters;
    l.stale = true;
}

fn bytes(l: *const Lines) usize {
    return l.all.items.len * @sizeOf(Line) + l.text.items.len;
}

pub fn setLimit(l: *Lines, limit: usize) void {
    if (l.limit == limit) return;
    l.limit = limit;
    if (l.bytes() > limit) l.forget();
}

/// Drops the oldest until there's an eighth free.
fn forget(l: *Lines) void {
    const all = l.bytes();
    const to = l.limit - l.limit / 8;
    const n = for (l.all.items, 0..) |line, i| {
        if (all - i * @sizeOf(Line) - line.start <= to) break i;
    } else l.all.items.len;
    if (n == 0) return;
    const start = if (n < l.all.items.len) l.all.items[n].start else l.text.items.len;
    for (l.all.items[0..n], 0..) |_, i| _ = l.picks.keys.remove(l.first + i);
    for (l.rows.items) |row| {
        if (row.line >= n) break;
        l.following.gone += 1;
    }
    l.all.replaceRangeAssumeCapacity(0, n, &.{});
    for (l.all.items) |*line| line.start -= start;
    l.text.replaceRangeAssumeCapacity(0, start, &.{});
    l.first += n;
    l.stale = true;
}

/// Forgets them all. New ones still come.
pub fn clear(l: *Lines) void {
    l.first += l.all.items.len;
    l.all.clearRetainingCapacity();
    l.text.clearRetainingCapacity();
    l.picks.clear();
    l.errors = 0;
    l.widest = 0;
    l.following.on = true;
    l.stale = true;
}

fn fromOf(l: *const Lines, line: Line) []const u8 {
    return l.text.items[line.start..][0..line.from];
}

fn textOf(l: *const Lines, line: Line) []const u8 {
    return l.text.items[line.start + line.from ..][0..line.len];
}

// Laid out, as it's drawn

/// The width of what's before a line's text, in letters.
const Before = struct {
    time: usize,
    level: usize,
    from: usize,

    fn all(b: Before) usize {
        return b.time + b.level + b.from;
    }
};

fn before(l: *const Lines) Before {
    const from = if (l.widest > 0) l.widest + 2 else 0;
    var b: Before = .{ .time = if (l.times) time_w else 0, .level = level_w, .from = from };
    for ([_]*usize{ &b.time, &b.level, &b.from }) |part| if (l.across < b.all() + least) {
        part.* = 0;
    };
    return b;
}

/// Every line's rows, `across` letters wide.
fn lay(l: *Lines, across: usize) !void {
    if (l.across != across or l.stale) {
        l.across = across;
        l.keys.clearRetainingCapacity();
        l.rows.clearRetainingCapacity();
        l.laid = 0;
    }
    l.stale = false;
    errdefer l.stale = true;
    const b = l.before();
    const room = @max(across -| b.all(), 8);
    while (l.laid < l.all.items.len) : (l.laid += 1) {
        const line = l.all.items[l.laid];
        if (@backingInt(line.level) > l.level or !l.passes(line)) continue;
        try l.keys.append(l.a, l.first + l.laid);
        const text = l.textOf(line);
        var at: usize = 0;
        while (true) {
            const row = wrap.next(text[at..], if (l.wraps) room else std.math.maxInt(usize));
            try l.rows.append(l.a, .{ .line = @intCast(l.laid), .start = @intCast(at), .len = @intCast(row.len) });
            at += row.past;
            if (at >= text.len) break;
        }
    }
}

fn passes(l: *const Lines, line: Line) bool {
    const part = l.filter.get();
    return part.len == 0 or std.ascii.findIgnoreCase(l.textOf(line), part) != null or std.ascii.findIgnoreCase(l.fromOf(line), part) != null;
}

/// In `r`, saying `none` while there are none.
pub fn draw(l: *Lines, w: *Widgets, r: Rect, none: []const u8) void {
    const style = w.mono(size);
    const each = style.width("0");
    if (r.w < 4 * pad or r.h < row_h) return;
    l.lay(@trunc(@max(r.w - 2 * pad - Widgets.scroll_w, 0) / each)) catch {};
    const s = w.scroll("lines", r);
    l.following.begin(r);
    const over = l.hear(w, r);

    const start: usize = @trunc(@max(r.y - s.from.y, 0) / row_h);
    const end = @min(start + @as(usize, @trunc(r.h / row_h)) + 2, l.rows.items.len);
    for (@min(start, end)..end) |i| l.paintRow(w, .{ .x = r.x, .y = s.from.y + @as(f32, @floatFromInt(i)) * row_h, .w = r.w, .h = row_h }, i, over == l.rows.items[i].line, each);
    if (l.rows.items.len == 0) {
        const said = if (l.all.items.len == 0) none else "No matches.";
        _ = w.p.block(w.body(14).in(w.theme.colors.dim), r.x + pad, r.y + 8, .{ .room = r.w - 2 * pad, .fit = .wrap }, said);
    }
    s.close(w, l.following.end(w, r, l.rows.items.len, row_h));
}

/// `draw` plus its tools on top, after `first` if given, its shortcuts and its menu.
pub fn drawWhole(l: *Lines, w: *Widgets, r: Rect, none: []const u8, first: ?Tools.Draw) void {
    var t: Tools = .along(w, r);
    if (first) |f| f.func(f.ctx, &t);
    if (t.button("Clear", .{ .enabled = l.all.items.len > 0, .tip = "Only clears this view" })) l.clear();
    t.end();
    l.tools(&t);
    const in: Rect = .{ .x = r.x, .y = r.y + Tools.along_h, .w = r.w, .h = @max(r.h - Tools.along_h, 0) };
    l.draw(w, in, none);
    const source: Menu.Source = .{ .ctx = l, .func = commandsOf };
    if (c.ImGui_IsWindowFocused(c.ImGuiFocusedFlags_RootAndChildWindows)) Menu.hear(w, source);
    const mouse = c.ImGui_GetIO().*.MousePos;
    const at: Vec2f = .{ .x = mouse.x, .y = mouse.y };
    if (in.has(at) and c.ImGui_IsWindowHovered(c.ImGuiHoveredFlags_ChildWindows) and c.ImGui_IsMouseReleased(c.ImGuiMouseButton_Right)) {
        l.menu = at;
        _ = c.ImGui_OpenPopup("lines", 0);
    }
    _ = Menu.show(w, "lines", l.menu, 160, source);
}

/// Its line commands, for owners that add more.
pub fn commandsOf(ctx: *anyopaque, m: *Menu) void {
    const l: *Lines = @ptrCast(@alignCast(ctx));
    l.commands(m);
}

fn paintRow(l: *const Lines, w: *Widgets, r: Rect, i: usize, over: bool, each: f32) void {
    const t = &w.theme.colors;
    const row = l.rows.items[i];
    const line = l.all.items[row.line];
    const style = w.mono(size);
    const picked = l.picks.has(l.first + row.line);
    if (picked) w.p.fill(r, t.selected) else if (line.level == .err) w.p.fill(r, fade(t.danger, 0.1));
    if (over and !picked) w.p.fill(r, fade(t.second, 0.08));
    if (picked) w.p.fill(.{ .x = r.x, .y = r.y, .w = 2, .h = r.h }, t.accent);
    const color = switch (line.level) {
        inline else => |level| @field(w.theme.log, @tagName(level)),
    };
    const b = l.before();
    const time_room = @as(f32, @floatFromInt(b.time)) * each;
    const level_room = @as(f32, @floatFromInt(b.level)) * each;
    const from_room = @as(f32, @floatFromInt(b.from)) * each;
    var x = r.x + pad;
    // Once, beside its first
    if (row.start == 0) {
        var buf: [16]u8 = undefined;
        if (b.time > 0) w.p.textIn(style.in(t.dim), .{ .x = x, .y = r.y, .w = time_room, .h = r.h }, .left, clock(&buf, line.at));
        if (b.level > 0) w.p.textIn(style.in(color), .{ .x = x + time_room, .y = r.y, .w = level_room, .h = r.h }, .left, @tagName(line.level));
        if (b.from > 0) w.p.textIn(style.in(t.secondLight), .{ .x = x + time_room + level_room, .y = r.y, .w = from_room - each, .h = r.h }, .left, l.fromOf(line));
    }
    x += time_room + level_room + from_room;
    w.p.textIn(style.in(color), .{ .x = x, .y = r.y, .w = @max(r.right() - Widgets.scroll_w - x, 0), .h = r.h }, .left, l.textOf(line)[row.start..][0..row.len]);
}

/// The time of day, like `12:04:11.204`.
fn clock(buf: *[16]u8, at: i64) []const u8 {
    const ms: u64 = @intCast(@mod(at, std.time.ms_per_day));
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{ ms / std.time.ms_per_hour, (ms / std.time.ms_per_min) % 60, (ms / std.time.ms_per_s) % 60, ms % 1000 }) catch unreachable;
}

/// Handles the mouse on its rows. Returns the line under it.
fn hear(l: *Lines, w: *Widgets, r: Rect) ?u32 {
    const io = c.ImGui_GetIO();
    const m = w.area("all", .{ .x = r.x, .y = r.y, .w = r.w - Widgets.scroll_w, .h = r.h });
    // Dragging past an edge selects as it scrolls
    l.following.drag(m.edge);
    const y = std.math.clamp(m.at.y, r.y, r.bottom() - 1) - r.y + l.following.at;
    const i: usize = @trunc(@max(y, 0) / row_h);
    const line = if (i < l.rows.items.len) l.rows.items[i].line else {
        if (m.pressed) l.picks.clear();
        return null;
    };
    const key = l.first + line;
    const which = std.sort.lowerBound(u64, l.keys.items, key, order);
    if (m.pressed) l.picks.click(l.keys.items, which, io.*.KeyCtrl, io.*.KeyShift) else if (m.right) {
        if (!l.picks.has(key)) l.picks.one(key);
    } else if (m.held and !io.*.KeyCtrl and l.picks.at != key) l.picks.click(l.keys.items, which, false, true);
    return if (m.over) line else null;
}

fn order(key: u64, with: u64) std.math.Order {
    return std.math.order(key, with);
}

/// Which are shown, for a panel's row of tools, from its right.
pub fn tools(l: *Lines, t: *Tools) void {
    if (t.pick("level", 88, &levels, &l.level)) l.stale = true;
    if (t.r.w >= 60 and t.search("##filter", std.math.clamp(t.r.w, 60, 160), &l.filter)) l.stale = true;
}

pub fn commands(l: *Lines, m: *Menu) void {
    const any = l.picks.any(l.keys.items);
    const some = l.keys.items.len > 0;
    if (m.command(.{ .label = if (any) "Copy" else "Copy all", .keys = fixed("Ctrl+C"), .enabled = some })) l.copy(any) catch {};
    if (m.command(.{ .label = "Select all", .keys = fixed("Ctrl+A"), .enabled = some })) l.picks.all(l.keys.items);
    if (m.command(.{ .label = "Select none", .enabled = any })) l.picks.clear();
    m.line();
    if (m.command(.{ .label = "Times", .on = l.times })) {
        l.times = !l.times;
        l.stale = true;
    }
    if (m.command(.{ .label = "Wrap", .on = l.wraps, .tip = "Wrap long lines" })) {
        l.wraps = !l.wraps;
        l.stale = true;
    }
    if (m.command(.{ .label = "Newest", .keys = fixed("End"), .enabled = some, .on = l.following.on })) l.following.jump();
    m.line();
    if (m.command(.{ .label = "Clear", .keys = fixed("Ctrl+L"), .enabled = l.all.items.len > 0, .tip = "Only clears this view" })) l.clear();
}

/// The selected lines, or every visible one, with tabs between their parts.
fn copy(l: *const Lines, only_picked: bool) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(l.a);
    for (l.keys.items) |key| {
        if (only_picked and !l.picks.has(key)) continue;
        const line = l.all.items[@intCast(key - l.first)];
        var buf: [16]u8 = undefined;
        if (out.items.len > 0) try out.append(l.a, '\n');
        try out.print(l.a, "{s}\t{t}\t{s}\t{s}", .{ clock(&buf, line.at), line.level, l.fromOf(line), l.textOf(line) });
    }
    try out.append(l.a, 0);
    c.ImGui_SetClipboardText(out.items[0 .. out.items.len - 1 :0]);
}

const tests = struct {
    const testing = std.testing;

    fn filled(texts: []const []const u8) Lines {
        var l: Lines = .init(testing.allocator);
        for (texts) |text| l.add(.{ .at = 0, .text = text });
        return l;
    }

    test "wrapped at spaces, at line breaks, and in the middle of what's too long" {
        var l = filled(&.{ "one two three", "a\r\nb\n", "", "abcdefghijkl" });
        defer l.deinit();
        l.times = false;
        try l.lay(8);
        // Too narrow to show what's before the text
        const said = [_][]const u8{ "one two", "three", "a", "b", "", "abcdefgh", "ijkl" };
        try testing.expectEqual(said.len, l.rows.items.len);
        for (said, l.rows.items) |text, row| try testing.expectEqualStrings(text, l.textOf(l.all.items[row.line])[row.start..][0..row.len]);
    }

    test "new ones are laid out after the rest, if they pass" {
        var l = filled(&.{"first"});
        defer l.deinit();
        try l.lay(80);
        l.add(.{ .level = .err, .at = 0, .from = "hook", .text = "second" });
        try l.lay(80);
        try testing.expectEqual(2, l.keys.items.len);
        try testing.expectEqual(1, l.errors);
        l.level = @backingInt(Level.warn);
        l.stale = true;
        try l.lay(80);
        try testing.expectEqualSlices(u64, &.{1}, l.keys.items);
        l.level = @backingInt(Level.trace);
        try l.filter.set(testing.allocator, "FIRST");
        l.stale = true;
        try l.lay(80);
        try testing.expectEqualSlices(u64, &.{0}, l.keys.items);
        // By who it's from too
        try l.filter.set(testing.allocator, "hoo");
        l.stale = true;
        try l.lay(80);
        try testing.expectEqualSlices(u64, &.{1}, l.keys.items);
    }

    test "the oldest go, with what's picked keeping its line" {
        var l: Lines = .init(testing.allocator);
        defer l.deinit();
        const each = @sizeOf(Line) + 4;
        l.limit = 800 * each;
        var buf: [16]u8 = undefined;
        for (0..800) |i| l.add(.{ .at = 0, .text = try std.fmt.bufPrint(&buf, "{d:0>4}", .{i}) });
        try l.lay(80);
        l.picks.click(l.keys.items, 0, false, false);
        l.picks.click(l.keys.items, 799, true, false);
        l.add(.{ .at = 0, .text = "last" });
        try testing.expectEqual(701, l.all.items.len);
        try testing.expectEqual(100, l.following.gone);
        try l.lay(80);
        try testing.expectEqual(1, l.picks.keys.count());
        try testing.expectEqualStrings("0799", l.textOf(l.all.items[799 - @as(usize, @intCast(l.first))]));
        try testing.expectEqualStrings("last", l.textOf(l.all.getLast()));
        l.setLimit(80 * each);
        try testing.expectEqual(70, l.all.items.len);
        try testing.expectEqualStrings("last", l.textOf(l.all.getLast()));
        l.clear();
        try l.lay(80);
        try testing.expectEqual(0, l.rows.items.len);
    }

    test clock {
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings("12:04:11.204", clock(&buf, 5 * std.time.ms_per_day + 43451204));
    }
};

test {
    _ = tests;
}
