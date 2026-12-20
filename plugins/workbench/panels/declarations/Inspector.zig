//! The selected declaration: what it is and its members, with live values if its address is set. Values can be edited. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const shaping = @import("shaping.zig");
const Building = @import("Building.zig");
const Call = @import("Call.zig");
const Calls = @import("Calls.zig");
const gaps = @import("gaps.zig");
const instance = @import("instance.zig");
const Listing = @import("Listing.zig");
const NewField = @import("NewField.zig");
const Rows = @import("Rows.zig");
const Tree = @import("Tree.zig");
const values = @import("values.zig");
const words = @import("words.zig");
const units = @import("../../units.zig");
const Shared = @import("../../Shared.zig");
const Facts = @import("../../places/Facts.zig");
const Offers = @import("../../offers.zig").Offers;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;
const handlers = lib_view.handlers;
const keyOf = @import("../Rows.zig").keyOf;
const W = wraith.Wraith;
const Text = lib_view.Text;

const Inspector = @This();

shared: *Shared,
rows: Rows,
calls: Calls,

/// For text and handlers, until the next build.
arena: std.heap.ArenaAllocator,

/// The selected rows' keys, and the one to select and scroll to.
picks: std.ArrayList(u64) = .empty,
shows_row: ?u64 = null,

/// The name of what's shown, and its source.
source: Text = .{},
name: Text = .{},

/// Only rows with names like this are shown.
filter: Text = .{},

/// An instance's address for each type, as typed, by the type's key.
places: std.hash_map.Auto(u64, *Place) = .empty,

/// The row something's being typed in, and what that is.
typing: ?u64 = null,
cell: Cell = .value,
typed: Text = .{},

/// The initial text isn't applied, unless Enter is pressed.
changed: bool = false,

/// How many times a box has been asked for, so each is its own and has the keyboard.
asked: u64 = 0,

/// Changes to the project's types.
building: Building,

/// Asks for another field or member, or a field's type.
new: NewField,

/// Types a field can have: ones from the same source, and public ones too for a project file.
known: [2][]const W.Declared = @splat(&.{}),

/// Why the typed text wasn't applied, or empty.
problem: []const u8 = "",

/// A call that gets the class's instance, whose result goes in `place`.
asking: ?struct { call: *Call, place: *Place } = null,

/// The error from that call.
refused: Text = .{},

/// Another type to show instead, at the end of the frame.
go: ?Go = null,

pub const Cell = enum {
    value,

    /// A field's or member's new name.
    name,

    /// A new struct's name.
    structure,

    /// A member's value.
    member,

    /// The struct's.
    size,

    /// The column it's typed in.
    fn column(x: Cell) ?usize {
        return switch (x) {
            .name => 0,
            .structure => 1,
            .value, .member => 2,
            .size => null,
        };
    }
};

/// The key for typing the size, which isn't in a row.
pub const size_key = 0;

/// Actions on the selection.
pub const Does = enum { define, add, rename, member, retype, as_text, structure, remove, undo, redo, value, instance, go, find, call, cancel, copy_gave, copy_value, copy_name, copy_type, copy_address, copy_offset, list };
pub const Offer = Offers(Inspector, Does, do).Offer;

pub const Go = struct { name: []const u8, at: ?usize };

const Place = struct {
    text: Text = .{},
    at: ?usize = null,
    problem: Text = .{},

    /// When it was last looked up, as anything read on the way can change.
    looked: ?u64 = null,
};

/// Nanoseconds between.
const look_every = 500 * std.time.ns_per_ms;

const columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 30, .digits = 12, .sorts = false },
    .{ .title = .from("Type"), .part = 24, .digits = 8, .sorts = false },
    .{ .title = .from("Value"), .part = 30, .digits = 10, .sorts = false },
    .{ .title = .from("Offset"), .part = 6, .digits = 8, .@"align" = .right, .sorts = false },
    .{ .title = .from("Address"), .part = 12, .digits = 14, .@"align" = .right, .sorts = false, .extra = true },
};

pub fn init(shared: *Shared, group: W.TaskGroup) Inspector {
    const a = shared.a;
    return .{
        .shared = shared,
        .rows = .{ .a = a, .api = shared.api, .group = group, .outlines = .{ .a = a, .api = shared.api }, .addresses = .{ .a = a, .api = shared.api }, .arena = .init(a) },
        .calls = .{ .shared = shared },
        .building = .{ .shared = shared },
        .new = .{ .arena = .init(a) },
        .arena = .init(a),
    };
}

/// Its task group has ended.
pub fn deinit(x: *Inspector) void {
    const a = x.shared.a;
    if (x.asking) |one| one.call.destroy();
    x.calls.deinit();
    x.building.deinit();
    x.new.deinit();
    x.rows.deinit();
    x.picks.deinit(a);
    x.arena.deinit();
    for ([_]*Text{ &x.source, &x.name, &x.filter, &x.typed, &x.refused }) |t| t.deinit();
    var it = x.places.valueIterator();
    while (it.next()) |p| {
        p.*.text.deinit();
        p.*.problem.deinit();
        a.destroy(p.*);
    }
    x.places.deinit(a);
}

/// Shows `name` from `source`, at `at` if there's one, or where it last was.
pub fn show(x: *Inspector, source: []const u8, name: []const u8, at: ?usize) !void {
    const a = x.shared.a;
    try x.source.set(a, source);
    try x.name.set(a, name);
    x.typing = null;
    x.problem = "";
    x.picks.clearRetainingCapacity();
    x.shows_row = null;
    const to = at orelse return;
    const p = try x.placeOf();
    const said = try std.fmt.allocPrint(a, "0x{X}", .{to});
    defer a.free(said);
    try p.text.set(a, said);
    p.looked = null;
}

pub fn shows(x: *const Inspector, source: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, x.source.get(), source) and std.mem.eql(u8, x.name.get(), name);
}

fn placeOf(x: *Inspector) !*Place {
    const a = x.shared.a;
    const slot = try x.places.getOrPut(a, keyOf(.{ x.source.get(), x.name.get() }));
    if (slot.found_existing) return slot.value_ptr.*;
    errdefer x.places.removeByPtr(slot.key_ptr);
    const p = try a.create(Place);
    p.* = .{};
    slot.value_ptr.* = p;
    return p;
}

pub fn build(x: *Inspector, in: Ui.View, listed: *const Listing) !void {
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    const name = x.name.get();
    x.answered();
    const from = listed.find(x.source.get()) orelse {
        x.rows.clear();
        x.calls.none();
        return in.with(.{ .tone = .quiet }).text(.from(if (name.len == 0) "Select something to see its type and value." else "Its source is gone."));
    };
    const ui = in.with(.{ .key = .from(name), .spacing = 4 }).column();
    const f: Facts = .init(ui, a, x.shared, null);
    const outline = x.outlined();
    const info = &from.info;
    x.known = .{ from.all, &.{} };
    if (x.builds() and !std.mem.eql(u8, x.source.get(), Listing.project)) {
        if (listed.find(Listing.project)) |public| x.known[1] = public.all;
    }
    const tools = title(&f, info, name, outline);
    const place = if (outline) |o| (if (words.hasFields(o.kind)) x.placeOf() catch null else null) else null;
    if (outline) |o| if (info.origin == .runtime and hasStatics(o)) {
        tools.with(.{ .key = .from("statics"), .size = .small, .tip = .from("Finds its statics. May run the class's static constructor") }).button(.from("Read statics"), .init(x, wantStatics));
    };
    try x.about(&f, place, outline);
    f.room("Filter").with(.{ .key = .from("filter"), .grow = 1, .tip = .from("Shows only fields, members and functions with names like this") }).field(.from("Name"), .from(x.filter.get()), .init(x, typeFilter), .none, .none);
    x.rows.filter = x.filter.get();
    x.rows.finds = info.origin != .runtime;
    x.rows.shows_gaps = x.builds();
    x.rows.adding = x.builds();
    try x.rows.make(x.source.get(), name, if (place) |p| p.at else null);
    x.table(ui);
    const function = x.functionOf(outline);
    if (function) |row| x.calls.pick(x.source.get(), row.full, row.params, if (place) |p| p.text.get() else "") else x.calls.none();
    try x.calls.build(a, ui, &x.rows);
    try x.offers(ui);
    try x.new.build(x, a, ui);
}

/// Its details, once they've been read.
pub fn outlined(x: *Inspector) ?W.TypeOutline {
    const answer = x.rows.outlines.get(x.rows.group, x.source.get(), x.name.get()) orelse return null;
    return answer.is;
}

/// The function that's shown, or selected in a type, if it can be called.
fn functionOf(x: *const Inspector, outline: ?W.TypeOutline) ?Rows.Row {
    const rows = x.rows.all.items;
    const row = if (outline != null and outline.?.kind == .function) (if (rows.len > 0) rows[0] else return null) else x.picked() orelse return null;
    return if (row.what == .function and row.full.len > 0) row else null;
}

/// The first that is.
pub fn picked(x: *const Inspector) ?Rows.Row {
    for (x.rows.keys.items, x.rows.all.items) |key, row| if (x.has(key)) return row;
    return null;
}

pub fn has(x: *const Inspector, key: u64) bool {
    return std.mem.findScalar(u64, x.picks.items, key) != null;
}

/// Selects only this, and scrolls to it.
pub fn pick(x: *Inspector, key: u64) void {
    x.picks.clearRetainingCapacity();
    x.picks.append(x.shared.a, key) catch {};
    x.shows_row = key;
}

fn setPicks(x: *Inspector, keys: skry.ConstSlice(u64)) void {
    x.shows_row = null;
    x.picks.clearRetainingCapacity();
    x.picks.appendSlice(x.shared.a, keys.slice()) catch {};
}

/// What it is. Returns the space next to its name.
fn title(f: *const Facts, from: *const W.TypeSourceInfo, name: []const u8, outline: ?W.TypeOutline) Ui.View {
    const short = Tree.shortOf(name);
    var said: std.Io.Writer.Allocating = .init(f.a);
    if (outline) |o| {
        said.writer.print("{s}", .{words.kind(o.kind)}) catch {};
        if (o.base.slice().len > 0) said.writer.print(": {s}", .{o.base.slice()}) catch {};
        if (o.size.get()) |size| said.writer.print(", {d} byte{s}", .{ size, if (size == 1) "" else "s" }) catch {};
    }
    said.writer.print("{s}in {s}", .{ if (said.written().len > 0) ", " else "", from.title.slice() }) catch {};
    if (outline) |o| if (o.file.slice().len > 0) said.writer.print(", {s}", .{o.file.slice()}) catch {};
    const tools = f.heading(said.written(), short);
    if (short.len < name.len) f.note(.main, name);
    if (outline) |o| if (o.doc.slice().len > 0) f.note(.soft, o.doc.slice());
    return tools;
}

fn hasStatics(o: W.TypeOutline) bool {
    for (o.rows.slice()) |one| if (one.kind == .variable and one.value.get() == null) return true;
    return false;
}

fn wantStatics(x: *Inspector) void {
    const o = x.outlined() orelse return;
    for (o.rows.slice()) |*one| if (one.kind == .variable) x.rows.want(one.fullName.slice());
}

/// How big it is, and where one is.
fn about(x: *Inspector, f: *const Facts, place: ?*Place, outline: ?W.TypeOutline) !void {
    if (outline) |o| if (x.builds() and o.kind == .structure) if (o.size.get()) |now| {
        const is_typed = x.typing == size_key;
        const size = f.room("Size").with(.{ .key = .from("size"), .grow = 1, .tip = .from("Size in bytes, with padding") });
        size.field(.empty, .from(if (is_typed) x.typed.get() else units.say(f.a, "0x{X}", .{now})), .init(x, typeSize), .none, .init(x, done));
    };
    if (place) |p| {
        x.look(p, false) catch {};
        const row = f.room("Address");
        row.with(.{ .key = .from("at"), .grow = 1 }).field(.from("Address or [pointer]"), .from(p.text.get()), .init(x, typeAt), .none, .none);
        if (instance.of(&x.rows, x.source.get(), x.name.get())) |one| {
            row.with(.{ .key = .from("instance"), .size = .small, .tip = .from(units.say(f.a, "Go to the {s} of {s}", .{ if (one.called) "result" else "value", one.full })), .enabled = x.asking == null }).button(.from("Instance"), .init(x, toInstance));
        }
        if (x.asking) |one| if (one.place == p) f.note(.quiet, "Waiting for the game...");
        if (p.problem.get().len > 0) f.note(.danger, p.problem.get()) else if (p.at) |at| f.say("Address", .soft, units.say(f.a, "0x{X}", .{at}));
    }
    if (x.problem.len > 0) f.note(.danger, x.problem);
}

fn typeAt(x: *Inspector, to: skry.String) void {
    const p = x.placeOf() catch return;
    p.text.set(x.shared.a, to.slice()) catch return;
    x.look(p, true) catch {};
}

fn typeFilter(x: *Inspector, to: skry.String) void {
    x.filter.set(x.shared.a, to.slice()) catch {};
}

fn typeSize(x: *Inspector, to: skry.String) void {
    x.typing = size_key;
    x.cell = .size;
    x.type_(to);
}

fn toInstance(x: *Inspector) void {
    if (x.asking != null) return;
    x.goTo(instance.of(&x.rows, x.source.get(), x.name.get()) orelse return);
}

/// Looks at what `one` has, or gives once it's been called on the game's thread.
fn goTo(x: *Inspector, one: instance.Instance) void {
    const a = x.shared.a;
    x.problem = "";
    const p = x.placeOf() catch return;
    if (!one.called) {
        const text = one.location(a) catch return;
        defer a.free(text);
        p.text.set(a, text) catch return;
        p.looked = null;
        return;
    }
    if (x.asking != null) return;
    const call = Call.create(a, x.shared.api, x.source.get(), one.full, 0) catch return;
    call.start(.game);
    x.asking = .{ .call = call, .place = p };
}

/// Takes what `goTo` called for, once it's there.
fn answered(x: *Inspector) void {
    const one = x.asking orelse return;
    if (one.call.state() != .idle) return;
    defer {
        one.call.destroy();
        x.asking = null;
    }
    const a = x.shared.a;
    const said = one.call.said.get();
    if (one.call.failed or std.mem.eql(u8, said, "null")) {
        x.refused.set(a, if (one.call.failed) said else "Returned null") catch return;
        x.problem = x.refused.get();
        return;
    }
    // Where it is, then its class
    one.place.text.set(a, said[0 .. std.mem.findScalar(u8, said, ' ') orelse said.len]) catch return;
    one.place.looked = null;
}

fn look(x: *Inspector, p: *Place, is_new: bool) !void {
    const now = units.nanos(x.shared.api);
    if (!is_new) if (p.looked) |at| if (now - at < look_every) return;
    p.looked = now;
    const a = x.shared.a;
    const text = std.mem.trim(u8, p.text.get(), " ");
    p.at = null;
    if (text.len == 0) return p.problem.set(a, "");
    const at = x.shared.api.addresses().find(.from(text), .empty).get() catch |err| {
        const why = rt.explanation(x.shared.api.runtime(), err);
        return p.problem.set(a, if (why.len > 0) why else @errorName(err));
    };
    if (at != 0) p.at = at;
    try p.problem.set(a, if (at == 0) "Null" else "");
}

fn table(x: *Inspector, ui: Ui.View) void {
    const t = ui.with(.{ .key = .from("made of"), .size = .small }).tableOf(.from(@as([]const Ui.Column, &columns)), .from(@as([]const u64, x.rows.keys.items)), .init(x, rowOf));
    t.tree(.from(@as([]const Ui.Shape, x.rows.shapes.items)));
    t.folded(.init(x, setFolded));
    t.picked(.init(x, setPicks));
    t.opened(.init(x, opened));
    if (x.shows_row) |key| t.show(.from(&[_]u64{key}));
}

fn rowOf(x: *Inspector, ui: Ui.View, i: u64) void {
    if (i >= x.rows.all.items.len) return;
    x.put(x.arena.allocator(), ui, x.rows.all.items[@intCast(i)]) catch {};
}

fn put(x: *Inspector, a: std.mem.Allocator, ui: Ui.View, row: Rows.Row) !void {
    const column = if (x.typing == row.key) x.cell.column() else null;
    if (column == 0) x.box(ui) else ui.with(.{ .tone = switch (row.what) {
        .group => .second,
        .note, .range, .gap, .adding => .quiet,
        .base => .soft,
        else => .plain,
    } }).text(.from(row.name));
    if (column == 1) x.box(ui) else if (row.what == .gap) {
        var bytes: [8]u8 = undefined;
        ui.with(.{ .tone = .quiet }).text(.from(gaps.hex(a, x.rows.bytesOf(row, &bytes))));
    } else ui.with(.{ .tone = .main }).text(.from(row.type));
    if (column == 2) x.box(ui) else try x.value(a, ui, row);
    ui.with(.{ .tone = .quiet }).text(.from(if (row.offset) |by| (if (row.slot.bits > 0) units.say(a, "+0x{X}.{d}", .{ by, row.slot.bit }) else units.say(a, "+0x{X}", .{by})) else ""));
    ui.with(.{ .tone = .quiet }).text(.from(if (row.at) |at| units.say(a, "{X}", .{at}) else ""));
}

/// Its value, or a choice if it's one of a few.
fn value(x: *Inspector, a: std.mem.Allocator, ui: Ui.View, row: Rows.Row) !void {
    const said = x.rows.valueOf(row, a) catch return ui.with(.{ .tone = .quiet }).text(.from("can't be read"));
    if (Rows.isNamed(row)) if (x.rows.numberOf(row)) |now| {
        return ui.with(.{ .grow = 1, .size = .small }).find(.empty, .from(said), now, try handlers.offered(a, choices, .{ x, row.key }), try handlers.found(a, choose, .{ x, row.key }));
    } else |_| {};
    const known = row.value != null or row.at != null;
    const tone: Ui.Tone = if (!known or row.what == .gap) .quiet else if (row.value != null or row.slot.isNumber()) .plain else .soft;
    ui.with(.{ .tone = tone }).text(.from(said));
}

fn choices(x: *Inspector, key: u64) []const Ui.Choice {
    const row = x.rows.find(key) orelse return &.{};
    return x.rows.choices(row.slot.opens, x.arena.allocator()) catch &.{};
}

fn choose(x: *Inspector, key: u64, to: i64) void {
    var buf: [24]u8 = undefined;
    x.write(x.rows.find(key) orelse return, std.fmt.bufPrint(&buf, "{d}", .{to}) catch unreachable);
}

fn setFolded(x: *Inspector, key: u64, _: bool) void {
    x.rows.turn(key);
}

/// Double clicked, or Enter pressed on.
fn opened(x: *Inspector, key: u64) void {
    const i = std.mem.findScalar(u64, x.rows.keys.items, key) orelse return;
    const row = x.rows.all.items[i];
    if (x.rows.shapes.items[i].folds) return x.rows.turn(key);
    if (shaping.opened(x, row)) return;
    if (!Rows.types(row)) {
        if (row.full.len > 0 and row.at == null) x.rows.want(row.full);
        return;
    }
    if (row.slot.holds != .flag) return x.edit(row);
    const now = x.rows.valueOf(row, x.arena.allocator()) catch return;
    x.write(row, if (std.mem.eql(u8, now, "true")) "false" else "true");
}

/// Has `row`'s value typed where it is.
fn edit(x: *Inspector, row: Rows.Row) void {
    const now = x.rows.valueOf(row, x.arena.allocator()) catch "";
    // Without the number after a name
    const end = if (row.slot.opens.len > 0) std.mem.findScalar(u8, now, ' ') orelse now.len else now.len;
    x.begin(row.key, .value, if (row.slot.isText() and now.len > 1) now[1 .. now.len - 1] else now[0..end]);
}

/// Has `cell` of the row of `key` typed, from `now`.
pub fn begin(x: *Inspector, key: u64, cell: Cell, now: []const u8) void {
    x.typed.set(x.shared.a, now) catch return;
    x.typing = key;
    x.cell = cell;
    x.changed = false;
    x.asked += 1;
}

/// The box for what's being typed.
fn box(x: *Inspector, ui: Ui.View) void {
    ui.with(.{ .key = .from(std.mem.asBytes(&x.asked)), .grow = 1, .on = true }).field(.empty, .from(x.typed.get()), .init(x, type_), .init(x, entered), .init(x, done));
}

fn type_(x: *Inspector, to: skry.String) void {
    x.typed.set(x.shared.a, to.slice()) catch return;
    x.changed = true;
}

/// Enter keeps the initial text too.
fn entered(x: *Inspector, _: skry.String) void {
    if (x.cell != .value) x.changed = true;
}

fn done(x: *Inspector, escaped: bool) void {
    const key = x.typing orelse return;
    const is_changed = x.changed;
    x.typing = null;
    x.changed = false;
    if (escaped or !is_changed) return;
    if (x.cell == .size) return shaping.resize(x);
    const row = x.rows.find(key) orelse return;
    if (x.cell == .value) x.write(row, x.typed.get()) else shaping.accept(x, row);
}

/// It's from the project, so it can also be edited here.
pub fn builds(x: *const Inspector) bool {
    return Listing.isProject(x.source.get());
}

fn write(x: *Inspector, row: Rows.Row, to: []const u8) void {
    x.problem = "";
    if (!Rows.types(row)) return;
    x.tryWrite(row, to) catch |err| {
        x.problem = switch (err) {
            error.NotOne => "Not a valid value",
            error.TooBig => "Not enough room",
            error.OutOfMemory => "Out of memory",
            error.AsmThere => "Asm is written there. Use Restore original first",
            else => "Can't write it",
        };
    };
}

fn tryWrite(x: *Inspector, row: Rows.Row, to: []const u8) !void {
    const a = x.shared.a;
    const bytes = try x.rows.typedOver(a, row, to);
    defer a.free(bytes);
    const said = try std.fmt.allocPrint(a, "Set {s}", .{row.name});
    defer a.free(said);
    try x.shared.patches.set(said, row.at.?, bytes);
}

/// Actions on the first selected row. Copying uses all of them.
fn offers(x: *Inspector, ui: Ui.View) !void {
    const a = x.arena.allocator();
    var all: std.ArrayList(Offer) = .empty;
    const row = x.picked() orelse Rows.Row{ .key = 0, .what = .note, .name = "" };
    if (x.builds()) try shaping.offers(x, a, &all, row);
    try all.append(a, .{ .does = .value, .label = "Change value", .keys = if (x.builds()) .empty else x.shared.keys.panel.now.change, .enabled = Rows.types(row) });
    if (x.instanceAt(row)) |its| try all.append(a, .{ .does = .instance, .label = if (its.called) "Show result" else "Show value", .enabled = x.asking == null });
    if (row.slot.opens.len > 0) try all.append(a, .{ .does = .go, .label = "Show type" });
    if (row.full.len > 0 and row.at == null) try all.append(a, .{ .does = .find, .label = if (row.what == .function) "Find code" else "Read value" });
    try x.calls.offers(a, &all);
    try all.appendSlice(a, &.{
        .line,
        .{ .does = .copy_value, .label = "Copy value", .keys = x.shared.keys.panel.now.copy, .enabled = row.value != null or row.at != null },
        .{ .does = .copy_name, .label = "Copy name", .enabled = row.name.len > 0 and row.what != .note and row.what != .gap and row.what != .adding, .tip = "The name to use in location text" },
        .{ .does = .copy_type, .label = "Copy type", .enabled = row.type.len > 0 },
        .{ .does = .copy_address, .label = "Copy address", .enabled = row.at != null },
        .{ .does = .copy_offset, .label = "Copy offset", .enabled = row.offset != null },
        .line,
    });
    try Offers(Inspector, Does, do).inView(x, a, ui, all.items);
    Shared.places(ui, row.at != null, x, spot);
    try Offers(Inspector, Does, do).inView(x, a, ui, &.{.{ .does = .list, .label = "Add to address list", .keys = x.shared.keys.panel.now.addToList, .enabled = row.slot.size > 0 and row.what != .function and (row.at != null or row.full.len > 0) }});
}

fn instanceAt(x: *Inspector, row: Rows.Row) ?instance.Instance {
    return if (row.full.len > 0) instance.at(&x.rows, x.source.get(), x.name.get(), row.full) else null;
}

fn spot(x: *Inspector) ?Shared.Spot {
    const row = x.picked() orelse return null;
    return .{ .address = row.at orelse return null, .size = @max(row.slot.size, 1) };
}

fn do(x: *Inspector, does: Does) void {
    switch (does) {
        .call => return x.calls.start(),
        .cancel => return x.calls.cancel(),
        .copy_gave => return x.calls.copyGave(),
        .undo => return x.shared.api.history().undo(),
        .redo => return x.shared.api.history().redo(),
        .add => return shaping.another(x),
        else => {},
    }
    const row = x.picked() orelse return;
    switch (does) {
        .call, .cancel, .copy_gave, .undo, .redo, .add => unreachable,
        .define, .rename, .member, .retype, .as_text, .structure, .remove => shaping.do(x, does, row),
        .value => x.edit(row),
        .instance => if (x.instanceAt(row)) |its| x.goTo(its),
        .go => x.go = .{ .name = row.slot.opens, .at = x.pointee(row) },
        .find => x.rows.want(row.full),
        .copy_value => x.copy(.value),
        .copy_name => x.copy(.name),
        .copy_type => x.copy(.type),
        .copy_address => x.copy(.address),
        .copy_offset => x.copy(.offset),
        .list => x.shared.list(.{ .address = row.at orelse 0, .name = row.full, .kind = row.slot.kind(), .size = row.slot.size, .hex = row.slot.pointer }),
    }
}

const Said = enum { value, name, type, address, offset };

/// Copies `what` of each selected row, one per line.
fn copy(x: *Inspector, what: Said) void {
    const a = x.shared.a;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    for (x.rows.keys.items, x.rows.all.items) |key, row| {
        if (!x.has(key)) continue;
        const text = switch (what) {
            .value => x.rows.valueOf(row, arena.allocator()) catch "",
            .name => if (row.what == .note) "" else if (row.full.len > 0) row.full else row.name,
            .type => row.type,
            .address => if (row.at) |at| units.say(arena.allocator(), "0x{X}", .{at}) else "",
            .offset => if (row.offset) |by| units.say(arena.allocator(), "0x{X}", .{by}) else "",
        };
        if (text.len == 0) continue;
        if (out.items.len > 0) out.append(a, '\n') catch return;
        out.appendSlice(a, text) catch return;
    }
    if (out.items.len > 0) x.shared.copy(out.items);
}

/// The address of the object `row` is or points to, if it has the right type.
fn pointee(x: *Inspector, row: Rows.Row) ?usize {
    const at = row.at orelse return null;
    if (row.slot.items != null or row.slot.holds != .structure) return null;
    if (!row.slot.pointer) return at;
    const to = values.word(x.shared.api.memory(), at) catch return null;
    return if (to == 0) null else to;
}
