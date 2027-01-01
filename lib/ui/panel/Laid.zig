//! A panel as drawn: its layout, and state that lasts between builds, like what's folded or typed. Used by the drawing thread with the panel's lock held.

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

/// Each has a stable address while it exists, as painting one can add more.
states: std.hash_map.Auto(Id, *State) = .empty,

pool: Pool(State),

/// Where it's shown.
at: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

frame: u64 = 0,

/// Scrolls to the top the next time it's shown.
to_top: bool = false,

/// Whose commands are shown, and where.
menu: ?struct { id: Id, at: Vec2f } = null,

/// For a docked one, the node with the commands of the last focused control.
used: ?Id = null,

/// What the mouse is on in its corner, that has a tip.
tip: ?Id = null,

/// Of a title bar, where the mouse does something, in order.
taken: std.ArrayList(Rect) = .empty,

/// One of a title bar's menus is open, as of the last frame, and of this one.
dropped: bool = false,
dropping: bool = false,

/// State for one item, saved while it exists, and for good once the player has folded, opened or dragged it.
const State = struct {
    frame: u64 = 0,
    folded: ?bool = null,

    /// How much of a split its first has, once the player's dragged it.
    part: ?f32 = null,

    /// How open it is, from 0 to 1. Null until it's first laid out.
    open: ?f32 = null,

    /// When it first appears, if it has a key.
    shown: f32 = 0,

    /// The last thing reported about it. Shows `now` until the build has caught up.
    n: u64 = 0,
    now: Panel.Said.What = .clicked,
    text: ?Widgets.Text = null,

    /// An active chord started taking a key, or a field has had the keyboard.
    asked: bool = false,

    /// A finder's rows were clicked, so its box takes the keyboard back once nothing else uses it.
    clicked: bool = false,

    /// A list has been scrolled to where it starts.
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

/// Null without the memory.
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
    };
    var painting: Painting = .{ .l = l, .p = p, .w = w, .view = r, .over = false };
    // It has the keyboard once its dock does
    const focused = p.docked and c.ImGui_IsWindowFocused(0) and !c.ImGui_IsAnyItemActive();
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

/// Added to `t`, for a docked one.
pub fn corner(l: *Laid, p: *Panel, t: *Toolbar) void {
    c.ImGui_PushIDPtr(p);
    defer c.ImGui_PopID();
    l.cornered(p, t);
}

fn cornered(l: *Laid, p: *Panel, t: *Toolbar) void {
    const n = (p.tree orelse return).root.corner orelse return;
    n.spacing = Toolbar.gap;
    const layout: Layout = .{ .l = l, .w = t.w };
    // The part that's cut to fit shrinks first if there's too little space
    const wide = @min(layout.total(n), @max(t.r.w, 1));
    const r = t.take(wide);
    _ = layout.across(n, n.first, null, 0, wide);
    var painting: Painting = .{ .l = l, .p = p, .w = t.w, .view = r, .over = false };
    painting.enter(r);
    painting.inside(n, .{ .x = r.x, .y = r.y });
    if (painting.tip) |of| l.tip = of.id;
}

/// For a docked one.
pub fn commands(l: *Laid, p: *Panel, m: *Menu) void {
    const tree = p.tree orelse return;
    var painting: Painting = .{ .l = l, .p = p, .w = m.w, .view = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .over = false };
    if (l.used) |id| if (tree.find(id)) |n| {
        over.list(&painting, Painting.inner(n), m);
        if (tree.root.commands) m.line();
    };
    over.list(&painting, &tree.root, m);
}

/// Runs any of its commands whose shortcut is pressed, wherever the focus is. Skips the ones on rows.
pub fn hear(l: *Laid, p: *Panel, w: *Widgets) void {
    const tree = p.tree orelse return;
    if (tree.over() != null or c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup)) return;
    var painting: Painting = .{ .l = l, .p = p, .w = w, .view = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .over = false };
    over.hear(&painting, &tree.root);
}

/// Its height when `wide` wide. 0 if it's empty.
pub fn height(l: *Laid, p: *Panel, w: *const Widgets, wide: f32) f32 {
    const root = &(p.tree orelse return 0).root;
    if (Tree.laid(root.first) == null) return 0;
    return (Layout{ .l = l, .w = w }).place(root, @max(wide, 1));
}

/// Drops the state of things that are gone.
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
