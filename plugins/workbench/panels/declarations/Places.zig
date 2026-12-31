//! Every named address, with where it is now or why it wasn't found. Includes the address list's.

const std = @import("std");
const copied = @import("lib_memory").copied;
const Shared = @import("../../Shared.zig");
const Facts = @import("plugins_shared").Facts;
const units = @import("plugins_shared").units;
const listing = @import("plugins_shared").Rows;
const Ui = @import("wraith_ui").Wraith.Ui;

const Places = @This();

shared: *Shared,
rows: listing.Rows(Row),

/// Only the ones that weren't found.
missing: bool = false,

const columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 24, .digits = 10 },
    .{ .title = .from("Kind"), .part = 9, .digits = 8 },
    .{ .title = .from("Address"), .part = 14, .digits = 12 },
    .{ .title = .from("Location"), .part = 27, .digits = 10 },
    .{ .title = .from("Whose"), .part = 13, .digits = 9 },
    .{ .title = .from("Is"), .part = 13, .digits = 6 },
};

const Row = struct {
    key: u64,
    name: []const u8,

    /// Empty while it's nowhere.
    kind: []const u8,
    location: []const u8,
    whose: []const u8,
    address: ?usize,
    problem: []const u8,

    /// Another's had by that name instead.
    hidden: bool,

    fn code(r: Row) bool {
        return std.mem.eql(u8, r.kind, "function");
    }

    /// Its last column.
    fn is(r: Row) []const u8 {
        return if (r.problem.len > 0) r.problem else if (r.hidden) "overridden" else "found";
    }

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.name,
            1 => r.kind,
            2 => if (r.address) |at| units.say(a, "{X}", .{at}) else "",
            3 => r.location,
            4 => r.whose,
            else => r.is(),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .plain,
            1 => .quiet,
            2 => .main,
            4 => .second,
            5 => if (r.problem.len > 0) .danger else if (r.hidden) .quiet else .success,
            else => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.name, b.name),
            1 => listing.words(a.kind, b.kind),
            2 => std.math.order(a.address orelse 0, b.address orelse 0),
            3 => listing.words(a.location, b.location),
            4 => listing.words(a.whose, b.whose),
            else => listing.words(a.is(), b.is()),
        };
    }
};

pub fn init(shared: *Shared) Places {
    return .{ .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 0 }) };
}

pub fn deinit(p: *Places) void {
    p.rows.deinit();
}

/// Shows the ones matching the filter, or only missing ones if `missing` is set.
pub fn table(p: *Places, ui: Ui.View) !void {
    p.rows.restart();
    try p.take();
    try p.rows.table(ui, if (p.missing) "All names found." else "No named addresses yet.", .none);
}

/// The selected one.
pub fn describe(p: *Places, a: std.mem.Allocator, ui: Ui.View) void {
    const f: Facts = .init(ui, a, &p.shared.common, null);
    const one = p.rows.picked() orelse return f.note(.quiet, "Select one to see where it is.");
    _ = f.heading(units.say(a, "Place{s}{s}, from {s}", .{ if (one.kind.len > 0) ", " else "", one.kind, one.whose }), one.name);
    f.say("Location", .plain, one.location);
    if (one.address) |at| f.to("Address", units.say(a, "0x{X}", .{at}), if (one.code()) .{ .code = at } else .{ .hex = .{ .address = at, .size = 1 } });
    if (one.hidden) f.note(.warning, "Another name is used instead.");
    if (one.problem.len > 0) f.note(.danger, one.problem);
}

fn take(p: *Places) !void {
    const all = try copied(p.rows.arena.allocator(), p.shared.api.addresses().list(""));
    for (all) |one| if (!p.missing or one.problem.slice().len > 0) try p.rows.add(.{
        .key = listing.keyOf(.{ one.name.slice(), one.plugin.slice() }),
        .name = one.name.slice(),
        .location = one.location.slice(),
        .whose = try if (one.plugin.optional()) |id| p.rows.text(units.whose(id)) else "Addresses",
        .address = one.address.get(),
        .problem = one.problem.slice(),
        .kind = if (one.kind.get()) |kind| (if (kind == .function) "function" else "data") else "",
        .hidden = one.hidden,
    });
}

const Does = enum { copy, name, address, list };
const O = @import("plugins_shared").offers.Offers(Places, Does, do);

fn do(p: *Places, what: Does) void {
    switch (what) {
        .copy => p.rows.copyPicked(),
        .name => p.copy(0),
        .address => p.copy(2),
        .list => for (p.rows.shown.items) |row| if (p.rows.picks.contains(row.key) and !row.code()) p.shared.list(.{ .name = row.name, .kind = .i32, .size = 4 }),
    }
}

fn copies(p: *const Places) [4]O.Offer {
    const any = p.rows.picked() != null;
    return .{
        .{ .does = .copy, .label = if (any) "Copy" else "Copy all", .keys = p.shared.keys.panel.now.copy, .enabled = p.rows.keys.items.len > 0 },
        .{ .does = .name, .label = "Copy name", .enabled = any },
        .{ .does = .address, .label = "Copy address", .enabled = any },
        .line,
    };
}

fn lists(p: *const Places) [1]O.Offer {
    return .{.{ .does = .list, .label = "Add to address list", .keys = p.shared.keys.panel.now.addToList, .enabled = if (p.rows.picked()) |one| !one.code() else false }};
}

pub fn commands(p: *Places, a: std.mem.Allocator, ui: Ui.View) !void {
    try O.inView(p, a, ui, &p.copies());
    Shared.places(ui, p.spot() != null, p, spot);
    try O.inView(p, a, ui, &p.lists());
}

fn spot(p: *Places) ?Shared.Spot {
    return .{ .address = (p.rows.picked() orelse return null).address orelse return null };
}

/// Copies `column` of each selected one, one per line.
fn copy(p: *Places, column: usize) void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(p.shared.a);
    var said: std.heap.ArenaAllocator = .init(p.shared.a);
    defer said.deinit();
    for (p.rows.shown.items) |row| if (p.rows.picks.contains(row.key)) {
        if (out.items.len > 0) out.append(p.shared.a, '\n') catch return;
        out.appendSlice(p.shared.a, row.text(column, said.allocator())) catch return;
    };
    p.shared.copy(out.items);
}
