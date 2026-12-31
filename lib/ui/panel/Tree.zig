//! What a panel's `build` described with `Wraith.Ui.View`. Plain data with copied text, so it can be drawn while the plugin runs. State is in the `Panel`, by `Id`.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const c = @import("lib_imgui").c;
const Pool = @import("lib_memory").Pool;
const Builder = @import("Builder.zig");
const Editor = @import("Editor.zig");
const Menu = @import("../widgets/Menu.zig");
const Table = @import("../widgets/Table.zig");
const Color = @import("lib_math").Color;
const Vec2f = @import("lib_math").Vec2f;
const Vec3d = @import("lib_math").Vec3d;
const Rect = @import("../draw/paint.zig").Rect;

const Tree = @This();

/// Identifies something across builds, from its parent and its key, or its kind and order.
pub const Id = u64;

arena: std.heap.ArenaAllocator,
root: Node,
ids: std.hash_map.Auto(Id, *Node) = .empty,

/// Nodes with a tree within them.
parts: std.ArrayList(*Node) = .empty,

/// What the plugin handed over, to drop with the tree.
drops: std.ArrayList(Drop) = .empty,

/// The last there is.
dialog: ?*Node = null,

from: *Maker,
failed: bool = false,

/// Used to make a panel's nodes.
pub const Maker = struct {
    a: std.mem.Allocator,

    /// The rows needed from each list, based on what's been visible.
    rows: std.hash_map.Auto(Id, Span) = .empty,

    /// The angles each rotation was last set as.
    turned: std.hash_map.Auto(Id, []Vec3d) = .empty,

    trees: Pool(Tree),

    pub fn init(a: std.mem.Allocator) Maker {
        return .{ .a = a, .trees = .init(a) };
    }

    /// With none of them left.
    pub fn deinit(m: *Maker) void {
        m.trees.deinit();
        m.rows.deinit(m.a);
        var it = m.turned.valueIterator();
        while (it.next()) |angles| m.a.free(angles.*);
        m.turned.deinit(m.a);
    }

    /// Without the memory for it, they're worked out from the rotation.
    pub fn turn(m: *Maker, id: Id, angles: []const Vec3d) void {
        const slot = m.turned.getOrPut(m.a, id) catch return;
        if (slot.found_existing and slot.value_ptr.len == angles.len) return @memcpy(slot.value_ptr.*, angles);
        const made: []Vec3d = m.a.dupe(Vec3d, angles) catch &.{};
        if (slot.found_existing) m.a.free(slot.value_ptr.*);
        slot.value_ptr.* = made;
    }
};

pub const Span = struct {
    from: u64,
    to: u64,

    pub fn has(s: Span, other: Span) bool {
        return s.from <= other.from and s.to >= other.to;
    }
};

const Drop = struct { self: ?*anyopaque, drop: *const fn (self: ?*anyopaque) callconv(.c) void };

pub const Node = struct {
    id: Id,
    what: What,
    tone: Ui.Tone = .plain,
    enabled: bool = true,
    keyed: bool = false,

    /// Has a `command` in it.
    commands: bool = false,

    /// What clicking it anywhere does, if it's something.
    press: ?*Node = null,

    /// What double clicking it does.
    doubled: ?*Node = null,

    /// What typing over it does.
    typed: ?*Node = null,

    /// Drawn behind its contents.
    backdrop: ?*Node = null,

    /// At the right of a section's title.
    corner: ?*Node = null,

    /// The first one floating `over` its contents.
    over: ?*Node = null,

    on: bool = false,
    partly: bool = false,
    cut: bool = false,
    marked: bool = false,
    size: Ui.Size = .usual,
    tip: []const u8 = "",
    grow: f32 = 0,
    width: f32 = 0,
    spacing: f32 = 10,
    aspect: f32 = 0,
    spill: f32 = 0,
    padding: f32 = 0,

    /// Exactly where it was put, by `With.at`.
    set: ?Rect = null,

    top: bool = false,
    folded: bool = false,

    /// In a toolbar or a table's row, so it's small.
    tool: bool = false,

    /// In a window's title bar, where controls fill its height.
    header: bool = false,

    first: ?*Node = null,
    last: ?*Node = null,
    next: ?*Node = null,

    /// How many of each kind in it have no key.
    counts: std.EnumArray(Kind, u32) = .initFill(0),

    /// Its place in its parent, set by layout.
    at: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    /// The height of its contents, if it scrolls.
    content: f32 = 0,

    /// It's beside others, not above them.
    beside: bool = false,

    /// A section that's fully open, set by layout.
    unfolded: bool = false,

    /// A big button's menu of other ways to do it, or that menu's button. Set by layout.
    joined: ?*Node = null,

    /// It's something in its place, not a command or what floats over it.
    pub fn isSeen(n: *const Node) bool {
        return switch (n.what) {
            .command, .commands, .line, .press, .doubled, .typed, .dialog, .aside, .backdrop, .corner, .over => false,
            else => true,
        };
    }
};

pub const Kind = std.meta.Tag(What);

/// `n`, or the first after it that takes up room.
pub fn laid(n: ?*Node) ?*Node {
    var it = n;
    while (it) |one| : (it = one.next) if (one.set == null and one.isSeen()) return one;
    return null;
}

/// Texts have their icon at the start.
pub const What = union(enum) {
    row,
    flow,
    column,
    grid: f32,
    card,
    box,
    toolbar,
    over: Ui.Corner,
    menu: [:0]const u8,
    popup: struct { label: [:0]const u8, width: f32 },
    section: [:0]const u8,
    corner,
    named: [:0]const u8,
    scroll: f32,

    /// `part` is the initial share, and `now` the current one. One above the other, or `beside` it.
    split: struct { part: f32, now: f32 = 0, beside: bool = false },

    dialog: struct { title: [:0]const u8, closed: Given("dialog", 2) },
    aside: struct { size: Vec2f, closed: Given("aside", 2) },
    text: [:0]const u8,
    title: [:0]const u8,
    heading: [:0]const u8,
    tag: [:0]const u8,
    link: struct { label: [:0]const u8, clicked: Given("link", 2) },

    /// Null while how much isn't known.
    bar: ?f32,

    gap,
    button: struct { label: [:0]const u8, clicked: Given("button", 2) },
    press: Given("press", 1),
    doubled: Given("doubled", 1),
    typed: struct { now: [:0]const u8, changed: Given("typed", 2) },

    /// `busy` from its click until it finishes.
    action: struct { label: [:0]const u8, run: Given("action", 2), busy: bool = false },

    toggle: struct { label: [:0]const u8, on: bool, changed: Given("toggle", 3) },
    slider: struct { label: [:0]const u8, value: f64, range: Ui.Range, changed: Given("slider", 4) },
    number: struct { label: [:0]const u8, value: f64, range: Ui.Range, changed: Given("number", 4) },
    stepper: struct { label: [:0]const u8, value: f64, range: Ui.Range, changed: Given("stepper", 4) },
    numbers: struct { label: [:0]const u8, values: []const f64, range: Ui.Range, changed: Given("numbers", 4) },
    color: struct { label: [:0]const u8, values: []const Color, is_hdr: bool, changed: Given("color", 4) },
    search: struct { hint: [:0]const u8, text: [:0]const u8, changed: Given("search", 3) },
    field: struct { label: [:0]const u8, text: [:0]const u8, changed: Given("field", 3), entered: Given("field", 4), done: Given("field", 5) },
    choice: struct { label: [:0]const u8, options: []const [:0]const u8, picked: u32, changed: Given("choice", 4) },
    pick: struct { label: [:0]const u8, choices: []const Choice, value: i64, changed: Given("pick", 4) },
    find: struct { label: [:0]const u8, now: [:0]const u8, value: i64, choices: Given("find", 4), changed: Given("find", 5) },
    chord: struct { label: [:0]const u8, now: [:0]const u8, changed: Given("chord", 3) },
    tabs: struct { labels: []const [:0]const u8, picked: u32, changed: Given("tabs", 3), taken: Given("tabs", 3) = .none },

    command: struct { label: [:0]const u8, icon: ?u16, keys: []const Ui.Chord, run: Given("command", 3) },

    /// Another thing's commands, read whenever they're shown.
    commands: Menu.Source,

    line,
    live: struct { ms: u32, build: Build, part: ?*Tree = null },
    list: struct { count: u64, height: f32, at: ?u64 = null, row: Given("list", 3), span: Span = .{ .from = 0, .to = 0 }, part: ?*Tree = null },
    finder: struct { hint: [:0]const u8, text: [:0]const u8, count: u64, height: f32, at: u64, seen: u32, full: bool, none: [:0]const u8, row: Given("finder", 4), typed: Given("finder", 5), moved: Given("finder", 6), picked: Given("finder", 7), span: Span = .{ .from = 0, .to = 0 }, part: ?*Tree = null },
    table: Rowed,
    lines: struct { limit: u64, none: [:0]const u8, since: Given("lines", 3), cleared: Given("lines", 4) },
    editor: struct {
        /// The tree has a reference.
        of: *Editor,

        height: f32,
        changed: GivenIn(Ui.Editing, "changed", 1) = .none,
        entered: GivenIn(Ui.Editing, "entered", 1) = .none,
        stepped: GivenIn(Ui.Editing, "stepped", 1) = .none,
        completes: GivenIn(Ui.Editing, "completes", 1) = .none,
    },
    canvas: struct { height: f32, draw: Given("canvas", 2) },
    backdrop: Given("backdrop", 1),
};

/// A table. Its shapes are none, or as many as its keys.
pub const Rowed = struct {
    columns: []Table.Column,
    keys: []const u64,
    shapes: []Table.Shape = &.{},
    row: Given("tableOf", 3),
    by: ?Ui.Sort = null,
    sorted: GivenIn(Ui.Table, "sorted", 2) = .none,
    picked: GivenIn(Ui.Table, "picked", 1) = .none,
    hovered: GivenIn(Ui.Table, "hovered", 1) = .none,
    opened: GivenIn(Ui.Table, "opened", 1) = .none,
    folded: GivenIn(Ui.Table, "folded", 1) = .none,
    dragged: GivenIn(Ui.Table, "dragged", 1) = .none,

    /// Picked and scrolled to, the last of them, as `Table.show` was last given.
    show: []const u64 = &.{},

    /// The selection, if something else holds it. Null if the table does.
    picks: ?[]const u64 = null,

    lit: []const u64 = &.{},
    empty: [:0]const u8 = "",
    span: Span = .{ .from = 0, .to = 0 },
    part: ?*Tree = null,
};

pub const Choice = struct { value: i64, label: [:0]const u8 };

/// The type of a parameter of one of `View`'s functions, as those types have no names.
pub fn Given(comptime function: []const u8, comptime i: usize) type {
    return GivenIn(Ui.View, function, i);
}

pub fn GivenIn(comptime Of: type, comptime function: []const u8, comptime i: usize) type {
    return @typeInfo(@TypeOf(@field(Of, function))).@"fn".param_types[i].?;
}

/// Describes a panel, or a part of one.
pub const Build = Given("live", 2);

/// How many rows a list or table builds before it's known how many are visible.
pub const first_rows = 40;

/// How everything in it looks.
pub const Look = enum {
    usual,

    /// As in a toolbar.
    small,

    /// As in a window's title bar.
    header,

    /// The look of the contents of `n`.
    pub fn in(n: *const Node) Look {
        return if (n.header) .header else if (n.tool) .small else .usual;
    }
};

/// What `build` describes. `id` is its parent, or 0 for a whole panel.
pub fn of(from: *Maker, id: Id, build: Build, look: Look) error{OutOfMemory}!*Tree {
    const t = try start(from, id);
    t.root.tool = look != .usual;
    t.root.header = look == .header;
    if (look != .usual) t.root.spacing = 4;
    if (t.place(&t.root)) |v| build.call(.{Ui.View.from(v)}) else |_| t.failed = true;
    return t.finished();
}

fn start(from: *Maker, id: Id) error{OutOfMemory}!*Tree {
    const t = try from.trees.takeLike(id, isOf);
    t.* = .{ .arena = t.arena, .root = .{ .id = id, .what = .column }, .from = from };
    return t;
}

fn isOf(id: Id, t: *const Tree) bool {
    return t.root.id == id;
}

fn finished(t: *Tree) error{OutOfMemory}!*Tree {
    if (!t.failed) return t;
    t.destroy();
    return error.OutOfMemory;
}

/// The rows of a list or table in `span`, clamped to what it has.
pub fn rowsOf(from: *Maker, n: *const Node, span: *Span) error{OutOfMemory}!*Tree {
    span.to = @min(span.to, switch (n.what) {
        inline .list, .finder => |v| v.count,
        .table => |v| v.keys.len,
        else => unreachable,
    });
    span.from = @min(span.from, span.to);
    const t = try start(from, n.id);
    var i = span.from;
    while (i < span.to) : (i += 1) {
        const key = if (n.what == .table) n.what.table.keys[@intCast(i)] else i;
        const row = t.put(&t.root, .{ .id = hash(n.id, "row", key), .what = .row, .tool = n.what == .table }) orelse break;
        const v = t.place(row) catch {
            t.failed = true;
            break;
        };
        switch (n.what) {
            inline .list, .finder, .table => |l| l.row.call(.{ Ui.View.from(v), i }),
            else => unreachable,
        }
    }
    return t.finished();
}

pub fn destroy(t: *Tree) void {
    for (t.parts.items) |n| if (partOf(n).*) |part| part.destroy();
    for (t.drops.items) |o| o.drop(o.self);
    t.from.trees.give(t);
}

/// The tree within `n`, if its kind can have one.
pub fn partOf(n: *Node) *?*Tree {
    return switch (n.what) {
        .live => |*l| &l.part,
        inline .list, .finder, .table => |*l| &l.part,
        else => unreachable,
    };
}

/// Which rows a list or table has built.
pub fn spanOf(n: *Node) *Span {
    return switch (n.what) {
        inline .list, .finder, .table => |*l| &l.span,
        else => unreachable,
    };
}

/// In it, or in any part of it.
pub fn find(t: *const Tree, id: Id) ?*Node {
    if (t.ids.get(id)) |n| return n;
    for (t.parts.items) |n| if (partOf(n).*) |part| if (part.find(id)) |found| return found;
    return null;
}

/// The dialog over all of it, if it or a part of it has one.
pub fn over(t: *const Tree) ?*Node {
    if (t.dialog) |n| return n;
    for (t.parts.items) |n| if (partOf(n).*) |part| if (part.over()) |found| return found;
    return null;
}

pub fn hash(parent: Id, key: []const u8, n: u64) Id {
    var h: std.hash.Wyhash = .init(parent);
    h.update(key);
    h.update(std.mem.asBytes(&n));
    return h.final();
}

pub fn place(t: *Tree, n: *Node) error{OutOfMemory}!*Builder {
    const v = try t.arena.allocator().create(Builder);
    v.* = .{ .t = t, .n = n };
    return v;
}

pub fn put(t: *Tree, in: *Node, node: Node) ?*Node {
    return t.tryPut(in, node) catch {
        t.failed = true;
        return null;
    };
}

fn tryPut(t: *Tree, in: *Node, node: Node) error{OutOfMemory}!*Node {
    const a = t.arena.allocator();
    const n = try a.create(Node);
    n.* = node;
    // Two with one key are told apart by order
    var slot = try t.ids.getOrPut(a, n.id);
    while (slot.found_existing) {
        n.id +%= 1;
        slot = try t.ids.getOrPut(a, n.id);
    }
    slot.value_ptr.* = n;
    if (in.last) |last| last.next = n else in.first = n;
    in.last = n;
    if (n.what == .command or n.what == .commands) in.commands = true;
    if (n.what == .press) in.press = n;
    if (n.what == .doubled) in.doubled = n;
    if (n.what == .typed) in.typed = n;
    if (n.what == .backdrop) in.backdrop = n;
    if (n.what == .corner) in.corner = n;
    if (n.what == .over and in.over == null) in.over = n;
    if (n.what == .dialog) t.dialog = n;
    return n;
}

const tests = struct {
    const fixed = @import("lib_view").keys.fixed;

    const testing = std.testing;

    const TestBuild = struct {
        names: []const []const u8,
        given: u32 = 0,
        dropped: u32 = 0,

        fn build(b: *TestBuild, ui: Ui.View) void {
            const list = ui.section("Spots");
            for (b.names) |name| {
                const row = list.with(.{ .key = .from(name), .icon = .from("trash") }).row();
                row.text(name);
                row.with(.{ .tone = .danger, .icon = .from("trash"), .enabled = false }).button("Forget", .owned(b, clicked, drop));
                b.given += 2;
                row.button("Go", .owned(b, clicked, drop));
            }
            ui.list(1000, 10, .init(b, rowOf));
            ui.command("Save", fixed("Ctrl+Shift+F5").slice(), .none);
        }

        fn rowOf(_: *TestBuild, ui: Ui.View, i: u64) void {
            var buf: [16]u8 = undefined;
            ui.text(std.fmt.bufPrint(&buf, "row {d}", .{i}) catch unreachable);
        }

        fn clicked(_: *TestBuild) void {}

        fn drop(b: *TestBuild) void {
            b.dropped += 1;
        }
    };

    test "the same thing has the same id, whatever came before it" {
        var b: TestBuild = .{ .names = &.{ "one", "two" } };
        var from: Maker = .init(testing.allocator);
        defer from.deinit();
        const t = try of(&from, 0, .init(&b, TestBuild.build), .usual);
        const two = t.root.first.?.first.?.next.?;
        const id = two.id;
        const go = two.last.?.id;
        try testing.expectEqualStrings("two", two.first.?.what.text);
        const forget = two.first.?.next.?;
        try testing.expect(std.mem.endsWith(u8, forget.what.button.label, "  Forget") and !forget.enabled and forget.tone == .danger);
        // `with` is for the next thing alone
        try testing.expect(two.last.?.enabled and two.last.?.tone == .plain);
        const save = t.root.last.?;
        try testing.expectEqualDeep(fixed("Ctrl+Shift+F5").slice()[0].control.get(), save.what.command.keys[0].control.get());
        try testing.expect(t.root.commands);
        t.destroy();
        try testing.expectEqual(4, b.dropped);

        b.names = &.{"two"};
        const list = list: {
            const u = try of(&from, 0, .init(&b, TestBuild.build), .usual);
            defer u.destroy();
            try testing.expectEqualStrings("two", u.find(id).?.first.?.what.text);
            try testing.expect(u.find(go) != null);
            break :list u.root.first.?.next.?.id;
        };
        // A list builds the rows asked for, up to its count
        try from.rows.put(testing.allocator, list, .{ .from = 990, .to = 2000 });
        const u = try of(&from, 0, .init(&b, TestBuild.build), .usual);
        defer u.destroy();
        const part = u.find(list).?.what.list;
        try testing.expectEqual(Span{ .from = 990, .to = 1000 }, part.span);
        try testing.expectEqualStrings("row 990", part.part.?.root.first.?.first.?.what.text);
        try testing.expect(u.find(part.part.?.root.last.?.first.?.id) != null);
    }

    test "without the memory there's no tree, and nothing's left" {
        var b: TestBuild = .{ .names = &.{ "one", "one" } };
        var most: usize = 0;
        // Reserving early can fail without this failing
        while (true) : (most += 1) {
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = most });
            var from: Maker = .init(failing.allocator());
            defer from.deinit();
            b.given = 0;
            b.dropped = 0;
            if (of(&from, 0, .init(&b, TestBuild.build), .usual)) |t| t.destroy() else |err| try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(b.given, b.dropped);
            if (!failing.has_induced_failure) break;
        }
        try testing.expect(most > 5);
    }
};

test {
    _ = tests;
}
