//! The address list: saved game values in groups, updated live. Saved in the project.

const std = @import("std");
const lib_view = @import("lib_view");
const Shared = @import("../../Shared.zig");
const kinds = @import("../../kinds.zig");
const Inspector = @import("Inspector.zig");
const Listing = @import("Listing.zig");
const described = @import("../../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const Addresses = @This();

view: described.Described(Addresses),
shared: *Shared,
list: Listing,
inspector: Inspector,

/// The value being typed in its row.
typing: ?struct { id: u64, what: Typed } = null,
typed: lib_view.Text = .{},

/// Something else has been typed there since, and how many times anything has been.
edited: bool = false,
asked: u64 = 0,

/// What it says with none, till the next build.
none: []const u8 = "",

/// The list's `version` when it was built.
was: u32 = 0,

const Typed = enum { label, value };

const columns = [_]Ui.Column{
    .{ .title = .from("Label"), .part = 30, .digits = 12, .sorts = false },
    .{ .title = .from("Value"), .part = 27, .digits = 8, .sorts = false },
    .{ .title = .from("Address"), .part = 31, .digits = 10, .sorts = false },
    .{ .title = .from("Kind"), .part = 12, .digits = 6, .sorts = false },
};

pub fn open(p: *Addresses, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .list = .init(shared),
        .inspector = .{ .list = &p.list },
    };
    p.view.open(shared, p, .{ .key = .from("addresses"), .title = .from("Addresses"), .icon = .from("bookmark") });
}

pub fn close(p: *Addresses) void {
    p.view.close();
    p.list.deinit();
    p.inspector.deinit();
    p.typed.deinit();
}

/// Adds what other panels have, and picks the first.
pub fn take(p: *Addresses, new: []const Shared.New) void {
    var arena: std.heap.ArenaAllocator = .init(p.shared.a);
    defer arena.deinit();
    p.tryTake(arena.allocator(), new) catch {};
}

fn tryTake(p: *Addresses, a: std.mem.Allocator, new: []const Shared.New) !void {
    const entries = try a.alloc(W.ListEntry, new.len);
    for (entries, new) |*e, x| e.* = .{
        .location = .from(try p.locationOf(a, x)),
        .kind = x.kind,
        .length = if (kinds.isNumber(x.kind)) 0 else std.math.lossyCast(u32, x.size),
        .hex = x.hex,
        .bigEndian = x.big and kinds.hasOrder(x.kind),
    };
    _ = p.list.add(entries);
}

/// By its name or its module if it can be, which is still right the next time the game's started.
fn locationOf(p: *Addresses, a: std.mem.Allocator, x: Shared.New) ![]const u8 {
    if (x.name.len > 0) return x.name;
    if (p.shared.api.addresses().nameOf(x.address)) |name| return a.dupe(u8, name);
    return std.fmt.allocPrint(a, "0x{X}", .{x.address});
}

// What a button or a command does

fn addAddress(p: *Addresses) void {
    if (p.list.add(&.{.{}}) == null) return;
    p.inspector.start(.location);
    p.shared.inspect(p.inspected());
    p.shared.inspecting = true;
}

fn addGroup(p: *Addresses) void {
    p.rename(p.list.add(&.{.{ .group = true }}) orelse return);
}

fn group(p: *Addresses) void {
    p.rename(p.list.group() orelse return);
}

fn rename(p: *Addresses, id: u64) void {
    p.typeIn(id, .label, if (p.list.rowOf(id)) |r| r.entry.label.slice() else "");
}

fn changeValue(p: *Addresses, id: u64) void {
    const now = p.shared.api.addressList().read(id);
    if (now.problem.slice().len == 0) p.typeIn(id, .value, now.text.slice());
}

fn typeIn(p: *Addresses, id: u64, what: Typed, text: []const u8) void {
    p.typed.set(p.shared.a, text) catch return;
    p.typing = .{ .id = id, .what = what };
    p.edited = false;
    p.asked += 1;
}

// Building

fn inspected(p: *Addresses) Shared.Inspected {
    return .{ .ctx = p, .page = &p.view.page, .build = inspect };
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Addresses = @ptrCast(@alignCast(ctx));
    p.list.follow();
    try p.inspector.build(a, ui);
}

pub fn used(p: *Addresses) void {
    p.shared.inspect(p.inspected());
}

pub fn seen(p: *Addresses) void {
    p.list.follow();
    p.view.count(p.list.all.len);
    if (p.was != p.list.version) p.view.changed();
    p.was = p.list.version;
}

pub fn build(p: *Addresses, a: std.mem.Allocator, ui: Ui.View) !void {
    const l = &p.list;
    const add = p.shared.keys.panel.now.addToList.slice();
    p.none = if (add.len == 0) "No addresses. Add one here." else try std.mem.concat(a, u8, &.{ try lib_view.keys.tipped(a, "No addresses. Add one here, or press", add[0..1]), " on something you selected." });
    l.follow();
    const corner = ui.corner();
    corner.with(.{ .key = .from("filter"), .width = 120 }).search("Filter", l.filter.get(), .init(p, setFilter));
    corner.with(.{ .key = .from("address"), .icon = .from("plus"), .tip = .from("Adds an address to the project's list") }).button("Address", .init(p, addAddress));
    corner.with(.{ .key = .from("group"), .icon = .from("plus"), .tip = .from("Adds an address") }).button("Group", .init(p, addGroup));
    corner.with(.{ .key = .from("remove"), .tone = .quiet, .icon = .from("x"), .enabled = l.picked().len > 0, .tip = .from("Remove") }).button("", .init(l, Listing.remove));
    if (l.problem.get().len > 0) ui.with(.{ .key = .from("problem"), .tone = .danger }).text(l.problem.get());

    // Each is read when it's drawn
    ui.live(1, .init(p, values));
    p.commands(ui);
}

fn values(p: *Addresses, ui: Ui.View) void {
    const l = &p.list;
    const t = ui.with(.{ .size = .small, .marked = true }).tableOf(@as([]const Ui.Column, &columns), @as([]const u64, l.keys.items), .init(p, row));
    t.empty(if (l.filtered()) "No matches." else p.none);
    t.picked(.init(p, setPicks));
    t.opened(.init(p, opened));
    if (!l.filtered()) {
        t.tree(@as([]const Ui.Shape, l.shapes.items));
        t.folded(.init(p, fold));
        t.dragged(.init(p, drop));
    }
    if (l.shows) |id| t.show(&[_]u64{id});
}

fn row(p: *Addresses, ui: Ui.View, i: u64) void {
    const l = &p.list;
    if (i >= l.shown.items.len) return;
    const r = &l.all[l.shown.items[@intCast(i)]];
    const e = &r.entry;
    if (p.types(e.id, .label)) p.box(ui) else ui.with(.{ .tone = if (e.group) .second else if (e.label.len > 0) .plain else .soft }).text(Listing.titleOf(r));
    if (e.group) {
        for (0..2) |_| ui.text("");
        return ui.with(.{ .tone = .quiet }).text("group");
    }
    if (p.types(e.id, .value)) p.box(ui) else {
        const now = p.shared.api.addressList().read(e.id);
        // A new one doesn't have an address yet
        const wrong = now.problem.len > 0;
        ui.with(.{ .tone = if (wrong) .danger else .soft }).text(if (!wrong) now.text.slice() else if (e.location.len > 0) "??" else "");
    }
    ui.with(.{ .tone = .soft }).text(e.location.slice());
    ui.with(.{ .tone = .main }).text(kinds.labelOf(e.kind, e.bigEndian));
}

fn types(p: *const Addresses, id: u64, what: Typed) bool {
    return if (p.typing) |t| t.id == id and t.what == what else false;
}

/// A box for typing a label or value, until Enter or another is selected.
fn box(p: *Addresses, ui: Ui.View) void {
    ui.with(.{ .key = .from(std.mem.asBytes(&p.asked)), .grow = 1, .on = true }).field("", p.typed.get(), .init(p, setTyped), .init(p, entered), .none);
}

fn setTyped(p: *Addresses, text: []const u8) void {
    p.typed.set(p.shared.a, text) catch return;
    p.edited = true;
}

fn entered(p: *Addresses, text: []const u8) void {
    p.setTyped(text);
    p.settle();
}

/// Applies the typed text, if there is any.
fn settle(p: *Addresses) void {
    const t = p.typing orelse return;
    p.typing = null;
    if (!p.edited) return;
    switch (t.what) {
        .value => p.list.setValue(t.id, p.typed.get()),
        .label => if (p.list.rowOf(t.id)) |r| {
            var to = r.entry;
            to.label = .from(p.typed.get());
            p.list.update(to);
        },
    }
}

fn setFilter(p: *Addresses, to: []const u8) void {
    p.list.filter.set(p.shared.a, to) catch {};
    p.list.stale = true;
}

fn setPicks(p: *Addresses, keys: []const u64) void {
    p.list.setPicks(keys);
    if (p.typing) |t| if (keys.len != 1 or keys[0] != t.id) p.settle();
}

fn opened(p: *Addresses, id: u64) void {
    const r = p.list.rowOf(id) orelse return;
    if (r.entry.group) p.list.fold(r) else p.changeValue(id);
}

fn fold(p: *Addresses, id: u64, _: bool) void {
    if (p.list.rowOf(id)) |r| p.list.fold(r);
}

fn drop(p: *Addresses, _: u64, to: u64, place: Ui.RowPlace) void {
    p.list.drop(to, place);
}

/// The selected one, if it's the only one and isn't a group.
fn value(p: *Addresses) ?*const W.ListRow {
    const r = p.list.one() orelse return null;
    return if (r.entry.group) null else r;
}

fn spot(p: *Addresses) ?Shared.Spot {
    const r = p.value() orelse return null;
    return .{ .address = p.shared.api.addressList().read(r.entry.id).address.get() orelse return null, .size = kinds.sizeOf(&r.entry) };
}

fn commands(p: *Addresses, ui: Ui.View) void {
    const l = &p.list;
    const one = l.one();
    const any = l.picked().len > 0;
    const is_value = p.value() != null;
    const at = p.spot() != null;
    // The table hears Enter itself
    ui.with(.{ .enabled = one != null, .marked = true, .tip = .from("[[key:Enter]]") }).command(if (one == null or is_value) "Change value" else if (one.?.entry.expanded) "Fold" else "Unfold", &.{}, .init(p, openPicked));
    Shared.places(ui, at, p, spot);
    ui.line();
    Shared.finding(ui, at, p, spot);
    ui.line();
    ui.command("Add address", p.shared.keys.list.now.newAddress.slice(), .init(p, addAddress));
    ui.command("Add group", p.shared.keys.list.now.newGroup.slice(), .init(p, addGroup));
    ui.with(.{ .enabled = any }).command("Group selected", p.shared.keys.list.now.group.slice(), .init(p, group));
    inline for (.{
        .{ "Up", "up", Listing.up },
        .{ "Down", "down", Listing.down },
        .{ "Move into group above", "into", Listing.into },
        .{ "Move out of group", "out", Listing.out },
    }) |x| ui.with(.{ .enabled = any and !l.filtered(), .tip = .from("You can also drag them") }).command(x[0], @field(p.shared.keys.list.now, x[1]).slice(), .init(l, x[2]));
    ui.with(.{ .enabled = one != null }).command("Rename", p.shared.keys.panel.now.change.slice(), .init(p, renamePicked));
    ui.line();
    ui.with(.{ .enabled = is_value }).command("Copy value", p.shared.keys.panel.now.copy.slice(), .init(p, copyValue));
    ui.with(.{ .enabled = at, .tip = .from("The current address") }).command("Copy address", p.shared.keys.panel.now.copyAddress.slice(), .init(p, copyAddress));
    ui.with(.{ .enabled = any, .tone = .danger, .tip = .from("Also deletes what's in the group") }).command("Remove", p.shared.keys.panel.now.delete.slice(), .init(l, Listing.remove));
}

fn openPicked(p: *Addresses) void {
    if (p.list.one()) |r| p.opened(r.entry.id);
}

fn renamePicked(p: *Addresses) void {
    if (p.list.one()) |r| p.rename(r.entry.id);
}

fn copyValue(p: *Addresses) void {
    const now = p.shared.api.addressList().read((p.value() orelse return).entry.id);
    if (now.problem.len == 0) p.shared.copy(now.text.slice());
}

fn copyAddress(p: *Addresses) void {
    if (p.spot()) |at| p.shared.copyAddress(at.address);
}
