//! A dropdown's list, with a search box. Names match by `ranking`, and Enter takes the highlighted one.

const std = @import("std");
const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const icon = @import("../draw/icon.zig");
const ranking = @import("lib_view").ranking;
const Lit = @import("Lit.zig");
const Widgets = @import("Widgets.zig");
const Rect = paint.Rect;
const fade = paint.fade;

names: []const []const u8,

now: ?usize = null,

/// Numbers at the right, which can be searched too. One per name.
values: ?[]const i64 = null,

/// Text at the right if there are no `values`. One per name.
notes: ?[]const []const u8 = null,

/// Typed text can be used even if it's not listed.
typed: bool = false,

/// Sized for a panel, not a toolbar.
big: bool = false,

const List = @This();

pub const Picked = union(enum) {
    one: usize,

    typed: []const u8,
};

/// Only one list can be open.
pub const Search = struct {
    text: Widgets.Text = .{},

    lit: Lit = .{},

    /// Frames left for the box to take the keyboard.
    settling: u8 = 0,

    /// The widest name's width, measured on opening.
    wide: f32 = 0,

    rows: usize = 0,

    /// Names there were when measured, as more can arrive.
    names: ?usize = null,
};

const pad = 6;

const Sizes = struct {
    box: f32,
    row: f32,

    left: f32,

    least: f32,

    seen: usize,
};

const small_sizes: Sizes = .{ .box = 24, .row = 24, .left = 30, .least = 180, .seen = 16 };
const big_sizes: Sizes = .{ .box = 34, .row = 34, .left = 14, .least = 160, .seen = 8 };

fn sizes(l: *const List) *const Sizes {
    return if (l.big) &big_sizes else &small_sizes;
}

/// `show` draws it.
pub fn open(w: *Widgets, id: [*:0]const u8) void {
    w.search.text.clear();
    w.search = .{ .text = w.search.text, .settling = 3 };
    _ = c.ImGui_OpenPopup(id, 0);
}

/// Call each frame. Opens under `r`, or above if it fits better.
pub fn show(l: List, w: *Widgets, id: [*:0]const u8, r: Rect) ?Picked {
    if (!c.ImGui_IsPopupOpen(id, 0)) return null;
    const s = &w.search;
    const z = l.sizes();
    const fresh = s.names != l.names.len;
    if (fresh) {
        s.names = l.names.len;
        s.wide = l.widest(w, r.w);
        s.rows = l.names.len;
    }
    const all = Widgets.around();
    const head = pad + z.box + pad;
    const want = head + l.highOf(l.names.len) + pad;
    const under = all.bottom() - r.bottom();
    const over = r.y - all.y;
    const goes_under = want <= under or under >= over;
    // Above, the height is fixed, or the box would move while typing
    const high = if (goes_under) @min(head + l.highOf(s.rows) + pad, under) else @min(want, over);
    const at: Rect = .{ .x = @max(@min(r.x, all.right() - s.wide), all.x), .y = if (goes_under) r.bottom() else r.y - high, .w = s.wide, .h = high };
    if (!Widgets.popup(id, at, 0)) return null;
    defer c.ImGui_EndPopup();
    const back = w.p;
    defer w.p = back;
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    const t = &w.theme.colors;
    if (l.big) w.sheet(at) else {
        c.ImDrawList_PushClipRectFullScreen(w.p.list);
        w.shadow(at);
        w.p.fill(at, t.card);
        w.p.outline(.rect(at), t.lineOn, 1);
        c.ImDrawList_PopClipRect(w.p.list);
    }

    if (s.settling > 0) c.ImGui_SetKeyboardFocusHere();
    const box: Rect = .{ .x = at.x + pad, .y = at.y + pad, .w = at.w - 2 * pad, .h = z.box };
    const changed = if (l.big) w.field("##search", box, "Filter", &s.text) else w.line("##search", box, .{ .size = 12, .small = true, .hint = if (l.typed) "Search or type" else "Search" }, &s.text);
    Lit.claim();
    s.settling = if (c.ImGui_IsItemActive()) 0 else s.settling -| 1;
    const text = std.mem.trim(u8, s.text.get(), " ");
    const rows = l.found(w.scratch(), text) catch return null;
    // The typed text is added as the last row, unless it's in the list
    const other = l.typed and text.len > 0 and (rows.len == 0 or !std.mem.eql(u8, l.names[rows[0]], text));
    const n = rows.len + @intFromBool(other);
    s.rows = n;
    if (changed) s.lit.at = 0;
    if (fresh) s.lit.at = std.mem.findScalar(usize, rows, l.now orelse 0) orelse 0;
    if (changed or fresh) s.lit.reveal = true;
    s.lit.at = @min(s.lit.at, n -| 1);

    const room: Rect = .{ .x = at.x + 1, .y = at.y + head, .w = at.w - 2, .h = @max(at.h - head - pad, 1) };
    var chosen = n > 0 and s.lit.keys(n, room.h, z.row);
    if (n == 0) {
        // The names may still be loading
        if (text.len > 0) w.p.textIn(w.body(14).in(t.dim), .{ .x = room.x + z.left, .y = room.y, .w = room.w - z.left, .h = z.row }, .left, "No matches.");
    } else if (l.draw(w, room, rows, if (other) text else null)) chosen = true;
    if (chosen) {
        c.ImGui_CloseCurrentPopup();
        return if (s.lit.at < rows.len) .{ .one = rows[s.lit.at] } else .{ .typed = text };
    }
    if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) c.ImGui_CloseCurrentPopup();
    return null;
}

pub const Line = struct {
    /// Enter was pressed, which also leaves the box.
    entered: bool,

    open: bool,
};

pub fn line(l: List, w: *Widgets, id: [*:0]const u8, r: Rect, hint: [*:0]const u8, text: *Widgets.Text) Line {
    c.ImGui_PushID(id);
    defer c.ImGui_PopID();
    const button_w = 28;
    _ = w.line("##line", .{ .x = r.x, .y = r.y, .w = r.w - button_w - 4, .h = r.h }, .{ .hint = hint, .flags = c.ImGuiInputTextFlags_AutoSelectAll }, text);
    const entered = Widgets.entered();
    if (w.dropdown("pick", .{ .x = r.right() - button_w, .y = r.y, .w = button_w, .h = r.h }, "").clicked) open(w, "list");
    var one = l;
    one.now = l.find(text.get());
    if (one.show(w, "list", r)) |to| text.set(w.a, switch (to) {
        .one => |i| l.names[i],
        .typed => |typed_in| typed_in,
    }) catch {};
    return .{ .entered = entered, .open = c.ImGui_IsPopupOpen("list", 0) };
}

pub fn find(l: List, name: []const u8) ?usize {
    return for (l.names, 0..) |one, i| {
        if (std.mem.eql(u8, one, name)) break i;
    } else null;
}

fn highOf(l: *const List, rows: usize) f32 {
    const z = l.sizes();
    return @as(f32, @floatFromInt(std.math.clamp(rows, 1, z.seen))) * z.row;
}

fn widest(l: List, w: *Widgets, from: f32) f32 {
    const z = l.sizes();
    const style = l.styleOf(w);
    var wide: f32 = @max(from, z.least);
    for (l.names, 0..) |name, i| wide = @max(wide, z.left + @ceil(style.width(name)) + l.besideOf(w, i) + 12 + Widgets.scroll_w);
    return @min(wide, Widgets.around().w);
}

fn besideOf(l: *const List, w: *const Widgets, i: usize) f32 {
    const note = (l.notes orelse return 0)[i];
    return if (note.len == 0) 0 else @ceil(w.mono(12).width(note)) + 14;
}

fn styleOf(l: *const List, w: *const Widgets) paint.Style {
    return w.body(if (l.big) 16 else 14);
}

/// Best first. Equal matches keep their order.
fn found(l: List, a: std.mem.Allocator, text: []const u8) ![]const usize {
    const out = try a.alloc(usize, l.names.len);
    if (text.len == 0) {
        for (out, 0..) |*to, i| to.* = i;
        return out;
    }
    const ranks = try a.alloc(?u32, l.names.len);
    for (l.names, ranks, 0..) |name, *to, i| to.* = ranking.of(name, text) orelse if (l.values) |all| value: {
        var buf: [24]u8 = undefined;
        break :value if (std.mem.find(u8, std.fmt.bufPrint(&buf, "{d}", .{all[i]}) catch unreachable, text) != null) ranking.worst else null;
    } else null;
    var n: usize = 0;
    for (0..ranking.worst + 1) |rank| for (ranks, 0..) |one, i| if (one == @as(u32, @intCast(rank))) {
        out[n] = i;
        n += 1;
    }
    return out[0..n];
}

/// True when a row is clicked, which also highlights it.
fn draw(l: List, w: *Widgets, r: Rect, rows: []const usize, other: ?[]const u8) bool {
    const t = &w.theme.colors;
    const s = &w.search;
    const z = l.sizes();
    const row_h = z.row;
    const n = rows.len + @intFromBool(other != null);
    const in = w.scroll("names", r);
    defer in.close(w, @as(f32, @floatFromInt(n)) * row_h);
    const by = c.ImGui_GetIO().*.MouseDelta;
    var clicked = false;
    var seen = s.lit.rows(w, r, in.from.y, n, row_h);
    while (seen.next()) |on| {
        const i = on.i;
        const row = on.r;
        if (on.over) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Arrow);
        if (on.over and (by.x != 0 or by.y != 0)) s.lit.at = i;
        if (on.clicked) {
            s.lit.at = i;
            clicked = true;
        }
        const is_name = i < rows.len;
        const is_now = is_name and l.now == rows[i];
        if (s.lit.at == i) w.p.fill(row, if (l.big) fade(t.second, 0.18) else fade(t.accent, 0.15));
        if (l.big) {
            if (is_now or s.lit.at == i) w.p.fill(.{ .x = row.x, .y = row.y, .w = 2, .h = row.h }, if (is_now) t.accent else t.second);
        } else if (is_now) w.icon(.{ .x = row.x + 8, .y = row.y, .w = 14, .h = row.h }, 12, t.accent, icon.named("check"));
        const label = if (is_name) l.names[rows[i]] else std.fmt.allocPrint(w.scratch(), "Use \"{s}\"", .{other.?}) catch other.?;
        const style = l.styleOf(w).in(if (!is_name) t.soft else if (l.big and is_now) t.accent else t.text);
        const room = row.w - z.left - 12 - if (is_name) l.besideOf(w, rows[i]) else 0;
        if (is_name) if (l.values) |all| w.p.textIn(w.mono(12).in(t.dim), .{ .x = row.x, .y = row.y, .w = row.w - 14, .h = row.h }, .right, std.fmt.allocPrint(w.scratch(), "{d}", .{all[rows[i]]}) catch "");
        if (is_name) if (l.notes) |all| w.p.textIn(w.mono(12).in(t.dim), .{ .x = row.x, .y = row.y, .w = row.w - 14, .h = row.h }, .right, all[rows[i]]);
        w.p.textIn(style, .{ .x = row.x + z.left, .y = row.y, .w = room, .h = row.h }, .left, label);
        if (on.over and style.width(label) > room) w.tip(label);
    }
    return clicked;
}

const tests = struct {
    const testing = std.testing;

    test "the best fit comes first, and those that fit as well stay in order" {
        const l: List = .{ .names = &.{ "u32", "Half32", "f32x4", "f32", "Game.f32y" } };
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4 }, try l.found(arena.allocator(), ""));
        try testing.expectEqualSlices(usize, &.{ 3, 2, 4, 1 }, try l.found(arena.allocator(), "F32"));
        try testing.expectEqual(0, (try l.found(arena.allocator(), "*Enemy")).len);
        const numbered: List = .{ .names = &.{ "Potion", "Tear Balm" }, .values = &.{ 12, 60 } };
        try testing.expectEqualSlices(usize, &.{1}, try numbered.found(arena.allocator(), "60"));
    }
};

test {
    _ = tests;
}
