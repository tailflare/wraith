//! History: every undo and redo step, oldest first, with the current one marked. Open a step to go to it. Details shows what it changed.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const copied = @import("lib_memory").copied;
const lib_view = @import("lib_view");
const Shared = @import("../Shared.zig");
const Facts = @import("plugins_shared").Facts;
const described = @import("../Described.zig");
const listing = @import("plugins_shared").Rows;
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const History = @This();

view: described.Described(History),
shared: *Shared,
rows: listing.Rows(Row),
of: Of = .all,

/// The state it was last built for.
changes: ?u64 = null,

entity: W.EntityId = W.game_entity,
file: lib_view.Text = .{},

/// The last listed step, as newer ones start folded.
newest: u64 = 0,

/// Whose steps are shown.
const Of = enum(u32) { all, entity, file };

const choices = [_]skry.String{ .from("Everything"), .from("Selected entity"), .from("Current file") };

const columns = [_]Ui.Column{
    .{ .title = .from("Step"), .part = 34, .digits = 14, .sorts = false },
    .{ .title = .from("What"), .part = 34, .digits = 12, .sorts = false },
    .{ .title = .from("When"), .part = 12, .digits = 8, .sorts = false },
    .{ .title = .from("Plugin"), .part = 20, .digits = 10, .sorts = false },
};

/// Where the change can be seen.
const Link = union(enum) {
    none,
    entity: W.EntityId,
    file: []const u8,
    memory: struct { address: usize, in_hex: bool },
};

/// A step, the start of the history with `step` 0, or one change of a step with several.
const Row = struct {
    key: u64,
    under: u64 = 0,
    step: u64,
    order_in: usize = 0,
    title: []const u8,
    what: []const u8 = "",
    at: []const u8 = "",
    plugin: []const u8 = "",
    link: Link = .none,
    is_undone: bool = false,

    /// The last one that's applied.
    is_now: bool = false,

    /// Notes when something happened, and changed nothing.
    is_mark: bool = false,

    pub fn text(r: Row, column: usize, _: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.title,
            1 => r.what,
            2 => r.at,
            else => r.plugin,
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        if (r.is_undone or r.is_mark) return .quiet;
        return if (column > 0) .soft else if (r.is_now) .main else .plain;
    }

    pub fn icon(r: Row, column: usize) []const u8 {
        return if (r.is_now and column == 0) "arrow-right" else "";
    }

    /// A mark's line across.
    pub fn put(r: Row, column: usize, ui: Ui.View) bool {
        if (!r.is_mark or column == 0 or column == 2) return false;
        ui.with(.{ .grow = 1 }).line();
        return true;
    }

    pub fn order(a: Row, b: Row, _: usize) std.math.Order {
        return if (a.step == b.step) std.math.order(a.order_in, b.order_in) else std.math.order(a.step, b.step);
    }
};

pub fn open(p: *History, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 0 }),
    };
    p.view.open(shared, p, .{ .key = .from("history"), .title = .from("History"), .icon = .from("history") });
}

pub fn close(p: *History) void {
    p.shared.details.gone(p);
    p.view.close();
    p.rows.deinit();
    p.file.deinit();
}

pub fn seen(p: *History) void {
    const s = p.shared;
    const changes = s.api.history().changes();
    const is_other = switch (p.of) {
        .all => false,
        .entity => p.entity != s.picked,
        .file => !std.mem.eql(u8, p.file.get(), s.editing.get()),
    };
    if (p.changes != changes or is_other) p.view.changed();
}

pub fn used(p: *History) void {
    if (p.rows.picked() != null) p.shared.details.show(.{ .ctx = p, .page = &p.view.page, .build = describe, .moves = moves, .commands = describedCommands });
}

pub fn build(p: *History, a: std.mem.Allocator, ui: Ui.View) !void {
    const corner = ui.corner();
    corner.with(.{ .key = .from("of"), .width = 112 }).choice("", @as([]const skry.String, &choices), @backingInt(p.of), .init(p, setOf));
    p.rows.search(corner);

    p.rows.restart();
    try p.take(a);
    p.rows.table(ui, switch (p.of) {
        .all => "No changes yet.",
        .entity => "No changes to this entity.",
        .file => "No changes to this file.",
    }, .init(p, goTo)) catch {};

    try p.commands(ui);
    ui.line();
    p.rows.copying(ui, p.shared.keys.panel.now.copy);
}

fn commands(p: *History, ui: Ui.View) !void {
    const one = p.rows.picked();
    ui.with(.{ .enabled = one != null and !one.?.is_now, .tip = .from("Undo or redo everything up to here") }).command("Go to this step", fixed("Enter").slice(), .init(p, goToPicked));
    ui.with(.{ .enabled = one != null and one.?.link != .none, .tip = .from("") }).command("Show change", &.{}, .init(p, showPicked));
}

// Contents

fn take(p: *History, a: std.mem.Allocator) !void {
    const s = p.shared;
    const history = s.api.history();
    p.changes = history.changes();
    p.entity = s.picked;
    try p.file.set(s.a, s.editing.get());
    const steps = (try copied(a, history.steps()));
    if (steps.len == 0) return;
    const names = try p.namesOf(a);

    // The next to undo is the first with changes, if there is one
    const now = for (steps) |*x| {
        if (!x.isUndone and x.changes.len > 0) break x.id;
    } else 0;
    const time = s.api.time();
    const started = time.ofDay() - time.real();
    if (p.of == .all) try p.rows.add(.{ .key = keyOf(0), .step = 0, .title = "Start", .is_now = now == 0 });
    for (steps) |*x| {
        const changes = x.changes.slice();
        if (!p.lets(a, changes)) continue;
        if (changes.len == 0) {
            try p.rows.add(.{ .key = keyOf(x.id), .step = x.id, .title = try p.rows.text(x.title.slice()), .at = clock(p.rows.arena.allocator(), started + x.at), .is_undone = x.isUndone, .is_mark = true });
            continue;
        }
        const key = keyOf(x.id);
        const plugin = try madeBy(p.rows.arena.allocator(), x);
        var row: Row = .{
            .key = key,
            .step = x.id,
            .title = try p.rows.text(x.title.slice()),
            .at = clock(p.rows.arena.allocator(), started + x.at),
            .plugin = plugin,
            .is_undone = x.isUndone,
            .is_now = x.id == now,
        };
        if (changes.len == 1) {
            row.link = try p.linkOf(&changes[0]);
            row.what = try p.whatOf(&names, &changes[0], row.link);
        } else {
            row.what = units.say(p.rows.arena.allocator(), "{d} changes", .{changes.len});
            if (x.id > p.newest) try p.rows.folded.put(p.rows.a, key, {});
            for (changes, 0..) |*c, i| {
                const link = try p.linkOf(c);
                try p.rows.add(.{
                    .key = listing.keyOf(.{ x.id, i }),
                    .under = key,
                    .step = x.id,
                    .order_in = i + 1,
                    .title = try p.rows.text(kindName(c)),
                    .what = try p.whatOf(&names, c, link),
                    .link = link,
                    .is_undone = x.isUndone,
                });
            }
        }
        try p.rows.add(row);
    }
    for (steps) |*x| p.newest = @max(p.newest, x.id);
    if (p.rows.shows != keyOf(now)) p.rows.pick(keyOf(now));
}

/// Its plugin, and the tool it was in if that's another's.
fn madeBy(a: std.mem.Allocator, x: *const W.HistoryStep) ![]const u8 {
    if (x.tool.get()) |t| if (!std.mem.eql(u8, t.plugin.slice(), x.plugin.slice())) return units.say(a, "{s} in {s}", .{ x.plugin.slice(), t.title.slice() });
    return a.dupe(u8, x.plugin.slice());
}

/// 0 means none.
fn keyOf(step: u64) u64 {
    return step + 1;
}

fn namesOf(p: *History, a: std.mem.Allocator) !std.hash_map.Auto(W.EntityId, []const u8) {
    var out: std.hash_map.Auto(W.EntityId, []const u8) = .empty;
    const view = p.shared.api.scene().view();
    if (view.table == null) return out;
    defer view.drop();
    for ((try copied(a, view.entities()))) |x| try out.put(a, x.entity, x.name.slice());
    return out;
}

/// Whether any of them match the filter.
fn lets(p: *History, a: std.mem.Allocator, changes: []const W.HistoryChange) bool {
    return switch (p.of) {
        .all => true,
        .entity => for (changes) |*c| {
            if (c.entity.get()) |entity| if (entity == p.entity) break true;
        } else false,
        .file => for (changes) |*c| {
            const at = parse(a, c.of.slice());
            if (at.path) |path| if (std.mem.eql(u8, path, p.file.get())) break true;
        } else false,
    };
}

/// What the workbench's own kinds of change say they're of.
const Place = struct { path: ?[]const u8 = null, address: ?usize = null, inHex: bool = false };

fn parse(a: std.mem.Allocator, of: []const u8) Place {
    return std.json.parseFromSliceLeaky(Place, a, of, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch .{};
}

const our_kinds = "Wraith.Workbench.";

fn linkOf(p: *History, c: *const W.HistoryChange) !Link {
    if (c.entity.get()) |entity| return .{ .entity = entity };
    if (!std.mem.startsWith(u8, c.kind.slice(), our_kinds)) return .none;
    const at = parse(p.rows.arena.allocator(), c.of.slice());
    if (at.path) |path| return .{ .file = path };
    if (at.address) |address| return .{ .memory = .{ .address = address, .in_hex = at.inHex } };
    return .none;
}

fn whatOf(p: *History, names: *const std.hash_map.Auto(W.EntityId, []const u8), c: *const W.HistoryChange, link: Link) ![]const u8 {
    const a = p.rows.arena.allocator();
    return switch (link) {
        .entity => |entity| if (names.get(entity)) |name| try a.dupe(u8, name) else units.say(a, "entity {d}", .{@backingInt(entity)}),
        .file => |path| path,
        .memory => |x| units.say(a, "0x{X}", .{x.address}),
        // The workbench's other targets are just numbers, and their titles say more
        .none => if (std.mem.startsWith(u8, c.kind.slice(), our_kinds)) "" else try a.dupe(u8, c.of.slice()),
    };
}

/// Without its namespace.
fn kindName(c: *const W.HistoryChange) []const u8 {
    const name = c.kind.slice();
    return name[if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0..];
}

/// Like `14:03:22`, from seconds since some midnight.
fn clock(a: std.mem.Allocator, seconds: f64) []const u8 {
    const s: u32 = @trunc(@mod(seconds, std.time.s_per_day));
    return units.say(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ s / 3600, (s / 60) % 60, s % 60 });
}

// Actions

fn setOf(p: *History, to: u32) void {
    p.of = @fromBackingInt(@intCast(to));
}

fn goTo(p: *History, key: u64) void {
    const row = p.rows.find(key) orelse return;
    p.shared.api.history().goTo(row.step);
    // Undoing shows what changed, which can be in front of this
    p.shared.raise = &p.view.page;
}

fn goToPicked(p: *History) void {
    if (p.rows.picked()) |one| p.goTo(one.key);
}

fn showPicked(p: *History) void {
    if (p.rows.picked()) |one| p.show(one.link);
}

fn show(p: *History, link: Link) void {
    const s = p.shared;
    switch (link) {
        .none => {},
        .entity => |entity| s.entity = entity,
        .file => |path| s.edit = .{ .path = path },
        .memory => |x| s.go = .{ .in = if (x.in_hex) .hex else .disassembly, .address = x.address },
    }
}

// In Details

fn from(ctx: *anyopaque) *History {
    return @ptrCast(@alignCast(ctx));
}

fn moves(ctx: *anyopaque) u64 {
    const p = from(ctx);
    return listing.keyOf(.{ if (p.rows.picked()) |one| one.key else 0, p.changes orelse 0 });
}

fn describedCommands(ctx: *anyopaque, _: std.mem.Allocator, ui: Ui.View) !void {
    try from(ctx).commands(ui);
}

fn describe(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p = from(ctx);
    const row = p.rows.picked() orelse return ui.with(.{ .tone = .quiet }).text("Select a step to see what it changed.");
    const f: Facts = .init(ui, a, &p.shared.common, null);
    if (row.step == 0) {
        _ = f.heading("Start", "Start");
        return;
    }
    const history = p.shared.api.history();
    const step = for ((try copied(a, history.steps()))) |x| {
        if (x.id == row.step) break x;
    } else return ui.with(.{ .tone = .quiet }).text("It no longer exists.");
    const all = (try copied(a, history.differences(row.step)));
    const time = p.shared.api.time();
    const at = clock(a, time.ofDay() - time.real() + step.at);
    const top = f.heading(units.say(a, "{s}{s}, {s}", .{ at, if (step.isUndone) ", undone" else "", try madeBy(a, &step) }), step.title.slice());
    if (!row.is_now) top.with(.{ .key = .from("go"), .size = .small, .tip = .from("Undo or redo everything up to here") }).button("Go to", .init(p, goToPicked));

    const names = try p.namesOf(a);
    for (step.changes.slice(), 0..) |*c, i| {
        // Only that one, if it's selected
        if (row.under != 0 and row.order_in != i + 1) continue;
        const link = try p.linkOf(c);
        const what = try p.whatOf(&names, c, link);
        const part = f.head(units.say(a, "{d}", .{i}), if (c.entity.get() != null) units.say(a, "{s} of {s}", .{ kindName(c), what }) else if (what.len > 0) what else kindName(c));
        if (link != .none) part.ui.corner().with(.{ .icon = .from("arrow-up-right"), .tone = .quiet, .tip = .from("Show") }).button("", try lib_view.handlers.press(a, show, .{ p, link }));
        if (c.had != c.has) part.note(if (c.has) .success else .danger, if (c.has) "Added" else "Removed");
        for (all) |*d| if (d.change == i) try difference(a, &part, d);
    }
}

fn difference(a: std.mem.Allocator, f: *const Facts, d: *const W.HistoryDifference) !void {
    const before = d.before.optional();
    const after = d.after.optional();
    const field = d.field.slice();
    if (!isLong(before) and !isLong(after)) {
        const r = f.room(field);
        r.with(.{ .key = .from("before"), .tone = .soft, .cut = true }).text(before orelse "none");
        r.with(.{ .key = .from("after"), .icon = .from("arrow-right"), .grow = 1, .cut = true }).text(after orelse "none");
        return;
    }
    const lines: Lines = .of(before orelse "", after orelse "");
    const in = f.ui.with(.{ .key = .from(field), .spacing = 2 }).column();
    in.with(.{ .key = .from("field"), .tone = .soft, .size = .small }).text(if (lines.first > 1) units.say(a, "{s}, from line {d}", .{ field, lines.first }) else field);
    if (lines.before.len > 0) in.with(.{ .key = .from("before"), .tone = .danger }).text(try marked(a, "- ", lines.before));
    if (lines.after.len > 0) in.with(.{ .key = .from("after"), .tone = .success }).text(try marked(a, "+ ", lines.after));
}

/// Too much to be beside another.
fn isLong(text: ?[]const u8) bool {
    const t = text orelse return false;
    return t.len > 32 or std.mem.findScalar(u8, t, '\n') != null;
}

/// The lines that differ, without the equal ones before and after them.
const Lines = struct {
    before: []const u8,
    after: []const u8,

    /// The number of the first.
    first: usize,

    fn of(x: []const u8, y: []const u8) Lines {
        const least = @min(x.len, y.len);
        var start = std.mem.findDiff(u8, x, y) orelse return .{ .before = "", .after = "", .first = 1 };
        while (start > 0 and x[start - 1] != '\n') start -= 1;
        var same: usize = 0;
        while (same < least - start and x[x.len - 1 - same] == y[y.len - 1 - same]) same += 1;
        // Up to where a line starts in both
        while (same > 0 and !(startsLine(x, x.len - same) and startsLine(y, y.len - same))) same -= 1;
        return .{ .before = x[start .. x.len - same], .after = y[start .. y.len - same], .first = std.mem.countScalar(u8, x[0..start], '\n') + 1 };
    }

    fn startsLine(text: []const u8, at: usize) bool {
        return at == 0 or text[at - 1] == '\n';
    }
};

/// Each line of `text` after `mark`.
fn marked(a: std.mem.Allocator, mark: []const u8, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text, '\n');
    while (lines.next()) |line| {
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, mark);
        try out.appendSlice(a, std.mem.trimEnd(u8, line, "\r"));
    }
    return out.items;
}

const tests = struct {
    test "only the lines that differ are shown, whole" {
        const testing = std.testing;
        const x: Lines = .of("one\ntwo\nthree\n", "one\ntwos\nthree\n");
        try testing.expectEqualStrings("two\n", x.before);
        try testing.expectEqualStrings("twos\n", x.after);
        try testing.expectEqual(2, x.first);
        const y: Lines = .of("one\ntwo\n", "one\nnew\ntwo\n");
        try testing.expectEqualStrings("", y.before);
        try testing.expectEqualStrings("new\n", y.after);
        const z: Lines = .of("48 8B", "48 8C");
        try testing.expectEqualStrings("48 8B", z.before);
        try testing.expectEqualStrings("48 8C", z.after);
        const same: Lines = .of("a\na\n", "a\na\na\n");
        try testing.expectEqualStrings("a\n", same.after);

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualStrings("- one\n- \n- two", try marked(arena.allocator(), "- ", "one\r\n\ntwo\n"));
    }

    test "where one is, as it says" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try std.testing.expectEqualStrings("a b.skry", parse(a, "{\"path\":\"a b.skry\"}").path.?);
        const at = parse(a, "{\"address\":4096,\"inHex\":true}");
        try std.testing.expect(at.address == 4096 and at.inHex and at.path == null);
        try std.testing.expectEqual(null, parse(a, "{\"number\":4}").address);
        try std.testing.expectEqualStrings("01:02:03", clock(a, 86400 + 3723.9));
    }
};

test {
    _ = tests;
}
