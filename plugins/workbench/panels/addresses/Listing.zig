//! The address list as shown: a copy, its rows, and commands for the selected ones. Tool thread only.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const copied = @import("lib_memory").copied;
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const W = @import("wraith").Wraith;
const Row = W.ListRow;
const Text = @import("lib_view").Text;

const Listing = @This();

shared: *Shared,

/// All of them, with their text in `arena`.
arena: std.heap.ArenaAllocator,
all: []const Row = &.{},

/// The list's `changes` when they were taken.
changes: ?u32 = null,

/// The indices in `all` of those with a row, with their keys and tree shapes.
shown: std.ArrayList(usize) = .empty,
keys: std.ArrayList(u64) = .empty,
shapes: std.ArrayList(Ui.Shape) = .empty,

/// The selected ones, and the one to select and scroll to, like a new one.
picks: std.hash_map.Auto(u64, void) = .empty,
shows: ?u64 = null,
filter: Text = .{},

/// `shown` needs rebuilding.
stale: bool = true,

/// Goes up when `shown` is rebuilt.
version: u32 = 0,

/// The selection when last asked for.
chosen: std.ArrayList(u64) = .empty,

/// Why the last change couldn't be, else empty.
problem: Text = .{},

pub fn init(shared: *Shared) Listing {
    return .{ .shared = shared, .arena = .init(shared.a) };
}

pub fn deinit(l: *Listing) void {
    const a = l.shared.a;
    l.arena.deinit();
    l.shown.deinit(a);
    l.keys.deinit(a);
    l.shapes.deinit(a);
    l.filter.deinit();
    l.picks.deinit(a);
    l.chosen.deinit(a);
    l.problem.deinit();
}

fn list(l: *const Listing) W.AddressList {
    return l.shared.api.addressList();
}

/// Once a frame, before it's drawn.
pub fn follow(l: *Listing) void {
    const now = l.list().changes();
    if (l.changes != now) {
        l.all = &.{};
        _ = l.arena.reset(.retain_capacity);
        if (copied(l.arena.allocator(), l.list().rows())) |rows| {
            l.all = rows.slice();
            l.changes = now;
        } else |_| {}
        l.stale = true;
    }
    if (!l.stale) return;
    l.clearShown();
    l.arrange() catch return l.clearShown();
    l.stale = false;
    l.version +%= 1;
}

fn clearShown(l: *Listing) void {
    l.shown.clearRetainingCapacity();
    l.keys.clearRetainingCapacity();
    l.shapes.clearRetainingCapacity();
}

/// They're looked through, so it isn't a tree.
pub fn filtered(l: *const Listing) bool {
    return l.filter.get().len > 0;
}

fn arrange(l: *Listing) !void {
    const a = l.shared.a;
    // How deep the folded group is that they're in
    var folded: ?u32 = null;
    for (l.all, 0..) |*r, i| {
        if (l.filtered()) {
            if (r.entry.group or !has(r, l.filter.get())) continue;
        } else {
            if (folded) |depth| if (r.depth > depth) continue;
            folded = if (r.entry.group and !r.entry.expanded) r.depth else null;
            try l.shapes.append(a, .{ .depth = r.depth, .folds = r.entry.group, .open = r.entry.expanded, .takes = r.entry.group });
        }
        try l.shown.append(a, i);
        try l.keys.append(a, r.entry.id);
    }
}

fn has(r: *const Row, part: []const u8) bool {
    for ([_][]const u8{ r.entry.label.slice(), r.fullName.slice(), r.entry.location.slice() }) |text| if (std.ascii.findIgnoreCase(text, part) != null) return true;
    return false;
}

/// Its name in the list.
pub fn titleOf(r: *const Row) []const u8 {
    if (r.entry.label.slice().len > 0) return r.entry.label.slice();
    if (r.entry.group) return if (r.entry.name.slice().len > 0) r.entry.name.slice() else "Group";
    if (r.fullName.slice().len > 0) return r.fullName.slice();
    return if (r.entry.location.slice().len > 0) r.entry.location.slice() else "New address";
}

pub fn rowOf(l: *const Listing, id: u64) ?*const Row {
    return &l.all[l.placeOf(id) orelse return null];
}

fn placeOf(l: *const Listing, id: u64) ?usize {
    for (l.all, 0..) |*r, i| if (r.entry.id == id) return i;
    return null;
}

/// The selected ones with a row, in order. Valid until the next call.
pub fn picked(l: *Listing) []const u64 {
    l.chosen.clearRetainingCapacity();
    for (l.keys.items) |id| if (l.picks.contains(id)) l.chosen.append(l.shared.a, id) catch break;
    return l.chosen.items;
}

/// Selects only this one, and scrolls to it.
pub fn pick(l: *Listing, id: u64) void {
    l.setPicks(&.{id});
    l.shows = id;
}

pub fn setPicks(l: *Listing, ids: []const u64) void {
    l.picks.clearRetainingCapacity();
    for (ids) |id| l.picks.put(l.shared.a, id, {}) catch return;
}

/// The selected one, if it's the only one.
pub fn one(l: *Listing) ?*const Row {
    const ids = l.picked();
    return if (ids.len == 1) l.rowOf(ids[0]) else null;
}

// Changes

fn complain(l: *Listing, what: []const u8, err: anyerror) void {
    const a = l.shared.a;
    const said = std.fmt.allocPrint(a, "{s}: {s}", .{ what, l.shared.why(err) }) catch return;
    defer a.free(said);
    l.problem.set(a, said) catch {};
}

pub fn update(l: *Listing, to: W.ListEntry) void {
    l.problem.clear();
    l.tryUpdate(to) catch |err| l.complain("Can't change it", err);
}

fn tryUpdate(l: *Listing, to: W.ListEntry) !void {
    const title = try l.titled("Change", to.id);
    defer l.shared.a.free(title);
    try l.shared.listed.change(title, put, .{ l, to });
}

fn put(l: *Listing, to: W.ListEntry) !void {
    try l.list().update(to).check();
}

/// Like `Change player.health`, the caller's to free.
fn titled(l: *const Listing, what: []const u8, id: u64) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(l.shared.a, "{s} {s}", .{ what, if (l.rowOf(id)) |r| titleOf(r) else "address" });
}

pub fn setValue(l: *Listing, id: u64, text: []const u8) void {
    l.problem.clear();
    l.trySet(id, text) catch |err| l.complain("Can't set it", err);
}

fn trySet(l: *Listing, id: u64, text: []const u8) !void {
    const r = l.rowOf(id) orelse return;
    const title = try l.titled("Set", id);
    defer l.shared.a.free(title);
    try l.shared.listed.setValue(title, &r.entry, text);
}

pub fn fold(l: *Listing, r: *const Row) void {
    var to = r.entry;
    to.expanded = !to.expanded;
    l.problem.clear();
    l.put(to) catch |err| l.complain("Can't fold it", err);
}

/// Adds entries after the selected one, or inside it if it's a group. Selects and returns the first.
pub fn add(l: *Listing, entries: []const W.ListEntry) ?u64 {
    var parent: u64 = 0;
    var after: u64 = 0;
    if (l.one()) |r| {
        if (r.entry.group) parent = r.entry.id else {
            parent = r.parent;
            after = r.entry.id;
        }
    }
    l.problem.clear();
    if (entries.len == 0) return null;
    const title = if (entries.len > 1) "Add addresses" else if (entries[0].group) "Add group" else "Add address";
    const first = l.shared.listed.change(title, tryAdd, .{ l, entries, parent, after }) catch |err| {
        l.complain("Can't add it", err);
        return null;
    };
    l.pick(first);
    // Filtered, they might not have rows
    l.filter.clear();
    l.stale = true;
    if (parent != 0) if (l.rowOf(parent)) |r| if (!r.entry.expanded) l.fold(r);
    return first;
}

/// Returns the first one's id.
fn tryAdd(l: *Listing, entries: []const W.ListEntry, parent: u64, after: u64) !u64 {
    return (try l.list().add(.from(entries), parent, after).get()).slice()[0];
}

pub fn remove(l: *Listing) void {
    const ids = l.picked();
    if (ids.len == 0) return;
    l.problem.clear();
    l.shared.listed.change(if (ids.len > 1) "Remove addresses" else "Remove address", tryRemove, .{ l, ids }) catch |err| return l.complain("Can't delete them", err);
    l.picks.clearRetainingCapacity();
}

fn tryRemove(l: *Listing, ids: []const u64) !void {
    l.list().remove(.from(ids));
}

/// Moves the selected ones into `parent`, before `before`, or last for 0.
fn moveTo(l: *Listing, parent: u64, before: u64) void {
    l.problem.clear();
    l.shared.listed.change("Move addresses", tryMove, .{ l, l.picked(), parent, before }) catch |err| l.complain("Can't move them", err);
}

fn tryMove(l: *Listing, ids: []const u64, parent: u64, before: u64) !void {
    try l.list().move(.from(ids), parent, before).check();
}

/// Puts them in a new group, where the first one is, and returns it.
pub fn group(l: *Listing) ?u64 {
    const ids = l.picked();
    if (ids.len == 0) return null;
    const parent = (l.rowOf(ids[0]) orelse return null).parent;
    l.problem.clear();
    return l.shared.listed.change("Group addresses", tryGroup, .{ l, ids, parent }) catch |err| {
        l.complain("Can't group them", err);
        return null;
    };
}

fn tryGroup(l: *Listing, ids: []const u64, parent: u64) !u64 {
    const to = l.list();
    const made = (try to.add(.from(&[_]W.ListEntry{.{ .group = true }}), parent, 0).get()).slice()[0];
    try to.move(.from(&[_]u64{made}), parent, ids[0]).check();
    try to.move(.from(ids), made, 0).check();
    l.pick(made);
    return made;
}

/// The next sibling of `all[i]`.
fn next(l: *const Listing, i: usize) ?usize {
    var at = i + 1;
    while (at < l.all.len and l.all[at].depth > l.all[i].depth) at += 1;
    return if (at < l.all.len and l.all[at].depth == l.all[i].depth) at else null;
}

fn previous(l: *const Listing, i: usize) ?usize {
    var at = i;
    while (at > 0) {
        at -= 1;
        if (l.all[at].depth < l.all[i].depth) return null;
        if (l.all[at].depth == l.all[i].depth) return at;
    }
    return null;
}

fn idAt(l: *const Listing, i: ?usize) u64 {
    return if (i) |x| l.all[x].entry.id else 0;
}

/// Moves them above the closest one that isn't selected.
pub fn up(l: *Listing) void {
    const ids = l.picked();
    if (ids.len == 0) return;
    var i = l.placeOf(ids[0]) orelse return;
    const parent = l.all[i].parent;
    while (l.previous(i)) |p| : (i = p) if (!l.picks.contains(l.idAt(p))) return l.moveTo(parent, l.idAt(p));
}

pub fn down(l: *Listing) void {
    const ids = l.picked();
    if (ids.len == 0) return;
    var i = l.placeOf(ids[ids.len - 1]) orelse return;
    const parent = l.all[i].parent;
    while (l.next(i)) |n| : (i = n) if (!l.picks.contains(l.idAt(n))) return l.moveTo(parent, l.idAt(l.next(n)));
}

/// Last into the group just above them.
pub fn into(l: *Listing) void {
    const ids = l.picked();
    if (ids.len == 0) return;
    var i = l.placeOf(ids[0]) orelse return;
    while (l.previous(i)) |p| : (i = p) {
        if (l.picks.contains(l.idAt(p))) continue;
        if (l.all[p].entry.group) l.moveTo(l.idAt(p), 0);
        return;
    }
}

/// After the group they're in.
pub fn out(l: *Listing) void {
    const ids = l.picked();
    if (ids.len == 0) return;
    const first = l.rowOf(ids[0]) orelse return;
    const in = l.placeOf(first.parent) orelse return;
    l.moveTo(l.all[in].parent, l.idAt(l.next(in)));
}

/// Where they're dropped, by `to`.
pub fn drop(l: *Listing, to: u64, where: Ui.RowPlace) void {
    const i = l.placeOf(to) orelse return;
    const parent = l.all[i].parent;
    switch (where) {
        .before => l.moveTo(parent, to),
        .after => l.moveTo(parent, l.idAt(l.next(i))),
        .into => l.moveTo(to, 0),
        else => {},
    }
}
