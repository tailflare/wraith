//! A panel's layout, and state that lasts between builds, like what's folded. For the drawing thread, with the panel's lock.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Pool = @import("lib_memory").Pool;
const Layout = @import("Layout.zig");
const lines = @import("lines.zig");
const Menu = @import("../widgets/Menu.zig");
const over = @import("over.zig");
const Painting = @import("Painting.zig");
const Panel = @import("Panel.zig");
const tables = @import("tables.zig");
const Tree = @import("Tree.zig");
const Toolbar = @import("../widgets/Tools.zig");
const Lit = @import("../widgets/Lit.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Rect = @import("../draw/paint.zig").Rect;
const Id = Tree.Id;

const Laid = @This();

a: std.mem.Allocator,

/// Pointers, as painting one can add more.
states: std.hash_map.Auto(Id, *State) = .empty,

pool: Pool(State),

/// Where it's shown.
at: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

frame: u64 = 0,

/// On the next show.
to_top: bool = false,

/// Whose commands are shown, and where.
menu: ?struct { id: Id, at: Vec2f } = null,

/// If docked, the node with the focused control's commands.
used: ?Id = null,

/// Under the mouse, in its corner.
tip: ?Id = null,

/// Where a title bar uses the mouse, in order.
taken: std.ArrayList(Rect) = .empty,

/// A title bar's menu was open last frame, and is now.
dropped: bool = false,
dropping: bool = false,

/// Freed with its item, unless the player folded, opened or dragged it.
const State = struct {
    frame: u64 = 0,
    folded: ?bool = null,

    /// The first side's share, once dragged.
    part: ?f32 = null,

    /// From 0 to 1. Null until laid out.
    open: ?f32 = null,

    /// How far it's faded in, if keyed.
    shown: f32 = 0,

    /// Its last report. Shows `now` until a build handles it.
    n: u64 = 0,
    now: Panel.Said.What = .clicked,
    text: ?Widgets.Text = null,

    /// A chord started listening, or a field had the keyboard.
    asked: bool = false,

    /// Its rows were clicked, so its box takes the keyboard back when it's free.
    clicked: bool = false,

    /// A popup is open.
    sheet: bool = false,

    /// Scrolled to its starting row.
    placed: bool = false,

    /// When a live part was last due.
    due: f64 = 0,

    table: ?*tables.State = null,
    lit: ?Lit = null,
    lines: ?*lines.State = null,

    fn deinit(k: *State, a: std.mem.Allocator) void {
        if (k.text) |*t| t.deinit();
        if (k.table) |t| t.destroy(a);
        if (k.lines) |s| s.destroy(a);
    }
};

pub fn init(a: std.mem.Allocator) Laid {
    return .{ .a = a, .pool = .init(a) };
}

pub fn deinit(l: *Laid) void {
    var it = l.states.valueIterator();
    while (it.next()) |k| l.letGo(k.*);
    l.states.deinit(l.a);
    l.taken.deinit(l.a);
    l.pool.deinit();
}

pub fn state(l: *Laid, id: Id) ?*State {
    const slot = l.states.getOrPut(l.a, id) catch return null;
    if (!slot.found_existing) {
        slot.value_ptr.* = l.pool.take() catch {
            l.states.removeByPtr(slot.key_ptr);
            return null;
        };
        slot.value_ptr.*.* = .{};
    }
    slot.value_ptr.*.frame = l.frame;
    return slot.value_ptr.*;
}

fn letGo(l: *Laid, k: *State) void {
    k.deinit(l.a);
    l.pool.give(k);
}

pub fn show(l: *Laid, p: *Panel, w: *Widgets, all: Rect) void {
    l.frame += 1;
    l.at = all;
    l.taken.clearRetainingCapacity();
    l.dropped = l.dropping;
    l.dropping = false;
    c.ImGui_PushIDPtr(p);
    defer c.ImGui_PopID();
    var r = all;
    if (p.tree) |t| if (!p.docked and t.root.corner != null) {
        var tools: Toolbar = .along(w, all);
        tools.end();
        l.cornered(p, &tools);
        r.y += Toolbar.along_h;
        r.h = @max(r.h - Toolbar.along_h, 1);
    }
    var painting: Painting = .{ .l = l, .p = p, .w = w, .view = r, .over = false };
    // Gets the keyboard with its dock, unless its corner is being typed in
    const focused = p.docked and c.ImGui_IsWindowFocused(0) and !c.ImGui_IsAnyItemActive() and !w.isTyping(null);
    const held = painting.open("panel", r);
    if (focused) c.ImGui_SetWindowFocus();
    const tree = p.tree orelse return painting.close(held, 0);
    if (l.to_top) c.ImGui_SetScrollY(0);
    l.to_top = false;

    const layout: Layout = .{ .l = l, .w = w };
    const root = &tree.root;
    root.at = .{ .x = p.padding.x, .y = p.padding.y, .w = @max(c.ImGui_GetContentRegionAvail().x - 2 * p.padding.x, 1), .h = 0 };
    root.at.h = layout.place(root, root.at.w);
    const left = r.h - 2 * p.padding.y - root.at.h;
    if (Layout.fills(root)) Layout.stretch(root, @max(left, 0));
    painting.paint(root, held.from);
    if (!p.docked) over.commands(&painting, tree) else if (!c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup)) {
        l.used = if (painting.row orelse painting.menu) |n| n.id else null;
    }
    if (tree.over()) |n| over.dialog(&painting, n) else over.shut();
    if (l.tip) |id| painting.tip = painting.tip orelse tree.find(id);
    l.tip = null;
    if (painting.tip) |n| w.rested(n.id ^ @intFromPtr(p), n.tip, n.marked);
    painting.close(held, root.at.h + 2 * p.padding.y);
    l.sweep();
}

/// To `t`, if docked.
pub fn corner(l: *Laid, p: *Panel, t: *Toolbar) void {
    c.ImGui_PushIDPtr(p);
    defer c.ImGui_PopID();
    l.cornered(p, t);
}

fn cornered(l: *Laid, p: *Panel, t: *Toolbar) void {
    const n = (p.tree orelse return).root.corner orelse return;
    n.spacing = Toolbar.gap;
    const layout: Layout = .{ .l = l, .w = t.w };
    // Parts with `cut` shrink first
    const wide = @min(layout.total(n), @max(t.r.w, 1));
    const r = t.take(wide);
    _ = layout.across(n, n.first, null, 0, wide);
    var painting: Painting = .{ .l = l, .p = p, .w = t.w, .view = r, .over = false };
    painting.enter(r);
    painting.inside(n, .{ .x = r.x, .y = r.y });
    if (painting.tip) |of| l.tip = of.id;
}

/// If docked.
pub fn commands(l: *Laid, p: *Panel, m: *Menu) void {
    const tree = p.tree orelse return;
    var painting: Painting = .{ .l = l, .p = p, .w = m.w, .view = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .over = false };
    if (l.used) |id| if (tree.find(id)) |n| {
        over.list(&painting, Painting.inner(n), m);
        if (tree.root.commands) m.line();
    }
    over.list(&painting, &tree.root, m);
}

/// By shortcut, wherever the focus is. Skips commands on rows.
pub fn hear(l: *Laid, p: *Panel, w: *Widgets) void {
    const tree = p.tree orelse return;
    if (tree.over() != null or c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup)) return;
    var painting: Painting = .{ .l = l, .p = p, .w = w, .view = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .over = false };
    over.hear(&painting, &tree.root);
}

/// At width `wide`. 0 if empty.
pub fn height(l: *Laid, p: *Panel, w: *const Widgets, wide: f32) f32 {
    const root = &(p.tree orelse return 0).root;
    if (Tree.laid(root.first) == null) return 0;
    return (Layout{ .l = l, .w = w }).place(root, @max(wide, 1));
}

fn sweep(l: *Laid) void {
    var it = l.states.iterator();
    while (it.next()) |e| {
        const k = e.value_ptr.*;
        // Its corner is painted before the frame's counted
        if (k.frame + 1 >= l.frame or k.folded != null or k.part != null) continue;
        l.letGo(k);
        l.states.removeByPtr(e.key_ptr);
    }
}

const tests = struct {
    test "what's remembered of something stays where it is as more is" {
        var l: Laid = .init(std.testing.allocator);
        defer l.deinit();
        const first = l.state(0).?;
        for (1..1000) |id| _ = l.state(id).?;
        try std.testing.expectEqual(first, l.state(0).?);
    }
};

test {
    _ = tests;
}
