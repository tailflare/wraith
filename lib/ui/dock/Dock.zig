//! Docked pages: splits, tabs and windows outside it. Starts from a `Plan` until the player moves things. `painting.zig` draws it. One thread only.

const std = @import("std");
const c = @import("lib_imgui").c;
const Vec2f = @import("lib_math").Vec2f;
const Widgets = @import("../widgets/Widgets.zig");
const Rect = @import("../draw/paint.zig").Rect;
const Menu = @import("../widgets/Menu.zig");
const Tools = @import("../widgets/Tools.zig");
const painting = @import("painting.zig");
pub const Saved = @import("Saved.zig");

const Dock = @This();

/// Between two, where they're sized by.
pub const gap = 7;

/// Their tabs, with the lines over and under them.
pub const strip_h = 28;

/// The height of a floating window's title bar.
pub const bar_h = 30;

/// The least of a split's side there is.
const least = 60;

/// How wide pages beside others are once they're put away, with their names down it.
pub const rail_w = 26;

a: std.mem.Allocator,
root: ?*Node = null,

/// Floating windows, the last used at the end.
outs: std.ArrayList(*Out) = .empty,

outs_made: u32 = 0,

/// Null if floating windows aren't allowed.
outside: ?Outside = null,

/// The plan it was last set to, which says where opened pages go.
plan: ?*const Plan = null,

/// Null where its plans have no place for documents.
documents: ?Documents = null,

/// The one in use.
used: ?*Page = null,

/// It was just opened, so it needs the keyboard.
focusing: bool = false,

/// The last document used. New ones open beside it.
document: ?*Page = null,

/// Its window has the focus. The current page is only highlighted then, and gets the keyboard back when this returns.
active: bool = true,

was_active: bool = true,
drag: ?Drag = null,

/// Where the last right click was.
menu: Vec2f = .{},

/// As last placed.
all: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

pub const Draw = struct {
    ctx: *anyopaque,

    /// In `r` of the current window. `used` is whether it's the one in use.
    func: *const fn (ctx: *anyopaque, w: *Widgets, r: Rect, used: bool) void,
};

/// Its owner's, and in one place of a dock at most.
pub const Page = struct {
    /// What plans call it.
    id: []const u8,

    title: []const u8,
    draw: Draw,

    /// At the right of its tabs while it's shown, or in a row under them without the room.
    tools: ?Tools.Draw = null,

    /// Their width when last drawn.
    tools_w: f32 = 0,

    /// Its commands: keys while it's in use, and its right click menu.
    commands: ?Menu.Source = null,

    /// The count next to its title.
    count: ?usize = null,

    /// Before its title.
    icon: ?u21 = null,

    /// Set for documents, like files, which there can be many of and are made when opened.
    document: ?Document = null,

    /// The page it's a tab with, if no plan has it. Can be empty.
    beside: []const u8 = "",
};

pub const Document = struct {
    ctx: *anyopaque,

    /// The player is closing it. It stays until its owner calls `remove`, which can be now.
    closed: *const fn (ctx: *anyopaque, p: *Page) void,
};

/// What there is in the place for documents, besides them.
pub const Documents = struct {
    ctx: *anyopaque,

    /// Pages that can be opened.
    menu: *const fn (ctx: *anyopaque, m: *Menu) void,

    /// Shown while none is.
    empty: *const fn (ctx: *anyopaque, w: *Widgets, r: Rect) void,

    /// Over all of them in the dock, while its `high` isn't 0.
    top: ?Top = null,
};

pub const Top = struct {
    high: f32 = 0,
    draw: *const fn (ctx: *anyopaque, w: *Widgets, r: Rect) void,

    /// As last placed.
    at: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

/// Where pages go, by id. Missing ones are skipped. Must outlive the dock.
pub const Plan = union(enum) {
    tabs: []const []const u8,

    /// Where documents go, after these. It's there while it has none too. One at most.
    documents: []const []const u8,

    across: Pair,
    down: Pair,

    /// The first has `part` of it, from 0 to 1.
    pub const Pair = struct { part: f32, first: *const Plan, second: *const Plan };

    /// It says where the page called `id` is.
    pub fn has(p: *const Plan, id: []const u8) bool {
        return switch (p.*) {
            .documents, .tabs => |ids| for (ids) |one| {
                if (std.mem.eql(u8, one, id)) break true;
            } else false,
            .across, .down => |pair| pair.first.has(id) or pair.second.has(id),
        };
    }

    /// What it calls `page`, or the one it's beside.
    pub fn nameOf(p: *const Plan, page: *const Page) ?[]const u8 {
        if (p.has(page.id)) return page.id;
        return if (page.beside.len > 0 and p.has(page.beside)) page.beside else null;
    }

    /// It has a place for documents.
    pub fn hasDocuments(p: *const Plan) bool {
        return switch (p.*) {
            .documents => true,
            .tabs => false,
            .across, .down => |pair| pair.first.hasDocuments() or pair.second.hasDocuments(),
        };
    }
};

/// Pages in a floating window, which can be split and tabbed the same way. Has its own ImGui viewport.
pub const Out = struct {
    id: u32,
    root: *Node,

    /// Its window, counted as the dock is.
    at: Rect,

    /// As of its last frame, or 0.
    viewport: c.ImGuiID = 0,

    /// Its window hasn't appeared yet. It'll be active, as it was just opened or dropped there.
    appearing: bool = true,

    /// Where its pages are.
    fn inside(o: *const Out) Rect {
        const r: Rect = .{ .x = o.at.x, .y = o.at.y + bar_h, .w = o.at.w, .h = @max(o.at.h - bar_h, 0) };
        return r.inset(gap);
    }

    /// The page it's named for.
    pub fn page(o: *const Out) *Page {
        return leftmost(o.root).what.tabs.page().?;
    }
};

pub const Outside = struct {
    /// The dock's whole window. A page dropped outside it floats.
    window: Rect,

    ctx: *anyopaque,

    /// Paints a floating window's title bar, in `r`.
    bar: *const fn (ctx: *anyopaque, w: *Widgets, o: *Out, r: Rect) void,
};

pub const Axis = enum { across, down };

pub const Node = struct {
    over: ?*Node = null,
    at: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    what: union(enum) { tabs: Tabs, split: Split },

    pub const Tabs = struct {
        /// Empty only where documents go.
        pages: std.ArrayList(*Page) = .empty,

        picked: usize = 0,

        /// The last of these in the dock is there while it's empty.
        documents: bool = false,

        /// Only shows their names, down the side or as tabs, while there's something beside them.
        away: bool = false,

        pub fn page(t: *const Tabs) ?*Page {
            return if (t.pages.items.len > 0) t.pages.items[t.picked] else null;
        }
    };

    pub fn isAway(n: *const Node) bool {
        return n.what == .tabs and n.what.tabs.away and n.over != null;
    }

    /// Its neighbor, or null if it fills the dock.
    pub fn beside(n: *const Node) ?struct { axis: Axis, first: bool } {
        const s = &(n.over orelse return null).what.split;
        return .{ .axis = s.axis, .first = s.kids[0] == n };
    }

    pub const Split = struct {
        axis: Axis,
        part: f32,
        kids: [2]*Node,
    };

    /// Between its two.
    pub fn between(n: *const Node) Rect {
        const s = &n.what.split;
        const first = s.kids[0].at;
        return switch (s.axis) {
            .across => .{ .x = first.right(), .y = n.at.y, .w = gap, .h = n.at.h },
            .down => .{ .x = n.at.x, .y = first.bottom(), .w = n.at.w, .h = gap },
        };
    }
};

pub const Side = enum { middle, left, right, top, bottom };

/// What the mouse has.
pub const Drag = union(enum) {
    /// The divider of a split, held this far from its start.
    split: struct { node: *Node, hold: f32 },

    page: struct { page: *Page, to: ?To = null },

    pub const To = union(enum) {
        beside: struct { node: *Node, side: Side },

        /// The empty dock.
        empty,

        /// In a separate window, here.
        out: Rect,
    };
};

pub fn init(a: std.mem.Allocator) Dock {
    return .{ .a = a };
}

pub fn deinit(d: *Dock) void {
    d.clear();
    d.outs.deinit(d.a);
}

fn clear(d: *Dock) void {
    if (d.root) |n| d.free(n);
    d.root = null;
    for (d.outs.items) |o| {
        d.free(o.root);
        d.a.destroy(o);
    }
    d.outs.clearRetainingCapacity();
    d.used = null;
    d.document = null;
    d.drag = null;
}

fn free(d: *Dock, n: *Node) void {
    switch (n.what) {
        .tabs => |*t| t.pages.deinit(d.a),
        .split => |s| for (s.kids) |k| d.free(k),
    }
    d.a.destroy(n);
}

/// Arranges `pages` and the open documents as in `plan`.
pub fn set(d: *Dock, plan: *const Plan, pages: []const *Page) error{OutOfMemory}!void {
    try d.become(plan, try d.make(plan, pages));
    for (pages) |p| try d.add(p);
}

/// `root` in place of all there is but its documents.
fn become(d: *Dock, plan: ?*const Plan, root: ?*Node) error{OutOfMemory}!void {
    const last = d.document;
    if (if (root) |n| forDocuments(n) else null) |n| {
        errdefer d.free(root.?);
        const tabs = &n.what.tabs;
        if (d.root) |from| try d.gather(from, tabs);
        for (d.outs.items) |o| try d.gather(o.root, tabs);
        if (last) |p| tabs.picked = std.mem.findScalar(*Page, tabs.pages.items, p) orelse 0;
    }
    d.clear();
    d.root = root;
    d.plan = plan;
    d.document = last;
}

fn gather(d: *Dock, n: *const Node, to: *Node.Tabs) !void {
    switch (n.what) {
        .tabs => |t| for (t.pages.items) |p| if (p.document != null) try to.pages.append(d.a, p),
        .split => |s| for (s.kids) |k| try d.gather(k, to),
    }
}

/// Null if none of it's there.
fn make(d: *Dock, plan: *const Plan, pages: []const *Page) error{OutOfMemory}!?*Node {
    switch (plan.*) {
        .documents, .tabs => |ids| {
            var tabs: Node.Tabs = .{ .documents = plan.* == .documents };
            errdefer tabs.pages.deinit(d.a);
            for (ids) |id| for (pages) |p| if (std.mem.eql(u8, p.id, id)) try tabs.pages.append(d.a, p);
            if (tabs.pages.items.len == 0 and !tabs.documents) return null;
            return try d.node(.{ .what = .{ .tabs = tabs } });
        },
        .across, .down => |pair, axis| {
            const first = try d.make(pair.first, pages);
            errdefer if (first) |n| d.free(n);
            const second = try d.make(pair.second, pages);
            errdefer if (second) |n| d.free(n);
            return try d.join(if (axis == .across) .across else .down, pair.part, first orelse return second, second orelse return first);
        },
    }
}

fn node(d: *Dock, n: Node) !*Node {
    const out = try d.a.create(Node);
    out.* = n;
    return out;
}

fn join(d: *Dock, axis: Axis, part: f32, first: *Node, second: *Node) !*Node {
    const out = try d.node(.{ .what = .{ .split = .{ .axis = axis, .part = part, .kids = .{ first, second } } } });
    first.over = out;
    second.over = out;
    return out;
}

// As the player left it

/// Its layout, allocated with `a`. `pages` are all but documents, and their ids aren't copied.
pub fn save(d: *const Dock, a: std.mem.Allocator, pages: []const *Page) error{OutOfMemory}!Saved {
    var outs: std.ArrayList(Saved.Window) = .empty;
    var none = false;
    for (d.outs.items) |o| if (try saveIn(a, o.root, &none)) |root| try outs.append(a, .{ .at = o.at, .root = root });
    var closed: std.ArrayList([]const u8) = .empty;
    for (pages) |p| if (d.find(p) == null) try closed.append(a, p.id);
    // The first place for documents is all it has
    var documents = if (d.plan) |plan| plan.hasDocuments() else false;
    return .{ .root = if (d.root) |n| try saveIn(a, n, &documents) else null, .outs = outs.items, .closed = closed.items };
}

/// Null if it only has documents, unless `documents` has a place for them left, which it takes.
fn saveIn(a: std.mem.Allocator, n: *const Node, documents: *bool) error{OutOfMemory}!?Saved.Part {
    switch (n.what) {
        .tabs => |*t| {
            var ids: std.ArrayList([]const u8) = .empty;
            for (t.pages.items) |p| if (p.document == null) try ids.append(a, p.id);
            const holds = t.documents and documents.*;
            if (holds) documents.* = false;
            if (ids.items.len == 0 and !holds) return null;
            const shown = if (t.page()) |p| (if (p.document == null) p.id else null) else null;
            return .{ .tabs = .{ .ids = ids.items, .shown = shown, .documents = holds, .away = t.away } };
        },
        .split => |s| {
            const first = try saveIn(a, s.kids[0], documents);
            const second = try saveIn(a, s.kids[1], documents);
            const kids = try a.alloc(Saved.Part, 2);
            kids[0] = first orelse return second;
            kids[1] = second orelse return first;
            const pair: Saved.Pair = .{ .part = s.part, .first = &kids[0], .second = &kids[1] };
            return if (s.axis == .across) .{ .across = pair } else .{ .down = pair };
        },
    }
}

/// Arranges `pages` as in `saved`, and new ones and the open documents as in `plan`. With no plan, documents stay where they are.
pub fn restore(d: *Dock, saved: *const Saved, plan: ?*const Plan, pages: []const *Page) error{OutOfMemory}!void {
    if (plan == null and d.anyDocument() != null) {
        for (pages) |p| if (d.find(p) == null and !saved.closes(p.id)) try d.settle(p);
        return;
    }
    const root = if (saved.root) |*part| try d.remake(part, pages) else null;
    // It's from before the plan had a place for documents
    if (plan) |planned_| if (planned_.hasDocuments() and (root == null or forDocuments(root.?) == null)) {
        if (root) |n| d.free(n);
        return d.set(planned_, pages);
    };
    try d.become(plan, root);
    for (saved.outs) |*one| {
        const n = try d.remake(&one.root, pages) orelse continue;
        errdefer d.free(n);
        try d.addOut(n, one.at);
    }
    for (pages) |p| if (d.find(p) == null and !saved.closes(p.id)) {
        if (plan == null) try d.settle(p) else try d.add(p);
    };
}

/// Null if none of it's there.
fn remake(d: *Dock, part: *const Saved.Part, pages: []const *Page) error{OutOfMemory}!?*Node {
    switch (part.*) {
        .tabs => |of| {
            var tabs: Node.Tabs = .{ .documents = of.documents, .away = of.away };
            errdefer tabs.pages.deinit(d.a);
            for (of.ids) |id| for (pages) |p| if (std.mem.eql(u8, p.id, id)) {
                if (of.shown) |shown| if (std.mem.eql(u8, shown, id)) {
                    tabs.picked = tabs.pages.items.len;
                };
                try tabs.pages.append(d.a, p);
            };
            if (tabs.pages.items.len == 0 and !tabs.documents) return null;
            return try d.node(.{ .what = .{ .tabs = tabs } });
        },
        .across, .down => |pair, axis| {
            const first = try d.remake(pair.first, pages);
            errdefer if (first) |n| d.free(n);
            const second = try d.remake(pair.second, pages);
            errdefer if (second) |n| d.free(n);
            return try d.join(if (axis == .across) .across else .down, std.math.clamp(pair.part, 0, 1), first orelse return second, second orelse return first);
        },
    }
}

/// Changes as anything `save` gives does. Allocates nothing.
pub fn signature(d: *const Dock) u64 {
    var h: std.hash.Wyhash = .init(0);
    if (d.root) |n| sign(&h, n);
    for (d.outs.items) |o| {
        h.update(std.mem.asBytes(&o.at));
        sign(&h, o.root);
    }
    return h.final();
}

fn sign(h: *std.hash.Wyhash, n: *const Node) void {
    switch (n.what) {
        .tabs => |*t| {
            h.update(&.{ 0, @intFromBool(t.documents), @intFromBool(t.away) });
            const shown = t.page();
            for (t.pages.items) |p| if (p.document == null) {
                h.update(p.id);
                h.update(&.{@intFromBool(p == shown)});
            };
        },
        .split => |*s| {
            h.update(&.{ 1, @intFromBool(s.axis == .across) });
            h.update(std.mem.asBytes(&s.part));
            for (s.kids) |k| sign(h, k);
        },
    }
}

// Its current pages

/// Null if it isn't in the dock or floating.
pub fn find(d: *const Dock, p: *const Page) ?*Node {
    if (d.root) |n| if (within(n, p)) |found| return found;
    const o = d.outOf(p) orelse return null;
    return within(o.root, p);
}

/// Its floating window, or null if it's docked or not open.
pub fn outOf(d: *const Dock, p: *const Page) ?*Out {
    for (d.outs.items) |o| if (within(o.root, p) != null) return o;
    return null;
}

fn leftmost(n: *Node) *Node {
    return if (n.what == .tabs) n else leftmost(n.what.split.kids[0]);
}

fn within(n: *Node, p: *const Page) ?*Node {
    switch (n.what) {
        .tabs => |t| return if (std.mem.findScalar(*Page, t.pages.items, @constCast(p)) != null) n else null,
        .split => |s| return within(s.kids[0], p) orelse within(s.kids[1], p),
    }
}

/// It's the one shown where it is.
pub fn isShown(d: *const Dock, p: *const Page) bool {
    const n = d.find(p) orelse return false;
    return n.what.tabs.page() == p and !n.isAway();
}

pub fn use(d: *Dock, p: *Page) void {
    d.used = p;
    if (p.document != null) d.document = p;
}

/// Shows and focuses `p`. If it isn't docked, documents go beside the last used one, and other pages where the plan says or there's most room.
pub fn open(d: *Dock, p: *Page) error{OutOfMemory}!void {
    if (d.find(p) == null) {
        const with = if (p.document != null and d.document != null) d.find(d.document.?) else null;
        if (with) |n| try n.what.tabs.pages.append(d.a, p) else try d.settle(p);
    }
    const t = &d.find(p).?.what.tabs;
    t.picked = std.mem.findScalar(*Page, t.pages.items, p).?;
    t.away = false;
    d.focusing = true;
    d.use(p);
}

/// Adds it where the plan says, if it does, after the others there, or where there's most room if they've all gone.
pub fn add(d: *Dock, p: *Page) error{OutOfMemory}!void {
    const plan = d.plan orelse return;
    if (plan.nameOf(p) == null or d.find(p) != null) return;
    try d.settle(p);
}

/// Like `open`, but in its own window at `r` if it isn't open yet.
pub fn openOut(d: *Dock, p: *Page, r: Rect) error{OutOfMemory}!void {
    if (d.find(p) == null) try d.newOut(p, r);
    try d.open(p);
}

fn newOut(d: *Dock, p: *Page, r: Rect) !void {
    const n = try d.alone(p);
    errdefer d.free(n);
    try d.addOut(n, r);
}

/// `root` is its from here.
fn addOut(d: *Dock, root: *Node, r: Rect) !void {
    try d.outs.ensureUnusedCapacity(d.a, 1);
    const o = try d.a.create(Out);
    o.* = .{ .id = d.outs_made, .root = root, .at = r };
    d.outs_made += 1;
    d.outs.appendAssumeCapacity(o);
}

/// Gives the pages in outside windows to `to`, the dock now shown, and removes their contents from it. Both must use the same allocator.
pub fn handOver(d: *Dock, to: *Dock) error{OutOfMemory}!void {
    try to.outs.ensureUnusedCapacity(to.a, d.outs.items.len);
    d.drag = null;
    to.drag = null;
    to.outs_made = @max(to.outs_made, d.outs_made);
    for (d.outs.items) |o| to.leave(o.root);
    if (d.used) |p| if (d.outOf(p) != null) {
        to.used = p;
        d.used = null;
    };
    if (d.document) |p| if (d.outOf(p) != null) {
        to.document = p;
        d.document = null;
    };
    to.outs.appendSliceAssumeCapacity(d.outs.items);
    d.outs.clearRetainingCapacity();
}

/// Removes the pages in `n`, from another dock.
fn leave(d: *Dock, n: *const Node) void {
    switch (n.what) {
        .tabs => |t| for (t.pages.items) |p| if (d.find(p)) |at| d.take(at, p),
        .split => |s| for (s.kids) |k| d.leave(k),
    }
}

/// Moves every document to `to`, which must have a place for them.
pub fn giveDocuments(d: *Dock, to: *Dock) error{OutOfMemory}!void {
    d.drag = null;
    while (d.anyDocument()) |p| {
        try to.settle(p);
        d.take(d.find(p).?, p);
    }
}

fn anyDocument(d: *const Dock) ?*Page {
    if (d.root) |n| if (documentIn(n)) |p| return p;
    for (d.outs.items) |o| if (documentIn(o.root)) |p| return p;
    return null;
}

fn documentIn(n: *const Node) ?*Page {
    switch (n.what) {
        .tabs => |t| for (t.pages.items) |p| if (p.document != null) return p,
        .split => |s| for (s.kids) |k| if (documentIn(k)) |p| return p,
    }
    return null;
}

/// Puts it in its place in the dock.
fn settle(d: *Dock, p: *Page) !void {
    const root = d.root orelse {
        d.root = try d.alone(p);
        return;
    };
    if (p.document == null) {
        if (d.plan) |plan| if (plan.nameOf(p)) |name| {
            if (try d.planned(root, plan, p, name) == .there) return;
        };
    }
    const last = if (d.document) |x| within(root, x) else null;
    const n = (if (p.document != null) last orelse forDocuments(root) else null) orelse widestPanels(root) orelse widest(root);
    const tabs = &n.what.tabs;
    try tabs.pages.append(d.a, p);
    tabs.picked = tabs.pages.items.len - 1;
    tabs.away = false;
}

/// Puts it with its neighbors in the plan, or splits it from what the plan has beside it.
fn planned(d: *Dock, root: *Node, plan: *const Plan, p: *Page, name: []const u8) error{OutOfMemory}!enum { elsewhere, nowhere, there } {
    switch (plan.*) {
        .documents, .tabs => |ids| {
            for (ids) |id| {
                if (std.mem.eql(u8, id, name)) break;
            } else return .elsewhere;
            const n = leftmostOf(root, plan) orelse return .nowhere;
            try n.what.tabs.pages.append(d.a, p);
            return .there;
        },
        .across, .down => |pair, axis| {
            for ([_]*const Plan{ pair.first, pair.second }, 0..) |one, i| switch (try d.planned(root, one, p, name)) {
                .elsewhere => {},
                .there => return .there,
                .nowhere => {
                    const by = holding(root, if (i == 0) pair.second else pair.first) orelse return .nowhere;
                    const made = try d.alone(p);
                    errdefer d.free(made);
                    try d.split(by, made, if (axis == .across) .across else .down, pair.part, i == 0);
                    return .there;
                },
            };
            return .elsewhere;
        },
    }
}

/// Puts `made` beside `by`, in the space `by` had.
fn split(d: *Dock, by: *Node, made: *Node, axis: Axis, part: f32, first: bool) !void {
    const n = try d.node(.{ .what = .{ .split = .{ .axis = axis, .part = part, .kids = if (first) .{ made, by } else .{ by, made } } } });
    d.put(by, n);
    by.over = n;
    made.over = n;
}

/// The least of it that has all there is of `plan`.
fn holding(n: *Node, plan: *const Plan) ?*Node {
    switch (n.what) {
        .tabs => |*t| return if (isOf(t, plan)) n else null,
        .split => |s| {
            const a, const b = .{ holding(s.kids[0], plan), holding(s.kids[1], plan) };
            return if (a != null and b != null) n else a orelse b;
        },
    }
}

fn leftmostOf(n: *Node, plan: *const Plan) ?*Node {
    return switch (n.what) {
        .tabs => |*t| if (isOf(t, plan)) n else null,
        .split => |s| leftmostOf(s.kids[0], plan) orelse leftmostOf(s.kids[1], plan),
    };
}

/// Whether it has one of the pages in `plan`.
fn isOf(t: *const Node.Tabs, plan: *const Plan) bool {
    switch (plan.*) {
        .documents => return t.documents,
        .tabs => |ids| {
            for (ids) |id| for (t.pages.items) |p| if (std.mem.eql(u8, p.id, id)) return true;
            return false;
        },
        .across, .down => |pair| return isOf(t, pair.first) or isOf(t, pair.second),
    }
}

/// The first place in `n` for documents.
fn forDocuments(n: *Node) ?*Node {
    return switch (n.what) {
        .tabs => |t| if (t.documents) n else null,
        .split => |s| forDocuments(s.kids[0]) orelse forDocuments(s.kids[1]),
    };
}

/// It's the only place in the dock for documents, so it stays.
fn isLast(d: *const Dock, n: *const Node) bool {
    const root = d.root orelse return false;
    return n.what.tabs.documents and forDocuments(root) == n and count(root) == 1;
}

/// How many places for documents there are in `n`.
fn count(n: *const Node) usize {
    return switch (n.what) {
        .tabs => |t| if (t.documents) 1 else 0,
        .split => |s| count(s.kids[0]) + count(s.kids[1]),
    };
}

fn alone(d: *Dock, p: *Page) !*Node {
    var tabs: Node.Tabs = .{ .documents = p.document != null };
    errdefer tabs.pages.deinit(d.a);
    try tabs.pages.append(d.a, p);
    return d.node(.{ .what = .{ .tabs = tabs } });
}

fn widest(n: *Node) *Node {
    if (n.what == .tabs) return n;
    const a, const b = .{ widest(n.what.split.kids[0]), widest(n.what.split.kids[1]) };
    return if (b.at.w * b.at.h > a.at.w * a.at.h) b else a;
}

/// The widest that isn't where documents go.
fn widestPanels(n: *Node) ?*Node {
    if (n.what == .tabs) return if (n.what.tabs.documents) null else n;
    const a = widestPanels(n.what.split.kids[0]) orelse return widestPanels(n.what.split.kids[1]);
    const b = widestPanels(n.what.split.kids[1]) orelse return a;
    return if (b.at.w * b.at.h > a.at.w * a.at.h) b else a;
}

/// Closes it like the player does. A document's owner is asked, and may not remove it.
pub fn close(d: *Dock, p: *Page) void {
    if (d.find(p) == null) return;
    if (p.document) |of| of.closed(of.ctx, p) else d.remove(p);
}

/// Its tabs go with their last, unless they're where documents go.
pub fn remove(d: *Dock, p: *Page) void {
    const n = d.find(p) orelse return;
    if (d.drag != null) d.drag = null;
    d.take(n, p);
}

/// Closes everything with `p` except `p`.
pub fn closeOthers(d: *Dock, p: *Page) void {
    const n = d.find(p) orelse return;
    var i: usize = 0;
    while (i < n.what.tabs.pages.items.len) {
        const other = n.what.tabs.pages.items[i];
        if (other != p) d.close(other);
        if (i < n.what.tabs.pages.items.len and n.what.tabs.pages.items[i] == other) i += 1;
    }
    d.use(p);
}

/// Only their names are left, or all of them's back.
pub fn setAway(d: *Dock, n: *Node, away: bool) void {
    const t = &n.what.tabs;
    t.away = away and n.over != null and !t.documents;
    if (!away) d.use(t.page() orelse return) else if (d.used) |p| if (within(n, p) != null) {
        d.used = null;
    };
}

fn take(d: *Dock, n: *Node, p: *Page) void {
    const t = &n.what.tabs;
    const i = std.mem.findScalar(*Page, t.pages.items, p).?;
    _ = t.pages.orderedRemove(i);
    if (t.picked > i or t.picked == t.pages.items.len) t.picked -|= 1;
    if (d.document == p) d.document = if (t.page()) |next| (if (next.document != null) next else null) else null;
    if (d.used == p) d.used = t.page();
    if (t.pages.items.len == 0 and !d.isLast(n)) d.drop(n);
}

/// What it was split from has its room.
fn drop(d: *Dock, n: *Node) void {
    if (n.over) |over| {
        const kids = over.what.split.kids;
        d.put(over, if (kids[0] == n) kids[1] else kids[0]);
        d.a.destroy(over);
    } else if (d.root == n) {
        d.root = null;
    } else for (d.outs.items, 0..) |o, i| if (o.root == n) {
        _ = d.outs.orderedRemove(i);
        d.a.destroy(o);
        break;
    };
    n.what.tabs.pages.deinit(d.a);
    d.a.destroy(n);
}

/// `n` where `was` is.
fn put(d: *Dock, was: *Node, n: *Node) void {
    n.over = was.over;
    const over = was.over orelse {
        if (d.root == was) d.root = n else for (d.outs.items) |o| if (o.root == was) {
            o.root = n;
        };
        return;
    };
    for (&over.what.split.kids) |*k| if (k.* == was) {
        k.* = n;
    };
}

// Where they are

/// Lays it out in `all`.
pub fn place(d: *Dock, all: Rect) void {
    d.all = all;
    if (d.root) |n| {
        placeIn(n, all);
        d.placeTop(n);
    }
    for (d.outs.items) |o| placeIn(o.root, o.inside());
}

/// Goes above the smallest part of `root` with every document in it, which gets that much shorter.
fn placeTop(d: *Dock, root: *Node) void {
    const top = if (d.documents) |*of| (if (of.top) |*t| t else return) else return;
    top.at = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const all = count(root);
    if (top.high == 0 or all == 0) return;
    var n = root;
    while (n.what == .split) n = for (n.what.split.kids) |k| {
        if (count(k) == all) break k;
    } else break;
    var r = n.at;
    top.at = .{ .x = r.x, .y = r.y, .w = r.w, .h = @min(top.high, r.h) };
    r.y += top.high + gap;
    r.h = @max(r.h - top.high - gap, 0);
    placeIn(n, r);
}

/// The system or the player put the window `viewport` somewhere else.
pub fn moved(d: *Dock, viewport: c.ImGuiID, r: Rect) void {
    const o = d.outIn(viewport) orelse return;
    o.at = r;
}

/// All the pages in the window `viewport`, as the system asks.
pub fn closeIn(d: *Dock, viewport: c.ImGuiID) void {
    // Documents can stay
    var stay: usize = 0;
    while (d.outIn(viewport)) |o| {
        var i = stay;
        const p = nth(o.root, &i) orelse return;
        d.close(p);
        if (d.find(p) != null) stay += 1;
    }
}

/// The page at index `i` in `n`, or reduces `i` by its count if it isn't there.
fn nth(n: *const Node, i: *usize) ?*Page {
    switch (n.what) {
        .tabs => |t| {
            if (i.* < t.pages.items.len) return t.pages.items[i.*];
            i.* -= t.pages.items.len;
            return null;
        },
        .split => |s| return nth(s.kids[0], i) orelse nth(s.kids[1], i),
    }
}

fn outIn(d: *const Dock, viewport: c.ImGuiID) ?*Out {
    for (d.outs.items) |o| if (o.viewport == viewport) return o;
    return null;
}

/// The dock's window moved or its scale changed. Outside windows stay in place on screen, which is now `times` their old position plus `by`.
pub fn rebase(d: *Dock, times: Vec2f, by: Vec2f) void {
    for (d.outs.items) |o| o.at = .{
        .x = @round(o.at.x * times.x + by.x),
        .y = @round(o.at.y * times.y + by.y),
        .w = @round(o.at.w * times.x),
        .h = @round(o.at.h * times.y),
    };
}

fn placeIn(n: *Node, r: Rect) void {
    n.at = r;
    const s = if (n.what == .split) &n.what.split else return;
    var a = r;
    var b = r;
    const room, const away: f32 = if (s.axis == .across) .{ r.w, rail_w } else .{ r.h, strip_h };
    const first = if (s.kids[0].isAway()) @min(away, room) else if (s.kids[1].isAway()) @max(room - gap - away, 0) else share(room, s.part);
    switch (s.axis) {
        .across => {
            a.w = first;
            b.x = a.right() + gap;
            b.w = @max(r.right() - b.x, 0);
        },
        .down => {
            a.h = first;
            b.y = a.bottom() + gap;
            b.h = @max(r.bottom() - b.y, 0);
        },
    }
    placeIn(s.kids[0], a);
    placeIn(s.kids[1], b);
}

/// The first part's size, in whole units, leaving some for both if there's space.
fn share(room: f32, part: f32) f32 {
    const both = @max(room - gap, 0);
    return @round(if (both < 2 * least) both / 2 else std.math.clamp(both * part, least, both - least));
}

// Dragging

pub fn grabSplit(d: *Dock, n: *Node, mouse: Vec2f) void {
    const r = n.between();
    d.drag = .{ .split = .{ .node = n, .hold = if (n.what.split.axis == .across) mouse.x - r.x else mouse.y - r.y } };
}

pub fn grab(d: *Dock, p: *Page) void {
    d.drag = .{ .page = .{ .page = p } };
}

/// Moves what's being dragged with the mouse.
pub fn dragged(d: *Dock, mouse: Vec2f) void {
    switch (if (d.drag) |*x| x.* else return) {
        .split => |x| {
            const r = x.node.at;
            const s = &x.node.what.split;
            const at, const room = if (s.axis == .across) .{ mouse.x - x.hold - r.x, r.w - gap } else .{ mouse.y - x.hold - r.y, r.h - gap };
            if (room > 2 * least) s.part = std.math.clamp(at, least, room - least) / room;
        },
        .page => |x| d.drag.?.page.to = d.under(x.page, mouse),
    }
}

/// Where a dropped page would go: into tabs, beside them near an edge, or outside if it's over no dock window. Null if nothing would change.
fn under(d: *const Dock, p: *Page, mouse: Vec2f) ?Drag.To {
    var i = d.outs.items.len;
    while (i > 0) {
        i -= 1;
        const o = d.outs.items[i];
        if (o.at.has(mouse)) return d.beside(p, o.root, mouse);
    }
    if (d.root) |n| {
        if (d.beside(p, n, mouse)) |to| return to;
    } else if (d.all.has(mouse)) return .empty;
    const x = d.outside orelse return null;
    if (x.window.has(mouse)) return null;
    // Held by its tab
    const r = d.outAt(p);
    return .{ .out = .{ .x = @round(mouse.x - 40), .y = @round(mouse.y - bar_h - gap - strip_h / 2), .w = r.w, .h = r.h } };
}

/// The window it would get, at its current size, or the one it has.
fn outAt(d: *const Dock, p: *const Page) Rect {
    const n = d.find(p).?;
    if (d.outOf(p)) |o| if (o.root == n and isAlone(n, p)) return o.at;
    return .{ .x = n.at.x + 40, .y = n.at.y + 40, .w = @round(@max(n.at.w, 320)), .h = @round(@max(n.at.h, 200)) + bar_h };
}

pub fn isAlone(n: *const Node, p: *const Page) bool {
    return n.what == .tabs and n.what.tabs.pages.items.len == 1 and n.what.tabs.pages.items[0] == p;
}

fn beside(d: *const Dock, p: *Page, root: *Node, mouse: Vec2f) ?Drag.To {
    const n = underIn(root, mouse) orelse return null;
    const r = n.at;
    const body_h = @max(r.h - strip_h, 1);
    const x, const y = .{ (mouse.x - r.x) / r.w, (mouse.y - r.y - strip_h) / body_h };
    const side: Side = if (y < 0 or n.isAway() or n.what.tabs.pages.items.len == 0) .middle else near: {
        const all = [_]struct { Side, f32 }{ .{ .left, x }, .{ .right, 1 - x }, .{ .top, y }, .{ .bottom, 1 - y } };
        var best = all[0];
        for (all[1..]) |one| if (one[1] < best[1]) {
            best = one;
        };
        break :near if (best[1] < 0.25) best[0] else .middle;
    };
    if (isAlone(n, p) or (side == .middle and d.find(p) == n)) return null;
    return .{ .beside = .{ .node = n, .side = side } };
}

fn underIn(n: *Node, mouse: Vec2f) ?*Node {
    if (!n.at.has(mouse)) return null;
    return switch (n.what) {
        .tabs => n,
        .split => |s| underIn(s.kids[0], mouse) orelse underIn(s.kids[1], mouse),
    };
}

/// Where it would go if it were dropped.
pub fn landing(d: *const Dock, to: Drag.To) Rect {
    const at = switch (to) {
        .beside => |x| x,
        .empty => return d.all,
        .out => |r| return r,
    };
    const r = at.node.at;
    const half: Rect = .{ .x = r.x, .y = r.y, .w = @round(r.w / 2), .h = @round(r.h / 2) };
    return switch (at.side) {
        .middle => r,
        .left => .{ .x = r.x, .y = r.y, .w = half.w, .h = r.h },
        .right => .{ .x = r.x + half.w, .y = r.y, .w = r.w - half.w, .h = r.h },
        .top => .{ .x = r.x, .y = r.y, .w = r.w, .h = half.h },
        .bottom => .{ .x = r.x, .y = r.y + half.h, .w = r.w, .h = r.h - half.h },
    };
}

/// The mouse was released.
pub fn dropped(d: *Dock) void {
    const held = d.drag orelse return;
    d.drag = null;
    if (held != .page) return;
    const to = held.page.to orelse return;
    d.move(held.page.page, to) catch {};
}

/// Moves it to its own window.
pub fn takeOut(d: *Dock, p: *Page) void {
    d.move(p, .{ .out = d.outAt(p) }) catch {};
}

/// Puts it back in the dock, where it would open.
pub fn putIn(d: *Dock, p: *Page) void {
    const from = d.find(p) orelse return;
    d.settle(p) catch return;
    d.take(from, p);
    d.use(p);
}

/// Splits it from the others it's with.
pub fn splitOff(d: *Dock, p: *Page, side: Side) void {
    const n = d.find(p) orelse return;
    if (!isAlone(n, p)) d.move(p, .{ .beside = .{ .node = n, .side = side } }) catch {};
}

/// Allocates everything before anything changes.
fn move(d: *Dock, p: *Page, to: Drag.To) !void {
    const from = d.find(p).?;
    switch (to) {
        .beside => |x| if (x.side == .middle) {
            const tabs = &x.node.what.tabs;
            try tabs.pages.append(d.a, p);
            tabs.picked = tabs.pages.items.len - 1;
            tabs.away = false;
        } else {
            const made = try d.alone(p);
            errdefer d.free(made);
            try d.split(x.node, made, if (x.side == .left or x.side == .right) .across else .down, 0.5, x.side == .left or x.side == .top);
        },
        .empty => d.root = try d.alone(p),
        .out => |r| {
            // Move the window it's already in
            if (d.outOf(p)) |o| if (isAlone(o.root, p)) {
                o.at = r;
                return;
            };
            try d.newOut(p, r);
        },
    }
    d.take(from, p);
    d.use(p);
}

/// In front of the others that are out.
pub fn raise(d: *Dock, o: *Out) void {
    const i = std.mem.findScalar(*Out, d.outs.items, o) orelse return;
    _ = d.outs.orderedRemove(i);
    d.outs.appendAssumeCapacity(o);
}

/// In a frame of `w`'s, in the current window.
pub fn draw(d: *Dock, w: *Widgets, all: Rect) void {
    d.place(all);
    painting.draw(d, w);
}

const tests = struct {
    const testing = std.testing;

    const Test = struct {
        d: Dock,
        pages: [4]Page,

        const plan: Plan = .{ .across = .{ .part = 0.25, .first = &.{ .tabs = &.{"a"} }, .second = &.{ .down = .{ .part = 0.5, .first = &.{ .tabs = &.{ "b", "gone", "c" } }, .second = &.{ .tabs = &.{"gone"} } } } } };

        fn open(t: *Test) !void {
            t.d = .init(testing.allocator);
            for (&t.pages, [_][]const u8{ "a", "b", "c", "d" }) |*p, id| p.* = .{ .id = id, .title = id, .draw = undefined };
            try t.d.set(&plan, &.{ &t.pages[0], &t.pages[1], &t.pages[2], &t.pages[3] });
            t.d.place(.{ .x = 0, .y = 0, .w = 1007, .h = 600 });
        }

        fn expect(t: *Test, i: usize, r: [4]f32) !void {
            t.d.place(t.d.all);
            const found = t.d.find(&t.pages[i]).?.at;
            try testing.expectEqual(r, [4]f32{ found.x, found.y, found.w, found.h });
        }

        fn drag(t: *Test, i: usize, to: Vec2f) void {
            t.d.grab(&t.pages[i]);
            t.d.dragged(to);
            t.d.dropped();
        }
    };

    test "as planned, less what isn't there" {
        var t: Test = undefined;
        try t.open();
        defer t.d.deinit();
        try t.expect(0, .{ 0, 0, 250, 600 });
        // Nothing's under it, so it has the room
        try t.expect(1, .{ 257, 0, 750, 600 });
        try testing.expect(t.d.isShown(&t.pages[1]) and !t.d.isShown(&t.pages[2]));
        try testing.expectEqual(null, t.d.find(&t.pages[3]));
    }

    test "opened with the one in use, and closed till none's left" {
        var t: Test = undefined;
        try t.open();
        defer t.d.deinit();
        // In the biggest space, as none is in use
        try t.d.open(&t.pages[3]);
        try testing.expectEqual(t.d.find(&t.pages[1]), t.d.find(&t.pages[3]));
        t.d.close(&t.pages[0]);
        try t.expect(3, .{ 0, 0, 1007, 600 });
        try t.d.open(&t.pages[2]);
        t.d.close(&t.pages[2]);
        try testing.expect(t.d.used != null and t.d.used != &t.pages[2]);
        for ([_]usize{ 1, 3 }) |i| t.d.close(&t.pages[i]);
        try testing.expect(t.d.root == null and t.d.used == null);
        try t.d.open(&t.pages[0]);
        try t.expect(0, .{ 0, 0, 1007, 600 });
    }

    const Docs = struct {
        d: Dock,
        pages: [6]Page,
        closed: usize = 0,

        /// The active one that isn't floating, as that's being closed.
        asks: ?*Page = null,

        const ids = [_][]const u8{ "side", "other", "low", "one", "two", "three" };
        const plan: Plan = .{ .across = .{ .part = 0.25, .first = &.{ .tabs = &.{ "side", "other" } }, .second = &.{ .down = .{ .part = 0.5, .first = &.{ .documents = &.{} }, .second = &.{ .tabs = &.{"low"} } } } } };

        fn open(t: *Docs) !void {
            t.* = .{ .d = .init(testing.allocator), .pages = undefined };
            for (&t.pages, ids, 0..) |*p, id, i| p.* = .{ .id = id, .title = id, .draw = undefined, .document = if (i >= 3) .{ .ctx = t, .closed = shut } else null };
            try t.put();
        }

        fn put(t: *Docs) !void {
            try t.d.set(&plan, &.{ &t.pages[0], &t.pages[1], &t.pages[2] });
            t.d.place(.{ .x = 0, .y = 0, .w = 1007, .h = 607 });
        }

        fn shut(ctx: *anyopaque, p: *Page) void {
            const t: *Docs = @ptrCast(@alignCast(ctx));
            t.closed += 1;
            if (p != t.asks) t.d.remove(p);
        }

        fn at(t: *Docs, i: usize) [4]f32 {
            t.d.place(t.d.all);
            const r = t.d.find(&t.pages[i]).?.at;
            return .{ r.x, r.y, r.w, r.h };
        }
    };

    test "documents go in their place, which is there with none, and their owner's told as they close" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        try testing.expectEqual([4]f32{ 257, 307, 750, 300 }, t.at(2));
        try t.d.open(&t.pages[0]);
        for (3..6) |i| try t.d.open(&t.pages[i]);
        for (3..6) |i| try testing.expectEqual([4]f32{ 257, 0, 750, 300 }, t.at(i));
        // With the last in use, wherever that is, though a panel's in use since
        t.d.splitOff(&t.pages[4], .right);
        t.d.close(&t.pages[5]);
        try t.d.open(&t.pages[4]);
        try t.d.open(&t.pages[0]);
        try t.d.open(&t.pages[5]);
        try testing.expectEqual([4]f32{ 636, 0, 371, 300 }, t.at(5));
        // Only the last place for them stays
        for ([_]usize{ 4, 5 }) |i| t.d.close(&t.pages[i]);
        try testing.expectEqual([4]f32{ 257, 0, 750, 300 }, t.at(3));
        t.d.close(&t.pages[3]);
        try testing.expectEqual(4, t.closed);
        try testing.expectEqual([4]f32{ 257, 307, 750, 300 }, t.at(2));
        try testing.expectEqual(null, t.d.document);
        try t.d.open(&t.pages[3]);
        try testing.expectEqual([4]f32{ 257, 0, 750, 300 }, t.at(3));
    }

    test "a document whose owner doesn't have it out stays, as the others go" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        for (3..6) |i| try t.d.open(&t.pages[i]);
        t.asks = &t.pages[4];
        t.d.closeOthers(&t.pages[5]);
        try testing.expectEqual(2, t.closed);
        try testing.expect(t.d.find(&t.pages[3]) == null and t.d.find(&t.pages[4]) != null and t.d.isShown(&t.pages[5]));
        t.d.takeOut(&t.pages[4]);
        t.d.outs.items[0].viewport = 7;
        t.d.closeIn(7);
        try testing.expectEqual(3, t.closed);
        try testing.expect(t.d.outOf(&t.pages[4]) != null);
    }

    test "one that's there only later goes where it's planned, behind what's shown" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        try t.d.set(&Docs.plan, &.{&t.pages[0]});
        t.d.place(.{ .x = 0, .y = 0, .w = 1007, .h = 607 });
        try t.d.add(&t.pages[1]);
        try testing.expectEqual(t.d.find(&t.pages[0]), t.d.find(&t.pages[1]));
        try testing.expect(t.d.isShown(&t.pages[0]));
        try t.d.add(&t.pages[2]);
        try testing.expectEqual([4]f32{ 257, 307, 750, 300 }, t.at(2));
        var more: Page = .{ .id = "more", .title = "more", .draw = undefined };
        try t.d.add(&more);
        try testing.expectEqual(null, t.d.find(&more));
    }

    test "what's over the documents is over all of them, wherever they're split" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        t.d.documents = .{ .ctx = &t, .menu = undefined, .empty = undefined, .top = .{ .high = 33, .draw = undefined } };
        for (3..6) |i| try t.d.open(&t.pages[i]);
        try testing.expectEqual([4]f32{ 257, 40, 750, 260 }, t.at(3));
        t.d.splitOff(&t.pages[4], .right);
        try testing.expectEqual([4]f32{ 636, 40, 371, 260 }, t.at(4));
        try testing.expectEqual(Rect{ .x = 257, .y = 0, .w = 750, .h = 33 }, t.d.documents.?.top.?.at);
        // Nothing under them changed
        try testing.expectEqual([4]f32{ 257, 307, 750, 300 }, t.at(2));
        t.d.documents.?.top.?.high = 0;
        try testing.expectEqual([4]f32{ 257, 0, 372, 300 }, t.at(3));
    }

    test "documents are still open as the panels are put back, wherever they were" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        for (3..6) |i| try t.d.open(&t.pages[i]);
        t.d.takeOut(&t.pages[3]);
        t.d.splitOff(&t.pages[5], .bottom);
        t.d.use(&t.pages[4]);
        try t.put();
        for (3..6) |i| try testing.expectEqual([4]f32{ 257, 0, 750, 300 }, t.at(i));
        try testing.expect(t.d.isShown(&t.pages[4]));
        try testing.expectEqual(0, t.closed);
    }

    test "what's out goes with whoever's shown, and isn't in both" {
        var work: Docs = undefined;
        try work.open();
        defer work.d.deinit();
        var other: Dock = .init(testing.allocator);
        defer other.deinit();
        const p = &work.pages;
        const tabs: Plan = .{ .across = .{ .part = 0.5, .first = &.{ .tabs = &.{"low"} }, .second = &.{ .tabs = &.{"other"} } } };
        try other.set(&tabs, &.{ &p[1], &p[2] });
        other.place(work.d.all);
        try work.d.open(&p[3]);
        try work.d.open(&p[4]);
        work.d.takeOut(&p[3]);
        work.d.takeOut(&p[2]);
        const id = work.d.outOf(&p[2]).?.id;
        try work.d.handOver(&other);
        try testing.expectEqual(0, work.d.outs.items.len);
        try testing.expectEqual(id, other.outOf(&p[2]).?.id);
        try testing.expect(other.used == &p[2] and work.d.find(&p[2]) == null);
        // It was docked here too
        try testing.expect(within(other.root.?, &p[2]) == null);
        try testing.expect(other.outOf(&p[3]) != null);
        // So another's window is never mistaken for one of these
        other.takeOut(&p[1]);
        try testing.expect(other.outOf(&p[1]).?.id > id);
        // As the panels here are put back
        try other.giveDocuments(&work.d);
        try other.set(&tabs, &.{ &p[1], &p[2] });
        try testing.expect(other.find(&p[3]) == null and work.d.find(&p[3]) != null);
        try testing.expectEqual(0, work.closed);
    }

    test "one that's nowhere opens out, and one that no plan has goes with panels" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        var more: Page = .{ .id = "more", .title = "more", .draw = undefined };
        const r: Rect = .{ .x = 50, .y = 60, .w = 400, .h = 300 };
        try t.d.openOut(&more, r);
        try testing.expectEqual(r, t.d.outOf(&more).?.at);
        try t.d.openOut(&more, .{ .x = 0, .y = 0, .w = 1, .h = 1 });
        try testing.expectEqual(1, t.d.outs.items.len);
        t.d.close(&more);
        try t.d.open(&more);
        try testing.expectEqual(t.d.find(&t.pages[2]), t.d.find(&more));
    }

    test "one no plan has is with the one it's beside" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        var more: Page = .{ .id = "more", .title = "more", .draw = undefined, .beside = "side" };
        try testing.expect(Docs.plan.nameOf(&more) != null);
        try t.d.add(&more);
        try testing.expectEqual(t.d.find(&t.pages[0]), t.d.find(&more));
        try testing.expect(t.d.isShown(&t.pages[0]) and !t.d.isShown(&more));
        try t.d.set(&Docs.plan, &.{ &more, &t.pages[0], &t.pages[2] });
        try testing.expectEqual(t.d.find(&t.pages[0]), t.d.find(&more));
        // With nothing there
        t.d.close(&t.pages[0]);
        t.d.close(&more);
        try t.d.open(&more);
        try testing.expect(t.d.find(&more) != null and t.d.find(&more) != t.d.find(&t.pages[2]));
    }

    test "a panel that was closed opens where it's planned" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        // With the other there
        t.d.close(&t.pages[0]);
        try t.d.open(&t.pages[0]);
        try testing.expectEqual(t.d.find(&t.pages[1]), t.d.find(&t.pages[0]));
        // With nothing there
        for ([_]usize{ 0, 1, 2 }) |i| t.d.close(&t.pages[i]);
        try t.d.open(&t.pages[2]);
        try testing.expectEqual([4]f32{ 0, 307, 1007, 300 }, t.at(2));
        try t.d.open(&t.pages[1]);
        try testing.expectEqual([4]f32{ 0, 0, 250, 607 }, t.at(1));
        try testing.expectEqual([4]f32{ 257, 307, 750, 300 }, t.at(2));
        t.d.takeOut(&t.pages[1]);
        t.d.putIn(&t.pages[1]);
        try testing.expectEqual([4]f32{ 0, 0, 250, 607 }, t.at(1));
    }

    test "put away, panels leave their names, till one's opened" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        const side = t.d.find(&t.pages[0]).?;
        const low = t.d.find(&t.pages[2]).?;
        t.d.setAway(side, true);
        t.d.setAway(low, true);
        try testing.expectEqual([4]f32{ 0, 0, rail_w, 607 }, t.at(0));
        try testing.expectEqual([4]f32{ rail_w + gap, 607 - strip_h, 1007 - rail_w - gap, strip_h }, t.at(2));
        try testing.expect(!t.d.isShown(&t.pages[0]));
        try t.d.open(&t.pages[1]);
        try testing.expect(t.d.isShown(&t.pages[1]));
        try testing.expectEqual([4]f32{ 0, 0, 250, 607 }, t.at(1));
        // The documents' place can't be collapsed, or the only one
        const place_ = forDocuments(t.d.root.?).?;
        t.d.setAway(place_, true);
        try testing.expect(!place_.isAway());
    }

    test "sized by what's between them" {
        var t: Test = undefined;
        try t.open();
        defer t.d.deinit();
        t.d.grabSplit(t.d.root.?, .{ .x = 252, .y = 300 });
        t.d.dragged(.{ .x = 402, .y = 300 });
        try t.expect(0, .{ 0, 0, 400, 600 });
        t.d.dragged(.{ .x = -50, .y = 300 });
        t.d.dropped();
        try t.expect(0, .{ 0, 0, least, 600 });
    }

    test "a page dragged beside others, and with them" {
        var t: Test = undefined;
        try t.open();
        defer t.d.deinit();
        // Where it is already
        t.drag(0, .{ .x = 100, .y = 300 });
        t.drag(1, .{ .x = 600, .y = 300 });
        try t.expect(1, .{ 257, 0, 750, 600 });
        // Under the one it was with
        t.drag(2, .{ .x = 600, .y = 590 });
        try t.expect(1, .{ 257, 0, 750, 297 });
        try t.expect(2, .{ 257, 304, 750, 296 });
        try testing.expectEqual(&t.pages[2], t.d.used.?);
        // Remove places it left empty
        t.drag(2, .{ .x = 100, .y = 10 });
        try t.expect(1, .{ 257, 0, 750, 600 });
        try testing.expectEqual(t.d.find(&t.pages[0]), t.d.find(&t.pages[2]));
        try testing.expect(t.d.isShown(&t.pages[2]));
        t.drag(0, .{ .x = 1000, .y = 300 });
        try t.expect(0, .{ 636, 0, 371, 600 });
    }

    fn noBar(_: *anyopaque, _: *Widgets, _: *Out, _: Rect) void {}

    test "a page dragged off its window has one of its own, which others join, till it's dragged back" {
        var t: Test = undefined;
        try t.open();
        defer t.d.deinit();
        // Nowhere to go
        t.drag(0, .{ .x = -300, .y = 300 });
        try testing.expectEqual(0, t.d.outs.items.len);
        t.d.outside = .{ .window = .{ .x = -10, .y = -30, .w = 1027, .h = 650 }, .ctx = &t, .bar = noBar };
        // On its window's title bar
        t.drag(0, .{ .x = 300, .y = -20 });
        try testing.expectEqual(0, t.d.outs.items.len);
        t.drag(0, .{ .x = -600, .y = 300 });
        try testing.expectEqual(1, t.d.outs.items.len);
        const o = t.d.outs.items[0];
        try testing.expectEqual(o, t.d.outOf(&t.pages[0]));
        try testing.expectEqual(Rect{ .x = -640, .y = 249, .w = 320, .h = 630 }, o.at);
        try t.expect(0, .{ -633, 286, 306, 586 });
        try t.expect(1, .{ 0, 0, 1007, 600 });

        // Moved, then split as another's dragged to its bottom
        t.drag(0, .{ .x = -700, .y = 200 });
        try testing.expectEqual(Rect{ .x = -740, .y = 149, .w = 320, .h = 630 }, o.at);
        t.d.place(t.d.all);
        t.drag(1, .{ .x = -600, .y = 750 });
        try testing.expectEqual(o, t.d.outOf(&t.pages[1]));
        try testing.expect(o.root.what == .split);

        // It stays where it is on the screen
        t.d.rebase(.{ .x = 2, .y = 2 }, .{ .x = 5, .y = 0 });
        try testing.expectEqual(Rect{ .x = -1475, .y = 298, .w = 640, .h = 1260 }, o.at);
        t.d.rebase(.{ .x = 0.5, .y = 0.5 }, .{ .x = 0, .y = 0 });

        // The dock's last one goes too, then one is put back
        t.d.place(t.d.all);
        t.d.takeOut(&t.pages[2]);
        try testing.expect(t.d.root == null and t.d.outs.items.len == 2);
        t.d.place(t.d.all);
        t.drag(0, .{ .x = 900, .y = 20 });
        try t.expect(0, .{ 0, 0, 1007, 600 });
        t.d.putIn(&t.pages[1]);
        try testing.expectEqual(1, t.d.outs.items.len);
        // Where it's planned
        try t.expect(1, .{ 257, 0, 750, 600 });
    }

    test "as it was left, through JSON, with pages that weren't there then as planned" {
        var t: Test = undefined;
        try t.open();
        defer t.d.deinit();
        t.d.outside = .{ .window = .{ .x = -10, .y = -30, .w = 1027, .h = 650 }, .ctx = &t, .bar = noBar };
        t.d.find(&t.pages[0]).?.over.?.what.split.part = 0.4;
        t.d.takeOut(&t.pages[1]);
        try t.d.open(&t.pages[3]);
        t.d.splitOff(&t.pages[3], .bottom);
        t.d.close(&t.pages[2]);
        const was = t.d.signature();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try std.json.Stringify.valueAlloc(a, try t.d.save(a, &.{ &t.pages[0], &t.pages[1], &t.pages[2], &t.pages[3] }), .{});
        const saved = try std.json.parseFromSliceLeaky(Saved, a, text, .{});

        try t.d.set(&Test.plan, &.{&t.pages[0]});
        try testing.expect(t.d.signature() != was);
        try t.d.restore(&saved, &Test.plan, &.{ &t.pages[3], &t.pages[2], &t.pages[1], &t.pages[0] });
        try testing.expectEqual(was, t.d.signature());
        try testing.expect(t.d.outOf(&t.pages[1]) != null);
        try testing.expectEqual(null, t.d.find(&t.pages[2]));

        // It said nothing of this one
        const less: Saved = .{ .root = .{ .tabs = .{ .ids = &.{"d"} } } };
        try t.d.restore(&less, &Test.plan, &.{ &t.pages[0], &t.pages[3] });
        try testing.expect(t.d.find(&t.pages[0]) != null and t.d.outs.items.len == 0);
    }

    test "one that isn't there as it's saved keeps its place, with what it was with or beside" {
        var t: Test = undefined;
        try t.open();
        defer t.d.deinit();
        const all = [_]*Page{ &t.pages[0], &t.pages[1], &t.pages[2], &t.pages[3] };
        try t.d.set(&Test.plan, &all);
        t.d.outside = .{ .window = .{ .x = -10, .y = -30, .w = 1027, .h = 650 }, .ctx = &t, .bar = noBar };
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        for (all, 0..) |gone, i| for ([_]bool{ false, true }) |out| {
            // The plan doesn't have it, so it's only ever out
            if (i == 3 and !out) continue;
            try t.d.set(&Test.plan, &all);
            if (out) try t.d.openOut(gone, .{ .x = 1100, .y = 10, .w = 200, .h = 100 });
            if (out) t.d.takeOut(gone);
            const was = t.d.signature();
            const first = try t.d.save(a, &all);
            var rest = all;
            std.mem.swap(*Page, &rest[i], &rest[3]);
            t.d.remove(gone);
            var now = try t.d.save(a, rest[0..3]);
            try testing.expect(!now.opens(gone.id) and !now.closes(gone.id));
            try now.addAbsent(a, &first, rest[0..3]);
            try testing.expect(now.opens(gone.id));
            try t.d.restore(&now, &Test.plan, &all);
            try testing.expect(t.d.find(gone) != null);
            try testing.expectEqual(out, t.d.outOf(gone) != null);
            // Its order among its tabs may have changed
            if (out) try testing.expectEqual(was, t.d.signature());
        };
    }

    test "documents stay open as a layout's restored, and have their place in it" {
        var t: Docs = undefined;
        try t.open();
        defer t.d.deinit();
        for (3..5) |i| try t.d.open(&t.pages[i]);
        t.d.close(&t.pages[2]);
        const was = t.d.signature();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const saved = try t.d.save(arena.allocator(), &.{ &t.pages[0], &t.pages[1], &t.pages[2] });
        try t.put();
        try t.d.restore(&saved, &Docs.plan, &.{ &t.pages[0], &t.pages[1], &t.pages[2] });
        try testing.expectEqual(was, t.d.signature());
        try testing.expectEqual([4]f32{ 257, 0, 750, 607 }, t.at(3));
        try testing.expectEqual(t.d.find(&t.pages[3]), t.d.find(&t.pages[4]));
    }

    test "a window's closed with all its pages" {
        var t: Test = undefined;
        try t.open();
        defer t.d.deinit();
        t.d.takeOut(&t.pages[0]);
        const o = t.d.outs.items[0];
        o.viewport = 7;
        try t.d.move(&t.pages[1], .{ .beside = .{ .node = o.root, .side = .left } });
        t.d.moved(7, .{ .x = 5, .y = 6, .w = 400, .h = 300 });
        try testing.expectEqual(5, o.at.x);
        t.d.closeIn(8);
        try testing.expectEqual(1, t.d.outs.items.len);
        t.d.closeIn(7);
        try testing.expectEqual(0, t.d.outs.items.len);
        for (0..2) |i| try testing.expectEqual(null, t.d.find(&t.pages[i]));
        try testing.expect(t.d.find(&t.pages[2]) != null);
    }
};

test {
    _ = tests;
}
