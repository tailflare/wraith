//! Declarations: every type, static and function from Skry or the game, as a tree or search results, plus named addresses. The Inspector shows the selected one. Opening it views it over memory.

const std = @import("std");
const lib_view = @import("lib_view");
const Inspector = @import("Inspector.zig");
const Listing = @import("Listing.zig");
const Places = @import("Places.zig");
const Tree = @import("Tree.zig");
const words = @import("words.zig");
const listing = @import("../Rows.zig");
const described = @import("../../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;
const units = @import("../../units.zig");
const Shared = @import("../../Shared.zig");
const W = @import("wraith").Wraith;
const Item = Tree.Item;

const Declarations = @This();

view: described.Described(Declarations),
shared: *Shared,

/// What asks for types. Everything asked for outlasts it.
group: W.TaskGroup,
listed: Listing,
tree: Tree,
inspector: Inspector,
places: Places,

/// How many copies have been made.
copies: u32 = 0,

/// The ones matching the filters, sorted if they're in a list.
items: std.ArrayList(Item) = .empty,
rows: std.ArrayList(Row) = .empty,
keys: std.ArrayList(u64) = .empty,
shapes: std.ArrayList(Ui.Shape) = .empty,

/// Holds a row's text until it's drawn.
said: std.heap.ArenaAllocator,

/// By key, so they stay expanded when they're listed again.
unfolded: std.hash_map.Auto(u64, void) = .empty,
search: lib_view.Text = .{},
kind: usize = 0,

whose: usize = 0,
sort: Ui.Sort = .{ .column = 0 },

/// To be filtered again, or only folded.
stale: bool = true,
refold: bool = false,

/// The selected ones, the one that's shown, and the one to select and scroll to.
picks: std.ArrayList(u64) = .empty,
picked: ?u64 = null,
shows: ?u64 = null,

/// It was reading when it was last built.
reading: bool = false,

/// Wraith's own aren't the game's, so they're asked for.
const whose_labels = said: {
    var out: [6]skry.String = undefined;
    for (&out, [_][]const u8{ "Not Wraith", "Everyone's", "Project", "Plugins'", "Game", "Wraith's" }) |*to, label| to.* = .from(label);
    break :said out;
};

const kind_labels = said: {
    var out: [words.Filter.labels.len]skry.String = undefined;
    for (&out, words.Filter.labels) |*to, label| to.* = .from(label);
    break :said out;
};

/// One declared, or only a namespace if it has no item.
const Row = struct { item: ?u32, node: ?u32 = null };

const columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 60, .digits = 24 },
    .{ .title = .from("Kind"), .part = 8, .digits = 9 },
    .{ .title = .from("Size"), .part = 10, .digits = 6, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("From"), .part = 16, .digits = 10, .extra = true },
};

/// A tree's, with what each is at its right.
const names = [_]Ui.Column{.{ .sorts = false }};

pub fn open(p: *Declarations, shared: *Shared) void {
    const a = shared.a;
    const group = shared.api.tasks().group();
    p.* = .{
        .view = undefined,
        .shared = shared,
        .group = group,
        .listed = .{ .a = a, .api = shared.api },
        .tree = .{ .a = a },
        .inspector = .init(shared, group),
        .places = .init(shared),
        .said = .init(a),
    };
    p.view.open(shared, p, .{ .key = .from("declarations"), .title = .from("Declarations"), .icon = .from("braces") });
}

pub fn close(p: *Declarations) void {
    const a = p.shared.a;
    // Waits for running lookups
    if (p.group.table != null) p.group.drop();
    p.view.close();
    p.inspector.deinit();
    p.places.deinit();
    p.listed.deinit();
    p.tree.deinit();
    p.items.deinit(a);
    p.rows.deinit(a);
    p.keys.deinit(a);
    p.shapes.deinit(a);
    p.said.deinit();
    p.picks.deinit(a);
    p.unfolded.deinit(a);
    p.search.deinit();
}

fn of(ctx: *anyopaque) *Declarations {
    return @ptrCast(@alignCast(ctx));
}

/// Looks for a new copy. Whatever shows any of it does.
pub fn refresh(p: *Declarations) void {
    if (p.group.table == null) return;
    if (!p.listed.refresh(p.group)) return;
    p.copies +%= 1;
    // The old ones may be gone
    p.clear();
    p.items.clearRetainingCapacity();
    p.changed();
    p.forget(&p.inspector, true);
}

/// Asks `x`'s changed ones again, or all of them if it missed a copy.
pub fn forget(p: *Declarations, x: *Inspector, next: bool) void {
    x.rows.clear();
    if (next) {
        x.rows.outlines.forget(p, stays);
        x.rows.addresses.forget(p, stays);
    } else {
        x.rows.outlines.forget(p, never);
        x.rows.addresses.forget(p, never);
    }
}

fn stays(p: *Declarations, source: []const u8) bool {
    const now = p.listed.find(source) orelse return false;
    return !now.fresh;
}

fn never(_: *Declarations, _: []const u8) bool {
    return false;
}

/// They're filtered and put in order again.
fn changed(p: *Declarations) void {
    p.stale = true;
    p.view.changed();
}

pub fn used(p: *Declarations) void {
    // The Inspector treats each as a separate thing
    const is_places = p.filter().isPlaces();
    p.shared.gone(if (is_places) @as(*anyopaque, p) else &p.places);
    p.shared.inspect(if (is_places) .{ .ctx = &p.places, .page = &p.view.page, .build = inspectPlace, .commands = placeCommands } else .{ .ctx = p, .page = &p.view.page, .build = inspect });
}

pub fn seen(p: *Declarations) void {
    p.follow();
    p.refresh();
    if (p.listed.copying != p.reading) p.view.changed();
}

pub fn build(p: *Declarations, a: std.mem.Allocator, ui: Ui.View) !void {
    p.reading = p.listed.copying;
    try p.filters(a, ui.with(.{ .key = .from("top"), .padding = 6, .spacing = 6 }).column());
    if (p.filter().isPlaces()) {
        p.places.missing = p.filter() == .missing;
        p.places.rows.setFilter(.from(p.search.get()));
        // Where each is can change
        ui.live(described.often, .init(p, findPlaces));
        return p.places.commands(a, ui);
    }
    try p.arrange();
    p.view.count(p.items.items.len);
    p.list(ui);
    p.commands(ui);
}

fn findPlaces(p: *Declarations, ui: Ui.View) void {
    p.places.table(ui) catch {};
    p.view.count(p.places.rows.all.items.len);
}

fn inspectPlace(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const x: *Places = @ptrCast(@alignCast(ctx));
    x.inspect(a, ui);
}

fn placeCommands(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const x: *Places = @ptrCast(@alignCast(ctx));
    try x.commands(a, ui);
}

fn inspect(ctx: *anyopaque, _: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    p.follow();
    p.refresh();
    try p.inspector.build(ui, &p.listed);
}

fn filters(p: *Declarations, a: std.mem.Allocator, ui: Ui.View) !void {
    ui.with(.{ .key = .from("search") }).search(.from("Search"), .from(p.search.get()), .init(p, setSearch));
    const which = ui.with(.{ .key = .from("which"), .spacing = 6 }).flow();
    which.with(.{ .key = .from("kind"), .width = 150 }).choice(.empty, .from(@as([]const skry.String, &kind_labels)), @intCast(p.kind), .init(p, setKind));
    if (!p.filter().isPlaces()) which.with(.{ .key = .from("whose"), .width = 120 }).choice(.empty, .from(@as([]const skry.String, &whose_labels)), @intCast(p.whose), .init(p, setWhose));
    if (p.reading) return which.with(.{ .key = .from("note"), .tone = .quiet }).text(.from("Reading..."));
    for (p.listed.sources.items) |s| if (s.problem.len > 0) {
        return which.with(.{ .key = .from("note"), .tone = .warning }).text(.from(units.say(a, "{s}: {s}", .{ s.info.title.slice(), s.problem })));
    };
}

fn setSearch(p: *Declarations, to: skry.String) void {
    const was = p.flat();
    p.search.set(p.shared.a, to.slice()) catch {};
    p.turned(was);
}

fn setKind(p: *Declarations, to: u32) void {
    const was = p.flat();
    p.kind = to;
    p.turned(was);
}

/// Keeps the selection when switching between the tree and the list.
fn turned(p: *Declarations, was_flat: bool) void {
    if (p.flat() != was_flat) p.shows = p.picked;
    p.changed();
}

fn setWhose(p: *Declarations, to: u32) void {
    p.whose = to;
    p.changed();
}

fn setSort(p: *Declarations, to: Ui.Sort) void {
    p.sort = to;
    p.changed();
}

fn lets(p: *const Declarations, origin: W.TypeOrigin) bool {
    return switch (p.whose) {
        0 => origin != .wraith,
        1 => true,
        2 => origin == .project,
        3 => origin == .plugin,
        4 => origin == .runtime,
        else => origin == .wraith,
    };
}

/// They're in a list, rather than a tree.
fn flat(p: *const Declarations) bool {
    return p.search.get().len > 0 or p.filter() == .code;
}

fn filter(p: *const Declarations) words.Filter {
    return @fromBackingInt(p.kind);
}

fn arrange(p: *Declarations) !void {
    if (p.stale) {
        p.stale = false;
        p.refold = true;
        p.clear();
        p.items.clearRetainingCapacity();
        for (p.listed.sources.items) |s| {
            if (!p.lets(s.info.origin)) continue;
            for (s.all) |*x| if (p.filter().lets(x.kind) and std.ascii.findIgnoreCase(x.name.slice(), p.search.get()) != null) try p.items.append(p.shared.a, .{ .from = &s.info, .is = x });
        }
        if (p.flat()) std.mem.sort(Item, p.items.items, p.sort, before) else try p.tree.build(p.items.items, Ui.Sort{ .column = 0 }, before);
    }
    if (!p.refold) return;
    p.refold = false;
    p.clear();
    if (!p.flat()) return p.unfold(0, 0);
    for (p.items.items, 0..) |x, i| try p.add(.{ .item = @intCast(i) }, x.key(), .{});
}

/// Removes the rows, until they're sorted again.
fn clear(p: *Declarations) void {
    p.rows.clearRetainingCapacity();
    p.keys.clearRetainingCapacity();
    p.shapes.clearRetainingCapacity();
}

fn add(p: *Declarations, row: Row, key: u64, shape: Ui.Shape) !void {
    const a = p.shared.a;
    try p.rows.append(a, row);
    try p.keys.append(a, key);
    try p.shapes.append(a, shape);
}

/// Adds rows for a node's contents, and for expanded ones inside it.
fn unfold(p: *Declarations, node: u32, depth: u32) !void {
    const nodes = p.tree.nodes.items;
    var next = nodes[node].first;
    while (next) |k| : (next = nodes[k].next) {
        const n = nodes[k];
        const is_open = n.first != null and p.unfolded.contains(n.key);
        try p.add(.{ .item = n.item, .node = k }, n.key, .{ .depth = depth, .folds = n.first != null, .open = is_open });
        if (is_open) try p.unfold(k, depth + 1);
    }
}

fn before(by: Ui.Sort, a: Item, b: Item) bool {
    const o = switch (by.column) {
        1 => listing.words(words.kind(a.is.kind), words.kind(b.is.kind)),
        2 => std.math.order(a.is.size.get() orelse 0, b.is.size.get() orelse 0),
        3 => listing.words(a.from.title.slice(), b.from.title.slice()),
        else => listing.words(a.is.name.slice(), b.is.name.slice()),
    };
    // Equal ones are sorted by name
    if (o == .eq) return listing.words(a.is.name.slice(), b.is.name.slice()) == .lt;
    return o == if (by.down) std.math.Order.gt else .lt;
}

fn list(p: *Declarations, ui: Ui.View) void {
    const is_flat = p.flat();
    const t = ui.with(.{ .key = .from(if (is_flat) "list" else "tree"), .size = .small }).tableOf(.from(@as([]const Ui.Column, if (is_flat) &columns else &names)), .from(@as([]const u64, p.keys.items)), .init(p, rowOf));
    t.empty(.from(if (p.listed.sources.items.len == 0) "Loading..." else if (p.search.get().len > 0) "No matches." else "Nothing declared yet."));
    if (is_flat) t.sorted(.from(p.sort), .init(p, setSort)) else {
        t.tree(.from(@as([]const Ui.Shape, p.shapes.items)));
        t.folded(.init(p, setFolded));
    }
    t.picked(.init(p, setPicks));
    t.opened(.init(p, opened));
    if (p.shows) |key| t.show(.from(&[_]u64{key}));
}

fn rowOf(p: *Declarations, ui: Ui.View, i: u64) void {
    if (i >= p.rows.items.len) return;
    defer _ = p.said.reset(.retain_capacity);
    const a = p.said.allocator();
    const row = p.rows.items[@intCast(i)];
    if (row.node) |n| return p.put(a, ui, &p.tree.nodes.items[n], p.picked == p.keys.items[@intCast(i)]);
    const item = p.items.items[row.item.?];
    ui.text(item.is.name);
    ui.with(.{ .tone = .quiet }).text(.from(words.kind(item.is.kind)));
    ui.with(.{ .tone = .soft }).text(.from(if (item.is.size.get()) |size| units.count(a, size) else ""));
    ui.with(.{ .tone = .second }).text(item.from.title);
}

/// A row of the tree: where they're from, a namespace, or one declared.
fn put(p: *const Declarations, a: std.mem.Allocator, in: Ui.View, node: *const Tree.Node, is_picked: bool) void {
    const ui = in.with(.{ .grow = 1, .spacing = 4 }).row();
    const item = if (node.item) |n| p.items.items[n] else null;
    const is_type = if (item) |x| words.Filter.types.lets(x.is.kind) else false;
    if (is_type) ui.with(.{ .key = .from("type"), .icon = .from("braces"), .tone = .main }).text(.empty);
    const tone: Ui.Tone = if (item == null and !node.group) .second else if (is_picked or node.group or is_type) .plain else .soft;
    ui.with(.{ .key = .from("name"), .grow = 1, .cut = true, .tone = tone }).text(.from(node.label));
    const note = if (item) |x| (if (x.is.size.get()) |size| units.say(a, "{s}, {s}", .{ words.kind(x.is.kind), units.count(a, size) }) else words.kind(x.is.kind)) else units.count(a, node.count);
    ui.with(.{ .key = .from("note"), .tone = .quiet }).text(.from(note));
}

fn setPicks(p: *Declarations, all: skry.ConstSlice(u64)) void {
    p.shows = null;
    p.picks.clearRetainingCapacity();
    p.picks.appendSlice(p.shared.a, all.slice()) catch {};
    // Of several it's still the one it was
    if (p.picked) |at| if (std.mem.findScalar(u64, p.picks.items, at) != null) return;
    p.picked = p.picks.getLastOrNull();
    const x = p.itemOf(p.picked orelse return) orelse return;
    if (!p.inspector.shows(x.from.id.slice(), x.is.name.slice())) p.inspector.show(x.from.id.slice(), x.is.name.slice(), null) catch {};
}

fn setFolded(p: *Declarations, key: u64, _: bool) void {
    p.turn(key);
}

fn opened(p: *Declarations, key: u64) void {
    const i = std.mem.findScalar(u64, p.keys.items, key) orelse return;
    if (p.shapes.items[i].folds) p.turn(key) else p.over(p.itemOf(key), false);
}

/// Opens it in its own document.
fn over(p: *Declarations, item: ?Item, new: bool) void {
    const x = item orelse return;
    p.shared.over = .{ .source = x.from.id.slice(), .name = x.is.name.slice(), .new = new };
}

fn turn(p: *Declarations, key: u64) void {
    if (!p.unfolded.remove(key)) p.unfolded.put(p.shared.a, key, {}) catch {};
    p.refold = true;
}

/// Goes to the type the Inspector was asked for.
fn follow(p: *Declarations) void {
    const go = p.inspector.go orelse return;
    p.inspector.go = null;
    const name = p.shared.a.dupe(u8, go.name) catch return;
    defer p.shared.a.free(name);
    p.reveal(p.listed.whoHas(p.inspector.source.get(), name), name, go.at) catch {};
}

fn itemOf(p: *const Declarations, key: u64) ?Item {
    const i = std.mem.findScalar(u64, p.keys.items, key) orelse return null;
    return p.items.items[p.rows.items[i].item orelse return null];
}

/// Shows `name` from `source`, over `at` if given, and selects it if listed. Clears filters that would hide it.
pub fn reveal(p: *Declarations, source: []const u8, name: []const u8, at: ?usize) !void {
    const a = p.shared.a;
    const from = p.listed.find(source) orelse return;
    const key = listing.keyOf(.{ from.info.id.slice(), name });
    try p.inspector.show(from.info.id.slice(), name, at);
    var around: Tree.Around = .of(&from.info, p.inspector.name.get());
    while (around.next()) |k| try p.unfolded.put(a, k, {});
    if (!p.lets(from.info.origin)) p.whose = 1;
    try p.search.set(a, "");
    p.kind = 0;
    p.picks.clearRetainingCapacity();
    try p.picks.append(a, key);
    p.picked = key;
    p.shows = key;
    p.changed();
}

/// Lists what `only` lets by with `text` in its name.
pub fn seek(p: *Declarations, only: words.Filter, text: []const u8) !void {
    try p.search.set(p.shared.a, text);
    p.kind = @backingInt(only);
    p.changed();
}

fn commands(p: *Declarations, ui: Ui.View) void {
    const any = p.current() != null;
    const one = ui.with(.{ .enabled = any });
    ui.with(.{ .enabled = any, .tip = .from("Open in its own tab") }).command(.from("Open"), .empty, .init(p, openPicked));
    ui.with(.{ .enabled = any, .tip = .from("Compare two of one type") }).command(.from("Open another"), .empty, .init(p, openAnother));
    ui.line();
    ui.with(.{ .enabled = any, .tip = .from("") }).command(.from("Copy name"), p.shared.keys.panel.now.copy, .init(p, copyNames));
    if (p.flat()) one.command(.from("Show in the tree"), .empty, .init(p, showInTree));
    ui.line();
    ui.with(.{ .enabled = !p.flat() and p.unfolded.count() > 0 }).command(.from("Collapse all"), .empty, .init(p, foldAll));
}

/// The one that's shown, if it's in the list.
fn current(p: *const Declarations) ?Item {
    return p.itemOf(p.picked orelse return null);
}

fn openPicked(p: *Declarations) void {
    p.over(p.current(), false);
}

fn openAnother(p: *Declarations) void {
    p.over(p.current(), true);
}

fn showInTree(p: *Declarations) void {
    const x = p.current() orelse return;
    p.reveal(x.from.id.slice(), x.is.name.slice(), null) catch {};
}

fn foldAll(p: *Declarations) void {
    p.unfolded.clearRetainingCapacity();
    p.refold = true;
}

fn copyNames(p: *const Declarations) void {
    const a = p.shared.a;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (p.picks.items) |key| {
        const x = p.itemOf(key) orelse continue;
        if (out.items.len > 0) out.append(a, '\n') catch return;
        out.appendSlice(a, x.is.name.slice()) catch return;
    }
    if (out.items.len > 0) p.shared.copy(out.items);
}

test {
    _ = Tree;
    _ = @import("Rows.zig");
    _ = @import("values.zig");
    _ = @import("instance.zig");
    _ = @import("gaps.zig");
    _ = @import("shaping.zig");
}
