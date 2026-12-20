//! The box for adding a component to the selection, searchable by name. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Entities = @import("Entities.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const NewComponent = @This();

entities: *Entities,
asking: bool = false,

/// How many times it's been opened, as it takes the keyboard each time.
asked: u32 = 0,

search: lib_view.Text = .{},

/// The matches from the last build, best first, and the highlighted one.
rows: []const *const W.ComponentInfo = &.{},

at: usize = 0,

/// What `rows` are in.
a: std.mem.Allocator = undefined,

const wide = 480;
const row_h = 42;

pub fn deinit(n: *NewComponent) void {
    n.search.deinit();
}

/// For the selection.
pub fn ask(n: *NewComponent) void {
    if (n.asking) return;
    n.search.clear();
    n.at = 0;
    n.asking = true;
    n.asked +%= 1;
}

/// Whether there are any that the selection doesn't have.
pub fn any(n: *const NewComponent) bool {
    for (n.entities.kinds) |*k| if (!n.entities.has(k.name.slice())) return true;
    return false;
}

/// Covers the whole window while it's open. `a` lasts until the next build.
pub fn build(n: *NewComponent, a: std.mem.Allocator, ui: Ui.View) !void {
    n.rows = &.{};
    n.a = a;
    if (!n.asking) return;
    // It can go while it's asked
    const one = n.entities.of(n.entities.picked) orelse return n.cancel();
    const d = ui.with(.{ .key = .from("new component"), .width = wide }).dialog(.from("ADD COMPONENT"), .init(n, cancel));
    const many = n.entities.picks.items.len;
    d.with(.{ .tone = .quiet }).text(.from(if (many > 1) units.say(a, "To {s} and {d} more", .{ one.name.slice(), many - 1 }) else units.say(a, "To {s}", .{one.name.slice()})));
    n.rows = try n.found(a);
    // What there is can change while it's open
    n.at = @min(n.at, n.rows.len -| 1);
    d.with(.{ .key = .from(units.say(a, "asked {d}", .{n.asked})), .on = true }).finder(.from("Search by name"), .from(n.search.get()), .{
        .count = n.rows.len,
        .height = row_h,
        .at = n.at,
        .seen = 7,
        .full = true,
        .none = .from(if (n.any()) "No matches." else "It has every component."),
    }, .init(n, row), .init(n, typed), .init(n, moved), .init(n, picked));
    const answers = d.with(.{ .key = .from("answers"), .spacing = 6 }).row();
    answers.gap();
    answers.with(.{ .tone = .main, .enabled = n.rows.len > 0 }).button(.from("Add"), .init(n, add));
    answers.button(.from("Cancel"), .init(n, cancel));
}

fn row(n: *NewComponent, ui: Ui.View, i: u64) void {
    if (i >= n.rows.len) return;
    const is = n.rows[@intCast(i)];
    const missing = n.entities.missing(is);
    const says = if (is.applied == .unneeded) "Not needed in this game." else if (is.applied != .yes) "Not used by any plugin in this game." else if (missing) |what| units.say(n.a, "Missing {s}.", .{what}) else is.help.slice();
    const in = ui.with(.{ .grow = 1, .spacing = 1 }).column();
    in.with(.{ .cut = true }).text(is.label);
    in.with(.{ .cut = true, .size = .small, .tone = if (is.applied == .yes and missing != null) .warning else .quiet }).text(.from(says));
}

fn typed(n: *NewComponent, text: skry.String) void {
    n.search.set(n.entities.shared.a, text.slice()) catch return;
    n.at = 0;
}

fn moved(n: *NewComponent, at: u64) void {
    n.at = @intCast(at);
}

fn picked(n: *NewComponent, one: Ui.FinderPick) void {
    n.at = @intCast(one.at);
    n.add();
}

fn add(n: *NewComponent) void {
    if (n.at >= n.rows.len) return;
    n.entities.add(n.rows[n.at]);
    n.cancel();
}

fn cancel(n: *NewComponent) void {
    n.asking = false;
}

/// The ones matching the typed text, in `a`. Ones that do nothing here come after equally good ones.
fn found(n: *const NewComponent, a: std.mem.Allocator) ![]const *const W.ComponentInfo {
    const Row = struct {
        rank: u32,
        is: *const W.ComponentInfo,

        fn before(_: void, x: @This(), y: @This()) bool {
            if (x.rank != y.rank) return x.rank < y.rank;
            return std.ascii.lessThanIgnoreCase(x.is.label.slice(), y.is.label.slice());
        }
    };
    const text = std.mem.trim(u8, n.search.get(), " ");
    var rows: std.ArrayList(Row) = .empty;
    for (n.entities.kinds) |*k| {
        if (n.entities.has(k.name.slice())) continue;
        const fits = lib_view.ranking.of(k.label.slice(), text) orelse lib_view.ranking.of(k.name.slice(), text) orelse continue;
        try rows.append(a, .{ .rank = fits * 2 + @intFromBool(k.applied != .yes or n.entities.missing(k) != null), .is = k });
    }
    std.mem.sort(Row, rows.items, {}, Row.before);
    const out = try a.alloc(*const W.ComponentInfo, rows.items.len);
    for (rows.items, out) |one, *to| to.* = one.is;
    return out;
}
