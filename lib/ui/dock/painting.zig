//! Paints a `Dock`: its tabs, the selected pages and the dividers.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const paint = @import("../draw/paint.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Menu = @import("../widgets/Menu.zig");
const numbers = @import("lib_view").numbers;
const icon = @import("../draw/icon.zig").named;
const Tools = @import("../widgets/Tools.zig");
const Dock = @import("Dock.zig");
const Node = Dock.Node;
const Page = Dock.Page;
const Rect = paint.Rect;
const fade = paint.fade;

/// Done once everything is painted, as it changes the list.
const Todo = union(enum) {
    none,
    use: *Page,
    close: *Page,
    others: *Page,
    take_out: *Page,
    put_in: *Page,
    split: struct { page: *Page, side: Dock.Side },
    put_away: *Node,
    put_back: *Node,
};

/// Of a button at the right of tabs.
const button_w = 26;

const on_it = c.ImGuiHoveredFlags_ChildWindows | c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem;

/// For a window in its own viewport.
const bare = c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoScrollWithMouse;

pub fn draw(d: *Dock, w: *Widgets) void {
    const io = c.ImGui_GetIO();
    const mouse: Vec2f = .{ .x = io.*.MousePos.x, .y = io.*.MousePos.y };
    if (d.drag != null) {
        if (io.*.MouseDown[0]) d.dragged(mouse) else d.dropped();
        d.place(d.all);
    }
    // Not through a menu
    var x: Painting = .{ .d = d, .w = w, .mouse = mouse, .over = c.ImGui_IsWindowHovered(on_it) };
    if (d.root) |n| x.draw(n);
    if (d.documents) |*of| if (of.top) |top| if (top.at.h > 0) top.draw(of.ctx, w, top.at);
    for (d.outs.items) |o| x.out(o);
    d.was_active = d.active;
    x.held();
    if (d.used) |p| if (p.commands) |of| Menu.hear(w, of);
    switch (x.todo) {
        .none => {},
        .use => |p| {
            d.use(p);
            if (d.outOf(p)) |o| d.raise(o);
        },
        .close => |p| d.close(p),
        .take_out => |p| d.takeOut(p),
        .put_in => |p| d.putIn(p),
        .split => |one| d.splitOff(one.page, one.side),
        .put_away => |n| d.setAway(n, true),
        .put_back => |n| d.setAway(n, false),
        .others => |p| d.closeOthers(p),
    }
}

const Painting = struct {
    d: *Dock,
    w: *Widgets,
    mouse: Vec2f,
    over: bool,
    todo: Todo = .none,

    fn draw(x: *Painting, n: *Node) void {
        switch (n.what) {
            .tabs => |*t| x.tabs(n, t),
            .split => |s| {
                for (s.kids) |k| x.draw(k);
                x.between(n);
            },
        }
    }

    fn out(x: *Painting, o: *Dock.Out) void {
        const w = x.w;
        const r = o.at;
        const title = o.page().title;
        // Its Windows title is the part before the hashes
        const id = std.fmt.allocPrintSentinel(w.scratch(), "{s}###Out {d}", .{ title, o.id }, 0) catch return;
        const back = w.p;
        const over = x.over;
        // Becomes active when it first appears, but not when its mode is shown again
        const as: c.ImGuiViewportFlags = if (o.appearing) 0 else c.ImGuiViewportFlags_NoFocusOnAppearing;
        o.appearing = false;
        w.p = w.painter(open(id, r, 0, as, c.ImGuiViewportFlags_NoDecoration | c.ImGuiViewportFlags_NoTaskBarIcon));
        defer {
            c.ImGui_End();
            w.p = back;
            x.over = over;
        }
        o.viewport = c.ImGui_GetWindowViewport().*.ID;
        x.over = c.ImGui_IsWindowHovered(on_it);
        w.ground(r, w.theme.colors.bg);
        if (x.d.outside) |of| of.bar(of.ctx, w, o, .{ .x = r.x, .y = r.y, .w = r.w, .h = Dock.bar_h });
        x.draw(o.root);
    }

    fn between(x: *Painting, n: *Node) void {
        const r = n.between();
        const across = n.what.split.axis == .across;
        for (n.what.split.kids) |k| if (k.isAway()) return;
        c.ImGui_PushIDPtr(n);
        defer c.ImGui_PopID();
        const s = x.w.item("between", r, false);
        if (s.held and x.d.drag == null) x.d.grabSplit(n, x.mouse);
        if (s.entered != null or s.held) c.ImGui_SetMouseCursor(if (across) c.ImGuiMouseCursor_ResizeEW else c.ImGuiMouseCursor_ResizeNS);
        const lit = if (s.held) 1 else s.hover;
        const line: Rect = if (across) .{ .x = r.x + 2, .y = r.y, .w = 3, .h = r.h } else .{ .x = r.x, .y = r.y + 2, .w = r.w, .h = 3 };
        if (lit > 0) x.w.p.fill(line, fade(x.w.theme.colors.accent, lit));
    }

    fn tabs(x: *Painting, n: *Node, t: *Node.Tabs) void {
        const w = x.w;
        const colors = &w.theme.colors;
        const r = n.at;
        if (n.isAway() and n.beside().?.axis == .across) return x.rail(n, t);
        if (r.w < 4 or r.h < Dock.strip_h) return;
        const p = t.page() orelse return x.empty(n);
        const used = x.d.active and x.d.used == p;
        const edge = if (used) colors.lineOn else colors.line;
        const top: Rect = .{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = Dock.strip_h - 2 };
        w.ground(r, colors.panel);
        w.ground(top, if (used) paint.mix(colors.selected, colors.text, 0.02) else colors.side);
        w.p.fill(.{ .x = top.x, .y = top.bottom(), .w = top.w, .h = 1 }, edge);
        w.p.outline(.rect(r), edge, 1);
        const away = n.isAway();
        if (!away and x.over and r.has(x.mouse) and (c.ImGui_IsMouseClicked(0) or c.ImGui_IsMouseClicked(1))) x.todo = .{ .use = p };
        const end = x.ends(n, top);
        const left = x.strip(n, t, .{ .x = top.x, .y = top.y, .w = @max(end - top.x, 1), .h = top.h }, used);
        if (away) return;

        c.ImGui_PushIDPtr(p);
        defer c.ImGui_PopID();
        var in: Rect = .{ .x = top.x, .y = top.bottom() + 1, .w = top.w, .h = r.bottom() - top.bottom() - 2 };
        if (p.tools) |of| {
            const beside: Rect = .{ .x = left + 8, .y = top.y, .w = @max(end - left - 12, 0), .h = top.h };
            const under = p.tools_w > beside.w and in.h > 2 * Tools.along_h;
            const row: Rect = if (under) .{ .x = in.x, .y = in.y, .w = in.w, .h = Tools.along_h } else top;
            var tools: Tools = if (under) .along(w, row) else .within(w, beside);
            if (under) {
                in.y += row.h;
                in.h -= row.h;
            }
            tools.end();
            const room = tools.r.w;
            w.p.clip(row);
            defer w.p.unclip();
            of.func(of.ctx, &tools);
            p.tools_w = room - tools.r.w;
        }
        c.ImGui_SetCursorScreenPos(.{ .x = in.x, .y = in.y });
        const back = w.p;
        if (used and (!x.d.was_active or x.d.focusing)) {
            c.ImGui_SetNextWindowFocus();
            x.d.focusing = false;
        }
        _ = c.ImGui_BeginChild("page", .{ .x = in.w, .y = in.h }, 0, c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoScrollbar | c.ImGuiWindowFlags_NoScrollWithMouse);
        w.p = w.painter(c.ImGui_GetWindowDrawList().?);
        p.draw.func(p.draw.ctx, w, in, used);
        c.ImGui_EndChild();
        w.p = back;
        const of = p.commands orelse return;
        if (x.over and in.has(x.mouse) and c.ImGui_IsMouseReleased(c.ImGuiMouseButton_Right) and !c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopup)) {
            x.d.menu = x.mouse;
            _ = c.ImGui_OpenPopup("commands", 0);
        }
        _ = Menu.show(w, "commands", x.d.menu, 160, of);
    }

    /// The documents' place, when it's empty.
    fn empty(x: *Painting, n: *Node) void {
        const w = x.w;
        const colors = &w.theme.colors;
        const r = n.at;
        const top: Rect = .{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = Dock.strip_h - 2 };
        w.ground(r, colors.panel);
        w.ground(top, colors.side);
        w.p.fill(.{ .x = top.x, .y = top.bottom(), .w = top.w, .h = 1 }, colors.line);
        w.p.outline(.rect(r), colors.line, 1);
        _ = x.ends(n, top);
        const of = x.d.documents orelse return;
        of.empty(of.ctx, w, .{ .x = top.x, .y = top.bottom() + 1, .w = top.w, .h = @max(r.bottom() - top.bottom() - 2, 1) });
    }

    /// The buttons at the right of the tabs. Returns where they start.
    fn ends(x: *Painting, n: *Node, r: Rect) f32 {
        const w = x.w;
        const t = &n.what.tabs;
        c.ImGui_PushIDPtr(n);
        defer c.ImGui_PopID();
        var at: Rect = .{ .x = r.right() - button_w, .y = r.y, .w = button_w, .h = r.h };
        if (!t.documents) {
            const by = n.beside() orelse return r.right();
            const away = n.isAway();
            const back = by.axis == .down and by.first != away;
            const mark = if (by.axis == .across) (if (by.first) icon("chevrons-left") else icon("chevrons-right")) else if (back) icon("chevron-up") else icon("chevron-down");
            if (button(w, if (away) "Back" else "Hide", at, mark)) x.todo = if (away) .{ .put_back = n } else .{ .put_away = n };
            return at.x;
        }
        const of = x.d.documents orelse return r.right();
        if (button(w, "Open", at, icon("plus"))) _ = c.ImGui_OpenPopup("opens", 0);
        _ = Menu.show(w, "opens", .{ .x = at.x, .y = at.bottom() }, 200, .{ .ctx = of.ctx, .func = of.menu });
        if (t.pages.items.len < 2) return at.x;
        at.x -= button_w;
        if (button(w, "Split", at, icon("columns-2"))) x.todo = .{ .split = .{ .page = t.page().?, .side = .right } };
        return at.x;
    }

    fn button(w: *Widgets, id: [:0]const u8, r: Rect, mark: u21) bool {
        const colors = &w.theme.colors;
        const s = w.item(id, r, false);
        w.icon(r, 13, paint.mix(colors.dim, colors.accentLight, s.hover), mark);
        if ((s.entered orelse 0) > 0.4) w.tip(id);
        return s.clicked;
    }

    /// Pages that are put away beside others, as their names down the side.
    fn rail(x: *Painting, n: *Node, t: *Node.Tabs) void {
        const w = x.w;
        const colors = &w.theme.colors;
        const r = n.at;
        if (r.w < Dock.rail_w or r.h < button_w) return;
        w.ground(r, colors.side);
        w.p.outline(.rect(r), colors.line, 1);
        c.ImGui_PushIDPtr(n);
        defer c.ImGui_PopID();
        if (button(w, "Back", .{ .x = r.x, .y = r.y, .w = r.w, .h = button_w }, if (n.beside().?.first) icon("chevrons-right") else icon("chevrons-left"))) x.todo = .{ .put_back = n };
        w.p.clip(r);
        defer w.p.unclip();
        const style = w.strong(14);
        var y = r.y + button_w;
        for (t.pages.items, 0..) |p, i| {
            c.ImGui_PushIDPtr(p);
            defer c.ImGui_PopID();
            const at: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = @ceil(style.width(p.title)) + 24 };
            if (at.bottom() > r.bottom()) break;
            y = at.bottom();
            const s = w.item("name", at, false);
            if (s.clicked) {
                t.picked = i;
                x.todo = .{ .put_back = n };
            }
            w.p.fill(at.inset(1), fade(colors.second, 0.12 * s.hover));
            w.p.fill(.{ .x = at.x, .y = y - 1, .w = at.w, .h = 1 }, colors.line);
            // Laid out along it, then turned to go down it
            const middle: Vec2f = .{ .x = at.x + at.w / 2, .y = at.y + at.h / 2 };
            const from = w.p.mark();
            w.p.textIn(style.in(paint.mix(colors.dim, colors.text, s.hover)), .{ .x = middle.x - at.h / 2, .y = middle.y - at.w / 2, .w = at.h, .h = at.w }, .center, p.title);
            w.p.tilt(from, middle, std.math.pi / 2.0);
        }
    }

    /// Returns where the last one ends.
    fn strip(x: *Painting, n: *Node, t: *Node.Tabs, r: Rect, used: bool) f32 {
        const w = x.w;
        const colors = &w.theme.colors;
        const style = w.strong(14);
        const small = w.mono(11);
        const most = x.widest(t, r.w);
        var at = r.x;
        for (t.pages.items, 0..) |p, i| {
            c.ImGui_PushIDPtr(p);
            defer c.ImGui_PopID();
            var buf: [26]u8 = undefined;
            const count = if (p.count) |of| numbers.commas(&buf, of) else "";
            const extra = x.extraWidth(p, count);
            const mark = markWidth(p);
            const on = i == t.picked and !n.isAway();
            const tab: Rect = .{ .x = at, .y = r.y, .w = @min(x.wide(p), most), .h = r.h };
            const cross: Rect = .{ .x = tab.right() - 22, .y = tab.y, .w = 18, .h = tab.h };
            const on_cross = p.document != null and tab.w > 60 and cross.has(x.mouse);
            at += tab.w;
            const s = w.item("tab", tab, on);
            if (s.entered != null) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Arrow);
            if (on_cross) {
                if (s.clicked) x.todo = .{ .close = p };
            } else if (c.ImGui_IsItemActivated()) {
                t.picked = i;
                t.away = false;
                x.todo = .{ .use = p };
            }
            if (c.ImGui_IsItemHovered(0) and c.ImGui_IsMouseReleased(c.ImGuiMouseButton_Middle)) x.todo = .{ .close = p };
            if (s.held and x.d.drag == null and !on_cross) {
                const off = x.mouse.x < r.x - 24 or x.mouse.x > r.right() + 24 or x.mouse.y < r.y - 12 or x.mouse.y > r.bottom() + 12;
                if (off) x.d.grab(p) else swap(x, t, i, tab);
            }
            if (on) w.ground(tab, colors.panel) else w.p.fill(tab, fade(colors.second, 0.12 * s.hover));
            if (on) w.p.fill(.{ .x = tab.x, .y = tab.y, .w = tab.w - 1, .h = 2 }, if (used) colors.accent else colors.lineStrong);
            w.p.fill(.{ .x = tab.right() - 1, .y = tab.y, .w = 1, .h = tab.h }, colors.line);
            const room = @max(tab.w - 24 - extra - mark, 0);
            const lit = if (on) colors.text else paint.mix(colors.dim, colors.text, s.hover);
            if (p.icon) |of| w.icon(.{ .x = tab.x + 10, .y = tab.y, .w = 14, .h = tab.h }, 13, if (on) colors.accent else lit, of);
            w.p.textIn(style.in(lit), .{ .x = tab.x + 12 + mark, .y = tab.y, .w = room, .h = tab.h }, .left, p.title);
            if (count.len > 0) w.p.textIn(small.in(if (on) colors.accent else colors.dim), .{ .x = tab.x + 12 + mark + room, .y = tab.y, .w = extra, .h = tab.h }, .right, count);
            if (p.unsaved and !on_cross) {
                w.p.disc(.{ .x = cross.x + 6, .y = @round(cross.y + cross.h / 2) - 3, .w = 6, .h = 6 }, 0, 1, colors.warn);
            } else if (p.document != null and tab.w > 60 and (on or s.hover > 0)) w.icon(cross, 11, if (on_cross) colors.text else fade(colors.dim, if (on) 1 else s.hover), icon("x"));
            // Tooltips show the full text if it was cut short
            if (room + 1 < style.width(p.title) and (s.entered orelse 0) > 0.4) w.tip(p.title);

            _ = c.ImGui_OpenPopupOnItemClick("tab menu", c.ImGuiPopupFlags_MouseButtonRight);
            var of: Tab = .{ .x = x, .n = n, .p = p };
            _ = Menu.show(w, "tab menu", .{ .x = tab.x, .y = tab.bottom() }, 160, .{ .ctx = &of, .func = Tab.commands });
        }
        return at;
    }

    /// The widest a tab can be for all to fit in `room`, so only the widest are cut short.
    fn widest(x: *const Painting, t: *const Node.Tabs, room: f32) f32 {
        var left = room;
        var n: f32 = @floatFromInt(t.pages.items.len);
        var most = left / n;
        // Each pass shares the space narrower ones don't need
        for (0..t.pages.items.len) |_| {
            left = room;
            n = 0;
            for (t.pages.items) |p| if (x.wide(p) <= most) {
                left -= x.wide(p);
            } else {
                n += 1;
            };
            if (n == 0) return room;
            const next = left / n;
            if (next <= most) break;
            most = next;
        }
        return @floor(most);
    }

    /// All of it fits in this.
    fn wide(x: *const Painting, p: *const Page) f32 {
        var buf: [26]u8 = undefined;
        const count = if (p.count) |n| numbers.commas(&buf, n) else "";
        return @ceil(x.w.strong(14).width(p.title) + x.extraWidth(p, count) + markWidth(p)) + 25;
    }

    /// The width after its title, for its count and close button.
    fn extraWidth(x: *const Painting, p: *const Page, count: []const u8) f32 {
        return (if (count.len > 0) x.w.mono(11).width(count) + 7 else 0) + @as(f32, if (p.document != null or p.unsaved) 18 else 0);
    }

    fn markWidth(p: *const Page) f32 {
        return if (p.icon != null) 19 else 0;
    }

    const Tab = struct {
        x: *Painting,
        n: *Node,
        p: *Page,

        fn commands(ctx: *anyopaque, m: *Menu) void {
            const of: *Tab = @ptrCast(@alignCast(ctx));
            const d = of.x.d;
            const its = d.outOf(of.p);
            const alone = of.n.what.tabs.pages.items.len == 1;
            if (m.command(.{ .label = "Split right", .enabled = !alone })) of.x.todo = .{ .split = .{ .page = of.p, .side = .right } };
            if (m.command(.{ .label = "Split down", .enabled = !alone })) of.x.todo = .{ .split = .{ .page = of.p, .side = .bottom } };
            if (of.n.isAway()) {
                if (m.command(.{ .label = "Move back from the side" })) of.x.todo = .{ .put_back = of.n };
            } else if (!of.n.what.tabs.documents and of.n.over != null and m.command(.{ .label = "Hide these" })) of.x.todo = .{ .put_away = of.n };
            if (its != null and m.command(.{ .label = "Reset layout" })) of.x.todo = .{ .put_in = of.p };
            if (d.outside != null) {
                const there = if (its) |o| Dock.isAlone(o.root, of.p) else false;
                if (m.command(.{ .label = "Move to its own window", .enabled = !there })) of.x.todo = .{ .take_out = of.p };
            }
            m.line();
            if (m.command(.{ .label = "Close" })) of.x.todo = .{ .close = of.p };
            if (m.command(.{ .label = "Close other tabs", .enabled = !alone })) of.x.todo = .{ .others = of.p };
        }
    };

    /// The dragged tab swaps with a neighbor when the mouse passes it.
    fn swap(x: *Painting, t: *Node.Tabs, i: usize, r: Rect) void {
        const all = t.pages.items;
        const to = if (x.mouse.x < r.x - 8 and i > 0) i - 1 else if (x.mouse.x > r.right() + 8 and i + 1 < all.len) i + 1 else return;
        std.mem.swap(*Page, &all[i], &all[to]);
        if (t.picked == i) t.picked = to else if (t.picked == to) t.picked = i;
    }

    /// The page the mouse has, and where it'd go, over them all.
    fn held(x: *Painting) void {
        const drag = x.d.drag orelse return;
        if (drag != .page) return;
        const w = x.w;
        const colors = &w.theme.colors;
        const back = w.p;
        defer w.p = back;
        if (drag.page.to) |to| {
            const r = x.d.landing(to);
            w.p = w.painter(x.above("###Landing", r));
            defer x.done();
            w.p.fill(r.inset(2), fade(colors.accent, 0.18));
            w.p.outline(.rect(r.inset(2)), colors.accent, 2);
        }
        const title = drag.page.page.title;
        const r = w.ghostAt(x.mouse, title);
        w.p = w.painter(x.above("###Held", r));
        defer x.done();
        w.ghost(r, title, true);
    }

    /// For painting in `r` over every window in the dock until `done`. The mouse goes through it.
    fn above(x: *Painting, id: [:0]const u8, r: Rect) *c.ImDrawList {
        if (x.d.outside == null) return c.ImGui_GetForegroundDrawList().?;
        return open(id, r, c.ImGuiWindowFlags_NoInputs | c.ImGuiWindowFlags_NoFocusOnAppearing, c.ImGuiViewportFlags_NoFocusOnAppearing | c.ImGuiViewportFlags_NoInputs | c.ImGuiViewportFlags_NoTaskBarIcon | c.ImGuiViewportFlags_TopMost, 0);
    }

    fn done(x: *Painting) void {
        if (x.d.outside != null) c.ImGui_End();
    }
};

/// A window in its own system window, which nothing else docks in, until `ImGui_End`.
fn open(id: [:0]const u8, r: Rect, flags: c.ImGuiWindowFlags, as: c.ImGuiViewportFlags, not: c.ImGuiViewportFlags) *c.ImDrawList {
    c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowClass(&.{ .ParentViewportId = std.math.maxInt(c.ImGuiID), .ViewportFlagsOverrideSet = as | c.ImGuiViewportFlags_NoAutoMerge, .ViewportFlagsOverrideClear = not, .DockingAllowUnclassed = true });
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowMinSize, .{ .x = 1, .y = 1 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    _ = c.ImGui_Begin(id, null, bare | flags);
    c.ImGui_PopStyleVarEx(3);
    return c.ImGui_GetWindowDrawList().?;
}
