//! Windows over a game: which pages are open, their frames and positions. Dragging one off the game makes it `out`, a real window. `frame.zig` draws them. One thread only.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Widgets = @import("../widgets/Widgets.zig");
const Pictures = @import("../draw/Pictures.zig");
const Rect = @import("../draw/paint.zig").Rect;
const Glitch = @import("../draw/Glitch.zig");
const frame = @import("frame.zig");

const Windows = @This();

pub const bar_h = 41;

/// How far outside its edges a window can be grabbed, or inside for one outside the game.
pub const reach = 5;

/// How near an edge of the screen a window's dragged to go to it.
const near = 12;

/// How much faster they come and go than what's smaller.
const faster = 2;

/// How much of a window's title always stays on the screen.
const reachable = 80;

a: std.mem.Allocator,
pages: std.ArrayList(*Page) = .empty,

/// In order, with the front ones last.
frames: std.ArrayList(*Frame) = .empty,

/// Closed, each with its last page, and painted till they've gone.
left: std.ArrayList(*Frame) = .empty,

/// The active one, until the game is clicked.
used: ?*Frame = null,

drag: ?Drag = null,

/// The `id` of one the focus has left for the game, 0 if none has.
leaving: u32 = 0,

/// The screen, as last painted on.
all: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

/// The usable area of each monitor, in the same coordinates as `all`. Empty if windows can't leave the game. The caller's, who may change it between frames.
screens: []const Screen = &.{},

/// Of their backgrounds, from 0 to 1, as sRGB's blended.
opacity: f32 = 0.9,

frames_made: u32 = 0,

/// A page is being drawn, which can't open or close any.
painting: bool = false,

/// Whether windows over the game can be used, as last painted. If not, only pinned ones show.
opened: bool = true,

/// For `draw`.
landed: bool = false,

/// A monitor's work area, and whether its windows are blended in linear light, like with HDR.
pub const Screen = struct { area: Rect, linear: bool = false };

pub const Draw = struct {
    ctx: *anyopaque,

    /// In `r` of the current window.
    func: *const fn (ctx: *anyopaque, w: *Widgets, r: Rect) void,
};

pub const Options = struct {
    title: []const u8,
    icon: ?u21 = null,

    /// Drawn for `icon`, in its colours. There until its page is removed.
    picture: ?Pictures.Picture = null,

    /// With its title, and where it first is, or near the middle.
    size: Vec2f,
    at: ?Vec2f = null,
    least: Vec2f = .{ .x = 220, .y = 130 },

    /// Always `size`.
    fixed: bool = false,

    draw: Draw,
};

/// A window's content. Closed ones remember where they were.
pub const Page = struct {
    of: Options,
    title: []const u8,
    frame: ?*Frame = null,
    rect: ?Rect = null,
    out: bool = false,
    pinned: bool = false,
    state: State = .free,

    /// Whether its layout's only for this game. Null shows no button for that.
    in_game: ?bool = null,

    /// The player pressed that. Its owner's to clear, with the next.
    flipped: bool = false,

    /// The player's put it somewhere.
    placed: bool = false,
};

pub const State = enum { free, maximized, left, right };

/// How the player left a window.
pub const Layout = struct { rect: Rect, state: State = .free, out: bool = false, pinned: bool = false };

pub const Frame = struct {
    id: u32,

    /// Never empty.
    tabs: std.ArrayList(*Page) = .empty,

    picked: usize = 0,

    /// Where it is while it's `free`.
    rect: Rect,

    state: State = .free,

    /// Outside the game, in system window `viewport`. Only changes by dragging, or if its screen is gone.
    out: bool = false,

    /// Seen on the game while the rest aren't, with the mouse going through it.
    pinned: bool = false,

    /// The ImGui viewport it was last painted in, or 0 if it's in the game's.
    viewport: c.ImGuiID = 0,

    /// Moves in front of the others the next time it's painted.
    to_front: bool = true,

    /// How active it looks, from 0 to 1, animated.
    lit: f32 = 0,

    comes: Glitch = .{},

    /// It's in `left`.
    closed: bool = false,

    pub fn page(f: *const Frame) *Page {
        return f.tabs.items[f.picked];
    }

    /// Shows even when windows over the game aren't `opened`.
    pub fn stays(f: *const Frame) bool {
        return f.out or f.pinned;
    }

    /// One page's that can't be sized, so the whole can't.
    pub fn fixed(f: *const Frame) bool {
        for (f.tabs.items) |p| if (p.of.fixed) return true;
        return false;
    }

    fn least(f: *const Frame) Vec2f {
        var out: Vec2f = .{ .x = 0, .y = 0 };
        for (f.tabs.items) |p| out = .{ .x = @max(out.x, p.of.least.x), .y = @max(out.y, p.of.least.y) };
        return out;
    }
};

pub const Edges = struct { left: bool = false, right: bool = false, top: bool = false, bottom: bool = false };

/// What the mouse is doing to a frame.
pub const Drag = struct {
    f: *Frame,

    /// From the mouse to its top left, or to the edges it's held by.
    hold: Vec2f,

    what: What,

    pub const What = union(enum) { move: To, size: Edges };

    /// Where it goes when dropped.
    pub const To = union(enum) { here, state: State, join: *Frame };
};

pub fn init(a: std.mem.Allocator) Windows {
    return .{ .a = a };
}

pub fn deinit(w: *Windows) void {
    for (w.frames.items) |f| w.free(f);
    w.frames.deinit(w.a);
    for (w.left.items) |f| w.free(f);
    w.left.deinit(w.a);
    for (w.pages.items) |p| w.forget(p);
    w.pages.deinit(w.a);
}

fn free(w: *Windows, f: *Frame) void {
    f.tabs.deinit(w.a);
    w.a.destroy(f);
}

fn forget(w: *Windows, p: *Page) void {
    w.a.free(p.title);
    w.a.destroy(p);
}

/// Starts closed.
pub fn add(w: *Windows, o: Options) !*Page {
    try w.pages.ensureUnusedCapacity(w.a, 1);
    const p = try w.a.create(Page);
    errdefer w.a.destroy(p);
    p.* = .{ .of = o, .title = try w.a.dupe(u8, o.title) };
    p.of.title = p.title;
    w.pages.appendAssumeCapacity(p);
    return p;
}

pub fn remove(w: *Windows, p: *Page) void {
    w.close(p);
    if (w.leftOf(p)) |i| w.free(w.left.orderedRemove(i));
    _ = w.pages.orderedRemove(std.mem.findScalar(*Page, w.pages.items, p).?);
    w.forget(p);
}

/// `title` is its from here, and its allocator's.
pub fn rename(w: *Windows, p: *Page, title: []const u8) void {
    w.a.free(p.title);
    p.title = title;
    p.of.title = title;
}

/// Or brings it to the front, if it's open.
pub fn open(w: *Windows, p: *Page) !void {
    std.debug.assert(!w.painting);
    if (p.frame) |f| {
        f.picked = std.mem.findScalar(*Page, f.tabs.items, p).?;
        return w.use(f);
    }
    if (w.leftOf(p)) |i| {
        // It comes back from wherever it is
        try w.frames.ensureUnusedCapacity(w.a, 1);
        const f = w.left.orderedRemove(i);
        f.closed = false;
        f.rect = p.rect.?;
        p.frame = f;
        w.frames.appendAssumeCapacity(f);
        return w.use(f);
    }
    if (w.joins(p)) |f| {
        try f.tabs.append(w.a, p);
        p.frame = f;
        f.picked = f.tabs.items.len - 1;
        return w.use(f);
    }
    const f = try w.frameFor(p, p.rect orelse w.firstOf(p));
    f.out = p.out;
    f.pinned = p.pinned;
    f.state = p.state;
    w.use(f);
}

/// The open one it was a tab of, which is just where it was.
fn joins(w: *const Windows, p: *const Page) ?*Frame {
    const was = p.rect orelse return null;
    for (w.frames.items) |f| if (std.meta.eql(f.rect, was) and f.state == p.state and f.out == p.out) return f;
    return null;
}

/// Where it goes if the player never moved it.
fn firstOf(w: *const Windows, p: *const Page) Rect {
    // Each a little further down, so one doesn't cover another
    const step: f32 = @floatFromInt((w.frames.items.len % 8) * 32);
    const size = p.of.size;
    const at = p.of.at orelse Vec2f{ .x = w.all.x + (w.all.w - size.x) / 2 + step, .y = w.all.y + (w.all.h - size.y) / 3 + step };
    return .{ .x = @round(at.x), .y = @round(at.y), .w = size.x, .h = size.y };
}

/// Null if it's never been open.
pub fn layoutOf(p: *const Page) ?Layout {
    if (p.frame) |f| return .{ .rect = f.rect, .state = f.state, .out = f.out, .pinned = f.pinned };
    return .{ .rect = p.rect orelse return null, .state = p.state, .out = p.out, .pinned = p.pinned };
}

/// Puts it as `to`, or where it first goes if null. It needn't be open.
pub fn arrange(w: *Windows, p: *Page, to: ?Layout) void {
    p.rect = if (to) |x| x.rect else null;
    if (p.of.fixed) if (p.rect) |*r| {
        r.w = p.of.size.x;
        r.h = p.of.size.y;
    }
    p.state = if (to) |x| (if (p.of.fixed) .free else x.state) else .free;
    p.out = if (to) |x| x.out else false;
    p.pinned = if (to) |x| x.pinned else false;
    const f = p.frame orelse return;
    if (w.holds(f)) w.drag = null;
    f.rect = p.rect orelse w.firstOf(p);
    f.state = p.state;
    f.out = p.out;
    f.pinned = p.pinned;
}

/// The player's put it somewhere.
fn tell(f: *const Frame) void {
    for (f.tabs.items) |p| p.placed = true;
}

/// Where `p`'s closed frame is in `left`.
fn leftOf(w: *const Windows, p: *const Page) ?usize {
    for (w.left.items, 0..) |f, i| if (f.page() == p) return i;
    return null;
}

/// It's open, or still painted as it goes.
pub fn isSeen(w: *const Windows, p: *const Page) bool {
    return p.frame != null or w.leftOf(p) != null;
}

/// Its frame goes with its last page.
pub fn close(w: *Windows, p: *Page) void {
    std.debug.assert(!w.painting);
    const f = p.frame orelse return;
    p.rect = f.rect;
    p.out = f.out;
    p.pinned = f.pinned;
    p.state = f.state;
    if (f.tabs.items.len == 1 and !f.comes.isGone()) {
        w.release(f);
        p.frame = null;
        f.closed = true;
        return w.left.append(w.a, f) catch w.free(f);
    }
    w.take(p);
    if (f.tabs.items.len == 0) w.drop(f);
}

/// For a click on its tile. Opens it, brings it to the front, or closes it if it's already active.
pub fn toggle(w: *Windows, p: *Page) !void {
    if (w.inUse(p)) w.close(p) else try w.open(p);
}

pub fn inUse(w: *const Windows, p: *const Page) bool {
    const f = p.frame orelse return false;
    return w.used == f and f.page() == p;
}

/// The focus moved from one of our windows to the game. Deselects it once the mouse isn't over our UI, as a click on the bar may be meant for it.
pub fn leave(w: *Windows) void {
    if (w.used) |f| w.leaving = f.id;
}

/// The focus is back.
pub fn back(w: *Windows) void {
    w.leaving = 0;
}

/// The active one's closed, so it's the next one over the game, or the game.
pub fn useNext(w: *Windows) void {
    var i = w.frames.items.len;
    while (i > 0) {
        i -= 1;
        const f = w.frames.items[i];
        if (!f.out and !w.through(f)) return w.use(f);
    }
    c.ImGui_SetWindowFocusStr(null);
}

fn use(w: *Windows, f: *Frame) void {
    f.to_front = true;
    w.raise(f);
}

/// Makes it active and brings it to the front.
pub fn raise(w: *Windows, f: *Frame) void {
    w.used = f;
    const i = std.mem.findScalar(*Frame, w.frames.items, f).?;
    std.mem.rotate(*Frame, w.frames.items[i..], 1);
}

fn frameFor(w: *Windows, p: *Page, rect: Rect) !*Frame {
    try w.frames.ensureUnusedCapacity(w.a, 1);
    const f = try w.a.create(Frame);
    errdefer w.a.destroy(f);
    w.frames_made += 1;
    f.* = .{ .id = w.frames_made, .rect = rect };
    try f.tabs.append(w.a, p);
    p.frame = f;
    w.frames.appendAssumeCapacity(f);
    return f;
}

/// Out of its frame, which may be left empty.
fn take(_: *Windows, p: *Page) void {
    const f = p.frame.?;
    const i = std.mem.findScalar(*Page, f.tabs.items, p).?;
    _ = f.tabs.orderedRemove(i);
    if (f.picked > i or f.picked == f.tabs.items.len) f.picked -|= 1;
    p.frame = null;
}

fn drop(w: *Windows, f: *Frame) void {
    w.release(f);
    w.free(f);
}

/// It's no longer one of the open ones.
fn release(w: *Windows, f: *Frame) void {
    if (w.used == f) w.used = null;
    if (w.drag) |d| if (d.f == f or (d.what == .move and d.what.move == .join and d.what.move.join == f)) {
        w.drag = null;
    }
    _ = w.frames.orderedRemove(std.mem.findScalar(*Frame, w.frames.items, f).?);
}

/// Where it's shown.
pub fn rectOf(w: *const Windows, f: *const Frame) Rect {
    return switch (f.state) {
        .free => f.rect,
        .maximized => if (f.out) (if (w.screenOf(f.rect)) |s| s.area else w.all) else w.all,
        else => |s| w.rectIn(s),
    };
}

/// How far its contents are from its sides and its bottom. Its edges are held there when it's outside the game.
fn sideOf(f: *const Frame) f32 {
    return if (f.out and !f.fixed() and f.state != .maximized) reach else 1;
}

/// Where its page is, in `r`, which is all of it.
pub fn contents(f: *const Frame, r: Rect) Rect {
    const side = sideOf(f);
    return .{ .x = r.x + side, .y = r.y + bar_h, .w = @max(r.w - 2 * side, 1), .h = @max(r.h - bar_h - side, 1) };
}

/// Null while it's closed.
pub fn contentsOf(w: *const Windows, p: *const Page) ?Rect {
    const f = p.frame orelse return null;
    return contents(f, w.rectOf(f));
}

/// Sizes a page's window so its contents are `size`, and moves them to `at` if that's given.
pub fn shape(_: *Windows, p: *Page, at: ?Vec2f, size: Vec2f) void {
    const side = if (p.frame) |f| sideOf(f) else 1;
    const all: Vec2f = .{ .x = size.x + 2 * side, .y = size.y + bar_h + side };
    const to: ?Vec2f = if (at) |v| .{ .x = v.x - side, .y = v.y - bar_h } else null;
    if (p.frame) |f| f.state = .free;
    if (if (p.frame) |f| &f.rect else if (p.rect) |*r| r else null) |r| {
        const from = to orelse Vec2f{ .x = r.x, .y = r.y };
        r.* = .{ .x = from.x, .y = from.y, .w = all.x, .h = all.y };
        return;
    }
    p.of.size = all;
    p.of.at = to orelse p.of.at;
}

/// The one the middle of its title's on, or any that it's on.
fn screenOf(w: *const Windows, r: Rect) ?Screen {
    const bar: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = bar_h };
    for (w.screens) |s| if (s.area.has(.{ .x = r.x + r.w / 2, .y = r.y + bar_h / 2 })) return s;
    for (w.screens) |s| if (bar.right() - reachable > s.area.x and bar.x + reachable < s.area.right() and bar.bottom() > s.area.y and bar.y < s.area.bottom()) return s;
    return null;
}

/// The background opacity for `f`, so it looks the same inside and outside the game. Inside, its drawer handles that.
pub fn opacityOf(w: *const Windows, f: *const Frame) f32 {
    const linear = f.out and if (w.screenOf(f.rect)) |s| s.linear else false;
    return if (linear) Widgets.inLinear(w.opacity) else w.opacity;
}

/// There are some to paint even while it isn't `opened`.
pub fn anyStays(w: *const Windows) bool {
    for (w.frames.items) |f| if (f.stays() or !f.comes.isGone()) return true;
    return w.left.items.len > 0;
}

/// The system or the player put the window `viewport` somewhere else.
pub fn moved(w: *Windows, viewport: c.ImGuiID, r: Rect) void {
    const f = w.frameIn(viewport) orelse return;
    if (w.drag) |d| if (d.f == f) return;
    f.rect = r;
    f.state = .free;
    tell(f);
}

/// All the pages in the window `viewport`, as the system asks.
pub fn closeIn(w: *Windows, viewport: c.ImGuiID) void {
    w.closeAll(w.frameIn(viewport) orelse return);
}

/// All of its pages, and so it too.
pub fn closeAll(w: *Windows, f: *Frame) void {
    while (f.tabs.items.len > 1) w.close(f.page());
    w.close(f.page());
}

fn frameIn(w: *const Windows, viewport: c.ImGuiID) ?*Frame {
    for (w.frames.items) |f| if (f.out and f.viewport == viewport) return f;
    return null;
}

/// The game's window moved or its scale changed. Windows outside it stay in place on screen, which is now `times` their old position plus `by`.
pub fn rebase(w: *Windows, times: Vec2f, by: Vec2f) void {
    for (w.frames.items) |f| if (f.out) {
        f.rect.x = @round(f.rect.x * times.x + by.x);
        f.rect.y = @round(f.rect.y * times.y + by.y);
    }
}

pub fn rectIn(w: *const Windows, s: State) Rect {
    const half = @round(w.all.w / 2);
    return switch (s) {
        .free, .maximized => w.all,
        .left => .{ .x = w.all.x, .y = w.all.y, .w = half, .h = w.all.h },
        .right => .{ .x = w.all.x + half, .y = w.all.y, .w = w.all.w - half, .h = w.all.h },
    };
}

/// Or back to where it was.
pub fn maximize(_: *Windows, f: *Frame) void {
    if (f.fixed()) return;
    f.state = if (f.state == .maximized) .free else .maximized;
    tell(f);
}

pub fn pin(_: *Windows, f: *Frame) void {
    f.pinned = !f.pinned;
    tell(f);
}

/// Between its layout being for every game and for this one.
pub fn flip(_: *Windows, f: *Frame) void {
    for (f.tabs.items) |p| p.flipped = p.in_game != null and p.in_game == f.page().in_game;
}

/// The screen may be another size, smaller than where some are.
pub fn fit(w: *Windows, all: Rect) void {
    w.all = all;
    for (w.frames.items) |f| {
        // Windows outside the game come back if their monitor is gone
        f.out = f.out and (w.screenOf(f.rect) != null or w.holds(f));
        if (f.out) continue;
        if (!f.fixed()) {
            f.rect.w = @min(f.rect.w, @max(all.w, f.least().x));
            f.rect.h = @min(f.rect.h, @max(all.h, f.least().y));
        }
        f.rect.x = std.math.clamp(f.rect.x, @min(all.x + reachable - f.rect.w, all.right() - reachable), all.right() - reachable);
        f.rect.y = std.math.clamp(f.rect.y, all.y, @max(all.bottom() - bar_h, all.y));
    }
}

/// It can only be seen: the mouse and keyboard go through it.
pub fn through(w: *const Windows, f: *const Frame) bool {
    return f.closed or (!w.opened and !f.out and !w.holds(f));
}

/// Whether the mouse is holding it.
pub fn holds(w: *const Windows, f: *const Frame) bool {
    return if (w.drag) |d| d.f == f else false;
}

// Moving and sizing

/// Its title's held, at `mouse`.
pub fn grab(w: *Windows, f: *Frame, mouse: Vec2f) void {
    const r = w.rectOf(f);
    w.drag = .{ .f = f, .hold = .{ .x = r.x - mouse.x, .y = r.y - mouse.y }, .what = .{ .move = .here } };
}

pub fn grabEdges(w: *Windows, f: *Frame, edges: Edges, mouse: Vec2f) void {
    if (f.fixed() or f.state == .maximized) return;
    // One that fills half the screen is free once it's sized
    f.rect = w.rectOf(f);
    f.state = .free;
    const r = f.rect;
    w.drag = .{ .f = f, .hold = .{ .x = if (edges.left) r.x - mouse.x else r.right() - mouse.x, .y = if (edges.top) r.y - mouse.y else r.bottom() - mouse.y }, .what = .{ .size = edges } };
}

/// Its tab was pulled off, so it gets its own window, held by the title.
pub fn part(w: *Windows, p: *Page, mouse: Vec2f) !void {
    const f = p.frame.?;
    if (f.tabs.items.len == 1) return w.grab(f, mouse);
    const r = w.rectOf(f);
    const size: Vec2f = if (f.state == .free) .{ .x = r.w, .y = r.h } else .{ .x = f.rect.w, .y = f.rect.h };
    const hold: Vec2f = .{ .x = -@min(90, size.x / 2), .y = -bar_h / 2 };
    const made = try w.frameFor(p, .{ .x = mouse.x + hold.x, .y = mouse.y + hold.y, .w = size.x, .h = size.y });
    made.out = f.out;
    made.pinned = f.pinned;
    made.comes = .there;
    const i = std.mem.findScalar(*Page, f.tabs.items, p).?;
    _ = f.tabs.orderedRemove(i);
    if (f.picked > i or f.picked == f.tabs.items.len) f.picked -|= 1;
    w.use(made);
    w.drag = .{ .f = made, .hold = hold, .what = .{ .move = .here } };
}

/// The window whose title `f` would drop on.
fn under(w: *const Windows, f: *const Frame, mouse: Vec2f) ?*Frame {
    if (f.fixed()) return null;
    // Windows outside the game are above it
    for ([_]bool{ true, false }) |out| {
        if (!out and (!w.opened or !w.all.has(mouse))) return null;
        var i = w.frames.items.len;
        while (i > 0) {
            i -= 1;
            const one = w.frames.items[i];
            const r = w.rectOf(one);
            if (one == f or one.out != out or !r.has(mouse)) continue;
            return if (mouse.y < r.y + bar_h and !one.fixed()) one else null;
        }
    }
    return null;
}

/// Moves what's being dragged with the mouse.
pub fn dragged(w: *Windows, mouse: Vec2f) void {
    const d = if (w.drag) |*d| d else return;
    const f = d.f;
    switch (d.what) {
        .move => |*to| {
            if (f.state != .free) {
                // Back to its free size, held as far along its title
                const was = w.rectOf(f);
                d.hold.x *= f.rect.w / was.w;
                f.state = .free;
            }
            const on = w.under(f, mouse);
            const over = w.all.has(mouse);
            f.rect.x = @round(mouse.x + d.hold.x);
            f.rect.y = @round(mouse.y + d.hold.y);
            if (!f.out and over) f.rect.y = @max(f.rect.y, w.all.y);
            // When its edge leaves, not the mouse. It only goes back when it's released
            f.out = w.screens.len > 0 and (f.out or !w.fits(f.rect) or (on != null and on.?.out));
            if (!f.out) f.rect.y = @max(f.rect.y, w.all.y);
            to.* = if (on) |one| .{ .join = one } else if (f.fixed() or !over) .here else if (mouse.x < w.all.x + near) .{ .state = .left } else if (mouse.x >= w.all.right() - near) .{ .state = .right } else if (mouse.y < w.all.y + near / 3) .{ .state = .maximized } else .here;
        },
        .size => |e| {
            const least = f.least();
            const r = &f.rect;
            const at: Vec2f = .{ .x = @round(mouse.x + d.hold.x), .y = @round(mouse.y + d.hold.y) };
            if (e.right) r.w = @max(at.x - r.x, least.x);
            if (e.bottom) r.h = @max(at.y - r.y, least.y);
            if (e.left) {
                const right = r.right();
                r.x = @min(at.x, right - least.x);
                r.w = right - r.x;
            }
            if (e.top) {
                const bottom = r.bottom();
                r.y = @min(at.y, bottom - least.y);
                if (!f.out) r.y = @max(r.y, w.all.y);
                r.h = bottom - r.y;
            }
        },
    }
}

/// The mouse was released.
pub fn dropped(w: *Windows) void {
    const d = w.drag orelse return;
    w.drag = null;
    defer tell(if (d.what == .move and d.what.move == .join) d.what.move.join else d.f);
    if (d.what != .move) return w.settle(d.f);
    switch (d.what.move) {
        .here => w.settle(d.f),
        .state => |s| {
            d.f.state = s;
            w.land(d.f);
        },
        .join => |to| {
            to.tabs.ensureUnusedCapacity(w.a, d.f.tabs.items.len) catch return;
            const picked = to.tabs.items.len + d.f.picked;
            for (d.f.tabs.items) |p| {
                p.frame = to;
                to.tabs.appendAssumeCapacity(p);
            }
            to.picked = picked;
            d.f.tabs.clearRetainingCapacity();
            w.drop(d.f);
            w.use(to);
        },
    }
}

/// Drops it in place: in the game if all of it fits, otherwise in its own window.
fn settle(w: *Windows, f: *Frame) void {
    f.out = w.screens.len > 0 and !w.fits(f.rect);
    if (!f.out) w.land(f);
}

/// All of it's on the game.
fn fits(w: *const Windows, r: Rect) bool {
    return r.x >= w.all.x and r.y >= w.all.y and r.right() <= w.all.right() and r.bottom() <= w.all.bottom();
}

fn land(w: *Windows, f: *Frame) void {
    f.out = false;
    w.landed = !w.opened and !f.pinned;
}

/// Call in a frame of `ui`, outside any window. Unless `opened`, only pinned ones show and none take input. True if one was dropped on the game while closed.
pub fn draw(w: *Windows, ui: *Widgets, all: Rect, opened: bool) bool {
    // In the order they were, as the rest come to the front by being seen again
    if (opened and !w.opened) for (w.frames.items) |f| if (f.pinned and !f.out) {
        f.to_front = true;
    }
    w.opened = opened;
    w.landed = false;
    w.fit(all);
    if (w.leaving != 0 and !c.ImGui_IsWindowHovered(c.ImGuiHoveredFlags_AnyWindow | c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem)) {
        if (w.used) |f| if (f.id == w.leaving) {
            c.ImGui_SetWindowFocusStr(null);
            w.used = null;
        }
        w.leaving = 0;
    }
    if (w.used) |f| if (w.through(f)) {
        c.ImGui_SetWindowFocusStr(null);
        w.used = null;
    }
    for (w.frames.items) |f| f.comes.step(ui.step * faster, f.stays() or opened or w.holds(f));
    var i: usize = 0;
    while (i < w.left.items.len) {
        const f = w.left.items[i];
        f.comes.step(ui.step * faster, false);
        if (f.comes.isGone()) w.free(w.left.orderedRemove(i)) else i += 1;
    }
    frame.drawAll(w, ui);
    return w.landed;
}

const tests = struct {
    const testing = std.testing;

    const Test = struct {
        w: Windows,
        pages: [3]*Page,

        fn init() !Test {
            var t: Test = .{ .w = .init(testing.allocator), .pages = undefined };
            errdefer t.w.deinit();
            t.w.fit(.{ .x = 0, .y = 0, .w = 1000, .h = 800 });
            for (&t.pages, 0..) |*p, i| {
                p.* = try t.w.add(.{ .title = "Test", .size = .{ .x = 400, .y = 300 }, .at = ([3]Vec2f{ .{ .x = 100, .y = 100 }, .{ .x = 500, .y = 100 }, .{ .x = 100, .y = 500 } })[i], .fixed = i == 2, .draw = undefined });
                try t.w.open(p.*);
            }
            return t;
        }

        fn expect(t: *Test, i: usize, r: [4]f32) !void {
            const at = t.w.rectOf(t.pages[i].frame.?);
            try testing.expectEqual(r, [4]f32{ at.x, at.y, at.w, at.h });
        }
    };

    test "dragged by its title, to a side, and off it at its own size" {
        var t: Test = try .init();
        defer t.w.deinit();
        const f = t.pages[0].frame.?;
        t.w.grab(f, .{ .x = 300, .y = 110 });
        t.w.dragged(.{ .x = 350, .y = 130 });
        try t.expect(0, .{ 150, 120, 400, 300 });
        t.w.dragged(.{ .x = 2, .y = 130 });
        try testing.expectEqual(State.left, t.w.drag.?.what.move.state);
        t.w.dropped();
        try t.expect(0, .{ 0, 0, 500, 800 });

        // Held halfway along, as it was
        t.w.grab(f, .{ .x = 250, .y = 10 });
        t.w.dragged(.{ .x = 600, .y = 200 });
        t.w.dropped();
        try t.expect(0, .{ 400, 190, 400, 300 });

        t.w.maximize(f);
        try t.expect(0, .{ 0, 0, 1000, 800 });
        t.w.maximize(f);
        try t.expect(0, .{ 400, 190, 400, 300 });
    }

    test "shaped by its contents, open or not" {
        var t: Test = try .init();
        defer t.w.deinit();
        const p = t.pages[0];
        t.w.maximize(p.frame.?);
        t.w.shape(p, null, .{ .x = 200, .y = 150 });
        try t.expect(0, .{ 100, 100, 202, 150 + bar_h + 1 });
        t.w.shape(p, .{ .x = 50, .y = 90 }, .{ .x = 300, .y = 100 });
        try testing.expectEqual(Rect{ .x = 50, .y = 90, .w = 300, .h = 100 }, t.w.contentsOf(p).?);
        t.w.close(p);
        try testing.expectEqual(null, t.w.contentsOf(p));
        t.w.shape(p, null, .{ .x = 320, .y = 110 });
        try t.w.open(p);
        try testing.expectEqual(Rect{ .x = 50, .y = 90, .w = 320, .h = 110 }, t.w.contentsOf(p).?);
    }

    test "one of one size goes to no side, and isn't sized" {
        var t: Test = try .init();
        defer t.w.deinit();
        const f = t.pages[2].frame.?;
        t.w.grab(f, .{ .x = 110, .y = 510 });
        t.w.dragged(.{ .x = 2, .y = 510 });
        t.w.dropped();
        t.w.maximize(f);
        try testing.expectEqual(State.free, f.state);
        t.w.grabEdges(f, .{ .right = true }, .{ .x = 0, .y = 0 });
        try testing.expectEqual(null, t.w.drag);
    }

    test "sized by its edges, no smaller than it can be" {
        var t: Test = try .init();
        defer t.w.deinit();
        const f = t.pages[0].frame.?;
        t.w.grabEdges(f, .{ .right = true, .bottom = true }, .{ .x = 502, .y = 402 });
        t.w.dragged(.{ .x = 602, .y = 452 });
        try t.expect(0, .{ 100, 100, 500, 350 });
        t.w.dropped();
        t.w.grabEdges(f, .{ .left = true, .top = true }, .{ .x = 100, .y = 100 });
        t.w.dragged(.{ .x = 900, .y = -50 });
        // Its right and bottom stay where they are
        try t.expect(0, .{ 380, 0, 220, 450 });
    }

    test "joined, picked between, and parted" {
        var t: Test = try .init();
        defer t.w.deinit();
        const a, const b = .{ t.pages[0], t.pages[1] };
        const to = a.frame.?;
        t.w.grab(b.frame.?, .{ .x = 510, .y = 110 });
        t.w.dragged(.{ .x = 120, .y = 115 });
        t.w.dropped();
        try testing.expectEqual(2, t.w.frames.items.len);
        try testing.expectEqual(to, b.frame.?);
        try testing.expect(t.w.inUse(b) and !t.w.inUse(a));
        try t.w.open(a);
        try testing.expect(t.w.inUse(a));

        try t.w.part(a, .{ .x = 500, .y = 500 });
        try testing.expect(a.frame.? != to and t.w.drag.?.f == a.frame.?);
        try t.expect(0, .{ 410, 480, 400, 300 });
        try testing.expectEqual(b, to.page());
    }

    test "closed, then opened where it was" {
        var t: Test = try .init();
        defer t.w.deinit();
        const p = t.pages[0];
        t.w.grab(p.frame.?, .{ .x = 100, .y = 100 });
        t.w.dragged(.{ .x = 200, .y = 300 });
        // Because it's still held
        t.w.close(p);
        try testing.expectEqual(null, t.w.drag);
        t.w.dropped();
        try t.w.toggle(p);
        try t.expect(0, .{ 200, 300, 400, 300 });
        try t.w.toggle(p);
        try testing.expectEqual(null, p.frame);
        try testing.expectEqual(null, t.w.used);
    }

    test "its title stays on a screen that shrinks" {
        var t: Test = try .init();
        defer t.w.deinit();
        t.pages[0].frame.?.rect = .{ .x = 900, .y = 700, .w = 900, .h = 700 };
        t.w.fit(.{ .x = 0, .y = 0, .w = 640, .h = 480 });
        try t.expect(0, .{ 560, 439, 640, 480 });
    }

    test "dragged off the game, back on it, and joined to one that's off" {
        var t: Test = try .init();
        defer t.w.deinit();
        t.w.screens = &.{ .{ .area = .{ .x = -500, .y = -200, .w = 2000, .h = 1400 } }, .{ .area = .{ .x = 1500, .y = -200, .w = 1000, .h = 900 }, .linear = true } };
        const a, const b = .{ t.pages[0].frame.?, t.pages[1].frame.? };
        t.w.grab(a, .{ .x = 110, .y = 110 });
        t.w.dragged(.{ .x = 610, .y = 110 });
        try testing.expect(!a.out);
        // Its edge leaves first
        t.w.dragged(.{ .x = 611, .y = 110 });
        try testing.expect(a.out);
        t.w.dragged(.{ .x = 1200, .y = -50 });
        try testing.expect(a.out);
        t.w.dropped();
        t.w.fit(t.w.all);
        try t.expect(0, .{ 1190, -60, 400, 300 });

        // HDR's on the other
        try testing.expectEqual(0.9, t.w.opacityOf(a));
        a.rect.x = 1600;
        try testing.expectApproxEqAbs(0.9937, t.w.opacityOf(a), 0.0001);
        a.rect.x = 1190;

        // Over all the monitor that its title's on
        t.w.maximize(a);
        try t.expect(0, .{ -500, -200, 2000, 1400 });
        t.w.maximize(a);

        t.w.grab(b, .{ .x = 510, .y = 110 });
        t.w.dragged(.{ .x = 1300, .y = -40 });
        t.w.dropped();
        try testing.expectEqual(a, t.pages[1].frame.?);

        // Partly off it counts as off, and all on it as on
        t.w.grab(a, .{ .x = 1200, .y = -50 });
        t.w.dragged(.{ .x = 900, .y = 300 });
        t.w.dropped();
        try testing.expect(a.out);
        t.w.grab(a, .{ .x = 900, .y = 300 });
        t.w.dragged(.{ .x = 300, .y = 300 });
        try testing.expect(a.out);
        t.w.dropped();
        try testing.expect(!a.out and !t.w.anyStays());

        t.w.grab(a, .{ .x = 300, .y = 300 });
        t.w.dragged(.{ .x = 1400, .y = 300 });
        t.w.dragged(.{ .x = 995, .y = 300 });
        t.w.dropped();
        try testing.expect(!a.out);
        try t.expect(0, .{ 500, 0, 500, 800 });
    }

    test "one off the game stays put as the game moves, and comes back when its monitor goes" {
        var t: Test = try .init();
        defer t.w.deinit();
        t.w.screens = &.{.{ .area = .{ .x = -500, .y = -200, .w = 3000, .h = 1400 } }};
        const f = t.pages[0].frame.?;
        t.w.grab(f, .{ .x = 100, .y = 100 });
        t.w.dragged(.{ .x = 1500, .y = 100 });
        t.w.dropped();
        f.viewport = 7;
        t.w.rebase(.{ .x = 1, .y = 1 }, .{ .x = -50, .y = 20 });
        try t.expect(0, .{ 1450, 120, 400, 300 });
        t.w.moved(7, .{ .x = 1600, .y = 0, .w = 500, .h = 400 });
        try t.expect(0, .{ 1600, 0, 500, 400 });
        t.w.fit(t.w.all);
        try testing.expect(f.out);
        t.w.screens = &.{};
        t.w.fit(t.w.all);
        try testing.expect(!f.out);
        try t.expect(0, .{ 920, 0, 500, 400 });
    }

    test "closed by the system, with every page it has" {
        var t: Test = try .init();
        defer t.w.deinit();
        t.w.screens = &.{.{ .area = .{ .x = 0, .y = 0, .w = 3000, .h = 1400 } }};
        const f = t.pages[0].frame.?;
        t.w.grab(t.pages[1].frame.?, .{ .x = 510, .y = 110 });
        t.w.dragged(.{ .x = 120, .y = 115 });
        t.w.dropped();
        f.out = true;
        f.viewport = 7;
        t.w.closeIn(7);
        try testing.expect(t.pages[0].frame == null and t.pages[1].frame == null and t.pages[2].frame != null);
    }

    test "a window's as it was left once it's arranged so, open or not, and where it first was with none" {
        var t: Test = try .init();
        defer t.w.deinit();
        const p = t.pages[0];
        const first = p.frame.?.rect;
        try testing.expect(!p.placed);
        t.w.grab(p.frame.?, .{ .x = 300, .y = 110 });
        t.w.dragged(.{ .x = 350, .y = 130 });
        t.w.dropped();
        try testing.expect(p.placed and !t.pages[1].placed);
        t.w.maximize(p.frame.?);
        const left = Windows.layoutOf(p).?;
        t.w.arrange(p, null);
        try testing.expectEqual(first.w, p.frame.?.rect.w);
        try testing.expect(p.frame.?.state == .free);
        t.w.close(p);
        t.w.arrange(p, left);
        try t.w.open(p);
        try testing.expectEqual(left, Windows.layoutOf(p).?);
    }

    test "pinned, it's still so once it's closed and opened, and let go on the game" {
        var t: Test = try .init();
        defer t.w.deinit();
        const p = t.pages[0];
        p.frame.?.pinned = true;
        try testing.expect(t.w.anyStays());
        t.w.close(p);
        try testing.expect(!t.w.anyStays());
        try t.w.open(p);
        try testing.expect(p.frame.?.pinned);
        t.w.opened = false;
        for ([_]usize{ 0, 1 }, [_]bool{ false, true }) |i, lands| {
            t.w.drag = null;
            t.w.grab(t.pages[i].frame.?, .{ .x = 0, .y = 0 });
            t.w.dropped();
            try testing.expectEqual(lands, t.w.landed);
        }
    }

    test "a closed one is painted till it's gone, or comes back, and a removed one goes at once" {
        const Surface = @import("../surface/Surface.zig");
        const Over = struct {
            s: Surface,
            t: Test,
            painted: u32 = 0,

            fn step(o: *@This(), seconds: f32, opened: bool) u32 {
                o.painted = 0;
                o.s.begin(1000, 800, 1, seconds);
                defer o.s.end();
                o.s.ui.begin();
                _ = o.t.w.draw(&o.s.ui, .{ .x = 0, .y = 0, .w = 1000, .h = 800 }, opened);
                return o.painted;
            }

            fn page(ctx: *anyopaque, _: *Widgets, _: Rect) void {
                const o: *@This() = @ptrCast(@alignCast(ctx));
                o.painted += 1;
            }
        };
        var o: Over = .{ .s = try .init(testing.allocator, Surface.test_options), .t = try .init() };
        defer o.s.deinit();
        defer o.t.w.deinit();
        const w = &o.t.w;
        for (o.t.pages) |p| p.of.draw = .{ .ctx = &o, .func = Over.page };
        try testing.expectEqual(3, o.step(0.02, true));
        for (0..10) |_| _ = o.step(0.02, true);
        const p = o.t.pages[0];
        const f = p.frame.?;
        w.close(p);
        try testing.expect(p.frame == null and w.isSeen(p) and w.through(f));
        try testing.expectEqual(3, o.step(0.02, true));
        try w.open(p);
        try testing.expectEqual(f, p.frame.?);
        try testing.expect(!w.through(f) and f.comes.at < 1);
        w.close(p);
        for (0..12) |_| _ = o.step(0.02, true);
        try testing.expect(!w.isSeen(p));
        try testing.expectEqual(2, o.step(0.02, true));
        // As the bar closes
        try testing.expectEqual(2, o.step(0.02, false));
        try testing.expect(w.anyStays());
        for (0..12) |_| _ = o.step(0.02, false);
        try testing.expect(!w.anyStays());
        try testing.expectEqual(0, o.step(0.02, false));
        try testing.expectEqual(2, o.step(0.02, true));
        w.remove(o.t.pages[1]);
        try testing.expectEqual(1, o.step(0.02, true));
    }

    test "with the mouse: put in use, dragged, sized by its grip, and closed" {
        const Surface = @import("../surface/Surface.zig");
        const Over = struct {
            s: Surface,
            t: Test,

            opened: bool = true,

            fn at(o: *@This(), x: f32, y: f32, down: bool) void {
                o.s.mouse(.{ .x = x, .y = y });
                o.s.button(.left, down);
                for (0..3) |_| {
                    // Any glitch is over by the next
                    o.s.begin(1000, 800, 1, 0.2);
                    defer o.s.end();
                    o.s.ui.begin();
                    _ = o.t.w.draw(&o.s.ui, .{ .x = 0, .y = 0, .w = 1000, .h = 800 }, o.opened);
                }
            }

            fn nothing(_: *anyopaque, _: *Widgets, _: Rect) void {}
        };
        var o: Over = .{ .s = try .init(testing.allocator, Surface.test_options), .t = try .init() };
        defer o.s.deinit();
        defer o.t.w.deinit();
        for (o.t.pages) |p| p.of.draw = .{ .ctx = undefined, .func = Over.nothing };
        o.at(0, 0, false);
        o.at(200, 120, false);
        try testing.expect(!o.t.w.inUse(o.t.pages[0]));
        o.at(200, 120, true);
        try testing.expect(o.t.w.inUse(o.t.pages[0]));
        o.at(230, 170, true);
        o.at(230, 170, false);
        try o.t.expect(0, .{ 130, 150, 400, 300 });
        // Its bottom right corner
        o.at(520, 440, false);
        o.at(520, 440, true);
        o.at(570, 470, true);
        o.at(570, 470, false);
        try o.t.expect(0, .{ 130, 150, 450, 330 });
        // Pinned and the rest are closed, so it stays and the mouse goes through it
        const f = o.t.pages[0].frame.?;
        o.at(580 - 105, 170, true);
        o.at(580 - 105, 170, false);
        try testing.expect(f.pinned);
        o.opened = false;
        for ([_]Vec2f{ .{ .x = 500, .y = 170 }, .{ .x = 500, .y = 300 } }) |m| {
            o.at(m.x, m.y, false);
            try testing.expect(!o.s.io.WantCaptureMouse and !o.s.io.WantCaptureKeyboard);
            o.at(m.x, m.y, true);
            o.at(m.x, m.y, false);
            try testing.expectEqual(null, o.t.w.used);
        }
        o.opened = true;
        o.at(500, 170, false);
        try testing.expect(o.s.io.WantCaptureMouse);
        // The game gets the focus, so it's active while the mouse is on something of ours, unless it's back
        try o.t.w.open(o.t.pages[0]);
        for ([_]bool{ true, false }) |back_| {
            o.t.w.leave();
            o.at(500, 170, false);
            try testing.expect(o.t.w.inUse(o.t.pages[0]));
            if (back_) o.t.w.back();
            o.at(900, 700, false);
            try testing.expectEqual(back_, o.t.w.inUse(o.t.pages[0]));
        }
        // Not over any of them, so the game gets it
        o.at(900, 700, true);
        o.at(900, 700, false);
        try testing.expectEqual(null, o.t.w.used);
        o.at(580 - 20, 170, false);
        o.at(580 - 20, 170, true);
        o.at(580 - 20, 170, false);
        try testing.expectEqual(null, o.t.pages[0].frame);
    }
};

test {
    _ = tests;
}
