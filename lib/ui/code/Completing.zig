//! The completion list under the caret. The owner provides the suggestions as you type.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const paint = @import("../draw/paint.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Rect = paint.Rect;
const fade = paint.fade;

const Completing = @This();

/// Has `all`.
arena: std.heap.ArenaAllocator,

all: []const Completion = &.{},

/// Its owner has some to give.
on: bool = false,

/// Its owner's to be asked, which it clears.
wanted: bool = false,

/// They're listed, or will be once they've come.
open: bool = false,

/// What Enter takes, once the arrow keys have been used. Tab takes it too, or the first.
at: ?usize = null,

/// Scrolled to `at`.
follow: bool = false,

/// The mouse is used on them, which takes the keyboard from the text.
held: bool = false,

pub const Completion = struct {
    text: []const u8,
    detail: []const u8 = "",
    icon: ?u16 = null,
};

const row_h = 20;
const most_rows = 10;
const pad = 8;
const icon_w = 18;

pub fn deinit(x: *Completing) void {
    x.arena.deinit();
}

/// `word` is being typed.
pub fn typed(x: *Completing, word: []const u8) void {
    if (!x.on or word.len == 0) return x.close();
    x.wanted = true;
    x.open = true;
    x.at = null;
}

/// Asked for by hand, to be gone through with the keyboard.
pub fn ask(x: *Completing) void {
    if (!x.on) return;
    x.wanted = true;
    x.open = true;
    x.at = 0;
    x.follow = true;
}

pub fn close(x: *Completing) void {
    x.open = false;
    x.wanted = false;
    x.held = false;
    x.at = null;
    x.all = &.{};
}

/// What `word` could be, in place of what there was.
pub fn give(x: *Completing, word: []const u8, all: anytype) error{OutOfMemory}!void {
    x.all = &.{};
    if (!x.open) return;
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    // It's one already
    if (all.len == 1 and std.mem.eql(u8, all[0].text.slice(), word)) return;
    const out = try a.alloc(Completion, all.len);
    for (out, all) |*to, *one| to.* = .{ .text = try a.dupe(u8, one.text.slice()), .detail = try a.dupe(u8, one.detail.slice()), .icon = @import("../draw/icon.zig").find(one.icon.slice()) };
    x.all = out;
    if (x.at) |at| x.at = @min(at, out.len -| 1);
}

pub fn shown(x: *const Completing) bool {
    return x.open and x.all.len > 0;
}

pub fn step(x: *Completing, by: i32) void {
    const n: i64 = @intCast(x.all.len);
    x.at = @intCast(@mod(@as(i64, @intCast(x.at orelse 0)) + by, n));
    x.follow = true;
}

/// The part of `one` to show, without what's already typed before `word`.
fn rest(word: []const u8, one: []const u8) []const u8 {
    const in = if (std.mem.findLastAny(u8, word, ".:")) |i| i + 1 else 0;
    return if (in < one.len and std.ascii.eqlIgnoreCase(word[0..in], one[0..in])) one[in..] else one;
}

/// Draws it under the word, or above if there's no room. `word_at` is the word's top left in a line `line_h` high. Returns the clicked one.
pub fn draw(x: *Completing, w: *Widgets, word: []const u8, word_at: Vec2f, line_h: f32) ?usize {
    if (!x.shown()) return null;
    const text = w.mono(12);
    const said = w.body(12);
    const bar = Widgets.scroll_w;
    var wide: f32 = 160;
    var icons = false;
    for (x.all) |one| {
        icons = icons or one.icon != null;
        wide = @max(wide, text.width(rest(word, one.text)) + if (one.detail.len > 0) 20 + said.width(one.detail) else 0);
    }
    const left = pad + if (icons) @as(f32, icon_w) else 0;
    const all = Widgets.around();
    wide = @min(@ceil(wide) + left + pad + bar, all.w);
    const high = @as(f32, @floatFromInt(@min(x.all.len, most_rows))) * row_h + 8;
    const below = word_at.y + line_h + 2;
    const r: Rect = .{
        .x = @max(@min(word_at.x - left, all.right() - wide), all.x),
        .y = if (below + high <= all.bottom() or word_at.y - high - 2 < all.y) below else word_at.y - high - 2,
        .w = wide,
        .h = high,
    };

    var name: [40]u8 = undefined;
    const id = std.fmt.bufPrintSentinel(&name, "completions {x}", .{@intFromPtr(x)}, 0) catch unreachable;
    c.ImGui_SetNextWindowViewport(c.ImGui_GetWindowViewport().*.ID);
    c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    _ = c.ImGui_Begin(id, null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoFocusOnAppearing | c.ImGuiWindowFlags_NoNav | c.ImGuiWindowFlags_NoDocking | w.inputFlags());
    c.ImGui_PopStyleVarEx(2);
    defer c.ImGui_End();
    c.wraith_to_front();
    const back = w.p;
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    defer w.p = back;
    c.ImDrawList_PushClipRectFullScreen(w.p.list);
    w.shadow(r);
    w.p.fill(r, w.theme.colors.card);
    w.p.outline(.rect(r), w.theme.colors.lineOn, 1);
    c.ImDrawList_PopClipRect(w.p.list);

    const in: Rect = .{ .x = r.x + 1, .y = r.y + 4, .w = r.w - 2, .h = r.h - 8 };
    const s = w.scroll("rows", in);
    const now = c.ImGui_GetScrollY();
    if (x.follow) if (x.at) |at| {
        const y = @as(f32, @floatFromInt(at)) * row_h;
        if (y < now) c.ImGui_SetScrollY(y) else if (y + row_h > now + in.h) c.ImGui_SetScrollY(y + row_h - in.h);
    };
    x.follow = false;
    var clicked: ?usize = null;
    const first: usize = @trunc(@max(now, 0) / row_h);
    for (@min(first, x.all.len)..@min(first + most_rows + 1, x.all.len)) |i| {
        const at: Rect = .{ .x = in.x, .y = s.from.y + @as(f32, @floatFromInt(i)) * row_h, .w = in.w - bar, .h = row_h };
        if (x.row(w, at, i, left - 1, rest(word, x.all[i].text))) clicked = i;
    }
    s.close(w, @as(f32, @floatFromInt(x.all.len)) * row_h);
    x.held = c.ImGui_IsWindowFocused(c.ImGuiFocusedFlags_RootAndChildWindows);
    return clicked;
}

fn row(x: *const Completing, w: *Widgets, r: Rect, i: usize, left: f32, label: []const u8) bool {
    const t = &w.theme.colors;
    const one = x.all[i];
    c.ImGui_PushIDInt(@intCast(i));
    defer c.ImGui_PopID();
    const s = w.item("one", r, false);
    const is_at = x.at == i;
    if (is_at) w.p.fill(r, fade(t.accent, 0.22)) else if (s.hover > 0) w.p.fill(r, fade(t.second, 0.12 * s.hover));
    if (one.icon) |letter| w.icon(.{ .x = r.x + pad - 2, .y = r.y, .w = 14, .h = r.h }, 12, t.secondLight, letter);
    // What Tab takes is lit
    const style = w.mono(12).in(if (i == (x.at orelse 0)) t.accentLight else t.text);
    const from = r.x + left;
    const right = r.right() - pad;
    w.p.textIn(style, .{ .x = from, .y = r.y, .w = @max(right - from, 1), .h = r.h }, .left, label);
    const at = from + style.width(label) + 20;
    if (one.detail.len > 0 and at < right) w.p.textIn(w.body(12).in(t.dim), .{ .x = at, .y = r.y, .w = right - at, .h = r.h }, .right, one.detail);
    return s.clicked;
}

const tests = struct {
    test rest {
        const same = std.testing.expectEqualStrings;
        try same("run", rest("Game.r", "Game.run"));
        try same("Game.run", rest("r", "Game.run"));
        try same("Game.run", rest("Car.r", "Game.run"));
        try same("Game", rest("", "Game"));
    }
};

test {
    _ = tests;
}
