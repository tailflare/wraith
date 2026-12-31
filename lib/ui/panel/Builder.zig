//! A `Wraith.Ui.View` that adds what it's given to a `Tree`, in one place, in order.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const math = @import("lib_math");
const Vec2f = math.Vec2f;
const axes = @import("axes.zig");
const Editor = @import("Editor.zig");
const EditorBuilder = @import("EditorBuilder.zig");
const Tree = @import("Tree.zig");
const icon_named = @import("../draw/icon.zig").find;
const TableBuilder = @import("TableBuilder.zig");
const markdown_ = @import("markdown.zig");
const Menu = @import("../widgets/Menu.zig");
const Table = @import("../widgets/Table.zig");
const Toolbar = @import("../widgets/Tools.zig");
const Build = Tree.Build;
const Given = Tree.Given;
const Node = Tree.Node;
const What = Tree.What;

const Builder = @This();

t: *Tree,
n: *Node,

/// The next control's options, and what comes before its label.
next: Node = .{ .id = 0, .what = .gap },
icon: ?u16 = null,
key: []const u8 = "",

/// Used for a table or editor when out of memory.
var nowhere: TableBuilder = .{};
var no_editing: EditorBuilder = .{};

pub fn failed(v: *Builder) void {
    v.t.failed = true;
}

/// Copied into the tree.
pub fn copy(v: *Builder, given: []const u8) [:0]const u8 {
    return v.t.arena.allocator().dupeSentinel(u8, given, 0) catch {
        v.failed();
        return "";
    };
}

fn copies(v: *Builder, given: []const skry.String) []const [:0]const u8 {
    const out = v.t.arena.allocator().alloc([:0]const u8, given.len) catch {
        v.failed();
        return &.{};
    };
    for (out, given) |*to, s| to.* = v.copy(s.slice());
    return out;
}

/// Like `copy`, after the next one's icon.
fn labelled(v: *Builder, given: []const u8) [:0]const u8 {
    const letter = v.icon orelse return v.copy(given);
    return std.fmt.allocPrintSentinel(v.t.arena.allocator(), "{u}{s}{s}", .{ letter, if (given.len > 0) "  " else "", given }, 0) catch {
        v.failed();
        return "";
    };
}

/// Dropped with the tree, or now if it can't be.
pub fn dropLater(v: *Builder, f: anytype) @TypeOf(f) {
    const drop = (f.table orelse return f).drop orelse return f;
    v.t.drops.append(v.t.arena.allocator(), .{ .self = f.self, .drop = drop }) catch {
        v.failed();
        drop(f.self);
    };
    return f;
}

pub fn add(v: *Builder, what: What) ?*Node {
    defer {
        v.next = .{ .id = 0, .what = .gap };
        v.icon = null;
        v.key = "";
    }
    // If it failed it's only dropped, so none of its handlers are called
    if (v.t.failed) return null;
    var n = v.next;
    n.what = what;
    // What's over a title bar isn't part of it
    const is_over = v.n.what == .dialog or v.n.what == .popup or v.n.what == .aside;
    n.header = v.n.header and !is_over;
    n.tool = (v.n.tool and v.n.what != .aside and !(v.n.header and v.n.what == .dialog)) or v.n.what == .toolbar or v.n.what == .over;
    n.keyed = v.key.len > 0;
    const count = v.n.counts.getPtr(what);
    n.id = if (n.keyed) Tree.hash(v.n.id, v.key, 0) else Tree.hash(v.n.id, @tagName(what), count.*);
    if (!n.keyed) count.* += 1;
    return v.t.put(v.n, n);
}

fn inside(v: *Builder, what: What) Ui.View {
    const n = v.add(what) orelse return .from(v);
    return .from(v.t.place(n) catch {
        v.failed();
        return .from(v);
    });
}

/// Makes `part` the tree within `n`.
fn fill(v: *Builder, n: *Node, part: error{OutOfMemory}!*Tree) void {
    const made = part catch return v.failed();
    v.t.parts.append(v.t.arena.allocator(), n) catch {
        made.destroy();
        return v.failed();
    };
    Tree.partOf(n).* = made;
}

// `Wraith.Ui.View`

pub fn with(v: *Builder, o: Ui.With) Ui.View {
    const out = v.t.place(v.n) catch {
        v.failed();
        return .from(v);
    };
    out.next = .{ .id = 0, .what = .gap, .tone = o.tone, .enabled = o.enabled, .tip = v.copy(o.tip.slice()), .grow = o.grow, .width = o.width, .on = o.on, .partly = o.partly, .cut = o.cut, .marked = o.marked, .size = o.size, .padding = o.padding, .top = o.top, .folded = o.folded, .spacing = o.spacing, .aspect = o.aspect, .spill = o.spill, .set = if (o.at.get()) |r| .{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .w = @floatFromInt(r.width), .h = @floatFromInt(r.height) } else null };
    out.icon = icon_named(o.icon.slice());
    out.key = v.copy(o.key.slice());
    return .from(out);
}

pub fn row(v: *Builder) Ui.View {
    return v.inside(.row);
}

pub fn flow(v: *Builder) Ui.View {
    return v.inside(.flow);
}

pub fn column(v: *Builder) Ui.View {
    return v.inside(.column);
}

pub fn grid(v: *Builder, width: f32) Ui.View {
    return v.inside(.{ .grid = width });
}

pub fn card(v: *Builder) Ui.View {
    return v.inside(.card);
}

pub fn box(v: *Builder) Ui.View {
    return v.inside(.box);
}

pub fn toolbar(v: *Builder) Ui.View {
    v.next.spacing = Toolbar.gap;
    return v.inside(.toolbar);
}

pub fn over(v: *Builder, at: Ui.Corner) Ui.View {
    v.next.spacing = Toolbar.gap;
    return v.inside(.{ .over = at });
}

pub fn menu(v: *Builder, label: []const u8) Ui.View {
    return v.inside(.{ .menu = if (v.n.header) v.labelled(label) else v.opening(label) });
}

pub fn popup(v: *Builder, label: []const u8, width: f32) Ui.View {
    return v.inside(.{ .popup = .{ .label = v.opening(label), .width = width } });
}

/// The text of a button that opens something, with an arrow unless it's only an icon.
fn opening(v: *Builder, label: []const u8) [:0]const u8 {
    const said = v.labelled(label);
    if (label.len == 0 and said.len > 0) return said;
    return std.fmt.allocPrintSentinel(v.t.arena.allocator(), "{s}{s}{u}", .{ said, if (said.len > 0) "  " else "", icon_named("chevron-down").? }, 0) catch {
        v.failed();
        return said;
    };
}

pub fn section(v: *Builder, label: []const u8) Ui.View {
    return v.inside(.{ .section = v.labelled(label) });
}

pub fn corner(v: *Builder) Ui.View {
    // A panel's is among tabs
    const small = v.n == &v.t.root and v.n.id == 0;
    const in = v.inside(.corner);
    if (small) if (v.n.corner) |n| {
        n.tool = true;
    };
    return in;
}

pub fn named(v: *Builder, label: []const u8) Ui.View {
    return v.inside(.{ .named = v.labelled(label) });
}

pub fn scroll(v: *Builder, height: f32) Ui.View {
    return v.inside(.{ .scroll = height });
}

pub fn split(v: *Builder, part: f32) Ui.View {
    return v.inside(.{ .split = .{ .part = part } });
}

pub fn sides(v: *Builder, part: f32) Ui.View {
    return v.inside(.{ .split = .{ .part = part, .beside = true } });
}

pub fn dialog(v: *Builder, label: []const u8, closed: Given("dialog", 2)) Ui.View {
    return v.inside(.{ .dialog = .{ .title = v.labelled(label), .closed = v.dropLater(closed) } });
}

pub fn aside(v: *Builder, size: Vec2f, closed: Given("aside", 2)) Ui.View {
    return v.inside(.{ .aside = .{ .size = size, .closed = v.dropLater(closed) } });
}

pub fn text(v: *Builder, said: []const u8) void {
    _ = v.add(.{ .text = v.labelled(said) });
}

pub fn title(v: *Builder, said: []const u8) void {
    _ = v.add(.{ .title = v.labelled(said) });
}

pub fn heading(v: *Builder, said: []const u8) void {
    _ = v.add(.{ .heading = v.labelled(said) });
}

pub fn subject(v: *Builder, said: []const u8) Ui.View {
    const as = v.next;
    const label = v.labelled(said);
    v.next.spacing = 4;
    const n = v.add(.row) orelse return .from(v);
    const in = v.t.place(n) catch {
        v.failed();
        return .from(v);
    };
    in.next = .{ .id = 0, .what = .gap, .grow = 1, .cut = true, .tip = as.tip, .tone = if (as.tone == .plain and as.size != .small) .second else as.tone };
    _ = in.add(.{ .text = label });
    return .from(in);
}

pub fn tag(v: *Builder, said: []const u8) void {
    _ = v.add(.{ .tag = v.labelled(said) });
}

pub fn link(v: *Builder, said: []const u8, clicked: Given("link", 2)) void {
    _ = v.add(.{ .link = .{ .label = v.labelled(said), .clicked = v.dropLater(clicked) } });
}

pub fn markdown(v: *Builder, said: []const u8, opened: markdown_.Opened) void {
    const to = v.dropLater(opened);
    // In a separate column, so it can have other spacing
    const in = v.column();
    markdown_.build(in, v.t.arena.allocator(), v.copy(said), to) catch v.failed();
}

pub fn gap(v: *Builder) void {
    _ = v.add(.gap);
}

pub fn button(v: *Builder, label: []const u8, clicked: Given("button", 2)) void {
    _ = v.add(.{ .button = .{ .label = v.labelled(label), .clicked = v.dropLater(clicked) } });
}

pub fn press(v: *Builder, clicked: Given("press", 1)) void {
    _ = v.add(.{ .press = v.dropLater(clicked) });
}

pub fn doubled(v: *Builder, clicked: Given("doubled", 1)) void {
    _ = v.add(.{ .doubled = v.dropLater(clicked) });
}

pub fn typed(v: *Builder, now: []const u8, changed: Given("typed", 2)) void {
    _ = v.add(.{ .typed = .{ .now = v.copy(now), .changed = v.dropLater(changed) } });
}

pub fn action(v: *Builder, label: []const u8, run: Given("action", 2)) void {
    _ = v.add(.{ .action = .{ .label = v.labelled(label), .run = v.dropLater(run) } });
}

pub fn toggle(v: *Builder, label: []const u8, on: bool, changed: Given("toggle", 3)) void {
    _ = v.add(.{ .toggle = .{ .label = v.labelled(label), .on = on, .changed = v.dropLater(changed) } });
}

fn ranged(v: *Builder, given: Ui.Range) Ui.Range {
    var out = given;
    out.unit = .from(v.copy(given.unit.slice()));
    return out;
}

pub fn slider(v: *Builder, label: []const u8, value: f64, range: Ui.Range, changed: Given("slider", 4)) void {
    _ = v.add(.{ .slider = .{ .label = v.labelled(label), .value = value, .range = v.ranged(range), .changed = v.dropLater(changed) } });
}

pub fn number(v: *Builder, label: []const u8, value: f64, range: Ui.Range, changed: Given("number", 4)) void {
    _ = v.add(.{ .number = .{ .label = v.labelled(label), .value = value, .range = v.ranged(range), .changed = v.dropLater(changed) } });
}

pub fn stepper(v: *Builder, label: []const u8, value: f64, range: Ui.Range, changed: Given("stepper", 4)) void {
    _ = v.add(.{ .stepper = .{ .label = v.labelled(label), .value = value, .range = v.ranged(range), .changed = v.dropLater(changed) } });
}

pub fn numbers(v: *Builder, label: []const u8, values: []const f64, range: Ui.Range, changed: Given("numbers", 4)) void {
    const all = v.t.arena.allocator().dupe(f64, values) catch return v.failed();
    _ = v.add(.{ .numbers = .{ .label = v.labelled(label), .values = all, .range = v.ranged(range), .changed = v.dropLater(changed) } });
}

pub fn vectors(v: *Builder, values: []const math.Vec3d, range: Ui.Range, changed: Given("vectors", 3)) void {
    axes.add(v, math.Vec3d, values, range, v.dropLater(changed)) catch v.failed();
}

pub fn rotations(v: *Builder, values: []const math.Quatd, changed: Given("rotations", 2)) void {
    axes.add(v, math.Quatd, values, .{ .step = 0.1, .speed = 0.5, .unit = .from("°") }, v.dropLater(changed)) catch v.failed();
}

pub fn color(v: *Builder, label: []const u8, values: []const math.Color, is_hdr: bool, changed: Given("color", 4)) void {
    const all = v.t.arena.allocator().dupe(math.Color, values) catch return v.failed();
    _ = v.add(.{ .color = .{ .label = v.labelled(label), .values = all, .is_hdr = is_hdr, .changed = v.dropLater(changed) } });
}

pub fn reset(v: *Builder, tip: []const u8, clicked: Given("reset", 2)) void {
    v.next.tone = .quiet;
    v.next.tip = v.copy(tip);
    v.icon = icon_named("undo-2");
    v.button("", clicked);
}

pub fn search(v: *Builder, hint: []const u8, has: []const u8, changed: Given("search", 3)) void {
    _ = v.add(.{ .search = .{ .hint = v.copy(hint), .text = v.copy(has), .changed = v.dropLater(changed) } });
}

pub fn field(v: *Builder, label: []const u8, has: []const u8, changed: Given("field", 3), entered: Given("field", 4), done: Given("field", 5)) void {
    _ = v.add(.{ .field = .{ .label = v.labelled(label), .text = v.copy(has), .changed = v.dropLater(changed), .entered = v.dropLater(entered), .done = v.dropLater(done) } });
}

pub fn choice(v: *Builder, label: []const u8, options: []const skry.String, picked: u32, changed: Given("choice", 4)) void {
    _ = v.add(.{ .choice = .{ .label = v.labelled(label), .options = v.copies(options), .picked = picked, .changed = v.dropLater(changed) } });
}

pub fn pick(v: *Builder, label: []const u8, choices: []const Ui.Choice, value: i64, changed: Given("pick", 4)) void {
    const all = v.t.arena.allocator().alloc(Tree.Choice, choices.len) catch return v.failed();
    for (all, choices) |*to, *one| to.* = .{ .value = one.value, .label = v.copy(one.label.slice()) };
    _ = v.add(.{ .pick = .{ .label = v.labelled(label), .choices = all, .value = value, .changed = v.dropLater(changed) } });
}

pub fn find(v: *Builder, label: []const u8, now: []const u8, value: i64, choices: Given("find", 4), changed: Given("find", 5)) void {
    _ = v.add(.{ .find = .{ .label = v.labelled(label), .now = v.copy(now), .value = value, .choices = v.dropLater(choices), .changed = v.dropLater(changed) } });
}

pub fn chord(v: *Builder, label: []const u8, now: []const u8, changed: Given("chord", 3)) void {
    _ = v.add(.{ .chord = .{ .label = v.labelled(label), .now = v.copy(now), .changed = v.dropLater(changed) } });
}

pub fn tabs(v: *Builder, labels: []const skry.String, picked: u32, changed: Given("tabs", 3)) void {
    _ = v.add(.{ .tabs = .{ .labels = v.copies(labels), .picked = picked, .changed = v.dropLater(changed) } });
}

/// As `Ui.View.tabs`, if `ui` is one of these. `taken` is called with one that's dragged off, while the mouse still has it.
pub fn addTabs(ui: Ui.View, labels: []const skry.String, picked: u32, changed: Given("tabs", 3), taken: Given("tabs", 3)) void {
    if (ui.table != Ui.View.from(@as(*Builder, undefined)).table) {
        taken.drop();
        return ui.tabs(labels, picked, changed);
    }
    const v: *Builder = @ptrCast(@alignCast(ui.self.?));
    _ = v.add(.{ .tabs = .{ .labels = v.copies(labels), .picked = picked, .changed = v.dropLater(changed), .taken = v.dropLater(taken) } });
}

pub fn bar(v: *Builder, part: Given("bar", 1)) void {
    _ = v.add(.{ .bar = if (part) |x| std.math.clamp(x, 0, 1) else null });
}

pub fn command(v: *Builder, label: []const u8, keys: []const Ui.Chord, run: Given("command", 3)) void {
    const copied = v.t.arena.allocator().dupe(Ui.Chord, keys) catch blk: {
        v.failed();
        break :blk &.{};
    };
    _ = v.add(.{ .command = .{ .label = v.copy(label), .icon = v.icon, .keys = copied, .run = v.dropLater(run) } });
}

/// The commands of `source`, if `ui` is one of these. `holds` is never called, only dropped when the source isn't needed any more.
pub fn addCommands(ui: Ui.View, source: Menu.Source, holds: Given("command", 3)) void {
    if (ui.table != Ui.View.from(@as(*Builder, undefined)).table) return holds.drop();
    const v: *Builder = @ptrCast(@alignCast(ui.self.?));
    _ = v.dropLater(holds);
    _ = v.add(.{ .commands = source });
}

pub fn line(v: *Builder) void {
    _ = v.add(.line);
}

pub fn live(v: *Builder, ms: u32, build: Build) void {
    const n = v.add(.{ .live = .{ .ms = ms, .build = v.dropLater(build) } }) orelse return;
    v.fill(n, Tree.of(v.t.from, n.id, build, .in(n)));
}

pub fn finder(v: *Builder, hint: []const u8, has: []const u8, rows: Ui.Finding, each: Given("finder", 4), typing: Given("finder", 5), moved: Given("finder", 6), picked: Given("finder", 7)) void {
    const n = v.add(.{ .finder = .{ .hint = v.copy(hint), .text = v.copy(has), .count = rows.count, .height = @max(rows.height, 1), .at = rows.at, .seen = rows.seen, .full = rows.full, .none = v.copy(rows.none.slice()), .row = v.dropLater(each), .typed = v.dropLater(typing), .moved = v.dropLater(moved), .picked = v.dropLater(picked) } }) orelse return;
    const f = &n.what.finder;
    f.span = v.t.from.rows.get(n.id) orelse .{ .from = 0, .to = Tree.first_rows };
    v.fill(n, Tree.rowsOf(v.t.from, n, &f.span));
}

pub fn list(v: *Builder, count: u64, height: f32, each: Given("list", 3)) void {
    v.listed(count, height, null, v.dropLater(each));
}

pub fn listAt(v: *Builder, count: u64, height: f32, at: u64, each: Given("listAt", 4)) void {
    v.listed(count, height, at, v.dropLater(each));
}

fn listed(v: *Builder, count: u64, height: f32, at: ?u64, each: Given("list", 3)) void {
    const n = v.add(.{ .list = .{ .count = count, .height = @max(height, 1), .at = at, .row = each } }) orelse return;
    const l = &n.what.list;
    l.span = v.t.from.rows.get(n.id) orelse .{ .from = 0, .to = Tree.first_rows };
    v.fill(n, Tree.rowsOf(v.t.from, n, &l.span));
}

pub fn tableOf(v: *Builder, columns: []const Ui.Column, keys: []const u64, each: Given("tableOf", 3)) Ui.Table {
    return .from(v.tabled(columns, keys, v.dropLater(each)) catch none: {
        v.failed();
        break :none &nowhere;
    });
}

fn tabled(v: *Builder, columns: []const Ui.Column, keys: []const u64, each: Given("tableOf", 3)) error{OutOfMemory}!*TableBuilder {
    const a = v.t.arena.allocator();
    const all = try a.alloc(Table.Column, columns.len);
    const sorts = try a.alloc(bool, columns.len);
    for (all, sorts, columns) |*to, *sort, *one| {
        // Until something sorts them
        to.* = .{ .title = v.copy(one.title.slice()), .part = @max(one.part, 0), .chars = one.digits, .right = one.@"align" == .right, .centered = one.@"align" == .center, .down = one.down, .sorts = false, .extra = one.extra };
        sort.* = one.sorts;
    }
    const b = try a.create(TableBuilder);
    const n = v.add(.{ .table = .{ .columns = all, .keys = try a.dupe(u64, keys), .row = each } }) orelse return error.OutOfMemory;
    b.* = .{ .v = try v.t.place(v.n), .n = n, .sorts = sorts };
    const t = &n.what.table;
    t.span = v.t.from.rows.get(n.id) orelse .{ .from = 0, .to = Tree.first_rows };
    v.fill(n, Tree.rowsOf(v.t.from, n, &t.span));
    return b;
}

pub fn lines(v: *Builder, limit: u64, none: []const u8, since: Given("lines", 3), cleared: Given("lines", 4)) void {
    _ = v.add(.{ .lines = .{ .limit = limit, .none = v.copy(none), .since = v.dropLater(since), .cleared = v.dropLater(cleared) } });
}

pub fn editor(v: *Builder, of: Ui.Editor, height: f32) Ui.Editing {
    const e = Editor.of(of) orelse return .from(&no_editing);
    return .from(v.edited(e, height) catch none: {
        v.failed();
        break :none &no_editing;
    });
}

fn edited(v: *Builder, e: *Editor, height: f32) error{OutOfMemory}!*EditorBuilder {
    const a = v.t.arena.allocator();
    const b = try a.create(EditorBuilder);
    b.* = .{ .v = try v.t.place(v.n) };
    try v.t.drops.append(a, .{ .self = e, .drop = letGo });
    e.refs.retain();
    b.n = v.add(.{ .editor = .{ .of = e, .height = height } }) orelse return error.OutOfMemory;
    return b;
}

fn letGo(e: ?*anyopaque) callconv(.c) void {
    Editor.release(@ptrCast(@alignCast(e.?)));
}

pub fn canvas(v: *Builder, height: f32, draw: Given("canvas", 2)) void {
    _ = v.add(.{ .canvas = .{ .height = height, .draw = v.dropLater(draw) } });
}

pub fn backdrop(v: *Builder, draw: Given("backdrop", 1)) void {
    _ = v.add(.{ .backdrop = v.dropLater(draw) });
}
