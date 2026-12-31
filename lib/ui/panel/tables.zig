//! A table in a panel: its rows, built as they come into view, in the widget's columns.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Layout = @import("Layout.zig");
const looks = @import("looks.zig");
const Painting = @import("Painting.zig");
const Tree = @import("Tree.zig");
const Table = @import("../widgets/Table.zig");
const Rect = @import("../draw/paint.zig").Rect;
const Node = Tree.Node;

/// Its state between frames.
pub const State = struct {
    table: Table.State,

    /// The picks its plugin's been told of.
    told: u32 = 0,

    /// The last it was asked to show.
    shown: std.ArrayList(u64) = .empty,

    /// The row the mouse is on, as its plugin was last told.
    hovered: ?u64 = null,

    fn create(a: std.mem.Allocator) error{OutOfMemory}!*State {
        const s = try a.create(State);
        s.* = .{ .table = .init(a, null) };
        return s;
    }

    pub fn destroy(s: *State, a: std.mem.Allocator) void {
        s.table.deinit();
        s.shown.deinit(a);
        a.destroy(s);
    }
};

pub fn sizeOf(n: *const Node, v: *const Tree.Rowed) Table.Size {
    const titled = for (v.columns) |one| {
        if (one.title.len > 0) break true;
    } else false;
    if (titled) return switch (n.size) {
        .small => .small,
        .big => .pictures,
        else => .normal,
    };
    return if (n.size == .small) .names else .tall;
}

pub fn paint(x: *Painting, n: *Node, r: Rect, v: *const Tree.Rowed) void {
    const k = x.l.state(n.id) orelse return;
    if (k.table == null) k.table = State.create(x.l.a) catch return;
    const s = k.table.?;
    const by = sort: {
        if (x.unanswered(n)) |now| if (now == .sorted) break :sort now.sorted;
        break :sort v.by;
    };
    s.table.sort = if (by) |o| (if (o.column < v.columns.len) .{ .column = o.column, .down = o.down } else null) else null;
    const before = s.table.sort;
    if (!std.mem.eql(u64, v.show, s.shown.items)) {
        s.shown.clearRetainingCapacity();
        s.shown.appendSlice(x.l.a, v.show) catch {};
        if (v.show.len > 0) {
            s.table.picks.these(v.show);
            s.table.show = s.table.picks.at;
            s.told = s.table.picks.version;
        }
    }

    if (v.picks) |picks| if (x.unanswered(n) == null and !s.table.picks.are(picks)) {
        s.table.picks.these(picks);
        s.table.show = s.table.picks.at;
        s.told = s.table.picks.version;
    };

    // A value being typed has the keyboard
    var t: Table = .open(x.w, "table", r, v.columns, &s.table, v.keys, .{ .size = sizeOf(n, v), .shapes = v.shapes, .drags = if (v.dragged.table == null) .none else if (takes(v.shapes)) .anywhere else .siblings, .takes_keys = !x.is_asking and !x.w.isTyping(null), .empty = v.empty, .marked = n.marked, .lit = v.lit });
    const view = x.view;
    const over = x.over;
    x.enter(t.view);
    x.wants(n, v.span, t.row, t.last);
    const at = if (c.ImGui_IsWindowFocused(0)) s.table.picks.at else null;
    var row = if (v.part) |part| part.root.first else null;
    var i = v.span.from;
    while (t.next()) |seen| {
        while (row != null and i < seen) : (i += 1) {
            x.unseen(row.?);
            row = row.?.next;
        }
        const one = row orelse continue;
        if (i != seen) continue;
        if (t.over == seen and x.over and one.commands) x.menu = one;
        if (at == v.keys[seen] and s.table.picks.has(v.keys[seen])) x.row = if (one.commands) one else x.place;
        cells(x, &t, one, v);
        row = one.next;
        i += 1;
    }
    while (row) |one| : (row = one.next) x.unseen(one);
    const hovered = if (t.over) |one| (if (x.over) v.keys[one] else null) else null;
    x.view = view;
    x.over = over;
    t.close();
    if (v.hovered.table != null and hovered != s.hovered) {
        // Nothing's built for it, so nothing waits for that
        _ = x.p.say(n.id, .{ .hovered = hovered }, false);
        s.hovered = hovered;
    }

    if (!std.meta.eql(s.table.sort, before)) if (s.table.sort) |to| x.say(n, .{ .sorted = .{ .column = @intCast(to.column), .down = to.down } });
    if (t.toggled) |to| x.say(n, .{ .folded = .{ .key = v.keys[to], .open = !v.shapes[to].open } });
    if (s.told != s.table.picks.version and v.picked.table != null) {
        const keys = x.w.scratch().alloc(u64, @min(s.table.picks.keys.count(), v.keys.len)) catch return;
        var count: usize = 0;
        for (v.keys) |key| if (count < keys.len and s.table.picks.has(key)) {
            keys[count] = key;
            count += 1;
        };
        x.say(n, .{ .keys = keys[0..count] });
        s.told = s.table.picks.version;
    }
    if (t.dropped) |d| if (s.table.picks.at) |key| x.say(n, .{ .dragged = .{ .key = key, .to = v.keys[d.row], .place = switch (d.place) {
        .before => .before,
        .after => .after,
        .into => .into,
    } } });
    if (t.opened) |to| x.say(n, .{ .opened = v.keys[to] });
}

fn takes(shapes: []const Table.Shape) bool {
    return for (shapes) |s| {
        if (s.takes) break true;
    } else false;
}

/// The first text in `n` that isn't just an icon.
fn named(n: *const Node) ?[]const u8 {
    if (n.what == .text) {
        const text = n.what.text;
        const first = std.unicode.utf8ByteSequenceLength(if (text.len > 0) text[0] else return null) catch return text;
        const is_icon = first == 3 and text.len == 3 and (std.unicode.utf8Decode3(text[0..3].*) catch 0) >= 0xe000;
        return if (is_icon) null else text;
    }
    var it = n.first;
    while (it) |child| : (it = child.next) if (named(child)) |text| return text;
    return null;
}

/// Paints a row's contents, each in the next column.
fn cells(x: *Painting, t: *Table, row: *Node, v: *const Tree.Rowed) void {
    c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(row.id))));
    defer c.ImGui_PopID();
    const io = c.ImGui_GetIO();
    const mouse: Vec2f = .{ .x = io.*.MousePos.x, .y = io.*.MousePos.y };
    const under = x.over and t.over == t.row - 1;
    // Canvases leave clicks to the row
    const around = x.within;
    x.within = under;
    defer x.within = around;
    var it = Tree.laid(row.first);
    for (v.columns) |column| {
        const child = it orelse return;
        it = Tree.laid(child.next);
        if (child.what == .text) {
            const left = t.x;
            t.cell(looks.style(x.w, child).color, child.what.text);
            if (under and child.tip.len > 0 and mouse.x >= left and mouse.x < t.x) x.tip = child;
            continue;
        }
        if (named(child)) |name| t.called(name);
        const r = t.room();
        if (r.w <= 0) {
            x.unseen(child);
            continue;
        }
        const layout: Layout = .{ .l = x.l, .w = x.w };
        const wide = if (child.grow > 0) r.w else @min(layout.natural(child), r.w);
        const high = @min(layout.place(child, wide), r.h - 2);
        const in = if (column.right) r.w - wide else if (column.centered) @round((r.w - wide) / 2) else 0;
        child.at = .{ .x = r.x + in, .y = r.y + @round((r.h - high) / 2), .w = wide, .h = high };
        x.w.p.clip(r);
        defer x.w.p.unclip();
        x.paint(child, .zero);
    }
}
