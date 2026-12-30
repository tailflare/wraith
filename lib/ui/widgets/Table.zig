//! A table that only draws visible rows. The owner sorts them by its `State`. `Options.shapes` makes it a tree, and `Options.drags` lets selected rows be dragged.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const icon = @import("../draw/icon.zig");
const paint = @import("../draw/paint.zig");
const scroll = @import("../widgets/scroll.zig");
const Widgets = @import("Widgets.zig");
const Menu = @import("Menu.zig");
const Picks = @import("lib_view").Picks;
const Color = paint.Color;
const Rect = paint.Rect;
const fade = paint.fade;

const Table = @This();

w: *Widgets,
columns: []const Column,
options: Options,
m: Measures,
state: *State,
keys: []const u64,
s: Widgets.Scrolled,

/// Where its rows are seen.
view: Rect,

/// How wide its columns are together.
wide: f32,

/// The frame's.
wides: []const f32,

/// The row under the mouse.
over: ?usize = null,

/// A row that was double clicked, or Enter was pressed on.
opened: ?usize = null,

/// A row to fold or unfold, by its arrow or the keyboard. The owner does it.
toggled: ?usize = null,

/// Where the selected rows were dropped. The owner moves them.
dropped: ?Drop = null,

// The row being painted is before `row`
row: usize = 0,
last: usize = 0,
column: usize = 0,
x: f32 = 0,

const pad = 8;

/// The width of an arrow, and of each level of indent.
const arrow_w = 16;
const step_w = 14;

pub const Size = enum {
    /// For showing a lot at once.
    small,

    normal,

    /// As `small`, with room for a picture in each row.
    pictures,

    /// Names in a tree, with no titles over them and no row shaded.
    names,

    /// As `names`, with room for what changes them in their rows.
    tall,
};

/// How high one is with `rows`, its titles too.
pub fn height(of: Size, rows: usize) f32 {
    const m: Measures = .of(of);
    return m.head + m.row * @as(f32, @floatFromInt(rows));
}

const Measures = struct {
    row: f32,
    head: f32,
    text: f32,
    title: f32,

    fn of(s: Size) Measures {
        return switch (s) {
            .small => .{ .row = 20, .head = 22, .text = 12, .title = 13 },
            .normal => .{ .row = 30, .head = 32, .text = 14, .title = 15 },
            .pictures => .{ .row = 40, .head = 22, .text = 12, .title = 13 },
            .names => .{ .row = 22, .head = 0, .text = 12, .title = 14 },
            .tall => .{ .row = 32, .head = 0, .text = 14, .title = 14 },
        };
    }
};

pub const Options = struct {
    size: Size = .normal,

    /// How each row sits in its tree, as many as there are keys, or none.
    shapes: []const Shape = &.{},

    drags: Drags = .none,

    /// Gets the keyboard once its window does.
    takes_keys: bool = true,

    /// Shown as selected because of what's in them.
    lit: []const u64 = &.{},

    /// What it says with no rows.
    empty: []const u8 = "",

    /// Draws the keys and icons in `empty`.
    marked: bool = false,
};

/// Dragging moves the selected rows here, instead of selecting more.
pub const Drags = enum {
    none,
    anywhere,

    /// Only moves the pressed one, among its siblings.
    siblings,
};

/// How a row sits in its tree.
pub const Shape = struct {
    /// How deep it's nested.
    depth: u32 = 0,

    /// It has an arrow.
    folds: bool = false,

    open: bool = false,

    /// Others can be dropped in it.
    takes: bool = false,

    /// It isn't dragged.
    fixed: bool = false,
};

pub const Place = enum {
    before,

    /// After it and its contents.
    after,

    /// Last in it.
    into,
};

pub const Drop = struct { row: usize, place: Place };

/// What a title has after it when they're sorted by it.
const mark_w = 13;

pub const Column = struct {
    title: [:0]const u8,

    /// Its share of the extra space.
    part: f32,

    /// The least number of digits it fits.
    chars: u8 = 0,

    right: bool = false,
    centered: bool = false,

    /// Sorted by it, the biggest come first.
    down: bool = false,

    /// They can be sorted by it.
    sorts: bool = true,

    /// Hidden until the player turns it on, by right clicking the titles.
    extra: bool = false,
};

pub const Sort = struct { column: usize, down: bool = false };

/// Its owner's, between frames.
pub const State = struct {
    picks: Picks,
    sort: ?Sort,

    /// The columns' relative widths, once the player has resized any.
    parts: std.ArrayList(f32) = .empty,

    /// Whether each column's been put in or left out by the player, as far as the last that has.
    turned: std.ArrayList(bool) = .empty,

    /// Where the columns' titles were last right clicked.
    menu: Vec2f = .{},

    /// One to have in view at the next frame.
    show: ?u64 = null,

    /// A menu was open at the last frame, so Escape may have been to close it.
    under: bool = false,

    /// The mouse's button went down on a row, so dragged over others it picks them too.
    picking: bool = false,

    /// The row being pressed, if rows can be dragged.
    press: ?struct {
        key: u64,

        /// It was already selected, so releasing it here selects only it.
        alone: bool,

        moving: bool = false,
    } = null,

    /// Its name, once it's been painted.
    pressed: Widgets.Text = .{},

    pub fn init(a: std.mem.Allocator, sort: ?Sort) State {
        return .{ .picks = .{ .a = a }, .sort = sort };
    }

    pub fn deinit(s: *State) void {
        s.parts.deinit(s.picks.a);
        s.pressed.deinit();
        s.turned.deinit(s.picks.a);
        s.picks.deinit();
    }

    pub fn shows(s: *const State, columns: []const Column, i: usize) bool {
        return columns[i].extra == (i < s.turned.items.len and s.turned.items[i]);
    }

    /// The last visible one can't be hidden.
    fn turn(s: *State, columns: []const Column, i: usize) void {
        if (i >= s.turned.items.len) s.turned.appendNTimes(s.picks.a, false, i + 1 - s.turned.items.len) catch return;
        const on = &s.turned.items[i];
        on.* = !on.*;
        for (0..columns.len) |k| if (s.shows(columns, k)) return;
        on.* = !on.*;
    }

    /// Sorts by the chosen column with `compare(ctx, column, a, b)`. Equal ones keep their order.
    pub fn arrange(s: *const State, T: type, rows: []T, ctx: anytype, comptime compare: fn (@TypeOf(ctx), usize, T, T) std.math.Order) void {
        const Less = struct {
            ctx: @TypeOf(ctx),
            by: Sort,

            fn less(l: @This(), a: T, b: T) bool {
                return compare(l.ctx, l.by.column, a, b) == if (l.by.down) std.math.Order.gt else .lt;
            }
        };
        std.mem.sort(T, rows, Less{ .ctx = ctx, .by = s.sort orelse return }, Less.less);
    }
};

/// With a row for each of `keys`, which stay a row's as it moves. `close` it.
pub fn open(w: *Widgets, id: [*:0]const u8, r: Rect, columns: []const Column, state: *State, keys: []const u64, options: Options) Table {
    const m: Measures = .of(options.size);
    c.ImGui_PushID(id);
    const body: Rect = .{ .x = r.x, .y = r.y + m.head, .w = r.w, .h = @max(r.h - m.head, 1) };
    const high = @as(f32, @floatFromInt(keys.len)) * m.row;
    const wide = r.w - @as(f32, if (high > body.h) scroll.bar else 0);
    const wides = w.scratch().alloc(f32, columns.len) catch @panic("Out of memory");
    for (columns, wides, 0..) |one, *of, i| of.* = needs(w, m, one, if (state.sort) |by| by.column == i else false);
    measure(columns, state, wide, wides);
    if (m.head > 0) heads(w, m, r, wides, columns, state, options.shapes.len > 0);
    if (keys.len == 0 and options.empty.len > 0) {
        const plain = w.body(14).in(w.theme.colors.dim);
        _ = w.p.block(if (options.marked) w.marked(plain) else plain, r.x + 10, r.y + if (m.head > 0) @as(f32, 30) else 8, .{ .room = r.w - 20, .fit = .wrap }, options.empty);
    }
    // The rows get the keyboard when their parent does
    const focused = options.takes_keys and c.ImGui_IsWindowFocused(0) and !c.ImGui_IsAnyItemActive();
    var t: Table = .{ .w = w, .columns = columns, .options = options, .m = m, .state = state, .keys = keys, .s = w.scroll("rows", body), .view = body, .wide = wide, .wides = wides };
    if (focused) c.ImGui_SetWindowFocus();
    // With fewer rows than it was scrolled through, it's back at the last, from this frame
    const past_last = body.y - t.s.from.y - @max(high - body.h, 0);
    if (past_last > 0) {
        c.ImGui_SetScrollY(c.ImGui_GetScrollY() - past_last);
        t.s.from.y += past_last;
    }
    t.hear(high);
    if (state.show) |k| {
        state.show = null;
        if (std.mem.findScalar(u64, keys, k)) |i| t.reveal(i);
    }
    t.row = @min(@as(usize, @trunc(@max(body.y - t.s.from.y, 0) / m.row)), keys.len);
    t.last = @min(t.row + @as(usize, @trunc(body.h / m.row)) + 2, keys.len);
    return t;
}

pub fn close(t: *Table) void {
    if (if (t.state.press) |p| p.moving else false) t.held();
    t.s.close(t.w, @as(f32, @floatFromInt(t.keys.len)) * t.m.row);
    c.ImGui_PopID();
}

/// What column `i` needs, for its title and its figures.
fn needs(w: *const Widgets, m: Measures, one: Column, sorted: bool) f32 {
    const title = w.body(m.title).width(one.title) + @as(f32, if (sorted) mark_w else 0);
    return @ceil(@max(title, w.mono(m.text).width("0") * @as(f32, @floatFromInt(one.chars)))) + 2 * pad + 1;
}

/// Writes each column's width to `to`, from `wide` in total, with 0 for hidden ones. `to` starts with what each needs.
fn measure(columns: []const Column, state: *const State, wide: f32, to: []f32) void {
    const sized = state.parts.items.len == columns.len;
    var needed: f32 = 0;
    var parts: f32 = 0;
    for (columns, to, 0..) |one, *of, i| {
        if (!state.shows(columns, i)) of.* = 0 else parts += if (sized) state.parts.items[i] else one.part;
        needed += of.*;
    }
    for (columns, to, 0..) |one, *of, i| {
        if (!state.shows(columns, i)) continue;
        of.* = if (sized) state.parts.items[i] / parts * wide else if (needed > wide) of.* / needed * wide else of.* + (wide - needed) * one.part / parts;
    }
}

/// The next visible one after `i`.
fn after(columns: []const Column, state: *const State, i: usize) ?usize {
    for (i + 1..columns.len) |k| if (state.shows(columns, k)) return k;
    return null;
}

fn heads(w: *Widgets, m: Measures, r: Rect, wides: []const f32, columns: []const Column, state: *State, tree: bool) void {
    const t = &w.theme.colors;
    w.ground(.{ .x = r.x, .y = r.y, .w = r.w, .h = m.head }, t.side);
    w.p.fill(.{ .x = r.x, .y = r.y + m.head - 1, .w = r.w, .h = 1 }, t.line);
    var x = r.x;
    for (columns, 0..) |one, i| {
        if (!state.shows(columns, i)) continue;
        const cell_: Rect = .{ .x = x, .y = r.y, .w = wides[i], .h = m.head - 1 };
        x += cell_.w;
        c.ImGui_PushIDInt(@intCast(i));
        defer c.ImGui_PopID();
        const s = w.item("head", .{ .x = cell_.x + 4, .y = cell_.y, .w = @max(cell_.w - 8, 1), .h = cell_.h }, false);
        const by = if (state.sort) |o| (if (o.column == i) o else null) else null;
        if (s.clicked and one.sorts) state.sort = .{ .column = i, .down = if (by) |o| !o.down else one.down };
        const style = w.body(m.title).in(paint.mix(t.dim, t.text, if (one.sorts) s.hover else 0));
        if (s.entered != null and !one.sorts) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Arrow);
        const mark: f32 = if (by != null) mark_w else 0;
        const word = @min(style.width(one.title), @max(cell_.w - 2 * pad - mark, 0));
        const left = if (one.right) cell_.right() - pad - word - mark else if (one.centered) @round(cell_.x + (cell_.w - word - mark) / 2) else cell_.x + pad;
        w.p.textIn(style, .{ .x = left, .y = cell_.y, .w = word, .h = cell_.h }, .left, one.title);
        if (by) |o| {
            const at: Vec2f = .{ .x = left + word + 8, .y = cell_.y + cell_.h / 2 };
            const up: f32 = if (o.down) 1 else -1;
            var points = [_]Vec2f{ .{ .x = at.x - 3.5, .y = at.y - 2 * up }, .{ .x = at.x + 3.5, .y = at.y - 2 * up }, .{ .x = at.x, .y = at.y + 2.5 * up } };
            w.p.polygon(&points, t.accent);
        }
        if (after(columns, state, i) == null) continue;
        const edge = w.item("edge", .{ .x = cell_.right() - 4, .y = cell_.y, .w = 8, .h = cell_.h }, false);
        const lit = if (edge.held) 1 else edge.hover;
        if (lit > 0) w.p.fill(.{ .x = cell_.right() - 1, .y = cell_.y, .w = 2, .h = cell_.h }, fade(t.accent, lit));
        if (edge.entered != null or edge.held) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_ResizeEW);
        if (edge.held and c.ImGui_IsMouseDragging(0, 1)) size(columns, state, wides, i, c.ImGui_GetIO().*.MousePos.x - cell_.x);
    }
    const mouse: Vec2f = .{ .x = c.ImGui_GetIO().*.MousePos.x, .y = c.ImGui_GetIO().*.MousePos.y };
    if (c.ImGui_IsMouseReleased(c.ImGuiMouseButton_Right) and c.ImGui_IsWindowHovered(0) and (Rect{ .x = r.x, .y = r.y, .w = r.w, .h = m.head }).has(mouse)) {
        _ = c.ImGui_OpenPopup("columns", 0);
        state.menu = mouse;
    }
    var of: Shown = .{ .columns = columns, .state = state, .tree = tree };
    _ = Menu.show(w, "columns", state.menu, 160, .{ .ctx = &of, .func = Shown.list });
}

/// Which columns there are, each ticked if it's shown.
const Shown = struct {
    columns: []const Column,
    state: *State,

    /// The first is the tree, which stays.
    tree: bool,

    fn list(ctx: *anyopaque, m: *Menu) void {
        const s: *Shown = @ptrCast(@alignCast(ctx));
        for (s.columns, 0..) |one, i| if (m.command(.{ .label = one.title, .on = s.state.shows(s.columns, i), .enabled = !s.tree or i > 0 })) s.state.turn(s.columns, i);
    }
};

/// Column `i` is `to` wide, from what the next had, with the rest as `wides` has them.
fn size(columns: []const Column, state: *State, wides: []const f32, i: usize, to: f32) void {
    const least = 24;
    const next_ = after(columns, state, i) orelse return;
    const both = wides[i] + wides[next_];
    if (both <= 2 * least) return;
    var sum: f32 = 0;
    var parts: f32 = 0;
    for (wides) |one| sum += one;
    for (columns) |one| parts += one.part;
    const sized = state.parts.items.len == columns.len;
    state.parts.ensureTotalCapacity(state.picks.a, columns.len) catch return;
    const was = state.parts.allocatedSlice()[0..columns.len];
    var shown: f32 = 0;
    if (sized) for (was, 0..) |one, k| if (state.shows(columns, k)) {
        shown += one;
    };
    for (columns, wides, was, 0..) |one, wide, *of, k| {
        // Hidden ones get the share they'd have had
        of.* = if (state.shows(columns, k)) wide else if (sized) of.* / shown * sum else one.part / parts * sum;
    }
    was[i] = std.math.clamp(to, least, both - least);
    was[next_] = both - was[i];
    state.parts.items.len = columns.len;
}

/// The mouse and keyboard on its rows, which are `high` together.
fn hear(t: *Table, high: f32) void {
    const io = c.ImGui_GetIO();
    const picks = &t.state.picks;
    const under = t.state.under;
    t.state.under = c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup);
    c.ImGui_SetCursorScreenPos(.{ .x = t.view.x, .y = t.view.y });
    // Controls in a row get the mouse first
    c.ImGui_SetNextItemAllowOverlap();
    _ = c.ImGui_InvisibleButton("all", .{ .x = @max(t.wide, 1), .y = t.view.h }, c.ImGuiButtonFlags_MouseButtonLeft | c.ImGuiButtonFlags_MouseButtonRight);
    if (c.ImGui_IsItemHovered(c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem)) {
        const y = io.*.MousePos.y - t.s.from.y;
        if (y >= 0 and y < high) t.over = @trunc(y / t.m.row);
    }
    if (c.ImGui_IsItemActivated()) {
        const right = io.*.MouseClicked[1];
        t.state.press = null;
        t.state.pressed.clear();
        t.state.picking = false;
        // Canvases in a row can take the mouse from it
        if (t.w.canvases.grabs.hovered != null) return;
        if (t.over) |i| {
            t.state.picking = !right and !t.onArrow(i);
            if (!right and t.onArrow(i)) {
                t.toggled = i;
            } else if (right) {
                if (!picks.has(t.keys[i])) picks.one(t.keys[i]);
            } else {
                const moves = t.drags(i);
                const alone = moves and !io.*.KeyCtrl and !io.*.KeyShift and picks.has(t.keys[i]);
                if (!alone) picks.click(t.keys, i, io.*.KeyCtrl, io.*.KeyShift);
                if (moves and picks.has(t.keys[i])) t.state.press = .{ .key = t.keys[i], .alone = alone };
                if (io.*.MouseDoubleClicked[0] and !io.*.KeyCtrl and !io.*.KeyShift) t.opened = i;
            }
        } else if (!right) picks.clear();
    } else if (t.options.drags != .none) {
        t.drag();
    } else if (t.state.picking and c.ImGui_IsItemActive() and c.ImGui_IsMouseDragging(0, -1) and !io.*.KeyCtrl) if (t.over) |i| {
        // Only when the mouse moves, not when rows move under it
        if (picks.at != t.keys[i]) picks.click(t.keys, i, false, true);
    };
    if (!c.ImGui_IsWindowFocused(0) or io.*.WantTextInput) return;
    const page: isize = @trunc(@max(t.view.h / t.m.row - 1, 1));
    const all = std.math.maxInt(isize);
    for ([_]struct { c.ImGuiKey, isize }{ .{ c.ImGuiKey_UpArrow, -1 }, .{ c.ImGuiKey_DownArrow, 1 }, .{ c.ImGuiKey_PageUp, -page }, .{ c.ImGuiKey_PageDown, page }, .{ c.ImGuiKey_Home, -all }, .{ c.ImGuiKey_End, all } }) |k| {
        if (io.*.KeyCtrl or io.*.KeyAlt or !c.ImGui_IsKeyPressed(k[0])) continue;
        t.reveal(picks.move(t.keys, k[1], io.*.KeyShift) orelse return);
    }
    if (t.options.shapes.len > 0 and !io.*.KeyCtrl and !io.*.KeyAlt) {
        if (c.ImGui_IsKeyPressed(c.ImGuiKey_RightArrow)) t.inward(true);
        if (c.ImGui_IsKeyPressed(c.ImGuiKey_LeftArrow)) t.inward(false);
    }
    if (c.ImGui_IsKeyChordPressed(c.ImGuiMod_Ctrl | c.ImGuiKey_A)) picks.all(t.keys);
    if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false) and !under) picks.clear();
    if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Enter, false)) if (picks.at) |k| if (picks.has(k)) {
        t.opened = std.mem.findScalar(u64, t.keys, k);
    };
}

fn reveal(t: *Table, i: usize) void {
    const top = @as(f32, @floatFromInt(i)) * t.m.row;
    const now = t.view.y - t.s.from.y;
    if (top < now) c.ImGui_SetScrollY(top) else if (top + t.m.row > now + t.view.h) c.ImGui_SetScrollY(top + t.m.row - t.view.h);
}

/// The right arrow unfolds the row or goes into it. The left one folds it or goes out.
fn inward(t: *Table, in: bool) void {
    const i = std.mem.findScalar(u64, t.keys, t.state.picks.at orelse return) orelse return;
    const s = t.options.shapes[i];
    if (s.folds and s.open != in) {
        t.toggled = i;
        return;
    }
    const to = if (in) (if (s.folds and i + 1 < t.keys.len and t.options.shapes[i + 1].depth > s.depth) i + 1 else return) else parent(t.options.shapes, i) orelse return;
    t.state.picks.one(t.keys[to]);
    t.reveal(to);
}

/// What row `i` is in.
fn parent(shapes: []const Shape, i: usize) ?usize {
    var at = i;
    while (at > 0) {
        at -= 1;
        if (shapes[at].depth < shapes[i].depth) return at;
    }
    return null;
}

/// The index after row `i` and its visible contents.
fn past(shapes: []const Shape, i: usize) usize {
    if (shapes.len == 0) return i + 1;
    var at = i + 1;
    while (at < shapes.len and shapes[at].depth > shapes[i].depth) at += 1;
    return at;
}

/// How far in row `i`'s first column starts.
fn inset(t: *const Table, i: usize) f32 {
    if (t.options.shapes.len == 0) return 0;
    return @as(f32, @floatFromInt(t.options.shapes[i].depth)) * step_w;
}

fn onArrow(t: *const Table, i: usize) bool {
    if (t.options.shapes.len == 0 or !t.options.shapes[i].folds) return false;
    const x = c.ImGui_GetIO().*.MousePos.x - t.view.x - pad - t.inset(i);
    return x >= -4 and x < arrow_w;
}

fn drags(t: *const Table, i: usize) bool {
    return t.options.drags != .none and (t.options.shapes.len == 0 or !t.options.shapes[i].fixed);
}

/// Moves, drops or cancels the pressed row.
fn drag(t: *Table) void {
    const press = if (t.state.press) |*p| p else return;
    if (c.ImGui_IsItemActive()) {
        if (c.ImGui_IsMouseDragging(c.ImGuiMouseButton_Left, 4)) press.moving = true;
        if (!press.moving) return;
        if (c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) {
            t.state.press = null;
            return;
        }
        // Held near an edge, it scrolls
        const y = c.ImGui_GetIO().*.MousePos.y;
        const past_edge = @min(y - t.view.y - t.m.row, 0) + @max(y - t.view.bottom() + t.m.row, 0);
        if (past_edge != 0) c.ImGui_SetScrollY(@max(c.ImGui_GetScrollY() + past_edge * 12 * t.w.step, 0));
        return;
    }
    if (press.moving) t.dropped = t.target() else if (press.alone) t.state.picks.one(press.key);
    t.state.press = null;
}

/// Where they'd go from where the mouse is. Nowhere on one of them, or in one.
fn target(t: *const Table) ?Drop {
    if (t.keys.len == 0) return null;
    const mouse = c.ImGui_GetIO().*.MousePos;
    if (mouse.x < t.view.x or mouse.x >= t.view.right()) return null;
    const at = std.math.clamp((mouse.y - t.s.from.y) / t.m.row, 0, @as(f32, @floatFromInt(t.keys.len)) - 0.001);
    const i: usize = @trunc(at);
    const shapes = t.options.shapes;
    if (t.options.drags == .siblings) return t.beside(i, at - @floor(at));
    var in: ?usize = i;
    while (in) |k| : (in = if (shapes.len > 0) parent(shapes, k) else null) if (t.state.picks.has(t.keys[k])) return null;
    return .{ .row = i, .place = placeOf(at - @floor(at), shapes.len > 0 and shapes[i].takes) };
}

/// Where it'd go among the pressed row's siblings, from `part` of the way down row `i`.
fn beside(t: *const Table, i: usize, part: f32) ?Drop {
    const shapes = t.options.shapes;
    const from = std.mem.findScalar(u64, t.keys, (t.state.press orelse return null).key) orelse return null;
    const to = sibling(shapes, from, i) orelse return null;
    if (to == from) return null;
    return .{ .row = to, .place = if (to == i) placeOf(part, false) else .after };
}

/// Row `i`, or its ancestor, that has the same parent as `of`.
fn sibling(shapes: []const Shape, of: usize, i: usize) ?usize {
    if (shapes.len == 0) return i;
    const in = parent(shapes, of);
    var at: ?usize = i;
    while (at) |k| : (at = parent(shapes, k)) if (shapes[k].depth == shapes[of].depth) return if (parent(shapes, k) == in) k else null;
    return null;
}

fn placeOf(part: f32, takes: bool) Place {
    if (!takes) return if (part < 0.5) .before else .after;
    return if (part < 0.25) .before else if (part > 0.75) .after else .into;
}

/// Sets the name of the row being painted, if it has none yet. `cell` does this with its text.
pub fn called(t: *Table, name: []const u8) void {
    const press = t.state.press orelse return;
    if (press.key == t.keys[t.row - 1] and t.state.pressed.get().len == 0) t.state.pressed.set(t.w.a, name) catch {};
}

/// Paints the dragged rows at the mouse, and where they'd go.
fn held(t: *Table) void {
    const to = t.target();
    if (to) |d| t.markDrop(d);
    const name = t.state.pressed.get();
    if (name.len == 0) return;
    const others = t.state.picks.keys.count() -| 1;
    const said = if (others == 0) name else std.fmt.allocPrint(t.w.scratch(), "{s} and {d} more", .{ name, others }) catch name;
    const back = t.w.p;
    defer t.w.p = back;
    t.w.p = t.w.painter(c.ImGui_GetForegroundDrawList().?);
    const mouse = c.ImGui_GetIO().*.MousePos;
    t.w.ghost(t.w.ghostAt(.{ .x = mouse.x, .y = mouse.y }, said), said, to != null);
}

fn markDrop(t: *Table, d: Drop) void {
    const color = t.w.theme.colors.accent;
    const r = t.place(d.row);
    if (d.place == .into) return t.w.p.outline(.rect(r), color, 1);
    const y = if (d.place == .before) r.y else t.place(past(t.options.shapes, d.row)).y;
    const left = pad + t.inset(d.row);
    t.w.p.fill(.{ .x = r.x + left, .y = y - 1, .w = r.w - left, .h = 2 }, color);
}

/// The next visible row. Call `cell` for every column, including hidden ones.
pub fn next(t: *Table) ?usize {
    if (t.row >= t.last) return null;
    const i = t.row;
    t.row += 1;
    t.column = 0;
    t.x = t.view.x;
    const colors = &t.w.theme.colors;
    const r = t.place(i);
    const picked = t.state.picks.has(t.keys[i]);
    const lit = !picked and std.mem.findScalar(u64, t.options.lit, t.keys[i]) != null;
    if (picked or lit) t.w.p.fill(r, if (lit) fade(colors.selected, 0.6) else colors.selected) else if (i % 2 == 1 and t.m.head > 0) t.w.p.fill(r, fade(colors.side, 0.24));
    if (t.over == i and !picked) t.w.p.fill(r, fade(colors.second, 0.08));
    if (picked or lit) t.w.p.fill(.{ .x = r.x, .y = r.y, .w = 2, .h = r.h }, if (lit) fade(colors.accent, 0.5) else colors.accent);
    return i;
}

fn place(t: *const Table, i: usize) Rect {
    return .{ .x = t.view.x, .y = t.s.from.y + @as(f32, @floatFromInt(i)) * t.m.row, .w = t.view.w, .h = t.m.row };
}

/// The next column's, for something other than text.
pub fn room(t: *Table) Rect {
    const r = t.place(t.row - 1);
    const wide = t.wides[t.column];
    defer {
        t.x += wide;
        t.column += 1;
    }
    const in = if (t.column == 0 and t.options.shapes.len > 0 and wide > 0) t.arrow(t.row - 1, r) else 0;
    return .{ .x = t.x + pad + in, .y = r.y, .w = @max(wide - 2 * pad - in, 0), .h = r.h };
}

/// Paints row `i`'s arrow if it has one, and returns where the rest starts.
fn arrow(t: *Table, i: usize, r: Rect) f32 {
    const s = t.options.shapes[i];
    const in = t.inset(i);
    if (s.folds) {
        const colors = &t.w.theme.colors;
        const lit = t.over == i and t.onArrow(i);
        t.w.icon(.{ .x = r.x + pad + in, .y = r.y, .w = 12, .h = r.h }, t.m.text, if (lit) colors.accent else colors.dim, if (s.open) icon.named("chevron-down") else icon.named("chevron-right"));
    }
    return in + arrow_w;
}

pub fn cell(t: *Table, color: Color, text: []const u8) void {
    const one = t.columns[t.column];
    t.called(text);
    const r = t.room();
    if (text.len > 0 and r.w > 0) t.w.p.textIn(t.w.mono(t.m.text).in(color), r, if (one.right) .right else if (one.centered) .center else .left, text);
}

const tests = struct {
    test "sorted either way, and columns sized between them" {
        var s: State = .init(std.testing.allocator, .{ .column = 0, .down = true });
        defer s.deinit();
        var rows = [_][2]u8{ .{ 1, 0 }, .{ 2, 1 }, .{ 1, 2 } };
        const compare = struct {
            fn f(_: void, column: usize, x: [2]u8, y: [2]u8) std.math.Order {
                return std.math.order(x[column], y[column]);
            }
        }.f;
        s.arrange([2]u8, &rows, {}, compare);
        try std.testing.expectEqual([_][2]u8{ .{ 2, 1 }, .{ 1, 0 }, .{ 1, 2 } }, rows);
        s.sort = .{ .column = 1 };
        s.arrange([2]u8, &rows, {}, compare);
        try std.testing.expectEqual([_][2]u8{ .{ 1, 0 }, .{ 2, 1 }, .{ 1, 2 } }, rows);

        const columns = [_]Column{ .{ .title = "a", .part = 5 }, .{ .title = "b", .part = 3 }, .{ .title = "c", .part = 2 } };
        const expect = struct {
            fn expect(state: *const State, needed: [3]f32, wide: f32, wanted: [3]f32) ![3]f32 {
                var wides = needed;
                measure(&columns, state, wide, &wides);
                for (wanted, wides) |x, y| try std.testing.expectApproxEqAbs(x, y, 0.1);
                return wides;
            }
        }.expect;
        // What they need first, then a share of the rest, or less each where there isn't that much
        _ = try expect(&s, .{ 100, 60, 40 }, 100, .{ 50, 30, 20 });
        const wides = try expect(&s, .{ 100, 60, 40 }, 1000, .{ 500, 300, 200 });
        size(&columns, &s, &wides, 0, 700);
        const after_ = try expect(&s, .{ 100, 60, 40 }, 1000, .{ 700, 100, 200 });
        size(&columns, &s, &after_, 0, 2000);
        _ = try expect(&s, .{ 100, 60, 40 }, 1000, .{ 776, 24, 200 });

        // A hidden one has no width, and gives it to the rest. One is always visible
        s.turn(&columns, 1);
        const two = try expect(&s, .{ 100, 60, 40 }, 976, .{ 776, 0, 200 });
        size(&columns, &s, &two, 0, 500);
        _ = try expect(&s, .{ 100, 60, 40 }, 976, .{ 500, 0, 476 });
        s.turn(&columns, 1);
        _ = try expect(&s, .{ 100, 60, 40 }, 1000, .{ 500, 24, 476 });
        s.turn(&columns, 1);
        s.turn(&columns, 0);
        s.turn(&columns, 2);
        _ = try expect(&s, .{ 100, 60, 40 }, 1000, .{ 0, 0, 1000 });
    }

    test "what a row in a tree is in, what's in it, and where others go by it" {
        // a { b { c } d } e
        const shapes = [_]Shape{ .{ .folds = true, .open = true }, .{ .depth = 1 }, .{ .depth = 2 }, .{ .depth = 1 }, .{} };
        for ([_]?usize{ null, 0, 1, 0, null }, [_]usize{ 4, 3, 3, 4, 5 }, 0..) |in, end, i| {
            try std.testing.expectEqual(in, parent(&shapes, i));
            try std.testing.expectEqual(end, past(&shapes, i));
        }
        // Only `b` and `d` are in `a`, and `c` is in one of them
        for ([_]?usize{ null, 1, 1, 3, null }, 0..) |to, i| try std.testing.expectEqual(to, sibling(&shapes, 1, i));
        for ([_]f32{ 0.1, 0.4, 0.6, 0.9 }, [_]Place{ .before, .before, .after, .after }, [_]Place{ .before, .into, .into, .after }) |part, plain, takes| {
            try std.testing.expectEqual(plain, placeOf(part, false));
            try std.testing.expectEqual(takes, placeOf(part, true));
        }
    }
};

test {
    _ = tests;
}
