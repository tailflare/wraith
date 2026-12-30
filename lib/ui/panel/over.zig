//! What floats over a panel or beside it: its dialog, asides and commands.

const std = @import("std");
const c = @import("lib_imgui").c;
const editors = @import("editors.zig");
const Layout = @import("Layout.zig");
const Painting = @import("Painting.zig");
const Tree = @import("Tree.zig");
const Dialog = @import("../widgets/Dialog.zig");
const chords = @import("../widgets/chords.zig");
const Menu = @import("../widgets/Menu.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Vec2f = @import("lib_math").Vec2f;
const Rect = @import("../draw/paint.zig").Rect;
const Node = Tree.Node;

/// In a window over all the others, so nothing else is used while it's there.
pub fn dialog(x: *Painting, n: *Node) void {
    const k = x.l.state(n.id) orelse return;
    // It'd be over the game with no way to answer it
    if (x.w.through) return;
    if (n.what.dialog.title.len == 0) return sheet(x, n, k);
    var name: [40]u8 = undefined;
    const id = std.fmt.bufPrintSentinel(&name, "dialog {x}", .{n.id ^ @intFromPtr(x.p)}, 0) catch unreachable;
    const wide = Dialog.room(if (n.width > 0) n.width else 560);
    const high = @ceil((Layout{ .l = x.l, .w = x.w }).down(n, 0, 0, wide));
    const d: Dialog = .open(x.w, id, &k.shown, .{ .title = n.what.dialog.title, .alarm = n.tone == .danger, .closable = n.what.dialog.closed.table != null, .wide = wide, .high = high });
    defer d.close(x.w);
    c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(n.id))));
    defer c.ImGui_PopID();
    if (d.closed and x.unanswered(n) == null) x.say(n, .clicked);
    const held = x.open("inside", d.inside);
    const within = x.w.p.mark();
    x.inside(n, held.from);
    if (d.alpha < 1) x.w.p.dim(within, d.alpha);
    x.close(held, high);
}

/// Without a title it's only its contents, near the top, and a click elsewhere closes it too.
fn sheet(x: *Painting, n: *Node, k: anytype) void {
    const told = x.unanswered(n) != null;
    // `shown` moves by itself for one with a key
    if (!k.asked) _ = c.ImGui_OpenPopup(over_all, 0);
    k.asked = true;
    if (!c.ImGui_IsPopupOpen(over_all, 0)) return if (!told) x.say(n, .clicked);
    const pad = 8;
    const all = Widgets.around();
    const wide = @min(if (n.width > 0) n.width else 560, all.w - 40);
    const high = @ceil((Layout{ .l = x.l, .w = x.w }).down(n, 0, 0, wide - 2 * pad));
    const r: Rect = .{ .x = @round(all.x + (all.w - wide) / 2), .y = all.y + 44, .w = wide, .h = @min(high + 2 * pad, @max(all.h - 64, 1)) };
    if (!Widgets.popup(over_all, r, 0)) return;
    const back = x.w.p;
    x.w.p = x.w.painter(c.ImGui_GetWindowDrawList().?);
    defer {
        c.ImGui_EndPopup();
        x.w.p = back;
    }
    x.w.sheet(r);
    c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(n.id))));
    defer c.ImGui_PopID();
    const held = x.open("inside", r.inset(pad));
    x.inside(n, held.from);
    x.close(held, high);
    if (!told and c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) x.say(n, .clicked);
}

/// In a window beside the panel, level with `top`, which it slides out from.
pub fn aside(x: *Painting, n: *Node, top: f32) void {
    const k = x.l.state(n.id) orelse return;
    if (x.w.through) return;
    const place = x.around;
    const gap = 8;
    const pad = 12;
    const all = Widgets.around();
    const panel = x.l.at;
    const size = n.what.aside.size;
    const wide = @max(@min(size.x, all.w - 2 * gap), 1);
    const tall = @max(@min(size.y, all.h - 2 * gap), 1);
    const left = panel.x - all.x;
    const is_left = left >= wide + 2 * gap or left >= all.right() - panel.right();
    if (k.shown == 0) c.ImGui_SetNextWindowFocus();
    k.shown = x.w.ease(k.shown, true);
    const alpha = Widgets.smooth(k.shown);
    const slid = 40 * (1 - alpha);
    const r: Rect = .{
        .x = @round(@max(@min(if (is_left) panel.x - gap - wide + slid else panel.right() + gap - slid, all.right() - gap - wide), all.x + gap)),
        .y = @round(@max(@min(top, all.bottom() - gap - tall), all.y + gap)),
        .w = wide,
        .h = tall,
    };
    c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowViewport(c.ImGui_GetWindowViewport().*.ID);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    var name: [40]u8 = undefined;
    const id = std.fmt.bufPrintSentinel(&name, "aside {x}", .{n.id ^ @intFromPtr(x.p)}, 0) catch unreachable;
    _ = c.ImGui_Begin(id, null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoScrollWithMouse);
    defer c.ImGui_End();
    c.ImGui_PopStyleVarEx(2);
    // A click behind it that doesn't close it would put that in front
    c.wraith_to_front();
    const back = x.w.p;
    defer x.w.p = back;
    x.w.p = x.w.painter(c.ImGui_GetWindowDrawList().?);
    const under = x.w.p.mark();
    x.w.sheet(r);
    if (alpha < 1) x.w.p.dim(under, alpha);
    c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(n.id))));
    defer c.ImGui_PopID();
    // One in it has Escape first
    const is_covered = c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup);
    const room = r.inset(pad);
    const high = (Layout{ .l = x.l, .w = x.w }).down(n, 0, 0, room.w);
    n.at = .{ .x = 0, .y = 0, .w = room.w, .h = high };
    Layout.stretch(n, @max(room.h - high, 0));
    const around = x.within;
    defer x.within = around;
    x.within = null;
    const held = x.open("inside", room);
    const within = x.w.p.mark();
    x.inside(n, held.from);
    if (alpha < 1) x.w.p.dim(within, alpha);
    x.close(held, n.at.h);
    if (is_covered or x.unanswered(n) != null) return;
    const mouse = c.ImGui_GetIO().*.MousePos;
    const at: Vec2f = .{ .x = mouse.x, .y = mouse.y };
    if (hears() and c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false)) {
        x.say(n, .{ .done = true });
    } else if (c.ImGui_IsMouseClicked(c.ImGuiMouseButton_Left) and !r.has(at) and !place.has(at)) x.say(n, .{ .done = false });
}

const over_all = "over all";

/// A sheet that isn't described any more.
pub fn shut() void {
    if (!c.ImGui_IsPopupOpen(over_all, 0) or !Widgets.popup(over_all, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, 0)) return;
    c.ImGui_CloseCurrentPopup();
    c.ImGui_EndPopup();
}

/// Commands under the mouse, by shortcut or right click. The panel's own shortcuts work wherever the mouse is.
pub fn commands(x: *Painting, tree: *Tree) void {
    if (hears()) {
        keys(x, &tree.root);
        if (x.row orelse x.menu) |n| if (n != &tree.root) keys(x, Painting.inner(n));
    }
    if (x.hit and c.ImGui_IsMouseReleased(c.ImGuiMouseButton_Right) and !c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup)) {
        const mouse = c.ImGui_GetIO().*.MousePos;
        x.l.menu = if (x.menu orelse (if (tree.root.commands) &tree.root else null)) |n| .{ .id = n.id, .at = .{ .x = mouse.x, .y = mouse.y } } else null;
        if (x.l.menu != null) _ = c.ImGui_OpenPopup("menu", 0);
    }
    const menu = x.l.menu orelse return;
    const n = if (menu.id == tree.root.id) &tree.root else Painting.inner(tree.find(menu.id) orelse return);
    var of: Commands = .{ .x = x, .n = n, .func = clicked };
    if (!Menu.show(x.w, "menu", menu.at, 140, .{ .ctx = &of, .func = Commands.all })) x.l.menu = null;
}

/// Whether it gets the keyboard.
fn hears() bool {
    return c.ImGui_IsWindowFocused(c.ImGuiFocusedFlags_RootAndChildWindows);
}

/// The contents of `n`, in a popup under `r` once that's opened it.
pub fn popup(x: *Painting, n: *Node, r: Rect, width: f32) void {
    if (!c.ImGui_IsPopupOpen("sheet", 0)) return;
    const pad = 8;
    const high = (Layout{ .l = x.l, .w = x.w }).down(n, 0, 0, @max(width - 2 * pad, 1));
    const m = x.w.under("sheet", r, width, high + 2 * pad) orelse return;
    defer m.close(x.w);
    const within = x.within;
    defer x.within = within;
    x.within = null;
    const held = x.open("inside", .{ .x = m.all.x + pad, .y = m.all.y + pad, .w = m.all.w - pad, .h = m.all.h - 2 * pad });
    x.inside(n, held.from);
    x.close(held, high);
}

/// The menu of `n`'s commands, once it's opened, under `r`. Their keys work while it's shut.
pub fn opened(x: *Painting, n: *const Node, r: Rect) void {
    const button = n.joined orelse n;
    const left = r.x + button.at.x - n.at.x;
    if (!showMenu(x, n, .{ .x = left, .y = r.bottom() + 2 }, @max(140, if (n.joined != null) r.right() - left else 0)) and n.enabled and hears()) keys(x, n);
}

fn showMenu(x: *Painting, n: *const Node, at: Vec2f, least: f32) bool {
    var of: Commands = .{ .x = x, .n = n, .func = list };
    return Menu.show(x.w, "commands", at, least, .{ .ctx = &of, .func = Commands.all, .big = n.size == .big });
}

/// A menu in a title bar. Opens on press, or on hover while another is open. Its shortcuts work with the bar's.
pub fn dropped(x: *Painting, n: *const Node, r: Rect, label: [:0]const u8) void {
    const is_open = c.ImGui_IsPopupOpen("commands", 0);
    const mouse = c.ImGui_GetIO().*.MousePos;
    const other = !is_open and x.l.dropped and c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopupId);
    if (x.w.menuName("name", r, label, n.tone, is_open) or (other and r.has(.{ .x = mouse.x, .y = mouse.y }))) _ = c.ImGui_OpenPopup("commands", 0);
    if (showMenu(x, n, .{ .x = r.x, .y = r.bottom() + 1 }, 200)) x.l.dropping = true;
}

/// Handles the keys of every command in `n`, wherever the keyboard is.
pub fn hear(x: *Painting, n: *const Node) void {
    if (!n.enabled) return;
    if (n.commands) keys(x, n);
    var it = n.first;
    while (it) |child| : (it = child.next) switch (child.what) {
        .row, .flow, .column, .menu, .section, .named, .box, .card, .live => hear(x, Painting.inner(child)),
        else => {},
    };
}

const Commands = struct {
    x: *Painting,
    n: *const Node,
    func: *const fn (x: *Painting, n: *const Node, m: *Menu) void,

    fn all(ctx: *anyopaque, m: *Menu) void {
        const s: *Commands = @ptrCast(@alignCast(ctx));
        s.func(s.x, s.n, m);
    }
};

/// The right click menu of `n`. An editor's commands come after its parents'.
fn clicked(x: *Painting, n: *const Node, m: *Menu) void {
    const root = &x.p.tree.?.root;
    if (n.what == .editor and root.commands) {
        list(x, root, m);
        m.line();
    }
    list(x, n, m);
}

/// Adds the commands in `n` to `m`.
pub fn list(x: *Painting, n: *const Node, m: *Menu) void {
    if (n.what == .editor) return editors.commands(x, n, m);
    var it = n.first;
    while (it) |one| : (it = one.next) switch (one.what) {
        .line => m.line(),
        .heading => |text| m.heading(text),
        .commands => |source| source.func(source.ctx, m),
        .command => |v| if (m.command(.{ .label = v.label, .icon = v.icon, .keys = .from(v.keys), .enabled = one.enabled, .on = one.on, .danger = one.tone == .danger, .tip = one.tip, .marked = one.marked })) x.say(one, .clicked),
        else => {},
    };
}

fn keys(x: *Painting, n: *const Node) void {
    const typing = c.ImGui_GetIO().*.WantTextInput;
    var it = n.first;
    while (it) |one| : (it = one.next) if (one.what == .command and one.enabled) {
        if (x.w.hears(one.what.command.keys, .{ .typing = typing, .escaped = x.escaped })) x.say(one, .clicked);
    };
}
