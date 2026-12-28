//! A frame of `Windows` painted: its title or tabs, its buttons, the edges it's sized by, and its page.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const icon = @import("../draw/icon.zig");
const paint = @import("../draw/paint.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Glitch = @import("../draw/Glitch.zig");
const surface_frame = @import("../surface/frame.zig");
const Windows = @import("Windows.zig");
const Frame = Windows.Frame;
const Page = Windows.Page;
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;
const mix = paint.mix;
const bar_h = Windows.bar_h;

/// How far outside its edges a window can be grabbed, or inside for one outside the game, where the real window ends.
const reach = Windows.reach;

const button_w = 42;

/// Its cut corner, and the lines across it.
const grip = 30;

pub const flags = c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoSavedSettings;

/// Done once they're all painted, as it can change the list.
const Todo = union(enum) { none, use: *Frame, close: *Page, part: *Page, unfocus };

pub fn drawAll(ws: *Windows, w: *Widgets) void {
    const io = c.ImGui_GetIO();
    const mouse: Vec2f = .{ .x = io.*.MousePos.x, .y = io.*.MousePos.y };
    if (ws.drag != null) {
        if (io.*.MouseDown[0]) ws.dragged(mouse) else ws.dropped();
    }
    var x: Painting = .{ .ws = ws, .w = w, .mouse = mouse, .settled = for (ws.frames.items) |f| {
        if (f.to_front and !f.comes.isGone()) break false;
    } else true };
    ws.painting = true;
    for (ws.left.items) |f| x.draw(f);
    for (ws.frames.items) |f| if (!f.comes.isGone()) x.draw(f);
    ws.painting = false;
    switch (x.todo) {
        .none => if (c.ImGui_IsMouseClicked(c.ImGuiMouseButton_Left) and !c.ImGui_IsWindowHovered(c.ImGuiHoveredFlags_AnyWindow | c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem)) {
            ws.used = null;
        },
        .use => |f| ws.raise(f),
        .close => |p| ws.close(p),
        .part => |p| ws.part(p, mouse) catch {},
        .unfocus => ws.useNext(),
    }
}

const Painting = struct {
    ws: *Windows,
    w: *Widgets,
    mouse: Vec2f,

    /// None is on its way to the front, so the one ImGui says is in use is.
    settled: bool,

    todo: Todo = .none,

    fn draw(x: *Painting, f: *Frame) void {
        const w = x.w;
        const t = &w.theme.colors;
        const r = x.ws.rectOf(f);
        const whole = f.state == .maximized;
        const through = x.ws.through(f);
        const sized = !whole and !f.fixed() and !through;
        w.through = through;
        defer w.through = false;
        const out: f32 = if (sized and !f.out) reach else 0;
        // Its Windows title is the part before the hashes
        const name = std.fmt.allocPrintSentinel(w.scratch(), "{s}###Frame {d}", .{ f.page().title, f.id }, 0) catch return;
        c.ImGui_SetNextWindowPos(.{ .x = r.x - out, .y = r.y - out }, c.ImGuiCond_Always);
        c.ImGui_SetNextWindowSize(.{ .x = r.w + 2 * out, .y = r.h + 2 * out }, c.ImGuiCond_Always);
        if (f.to_front) c.ImGui_SetNextWindowFocus();
        f.to_front = false;
        c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
        c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
        defer c.ImGui_PopStyleVarEx(2);
        place(x.ws, f);
        _ = c.ImGui_Begin(name, null, flags | w.inputFlags());
        defer c.ImGui_End();
        defer x.glitch(f, r);
        if (f.closed and x.todo == .none and c.ImGui_IsWindowFocused(c.ImGuiFocusedFlags_RootAndChildWindows)) x.todo = .unfocus;
        f.viewport = if (f.out) c.ImGui_GetWindowViewport().*.ID else 0;
        if (x.settled and !through and x.ws.used != f and c.ImGui_IsWindowFocused(c.ImGuiFocusedFlags_RootAndChildWindows)) x.todo = .{ .use = f };
        f.lit = w.ease(f.lit, x.ws.used == f);
        const back = w.p;
        defer w.p = back;
        w.p = w.painter(c.ImGui_GetWindowDrawList().?);
        const p = w.p;

        const cut = if (whole) 0 else if (f.fixed()) w.theme.cuts.panel else w.theme.cuts.dialog;
        const shape: Shape = if (cut == 0) .rect(r) else .cut(r, cut, cut);
        c.ImDrawList_PushClipRectFullScreen(p.list);
        const held = moving(x.ws, f);
        if (held and x.ws.drag.?.what.move == .state) {
            // On the game, wherever the one held is
            if (f.out) w.p = w.painter(c.ImGui_GetForegroundDrawListEx(c.ImGui_GetMainViewport()).?);
            defer w.p = p;
            x.landing(x.ws.rectIn(x.ws.drag.?.what.move.state).inset(4));
        }
        if (!whole and !f.out and f.lit > 0) p.glow(shape.slice(), fade(t.second, 0.6 * f.lit), 30);
        p.fillShape(shape, fade(t.bg, x.ws.opacityOf(f)));
        p.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = bar_h }, fade(t.second, 0.06 + 0.1 * f.lit));
        p.fill(.{ .x = r.x, .y = r.y + bar_h - 1, .w = r.w, .h = 1 }, t.line);
        p.outline(shape, mix(t.line, t.lineOn, f.lit), 1);
        p.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 2 }, t.lineStrong);
        if (f.lit > 0) {
            const mark = p.mark();
            w.neon(.{ .x = r.x, .y = r.y, .w = r.w, .h = 2 });
            p.dim(mark, f.lit);
        }
        c.ImDrawList_PopClipRect(p.list);

        const held_by: Windows.Edges = if (sized) x.edges(f, r.inset(-out)) else .{};
        var bar: Rect = .{ .x = r.x, .y = r.y + 2, .w = r.w, .h = bar_h - 3 };
        if (!through or !f.pinned) x.buttons(f, &bar);
        if (f.tabs.items.len > 1) x.tabs(f, &bar);
        x.title(f, bar);
        x.page(f, r, cut, sized, held_by);

        // Over them both, but one off the game can only be drawn over by itself
        const d = x.ws.drag orelse return;
        if (d.what != .move or d.what.move != .join) return;
        const to = d.what.move.join;
        if (if (to.out) to != f else !held) return;
        const at = x.ws.rectOf(to);
        c.ImDrawList_PushClipRectFullScreen(p.list);
        p.fill(.{ .x = at.x, .y = at.y, .w = at.w, .h = bar_h }, fade(t.accent, 0.18));
        p.outline(.rect(.{ .x = at.x, .y = at.y, .w = at.w, .h = bar_h }), t.accent, 2);
        c.ImDrawList_PopClipRect(p.list);
    }

    /// Its page is drawn apart from it, as is each part of that which scrolls, so each is cut alike.
    fn glitch(x: *Painting, f: *const Frame, r: Rect) void {
        if (f.comes.at >= 1 and f.comes.alpha >= 1) return;
        var each: Each = .{ .w = x.w, .comes = &f.comes, .r = r };
        c.wraith_each_list(Each.apply, &each);
    }

    const Each = struct {
        w: *const Widgets,
        comes: *const Glitch,
        r: Rect,
        is_first: bool = true,

        fn apply(ctx: ?*anyopaque, list: ?*c.ImDrawList) callconv(.c) void {
            const e: *Each = @ptrCast(@alignCast(ctx.?));
            e.comes.apply(e.w.painter(list.?), .{ .vertex = 0, .index = 0 }, e.r, if (e.is_first) &e.w.theme.colors else null);
            e.is_first = false;
        }
    };

    fn moving(ws: *const Windows, f: *const Frame) bool {
        return ws.holds(f) and ws.drag.?.what == .move;
    }

    /// Paints it in the game, or in its own system window that nothing else docks in.
    fn place(ws: *const Windows, f: *const Frame) void {
        if (!f.out) return c.ImGui_SetNextWindowViewport(c.ImGui_GetMainViewport().*.ID);
        // Opens in front of the game, but the game stays active
        var as: c.ImGuiViewportFlags = c.ImGuiViewportFlags_NoAutoMerge | c.ImGuiViewportFlags_NoFocusOnAppearing;
        // The window under it gets the mouse while it's dragged
        if (moving(ws, f) or f.closed) as |= c.ImGuiViewportFlags_NoInputs;
        c.ImGui_SetNextWindowClass(&.{ .ParentViewportId = std.math.maxInt(c.ImGuiID), .ViewportFlagsOverrideSet = as, .DockingAllowUnclassed = true });
    }

    /// Where it would go if dropped now. At most `most` bytes, cut between letters.
    fn landing(x: *Painting, r: Rect) void {
        const t = &x.w.theme.colors;
        x.w.p.glow(Shape.rect(r).slice(), fade(t.accent, 0.5), 22);
        x.w.p.fill(r, fade(t.accent, 0.18));
        x.w.p.outline(.rect(r), t.accent, 2);
    }

    /// At the end of `bar`, which is then the rest of it.
    fn buttons(x: *Painting, f: *Frame, bar: *Rect) void {
        const t = &x.w.theme.colors;
        if (x.button("close", last(bar), icon.named("x"), t.dim, t.danger, t.bg, 1).clicked) x.todo = .{ .close = f.page() };
        if (!f.fixed() and x.button("maximize", last(bar), if (f.state == .maximized) icon.named("copy") else icon.named("square"), t.dim, t.accent, t.accentLight, 0.18).clicked) x.ws.maximize(f);
        if (f.page().in_game) |in_game| {
            const s = x.button("scope", last(bar), if (in_game) icon.named("gamepad-2") else icon.named("globe"), if (in_game) t.accent else t.dim, t.accent, t.accentLight, 0.18);
            if (s.clicked) x.ws.flip(f);
            if (s.entered != null) x.w.tip(surface_frame.scopeTip(in_game));
        }
        // Off the game it's always seen
        if (f.out) return;
        const pin = x.button("pin", last(bar), icon.named("pin"), if (f.pinned) t.accent else t.dim, t.accent, t.accentLight, 0.18);
        if (pin.clicked) x.ws.pin(f);
        if (pin.entered != null) x.w.tip(if (f.pinned) "Hide with the bar" else "Keep showing when the bar is closed");
    }

    fn last(bar: *Rect) Rect {
        bar.w -= button_w;
        return .{ .x = bar.right(), .y = bar.y, .w = button_w, .h = bar.h };
    }

    /// Filled with `lit` at `most` as the mouse is on it, its icon turning from `off` to `on`.
    fn button(x: *Painting, id: [*:0]const u8, r: Rect, of: u16, off: paint.Color, lit: paint.Color, on: paint.Color, most: f32) Widgets.State {
        const s = x.w.item(id, r, false);
        const hover = if (s.held) 1 else s.hover;
        x.w.p.fill(r, fade(lit, most * hover));
        x.w.icon(r, 15, mix(off, on, hover), of);
        return s;
    }

    /// Drags the window. A double click maximizes it.
    fn title(x: *Painting, f: *Frame, bar: Rect) void {
        const w = x.w;
        const t = &w.theme.colors;
        if (bar.w < 1) return;
        const hit: Hit = .at("title", bar, c.ImGuiMouseCursor_Arrow);
        if (hit.over and c.ImGui_IsMouseDoubleClicked(c.ImGuiMouseButton_Left)) {
            x.ws.maximize(f);
        } else if (hit.held and x.ws.drag == null and c.ImGui_IsMouseDragging(c.ImGuiMouseButton_Left, 4)) {
            const from = c.ImGui_GetIO().*.MouseClickedPos[0];
            x.ws.grab(f, .{ .x = from.x, .y = from.y });
        }
        if (f.tabs.items.len > 1) return;
        const of = f.page();
        var at = bar.x + 15;
        if (of.of.icon) |one| {
            w.icon(.{ .x = at, .y = bar.y, .w = 16, .h = bar.h }, 16, mix(t.mute, t.accent, f.lit), one);
            at += 16 + 11;
        }
        w.p.textIn(label(w, 13, 2).in(mix(t.mute, t.text, f.lit)), .{ .x = at, .y = bar.y, .w = @max(bar.right() - at - 8, 0), .h = bar.h }, .left, of.title);
    }

    fn label(w: *const Widgets, size: f32, spacing: f32) paint.Style {
        var s = w.display(size, spacing);
        s.caps = true;
        return s;
    }

    /// Along `bar`, which is then the rest of it.
    fn tabs(x: *Painting, f: *Frame, bar: *Rect) void {
        const w = x.w;
        const t = &w.theme.colors;
        const style = label(w, 12, 1.5);
        // Some of the title's always left to hold
        const most = (bar.w - 40) / @as(f32, @floatFromInt(f.tabs.items.len));
        for (f.tabs.items, 0..) |one, i| {
            c.ImGui_PushIDPtr(one);
            defer c.ImGui_PopID();
            const before: f32 = if (one.of.icon != null) 14 + 15 + 9 else 14;
            const wide = @max(@min(@ceil(style.width(one.title)) + before + 14, most), 30);
            const r: Rect = .{ .x = bar.x, .y = bar.y, .w = wide, .h = bar.h };
            bar.x += wide;
            bar.w -= wide;
            const s = w.item("tab", r, i == f.picked);
            if (s.clicked) f.picked = i;
            if (s.held and x.ws.drag == null) {
                if (x.mouse.y < r.y - 14 or x.mouse.y > r.bottom() + 14) x.todo = .{ .part = one } else x.swap(f, i, r);
            }
            const lit = @max(s.on, 0.4 * s.hover);
            if (lit > 0) {
                w.p.down(r, &.{ .{ .at = 0, .color = fade(t.accent, 0.03 * lit) }, .{ .at = 1, .color = fade(t.accent, 0.22 * lit) } });
                w.p.fill(.{ .x = r.x, .y = r.bottom() - 2, .w = r.w, .h = 2 }, fade(t.accent, lit * (0.4 + 0.6 * f.lit)));
            }
            w.p.fill(.{ .x = r.right() - 1, .y = r.y, .w = 1, .h = r.h }, t.line);
            if (one.of.icon) |of| w.icon(.{ .x = r.x + 14, .y = r.y, .w = 15, .h = r.h }, 15, mix(t.mute, t.accent, s.on * f.lit), of);
            w.p.textIn(style.in(mix(t.dim, t.text, @max(s.on * f.lit, s.hover))), .{ .x = r.x + before, .y = r.y, .w = @max(r.w - before - 10, 0), .h = r.h }, .left, one.title);
        }
    }

    /// The dragged tab swaps with a neighbor when the mouse passes it.
    fn swap(x: *Painting, f: *Frame, i: usize, r: Rect) void {
        const to = if (x.mouse.x < r.x - 8 and i > 0) i - 1 else if (x.mouse.x > r.right() + 8 and i + 1 < f.tabs.items.len) i + 1 else return;
        std.mem.swap(*Page, &f.tabs.items[i], &f.tabs.items[to]);
        if (f.picked == i) f.picked = to else if (f.picked == to) f.picked = i;
    }

    fn page(x: *Painting, f: *Frame, r: Rect, cut: f32, sized: bool, by: Windows.Edges) void {
        const w = x.w;
        const t = &w.theme.colors;
        const of = f.page();
        const in = Windows.contents(f, r);
        const back = w.p;
        defer w.p = back;
        c.ImGui_SetCursorScreenPos(.{ .x = in.x, .y = in.y });
        c.ImGui_PushIDPtr(of);
        _ = c.ImGui_BeginChild("page", .{ .x = in.w, .y = in.h }, 0, c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoScrollbar | c.ImGuiWindowFlags_NoScrollWithMouse | w.inputFlags());
        w.p = w.painter(c.ImGui_GetWindowDrawList().?);
        of.of.draw.func(of.of.draw.ctx, w, in);
        c.ImGui_EndChild();
        c.ImGui_PopID();

        // Over the page, for the grip to be held, and to dim it while another's in use
        const at: Rect = .{ .x = r.right() - grip, .y = r.bottom() - grip, .w = grip, .h = grip };
        c.ImGui_SetCursorScreenPos(.{ .x = at.x, .y = at.y });
        _ = c.ImGui_BeginChild("over", .{ .x = at.w, .y = at.h }, 0, c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoScrollbar | c.ImGuiWindowFlags_NoScrollWithMouse | if (sized) 0 else c.ImGuiWindowFlags_NoInputs);
        defer c.ImGui_EndChild();
        w.p = w.painter(c.ImGui_GetWindowDrawList().?);
        const p = w.p;
        c.ImDrawList_PushClipRectFullScreen(p.list);
        defer c.ImDrawList_PopClipRect(p.list);
        if (f.lit < 1 and !(w.through and f.pinned)) p.fillShape(.cut(in, cut, cut), fade(t.bg, 0.3 * (1 - f.lit)));
        if (!sized) return;
        x.light(r.inset(1), cut, by);
        const hit: Hit = .at("grip", at, c.ImGuiMouseCursor_ResizeNWSE);
        if (hit.pressed) x.ws.grabEdges(f, .{ .right = true, .bottom = true }, x.mouse);
        const lit = hit.over or hit.held;
        const color = if (lit) t.accent else t.lineStrong;
        const far: f32 = grip + 8;
        if (lit) p.line(.{ .x = r.right(), .y = r.bottom() - grip }, .{ .x = r.right() - grip, .y = r.bottom() }, fade(t.accent, 0.3), 8);
        p.line(.{ .x = r.right(), .y = r.bottom() - grip }, .{ .x = r.right() - grip, .y = r.bottom() }, color, if (lit) 3 else 2);
        p.line(.{ .x = r.right(), .y = r.bottom() - far }, .{ .x = r.right() - far, .y = r.bottom() }, fade(color, 0.7), 1);
    }

    /// Highlights the edges of `r` that would be resized.
    fn light(x: *Painting, r: Rect, cut: f32, by: Windows.Edges) void {
        const bottom = r.bottom() - cut;
        const right = r.right() - cut;
        for ([_]struct { bool, Vec2f, Vec2f }{
            .{ by.left, .{ .x = r.x, .y = r.y }, .{ .x = r.x, .y = r.bottom() } },
            .{ by.right, .{ .x = r.right(), .y = r.y }, .{ .x = r.right(), .y = bottom } },
            .{ by.top, .{ .x = r.x, .y = r.y }, .{ .x = r.right(), .y = r.y } },
            .{ by.bottom, .{ .x = r.x, .y = r.bottom() }, .{ .x = right, .y = r.bottom() } },
        }) |e| if (e[0]) {
            x.w.p.line(e[1], e[2], fade(x.w.theme.colors.accent, 0.3), 8);
            x.w.p.line(e[1], e[2], x.w.theme.colors.accent, 3);
        };
    }

    /// Along the inside of `o`. Returns the edges the mouse is on.
    fn edges(x: *Painting, f: *Frame, o: Rect) Windows.Edges {
        var lit: Windows.Edges = .{};
        const thick: f32 = if (f.out) reach else reach + 2;
        const corner = 14;
        const right = o.right() - thick;
        const bottom = o.bottom() - thick;
        const Edge = struct { [*:0]const u8, Rect, Windows.Edges, c.ImGuiMouseCursor };
        for ([_]Edge{
            .{ "top left", .{ .x = o.x, .y = o.y, .w = corner, .h = thick }, .{ .left = true, .top = true }, c.ImGuiMouseCursor_ResizeNWSE },
            .{ "top right", .{ .x = o.right() - corner, .y = o.y, .w = corner, .h = thick }, .{ .right = true, .top = true }, c.ImGuiMouseCursor_ResizeNESW },
            .{ "bottom left", .{ .x = o.x, .y = bottom, .w = corner, .h = thick }, .{ .left = true, .bottom = true }, c.ImGuiMouseCursor_ResizeNESW },
            .{ "bottom right", .{ .x = o.right() - corner, .y = bottom, .w = corner, .h = thick }, .{ .right = true, .bottom = true }, c.ImGuiMouseCursor_ResizeNWSE },
            .{ "left", .{ .x = o.x, .y = o.y, .w = thick, .h = o.h }, .{ .left = true }, c.ImGuiMouseCursor_ResizeEW },
            .{ "right", .{ .x = right, .y = o.y, .w = thick, .h = o.h }, .{ .right = true }, c.ImGuiMouseCursor_ResizeEW },
            .{ "top", .{ .x = o.x, .y = o.y, .w = o.w, .h = thick }, .{ .top = true }, c.ImGuiMouseCursor_ResizeNS },
            .{ "bottom", .{ .x = o.x, .y = bottom, .w = o.w, .h = thick }, .{ .bottom = true }, c.ImGuiMouseCursor_ResizeNS },
        }) |e| {
            const hit: Hit = .at(e[0], e[1], e[3]);
            if (hit.pressed) x.ws.grabEdges(f, e[2], x.mouse);
            if (hit.over or hit.held) lit = e[2];
        }
        return lit;
    }
};

/// What the mouse does to a place that isn't a widget.
const Hit = struct {
    over: bool,
    held: bool,

    /// In this frame.
    pressed: bool,

    fn at(id: [*:0]const u8, r: Rect, cursor: c.ImGuiMouseCursor) Hit {
        c.ImGui_SetCursorScreenPos(.{ .x = r.x, .y = r.y });
        _ = c.ImGui_InvisibleButton(id, .{ .x = r.w, .y = r.h }, 0);
        const h: Hit = .{ .over = c.ImGui_IsItemHovered(0), .held = c.ImGui_IsItemActive(), .pressed = c.ImGui_IsItemActivated() };
        if (h.over or h.held) c.ImGui_SetMouseCursor(cursor);
        return h;
    }
};
