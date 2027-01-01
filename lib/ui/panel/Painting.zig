//! Paints a frame of a panel with the widgets, and reports what's done to it.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const controls = @import("controls.zig");
const editors = @import("editors.zig");
const Laid = @import("Laid.zig");
const Layout = @import("Layout.zig");
const lines = @import("lines.zig");
const looks = @import("looks.zig");
const Panel = @import("Panel.zig");
const menus = @import("over.zig");
const tables = @import("tables.zig");
const Tree = @import("Tree.zig");
const Canvas = @import("../draw/Canvas.zig");
const Toolbar = @import("../widgets/Tools.zig");
const Widgets = @import("../widgets/Widgets.zig");
const draw = @import("../draw/paint.zig");
const Rect = draw.Rect;
const Node = Tree.Node;

const Painting = @This();

l: *Laid,
p: *Panel,
w: *Widgets,

/// What can be seen of it, on the screen.
view: Rect,

/// The mouse is on it, with nothing over it.
over: bool,

/// Whether the mouse is on the clickable place around what's being painted, if there's one.
within: ?bool = null,

/// The place that what's being painted is in.
around: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

/// The mouse is on something floating above it.
covered: bool = false,

/// The mouse is on some of it, with nothing over it.
hit: bool = false,

/// Escape was pressed in an editor that had no use for it, so it can be a command's.
escaped: bool = false,

/// A text box has asked for the keyboard this frame, so a table doesn't take it back.
is_asking: bool = false,

/// What has the commands of the table's row that has the keyboard, if one does.
row: ?*const Node = null,

/// The innermost place with commands around what's being painted, except the panel itself.
place: ?*const Node = null,

/// The innermost under the mouse with a tip, and with commands.
tip: ?*const Node = null,
menu: ?*const Node = null,

/// Paints `n`, whose parent is at `from` on the screen.
pub fn paint(x: *Painting, n: *Node, from: Vec2f) void {
    if (n.what == .aside) return menus.aside(x, n, from.y);
    const r: Rect = .{ .x = from.x + n.at.x, .y = from.y + n.at.y, .w = n.at.w, .h = n.at.h };
    // A bit past what's visible, so the keyboard can get there
    if (r.bottom() < x.view.y - 400 or r.y > x.view.bottom() + 400) return x.unseen(n);
    c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(n.id))));
    defer c.ImGui_PopID();
    if (n.header and takes(n)) x.l.taken.append(x.l.a, r) catch {};
    const p = &x.w.p;
    const mark = p.mark();
    var alpha: f32 = 1;
    if (n.keyed) if (x.l.state(n.id)) |k| {
        k.shown = x.w.ease(k.shown, true);
        alpha = k.shown;
    };
    if (!n.enabled) {
        alpha *= 0.4;
        c.ImGui_BeginDisabled(true);
    }
    defer {
        if (!n.enabled) c.ImGui_EndDisabled();
        if (alpha < 1) p.dim(mark, alpha);
    }
    const mouse = c.ImGui_GetIO().*.MousePos;
    if (x.over and r.has(.{ .x = mouse.x, .y = mouse.y })) {
        if (n.tip.len > 0) x.tip = n;
        if ((inner(n).commands and n.what != .menu) or n.what == .editor) x.menu = n;
    }
    const at: Vec2f = .{ .x = r.x, .y = r.y };
    const around = x.within;
    defer x.within = around;
    const place = x.place;
    defer x.place = place;
    if (inner(n).commands and n.what != .menu and n != &x.p.tree.?.root) x.place = n;
    if (n.press) |p_| if (p_.enabled) {
        const s = x.w.press("press", r);
        x.within = s.over;
        // Canvases in it can take the mouse from it
        if (s.clicked and x.w.canvases.grabs.hovered == null) x.say(p_, .clicked);
    };
    if (n.doubled) |twice| if (twice.enabled) {
        const over = if (n.press != null) x.within == true else x.over and r.has(.{ .x = mouse.x, .y = mouse.y });
        if (over and c.ImGui_IsMouseDoubleClicked(c.ImGuiMouseButton_Left) and x.w.canvases.grabs.hovered == null) x.say(twice, .clicked);
    };
    if (n.typed) |typed| if (typed.enabled and x.typesOver(typed, r)) return;
    switch (n.what) {
        .row, .flow, .column, .grid => x.inside(n, at),
        .over => {
            const t = &x.w.theme.colors;
            p.fill(r, draw.fade(t.card, 0.88));
            p.outline(.rect(r), t.lineStrong, 1);
            x.inside(n, at);
        },
        .named => |label| {
            _ = x.w.labelled(r, n.tool, label);
            x.inside(n, at);
        },
        .box => {
            x.w.panel(r);
            x.inside(n, at);
        },
        .toolbar => {
            if (r.h > 0) Toolbar.under(x.w, r);
            x.inside(n, at);
        },
        .menu => |label| if (n.header) menus.dropped(x, n, r, label) else {
            if (x.pressed(n, r, label)) _ = c.ImGui_OpenPopup("commands", 0);
            menus.opened(x, n, r);
        },
        .popup => |v| {
            if (x.pressed(n, r, v.label)) _ = c.ImGui_OpenPopup("sheet", 0);
            menus.popup(x, n, r, v.width);
        },
        .split => {
            x.inside(n, at);
            const first = Tree.laid(n.first) orelse return;
            if (Tree.laid(first.next) == null) return;
            const k = x.l.state(n.id) orelse return;
            const v = &n.what.split;
            const at_: Rect = if (v.beside) .{ .x = r.x + first.at.w, .y = r.y, .w = Widgets.divider_h, .h = r.h } else .{ .x = r.x, .y = r.y + first.at.h, .w = r.w, .h = Widgets.divider_h };
            const start, const room = if (v.beside) .{ r.x, r.w } else .{ r.y, r.h };
            switch (x.w.divider("divider", at_, v.beside)) {
                .still => {},
                .to => |to| k.part = std.math.clamp((to - start) / @max(room - Widgets.divider_h, 1), 0, 1),
                .back => k.part = null,
            }
        },
        .scroll => {
            const held = x.open("scroll", r);
            x.inside(n, held.from);
            x.close(held, n.content);
        },
        .card => {
            x.w.card(r, n.tone == .main);
            x.inside(n, at);
        },
        .section => |title| x.section(n, r, title),
        .text, .title, .heading => |text| if (n.cut) {
            const s = looks.style(x.w, n);
            p.textWithin(s, r.x, r.y, r.w, text);
            if (x.tip == n or n.tip.len > 0 or !(x.over and r.has(.{ .x = mouse.x, .y = mouse.y }))) return;
            if (s.width(text) <= r.w) return;
            n.tip = text;
            x.tip = n;
        } else {
            _ = p.block(looks.style(x.w, n), r.x, r.y, .{ .room = r.w, .fit = .wrap }, text);
        },
        .tag => |text| {
            const t = &x.w.theme.colors;
            const color = if (n.tone == .second and n.on) t.second else if (n.tone == .soft) null else looks.tint(x.w, n);
            if (n.on) x.w.pill(r, color orelse t.soft, text) else _ = x.w.tag(r.x, r.y, n.size == .small, color, text);
        },
        .link => |l| {
            const t = &x.w.theme.colors;
            const s = x.w.item("link", r, false);
            _ = p.block(looks.style(x.w, n).in(draw.mix(t.accent, t.text, s.hover)), r.x, r.y, .{ .room = r.w, .fit = .wrap }, l.label);
            if (s.clicked) x.say(n, .clicked);
        },
        .bar => |part| x.w.progress(r, part),
        .gap, .command, .commands, .line, .press, .doubled, .typed, .dialog, .aside, .backdrop, .corner => {},
        .button => |b| x.button(n, r, b.label),
        .action => |b| {
            const waiting = b.busy or x.unanswered(n) != null;
            c.ImGui_BeginDisabled(waiting);
            x.button(n, r, b.label);
            c.ImGui_EndDisabled();
            if (waiting) x.w.busy(r);
        },
        .toggle => |v| {
            var on = if (x.unanswered(n)) |now| now.on else v.on;
            if (n.tool or n.size == .small) {
                const now: Widgets.Ticked = if (n.partly and !on) .part else .of(on);
                var t: Toolbar = .{ .w = x.w, .r = r };
                if (t.ticked(v.label, now, "")) x.say(n, .{ .on = !on });
                return;
            }
            if (x.w.switched("switch", r, v.label, &on, n.partly and !on)) x.say(n, .{ .on = on });
        },
        .slider => |v| controls.slider(x, n, r, v),
        .number => |v| controls.number(x, n, r, v),
        .stepper => |v| controls.stepper(x, n, r, v),
        .numbers => |v| controls.numbers(x, n, r, v),
        .color => |v| controls.color(x, n, r, v),
        .search => |v| controls.search(x, n, r, v),
        .field => |v| controls.field(x, n, r, v),
        .choice => |v| controls.choice(x, n, r, v),
        .pick => |v| controls.pick(x, n, r, v),
        .find => |v| controls.find(x, n, r, v),
        .chord => |v| controls.chord(x, n, r, v),
        .tabs => |v| {
            const picked = if (x.unanswered(n)) |now| now.picked else v.picked;
            var torn: ?usize = null;
            if (if (n.header) x.w.headerTabs("tabs", r, v.labels, picked) else x.w.tabs("tabs", r, v.labels, picked, if (v.taken.table != null) &torn else null)) |i| if (i != picked) x.say(n, .{ .picked = @intCast(i) });
            if (torn) |i| x.say(n, .{ .torn = @intCast(i) });
        },
        .live => |v| {
            const k = x.l.state(n.id);
            if (v.part) |part| x.inside(&part.root, at);
            const now = x.w.time;
            if (k) |one| if (one.n <= x.p.answered) {
                // From when it's first visible, as it was just built
                if (one.n == 0 and one.due == 0) one.due = now;
                if (v.ms > 0 and now - one.due >= @as(f64, @floatFromInt(v.ms)) / 1000) {
                    one.due = now;
                    x.say(n, .live);
                }
            };
        },
        .list => |v| {
            if (v.at) |i| if (x.l.state(n.id)) |k| if (!k.placed) {
                k.placed = true;
                const top = r.y + @as(f32, @floatFromInt(i)) * v.height;
                c.ImGui_SetScrollY(c.ImGui_GetScrollY() + top - x.view.y - (x.view.h - v.height) / 2);
            };
            x.rows(n, r, v);
        },
        .finder => |v| controls.finder(x, n, r, v),
        .table => |*v| tables.paint(x, n, r, v),
        .lines => |v| lines.paint(x, n, r, v),
        .editor => |v| editors.paint(x, n, r, v),
        .canvas => |v| {
            var canvas: Canvas = x.w.canvas("canvas", r, .{ .spill = n.spill, .within = if (x.covered) false else x.within });
            defer canvas.close();
            if (v.draw.table != null) v.draw.call(.{ canvas.draw(), Vec2f.init(r.w, r.h) });
        },
    }
}

/// Whether what's in `r` is being typed over, in place of being shown.
fn typesOver(x: *Painting, n: *const Node, r: Rect) bool {
    const me = c.ImGui_GetID("typed over");
    if (x.w.isTyping(me)) {
        if (x.w.typingBox(r)) |text| x.say(n, .{ .text = text });
        return true;
    }
    const mouse = c.ImGui_GetIO().*.MousePos;
    if (!Widgets.typesInstead() or !x.over or !r.has(.{ .x = mouse.x, .y = mouse.y })) return false;
    // It's before what's in the place, so that isn't clicked
    if (x.w.item("types", r, false).clicked) x.w.typeOver(me, n.what.typed.now);
    if (c.ImGui_IsItemHovered(0)) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_TextInput);
    return false;
}

/// The mouse does something there, so a title bar isn't moved by it.
fn takes(n: *const Node) bool {
    if (n.press != null or n.doubled != null or n.typed != null or n.tip.len > 0) return true;
    return switch (n.what) {
        .menu, .popup, .button, .action, .toggle, .slider, .number, .stepper, .numbers, .color, .search, .field, .choice, .pick, .find, .chord, .tabs, .editor, .list, .finder, .table, .lines => true,
        else => false,
    };
}

fn button(x: *Painting, n: *const Node, r: Rect, label: [:0]const u8) void {
    if (x.pressed(n, r, label)) x.say(n, .clicked);
}

fn pressed(x: *Painting, n: *const Node, r: Rect, label: [:0]const u8) bool {
    if (n.header and n.tone == .quiet) return x.w.headerButton("button", r, label, n.on);
    if (n.tool) {
        var t: Toolbar = .{ .w = x.w, .r = r };
        if (n.tone == .quiet) return x.w.quiet("button", r, label, n.on);
        return t.button(label, .{ .kind = if (n.on) .on else switch (n.tone) {
            .main => .main,
            .danger => .danger,
            else => .plain,
        }, .width = r.w });
    }
    return if (n.size == .small) x.w.filter("button", r, n.on, false, label) else x.w.button("button", r, if (n.joined != null and n.what != .menu) .split else looks.kind(n), label);
}

pub fn inside(x: *Painting, n: *const Node, at: Vec2f) void {
    if (n.backdrop) |b| {
        const r: Rect = .{ .x = at.x, .y = at.y, .w = n.at.w, .h = n.at.h };
        const mouse = c.ImGui_GetIO().*.MousePos;
        var canvas: Canvas = x.w.canvas("backdrop", r, .{ .spill = b.spill, .within = x.within orelse (x.over and r.has(.{ .x = mouse.x, .y = mouse.y })) });
        defer canvas.close();
        if (b.what.backdrop.table != null) b.what.backdrop.call(.{ canvas.draw(), Vec2f.init(r.w, r.h) });
    }
    if (n.over != null) return x.covers(n, at);
    var it = n.first;
    while (it) |child| : (it = child.next) {
        x.around = .{ .x = at.x, .y = at.y, .w = n.at.w, .h = n.at.h };
        x.paint(child, at);
    }
}

/// Floating content is painted last, and takes the mouse where it is.
fn covers(x: *Painting, n: *const Node, at: Vec2f) void {
    (Layout{ .l = x.l, .w = x.w }).placeOver(n);
    const mouse = c.ImGui_GetIO().*.MousePos;
    const was = .{ x.covered, x.over };
    var it = n.over;
    while (it) |one| : (it = one.next) if (one.what == .over and placed(one, at).has(.{ .x = mouse.x, .y = mouse.y })) {
        x.covered = true;
        x.over = false;
    };
    it = n.first;
    while (it) |child| : (it = child.next) if (child.what != .over) {
        x.around = .{ .x = at.x, .y = at.y, .w = n.at.w, .h = n.at.h };
        x.paint(child, at);
    };
    x.covered, x.over = was;
    it = n.over;
    while (it) |one| : (it = one.next) if (one.what == .over) {
        const r = placed(one, at);
        c.ImGui_PushIDInt(@bitCast(@as(u32, @truncate(one.id))));
        c.ImGui_SetCursorScreenPos(.{ .x = r.x, .y = r.y });
        c.ImGui_SetNextItemAllowOverlap();
        _ = c.ImGui_InvisibleButton("under", .{ .x = @max(r.w, 1), .y = @max(r.h, 1) }, 0);
        c.ImGui_PopID();
        x.paint(one, at);
    };
}

fn placed(n: *const Node, at: Vec2f) Rect {
    return .{ .x = at.x + n.at.x, .y = at.y + n.at.y, .w = n.at.w, .h = n.at.h };
}

/// What was being painted on, restored when the scroll area closes.
const Held = struct { view: Rect, over: bool, s: Widgets.Scrolled, from: Vec2f };

/// Paints in `r` until it's closed, scrolled to where the player left it, starting at `from`.
pub fn open(x: *Painting, id: [*:0]const u8, r: Rect) Held {
    const s = x.w.scroll(id, r);
    defer x.enter(r);
    return .{ .view = x.view, .over = x.over, .s = s, .from = s.from };
}

/// Paints in its own window from here on, visible in `r`.
pub fn enter(x: *Painting, r: Rect) void {
    x.view = r;
    x.over = c.ImGui_IsWindowHovered(c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem);
    x.hit = x.hit or x.over;
}

/// It scrolls through `high`.
pub fn close(x: *Painting, held: Held, high: f32) void {
    held.s.close(x.w, high);
    x.view = held.view;
    x.over = held.over;
}

/// It exists but is scrolled out of view, so keep its state.
pub fn unseen(x: *Painting, n: *const Node) void {
    if (x.l.states.get(n.id)) |k| k.frame = x.l.frame;
    var it = inner(n).first;
    while (it) |child| : (it = child.next) x.unseen(child);
}

/// The node with its contents: the root of its own tree, if it has one.
pub fn inner(n: *const Node) *const Node {
    const part = switch (n.what) {
        .live => |v| v.part,
        inline .list, .finder, .table => |v| v.part,
        else => null,
    };
    return if (part) |t| &t.root else n;
}

/// The value the player set, until the build knows about it.
pub fn unanswered(x: *Painting, n: *const Node) ?Panel.Said.What {
    const k = x.l.states.get(n.id) orelse return null;
    k.frame = x.l.frame;
    return if (k.n > x.p.answered) k.now else null;
}

pub fn say(x: *Painting, n: *const Node, what: Panel.Said.What) void {
    const said = x.p.say(n.id, what, (what == .value or what == .number or what == .several or what == .color) and !x.w.typed) orelse return;
    const k = x.l.state(n.id) orelse return;
    k.n = said;
    k.now = if (what == .text or what == .entered or what == .ran or what == .keys) .clicked else what;
}

fn section(x: *Painting, n: *const Node, r: Rect, title: []const u8) void {
    const k = x.l.state(n.id) orelse return;
    const opened = k.open orelse return;
    const small = n.size == .small;
    const corner = n.corner;
    const high: f32 = if (corner) |x_| x_.at.h else if (small and n.tool) Toolbar.tool_h else Widgets.section_h;
    const line: Rect = .{ .x = r.x, .y = r.y, .w = if (corner) |x_| @max(x_.at.x - 4, 1) else r.w, .h = if (small) high else Widgets.section_h };
    const folds = !small or Tree.laid(n.first) != null;
    if (if (small) x.w.fold("section", line, Widgets.smooth(opened), folds, x.w.labelStyle(n.tool), title) else x.w.section("section", line, Widgets.smooth(opened), title)) {
        if (folds) k.folded = !(k.folded orelse n.folded);
    }
    if (corner) |x_| x.inside(x_, .{ .x = r.x + x_.at.x, .y = r.y + x_.at.y });
    if (opened == 0) return x.unseen(n);
    // Uncovered from its top as it opens
    const partly = opened < 1;
    if (partly) x.w.p.clip(r);
    defer if (partly) x.w.p.unclip();
    x.inside(n, .{ .x = r.x, .y = r.y });
}

/// All of a list's or finder's, where they'd be if each were built.
pub fn rows(x: *Painting, n: *Node, r: Rect, v: anytype) void {
    const part = v.part orelse return;
    x.inside(&part.root, .{ .x = r.x, .y = r.y });
    const top = @max(x.view.y - r.y, 0);
    const bottom = @min(x.view.bottom(), r.bottom()) - r.y;
    if (bottom <= top) return;
    const from: u64 = @floor(top / v.height);
    const to: u64 = @min(@as(u64, @ceil(bottom / v.height)), v.count);
    x.wants(n, v.span, from, to);
}

/// Asks for rows that are seen but not built.
pub fn wants(x: *Painting, n: *const Node, span: Tree.Span, from: u64, to: u64) void {
    if (span.has(.{ .from = from, .to = to })) return;
    const k = x.l.state(n.id) orelse return;
    if (k.n > x.p.answered) return;
    // The same amount on each side, so small scrolls don't need more
    const more = to - from + 1;
    x.say(n, .{ .rows = .{ .from = from -| more, .to = to + more } });
}
