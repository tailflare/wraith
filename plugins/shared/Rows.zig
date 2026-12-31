//! A table's rows: a copy taken on each build, filtered and sorted. `Row` has:
//!
//!     key: u64                                        Stays the same while it exists
//!     fn text(row, column, a: Allocator) []const u8   Also what's copied
//!     fn tone(row, column) Tone
//!     fn order(a, b, column) std.math.Order
//!
//! A field `under: u64`, its parent's key or 0, makes it a tree. Parents of matches are shown too. Optional:
//!
//!     fn part(row, column) ?f32                       A bar instead of text
//!     fn icon(row, column) []const u8
//!     fn tip(row, column, a: Allocator) []const u8
//!     fn put(row, column, ui) bool                    Draws it, or false for the text
//!     fn before(a, b, sort) bool                      Instead of `order`
//!     fn searches(column) bool                        Whether the filter looks in it
//!     const holds = true                              They stay in place while the mouse is on one

const std = @import("std");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

/// Called with the key of a row that's opened.
pub const Opened = @typeInfo(@TypeOf(Ui.Table.opened)).@"fn".param_types[1].?;

pub fn Rows(comptime Row: type) type {
    return struct {
        const Self = @This();
        const is_tree = @hasField(Row, "under");
        const holds = @hasDecl(Row, "holds");

        a: std.mem.Allocator,
        clipboard: W.Clipboard,
        columns: []const Ui.Column,
        arena: std.heap.ArenaAllocator,

        /// For one row's text.
        said: std.heap.ArenaAllocator,

        all: std.ArrayList(Row) = .empty,

        /// The visible rows in order, with their keys.
        shown: std.ArrayList(Row) = .empty,
        keys: std.ArrayList(u64) = .empty,

        /// The shape of each row in a tree, and the folded ones.
        shapes: std.ArrayList(Ui.Shape) = .empty,
        folded: std.hash_map.Auto(u64, void) = .empty,

        /// For putting them in their tree.
        nesting: std.heap.ArenaAllocator,
        sort: ?Ui.Sort,
        size: Ui.Size = .small,

        /// The mouse is on one, so they keep the places in `places` unless `resorts`.
        over: bool = false,
        resorts: bool = true,
        places: std.hash_map.Auto(u64, usize) = .empty,

        /// `shown` needs rebuilding, as the rows, sorting or filter changed.
        stale: bool = true,

        /// The selected rows' keys, some of which may be gone.
        picks: std.hash_map.Auto(u64, void) = .empty,
        filter: std.ArrayList(u8) = .empty,

        /// The row to select and scroll to, from `pick`.
        shows: ?u64 = null,

        pub fn init(a: std.mem.Allocator, clipboard: W.Clipboard, columns: []const Ui.Column, sort: ?Ui.Sort) Self {
            return .{ .a = a, .clipboard = clipboard, .columns = columns, .arena = .init(a), .said = .init(a), .nesting = .init(a), .sort = sort };
        }

        pub fn deinit(s: *Self) void {
            s.all.deinit(s.a);
            s.shown.deinit(s.a);
            s.keys.deinit(s.a);
            s.shapes.deinit(s.a);
            s.folded.deinit(s.a);
            s.places.deinit(s.a);
            s.picks.deinit(s.a);
            s.filter.deinit(s.a);
            s.nesting.deinit();
            s.arena.deinit();
            s.said.deinit();
        }

        /// None there now, to be copied again: `add` each, its text in `arena`.
        pub fn restart(s: *Self) void {
            s.stale = true;
            // The visible rows have text in it too
            s.shown.clearRetainingCapacity();
            s.keys.clearRetainingCapacity();
            s.all.clearRetainingCapacity();
            _ = s.arena.reset(.retain_capacity);
        }

        pub fn add(s: *Self, row: Row) error{OutOfMemory}!void {
            s.stale = true;
            try s.all.append(s.a, row);
        }

        pub fn text(s: *Self, of: []const u8) error{OutOfMemory}![]const u8 {
            return s.arena.allocator().dupe(u8, of);
        }

        /// Updates the visible rows now, without waiting for its table to be built.
        pub fn arrangeNow(s: *Self) error{OutOfMemory}!void {
            if (s.stale) try s.arrange();
            s.stale = false;
        }

        fn arrange(s: *Self) error{OutOfMemory}!void {
            s.shown.clearRetainingCapacity();
            s.keys.clearRetainingCapacity();
            try s.shown.ensureTotalCapacity(s.a, s.all.items.len);
            try s.keys.ensureTotalCapacity(s.a, s.all.items.len);
            for (s.all.items) |row| if (s.lets(row)) s.shown.appendAssumeCapacity(row);
            // Equal ones keep their original order
            if (s.sort) |by| std.mem.sort(Row, s.shown.items, by, struct {
                fn less(x: Ui.Sort, a: Row, b: Row) bool {
                    if (@hasDecl(Row, "before")) return a.before(b, x);
                    return a.order(b, x.column) == @as(std.math.Order, if (x.down) .gt else .lt);
                }
            }.less);
            if (holds) try s.hold();
            if (is_tree) try s.nest();
            for (s.shown.items) |row| s.keys.appendAssumeCapacity(row.key);
        }

        /// Puts them where they were if the mouse is on one, with new ones last.
        fn hold(s: *Self) error{OutOfMemory}!void {
            if (s.over and !s.resorts) std.mem.sort(Row, s.shown.items, &s.places, struct {
                fn less(places: *const std.hash_map.Auto(u64, usize), a: Row, b: Row) bool {
                    const last = std.math.maxInt(usize);
                    return (places.get(a.key) orelse last) < (places.get(b.key) orelse last);
                }
            }.less);
            s.resorts = false;
            s.places.clearRetainingCapacity();
            for (s.shown.items, 0..) |row, i| try s.places.put(s.a, row.key, i);
        }

        fn setOver(s: *Self, key: ?u64) void {
            s.over = key != null;
        }

        /// Puts each visible row after its parent, without the folded ones.
        fn nest(s: *Self) error{OutOfMemory}!void {
            s.shapes.clearRetainingCapacity();
            try s.shapes.ensureTotalCapacity(s.a, s.all.items.len);
            defer _ = s.nesting.reset(.retain_capacity);
            const a = s.nesting.allocator();
            var there: std.hash_map.Auto(u64, Row) = .empty;
            for (s.all.items) |row| try there.put(a, row.key, row);
            // Parents of matches are included, sorted by their first match
            var flat: std.ArrayList(Row) = .empty;
            var had: std.hash_map.Auto(u64, void) = .empty;
            for (s.shown.items) |row| {
                var at: ?Row = row;
                while (at) |x| : (at = there.get(x.under)) {
                    if ((try had.getOrPut(a, x.key)).found_existing) break;
                    try flat.append(a, x);
                }
            }
            s.shown.clearRetainingCapacity();
            var within: Within = .empty;
            for (flat.items) |row| if (there.contains(row.under)) {
                const to = try within.getOrPut(a, row.under);
                if (!to.found_existing) to.value_ptr.* = .empty;
                try to.value_ptr.append(a, row);
            };
            for (flat.items) |row| if (!there.contains(row.under)) s.place(&within, row, 0);
        }

        /// The direct children of each, in order.
        const Within = std.hash_map.Auto(u64, std.ArrayList(Row));

        fn place(s: *Self, within: *const Within, row: Row, depth: u32) void {
            const under = within.get(row.key);
            const is_open = !s.folded.contains(row.key);
            s.shown.appendAssumeCapacity(row);
            s.shapes.appendAssumeCapacity(.{ .depth = depth, .folds = under != null, .open = is_open });
            if (is_open) if (under) |all| for (all.items) |x| s.place(within, x, depth + 1);
        }

        /// Whether any column contains the filter, ignoring case.
        fn lets(s: *Self, row: Row) bool {
            const wanted = s.filter.items;
            if (wanted.len == 0) return true;
            defer _ = s.said.reset(.retain_capacity);
            for (0..s.columns.len) |i| {
                if (@hasDecl(Row, "searches")) if (!Row.searches(i)) continue;
                if (std.ascii.findIgnoreCase(row.text(i, s.said.allocator()), wanted) != null) return true;
            }
            return false;
        }

        // Building

        /// A box that filters them.
        pub fn search(s: *Self, ui: Ui.View) void {
            ui.with(.{ .width = 120, .key = .from("filter") }).search("Filter", s.filter.items, .init(s, setFilter));
        }

        /// `none` is shown when it's empty.
        pub fn table(s: *Self, ui: Ui.View, none: []const u8, opened: Opened) error{OutOfMemory}!void {
            try s.arrangeNow();
            const t = ui.with(.{ .size = s.size }).tableOf(s.columns, @as([]const u64, s.keys.items), .init(s, build));
            t.empty(if (s.filter.items.len > 0) "No matches." else none);
            if (is_tree) {
                t.tree(@as([]const Ui.Shape, s.shapes.items));
                t.folded(.init(s, fold));
            }
            if (for (s.columns) |one| {
                if (one.sorts) break true;
            } else false) t.sorted(if (s.sort) |by| by else null, .init(s, setSort));
            if (holds) t.hovered(.init(s, setOver));
            t.picked(.init(s, setPicks));
            t.opened(opened);
            if (s.shows) |key| t.show(&[_]u64{key});
        }

        fn build(s: *Self, ui: Ui.View, i: u64) void {
            if (i >= s.shown.items.len) return;
            const row = s.shown.items[@intCast(i)];
            defer _ = s.said.reset(.retain_capacity);
            for (0..s.columns.len) |column| {
                if (@hasDecl(Row, "part")) if (row.part(column)) |part| {
                    ui.with(.{ .grow = 1 }).bar(part);
                    continue;
                };
                if (@hasDecl(Row, "put")) if (row.put(column, ui)) continue;
                ui.with(.{ .tip = .from(if (@hasDecl(Row, "tip")) row.tip(column, s.said.allocator()) else ""), .tone = row.tone(column), .icon = .from(if (@hasDecl(Row, "icon")) row.icon(column) else "") }).text(row.text(column, s.said.allocator()));
            }
        }

        /// Filters by `to`, from the next build.
        pub fn setFilter(s: *Self, to: []const u8) void {
            s.filter.clearRetainingCapacity();
            s.filter.appendSlice(s.a, to) catch {};
            s.stale = true;
        }

        fn setSort(s: *Self, by: Ui.Sort) void {
            s.sort = by;
            s.resorts = true;
            s.stale = true;
        }

        fn setPicks(s: *Self, keys: []const u64) void {
            s.picks.clearRetainingCapacity();
            for (keys) |key| s.picks.put(s.a, key, {}) catch return;
        }

        fn fold(s: *Self, key: u64, is_open: bool) void {
            if (is_open) _ = s.folded.remove(key) else s.folded.put(s.a, key, {}) catch {};
            s.stale = true;
        }

        // Selection

        /// Selects only this row and tells the owner. Also called when the player selects one, as selecting it again does nothing.
        pub fn pick(s: *Self, key: u64) void {
            s.picks.clearRetainingCapacity();
            s.picks.put(s.a, key, {}) catch {};
            s.shows = key;
        }

        /// The first selected row.
        pub fn picked(s: *const Self) ?Row {
            for (s.shown.items) |row| if (s.picks.contains(row.key)) return row;
            return null;
        }

        pub fn find(s: *const Self, key: u64) ?Row {
            for (s.shown.items) |row| if (row.key == key) return row;
            return null;
        }

        fn anyPicked(s: *const Self) bool {
            return s.picked() != null;
        }

        /// The command that copies them, on `keys`.
        pub fn copying(s: *Self, ui: Ui.View, keys: skry.ConstSlice(Ui.Chord)) void {
            ui.with(.{ .enabled = s.keys.items.len > 0 }).command(if (s.anyPicked()) "Copy" else "Copy all", keys.slice(), .init(s, copyPicked));
        }

        /// Copies the selected rows, or all of them, with every column, for pasting into a spreadsheet.
        pub fn copyPicked(s: *Self) void {
            s.copy(s.anyPicked()) catch {};
        }

        fn copy(s: *Self, any: bool) !void {
            var out: std.Io.Writer.Allocating = .init(s.a);
            defer out.deinit();
            for (s.columns, 0..) |column, i| try out.writer.print("{s}{s}", .{ if (i > 0) "\t" else "", column.title.slice() });
            for (s.shown.items) |row| {
                if (any and !s.picks.contains(row.key)) continue;
                defer _ = s.said.reset(.retain_capacity);
                for (0..s.columns.len) |i| {
                    try out.writer.print("{s}{s}", .{ if (i > 0) "\t" else "\n", row.text(i, s.said.allocator()) });
                }
            }
            try s.clipboard.setText(out.written());
        }
    };
}

/// A row's shape, from its contents.
pub fn keyOf(parts: anytype) u64 {
    var h: std.hash.Wyhash = .init(0);
    inline for (parts) |part| {
        if (@TypeOf(part) == []const u8) {
            h.update(part);
            h.update(&.{0});
        } else h.update(std.mem.asBytes(&part));
    }
    return h.final();
}

/// Case ignored.
pub fn words(a: []const u8, b: []const u8) std.math.Order {
    return std.ascii.orderIgnoreCase(a, b);
}

const tests = struct {
    const Part = struct {
        key: u64,
        under: u64 = 0,
        word: []const u8,

        fn text(x: Part, _: usize, _: std.mem.Allocator) []const u8 {
            return x.word;
        }

        fn order(a: Part, b: Part, _: usize) std.math.Order {
            return words(a.word, b.word);
        }
    };

    test "a tree's are each after what they're in, folded or found in it" {
        const testing = std.testing;
        var rows: Rows(Part) = .init(testing.allocator, .none, &.{.{ .title = .from("Word") }}, .{ .column = 0 });
        defer rows.deinit();
        for ([_]Part{ .{ .key = 1, .word = "b" }, .{ .key = 2, .word = "a" }, .{ .key = 3, .under = 1, .word = "z" }, .{ .key = 4, .under = 1, .word = "y" }, .{ .key = 5, .under = 4, .word = "x" } }) |x| try rows.add(x);
        try rows.arrange();
        try testing.expectEqualSlices(u64, &.{ 2, 1, 4, 5, 3 }, rows.keys.items);
        try testing.expectEqual(2, rows.shapes.items[3].depth);
        rows.fold(4, false);
        try rows.arrange();
        try testing.expectEqualSlices(u64, &.{ 2, 1, 4, 3 }, rows.keys.items);
        rows.fold(4, true);
        rows.setFilter("x");
        try rows.arrange();
        try testing.expectEqualSlices(u64, &.{ 1, 4, 5 }, rows.keys.items);
    }

    const Word = struct {
        key: u64,
        word: []const u8,

        fn text(x: Word, _: usize, _: std.mem.Allocator) []const u8 {
            return x.word;
        }

        fn order(a: Word, b: Word, _: usize) std.math.Order {
            return words(a.word, b.word);
        }
    };

    test "sorted and filtered, till they're copied again" {
        const testing = std.testing;
        var rows: Rows(Word) = .init(testing.allocator, .none, &.{.{ .title = .from("Word") }}, .{ .column = 0 });
        defer rows.deinit();
        for ([_][]const u8{ "banana", "Apple", "cherry" }, 1..) |word, i| try rows.add(.{ .key = i, .word = try rows.text(word) });
        try rows.arrange();
        try testing.expectEqualSlices(u64, &.{ 2, 1, 3 }, rows.keys.items);
        rows.sort.?.down = true;
        try rows.arrange();
        try testing.expectEqualSlices(u64, &.{ 3, 1, 2 }, rows.keys.items);
        rows.setFilter("AN");
        try rows.arrange();
        try testing.expectEqualSlices(u64, &.{1}, rows.keys.items);
        rows.restart();
        try rows.arrange();
        try testing.expectEqual(0, rows.keys.items.len);
    }

    const Costly = struct {
        key: u64,
        word: []const u8,

        fn text(x: Costly, column: usize, _: std.mem.Allocator) []const u8 {
            return if (column == 0) x.word else unreachable;
        }

        pub fn searches(column: usize) bool {
            return column == 0;
        }

        fn order(a: Costly, b: Costly, _: usize) std.math.Order {
            return words(a.word, b.word);
        }
    };

    test "the filter doesn't read columns it doesn't search" {
        const testing = std.testing;
        var rows: Rows(Costly) = .init(testing.allocator, .none, &.{ .{ .title = .from("Word") }, .{ .title = .from("Value") } }, .{ .column = 0 });
        defer rows.deinit();
        for ([_][]const u8{ "banana", "cherry" }, 1..) |word, i| try rows.add(.{ .key = i, .word = word });
        rows.setFilter("an");
        try rows.arrange();
        try testing.expectEqualSlices(u64, &.{1}, rows.keys.items);
    }

    const Drawn = struct {
        key: u64,
        draws: u32,

        pub const holds = true;

        fn text(_: Drawn, _: usize, _: std.mem.Allocator) []const u8 {
            return "";
        }

        fn order(a: Drawn, b: Drawn, _: usize) std.math.Order {
            return std.math.order(a.draws, b.draws);
        }
    };

    test "rows stay in place while the mouse is on one" {
        const testing = std.testing;
        var rows: Rows(Drawn) = .init(testing.allocator, .none, &.{.{ .title = .from("Draws") }}, .{ .column = 0, .down = true });
        defer rows.deinit();
        const again = struct {
            fn again(r: *Rows(Drawn), all: []const Drawn) ![]const u64 {
                r.restart();
                for (all) |x| try r.add(x);
                try r.arrange();
                return r.keys.items;
            }
        }.again;
        try testing.expectEqualSlices(u64, &.{ 2, 1 }, try again(&rows, &.{ .{ .key = 1, .draws = 1 }, .{ .key = 2, .draws = 2 } }));
        rows.setOver(2);
        const now: []const Drawn = &.{ .{ .key = 3, .draws = 9 }, .{ .key = 1, .draws = 5 }, .{ .key = 2, .draws = 2 } };
        try testing.expectEqualSlices(u64, &.{ 2, 1, 3 }, try again(&rows, now));
        rows.setSort(.{ .column = 0 });
        try testing.expectEqualSlices(u64, &.{ 2, 1, 3 }, try again(&rows, now));
        rows.setSort(.{ .column = 0, .down = true });
        try testing.expectEqualSlices(u64, &.{ 3, 1, 2 }, try again(&rows, now));
        rows.setOver(null);
        try testing.expectEqualSlices(u64, &.{ 1, 2 }, try again(&rows, &.{ .{ .key = 2, .draws = 2 }, .{ .key = 1, .draws = 5 } }));
    }
};

test {
    _ = tests;
}
