//! `Wraith.Choosers`: searches beside panels, to pick one of many. Built from `Ui.View`, like a plugin's own.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const memory = @import("lib_memory");
const usage = @import("lib_usage");
const ranking = @import("lib_view").ranking;
const Text = @import("lib_view").Text;
const Things = @import("../Things.zig");
const PictureCache = @import("../graphics/PictureCache.zig");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;

const Vec2f = math.Vec2f;
const gpa = usage.heap.named("choosers");

const Picked = @typeInfo(@TypeOf(W.Choosers.make)).@"fn".param_types[2].?;

fn Given(comptime function: []const u8, comptime i: usize) type {
    return @typeInfo(@TypeOf(@field(Ui.View, function))).@"fn".param_types[i].?;
}

/// Points to the plugin's `Things`.
pub const Api = opaque {
    pub fn make(x: *Api, options: W.ChooserOptions, picked: Picked, load: PictureCache.Load) W.Chooser {
        const things: *Things = @ptrCast(@alignCast(x));
        return .from(Chooser.create(things, options, picked, load) catch {
            picked.drop();
            load.drop();
            return .none;
        });
    }
};

/// What the list is limited to.
const Tab = union(enum) { all, kind: u32, starred, recent };

const Item = struct {
    id: u64,
    version: []const u8,
    detail: []const u8,
    about: []const u8,
    number: []const u8,

    /// The number in brackets.
    bracketed: []const u8,

    picture: u64,
};

/// One line, for every version with its name and kind.
const Row = struct {
    name: []const u8,
    kind: u32,
    groups: []const []const u8,
    items: std.ArrayList(Item) = .empty,

    /// From `items`, if there are several.
    versions: []const skry.String = &.{},

    is_minor: bool,

    /// The text searched, in lower case.
    words: std.ArrayList(u8) = .empty,

    /// What it's saved by.
    key: []const u8,

    fn has(r: *const Row, id: u64) ?usize {
        for (r.items.items, 0..) |one, i| if (one.id == id) return i;
        return null;
    }
};

const Found = struct {
    row: u32,
    rank: u32,

    fn before(_: void, a: Found, b: Found) bool {
        return a.rank < b.rank;
    }
};

const recent_most = 30;

pub const Chooser = struct {
    thing: Things.Thing,
    picked: Things.Callback(Picked),
    pictures: W.PictureCache,
    key: []const u8,
    hint: []const u8,
    size: Vec2f,

    is_open: os.atomic.Value(bool) = .init(false),

    /// Tells one opening from the next.
    opened: u32 = 0,

    title: []const u8 = "",
    text: Text = .{},
    tab: Tab = .all,

    /// The group its kind is narrowed to, or empty.
    group: []const u8 = "",

    /// The picked item, as last shown or chosen.
    now: ?u64 = null,

    /// Something was picked since it opened.
    has_tried: bool = false,

    /// The highlighted row, in `found`.
    at: usize = 0,

    /// The key of the row that was highlighted when this title was last closed.
    last: []const u8 = "",

    left: LeftOff = .{},

    /// Holds what it was opened for, until it's opened again.
    arena: std.heap.ArenaAllocator,

    rows: std.ArrayList(Row) = .empty,
    kinds: std.ArrayList([]const u8) = .empty,
    has_pictures: bool = false,
    has_about: bool = false,

    /// How many of each kind match the search.
    counts: []u32 = &.{},

    found: std.ArrayList(Found) = .empty,

    /// Reset for each build.
    said: std.heap.ArenaAllocator,

    /// By `Row.key`, newest last.
    starred: Saved = .{ .part = "starred" },

    recent: Saved = .{ .part = "recent" },

    /// Reused, as each row needs some on every build.
    tiles: memory.Pool(Tile),

    presses: memory.Pool(Press),

    fn create(things: *Things, options: W.ChooserOptions, picked: Picked, load: PictureCache.Load) error{ OutOfMemory, Closing }!*Chooser {
        const c = try gpa.create(Chooser);
        errdefer gpa.destroy(c);
        const key = try gpa.dupe(u8, options.key.slice());
        errdefer gpa.free(key);
        const hint = try gpa.dupe(u8, options.hint.slice());
        errdefer gpa.free(hint);
        c.* = .{
            .thing = .{ .things = things, .end = end, .destroy = destroy },
            .picked = .init(things, picked),
            .pictures = .none,
            .key = key,
            .hint = hint,
            .size = .{ .x = @floatFromInt(options.size.width), .y = @floatFromInt(options.size.height) },
            .arena = .init(gpa),
            .said = .init(gpa),
            .tiles = .init(gpa),
            .presses = .init(gpa),
        };
        errdefer c.picked.forget();
        for ([_]*Saved{ &c.starred, &c.recent }) |s| s.read(c);
        errdefer for ([_]*Saved{ &c.starred, &c.recent }) |s| s.deinit();
        c.left.read(c);
        errdefer c.left.deinit();
        try things.add(&c.thing);
        // `c` drops it, so nothing can fail after this
        if (load.table != null) c.pictures = PictureCache.create(things, load) catch none: {
            load.drop();
            break :none .none;
        };
        return c;
    }

    fn end(t: *Things.Thing) void {
        const c = t.as(Chooser);
        c.is_open.store(false, .release);
        c.picked.end();
    }

    fn destroy(t: *Things.Thing) void {
        const c = t.as(Chooser);
        c.starred.deinit();
        c.recent.deinit();
        c.left.deinit();
        c.found.deinit(gpa);
        c.text.deinit();
        c.said.deinit();
        c.arena.deinit();
        c.tiles.deinit();
        c.presses.deinit();
        gpa.free(c.key);
        gpa.free(c.hint);
        gpa.destroy(c);
    }

    // `Wraith.Chooser`

    pub fn drop(c: *Chooser) void {
        const pictures = c.pictures;
        c.thing.drop();
        pictures.drop();
    }

    pub fn open(c: *Chooser, title: []const u8, items: []const W.ChooserItem) void {
        if (c.isOpen()) c.leaveOff();
        c.take(title, items) catch |err| {
            c.is_open.store(false, .release);
            return c.thing.things.say("can't open the search for {s}: {t}", .{ title, err });
        };
        c.is_open.store(true, .release);
        c.opened +%= 1;
    }

    pub fn isOpen(c: *Chooser) bool {
        return c.is_open.load(.acquire);
    }

    pub fn close(c: *Chooser) void {
        if (!c.isOpen()) return;
        c.is_open.store(false, .release);
        c.leaveOff();
        if (!c.has_tried) return;
        const id = c.now orelse return;
        for (c.rows.items) |*row| if (row.has(id) != null) return c.recent.add(c, row.key, recent_most);
    }

    pub fn show(c: *Chooser, ui: Ui.View, now: ?u64) void {
        if (!c.isOpen()) return;
        _ = c.said.reset(.retain_capacity);
        if (c.now != now) {
            c.now = now;
            _ = c.lightNow();
        }
        c.build(ui) catch {};
    }

    // The items

    fn take(c: *Chooser, title: []const u8, items: []const W.ChooserItem) !void {
        c.rows = .empty;
        c.kinds = .empty;
        c.found.clearRetainingCapacity();
        c.counts = &.{};
        c.group = "";
        c.has_pictures = false;
        c.has_about = false;
        _ = c.arena.reset(.retain_capacity);
        const a = c.arena.allocator();
        c.title = try a.dupe(u8, title);
        c.text.clear();
        c.tab = .all;
        c.now = null;
        c.has_tried = false;
        c.at = 0;
        c.last = "";
        var kinds: std.hash_map.String(u32) = .empty;
        var shared: std.hash_map.String(u32) = .empty;
        try c.rows.ensureTotalCapacity(a, items.len);
        for (items) |*from| {
            const kind = kind: {
                const slot = try kinds.getOrPut(a, from.kind.slice());
                if (!slot.found_existing) {
                    slot.key_ptr.* = try a.dupe(u8, from.kind.slice());
                    slot.value_ptr.* = @intCast(c.kinds.items.len);
                    try c.kinds.append(a, slot.key_ptr.*);
                }
                break :kind slot.value_ptr.*;
            };
            const key = try std.fmt.allocPrint(a, "{s}/{s}", .{ from.kind.slice(), from.name.slice() });
            const at = at: {
                if (from.version.len > 0) {
                    const slot = try shared.getOrPut(a, key);
                    if (slot.found_existing) break :at slot.value_ptr.*;
                    slot.value_ptr.* = @intCast(c.rows.items.len);
                }
                const groups = try a.alloc([]const u8, from.groups.len);
                for (groups, from.groups.slice()) |*to, group| to.* = try a.dupe(u8, group.slice());
                c.rows.appendAssumeCapacity(.{ .name = try a.dupe(u8, from.name.slice()), .kind = kind, .groups = groups, .is_minor = from.isMinor, .key = key });
                const row = &c.rows.items[c.rows.items.len - 1];
                try row.words.appendSlice(a, row.name);
                for (groups) |group| {
                    try row.words.append(a, '\n');
                    try row.words.appendSlice(a, group);
                }
                break :at c.rows.items.len - 1;
            };
            const row = &c.rows.items[at];
            const item: Item = .{
                .id = from.id,
                .version = try a.dupe(u8, from.version.slice()),
                .detail = try a.dupe(u8, from.detail.slice()),
                .about = try a.dupe(u8, from.about.slice()),
                .number = try a.dupe(u8, from.number.slice()),
                .bracketed = try std.fmt.allocPrint(a, "({s})", .{from.number.slice()}),
                .picture = from.picture,
            };
            try row.items.append(a, item);
            for ([_][]const u8{ item.version, item.about, item.number, from.words.slice() }) |text| if (text.len > 0) {
                try row.words.append(a, '\n');
                try row.words.appendSlice(a, text);
            }
            c.has_pictures = c.has_pictures or item.picture != 0;
            c.has_about = c.has_about or item.about.len > 0 or item.number.len > 0;
        }
        // If all are minor, none are
        const only_minor = for (c.rows.items) |*row| {
            if (!row.is_minor) break false;
        } else true;
        for (c.rows.items) |*row| {
            row.is_minor = row.is_minor and !only_minor;
            _ = std.ascii.lowerString(row.words.items, row.words.items);
            if (row.items.items.len < 2) continue;
            const versions = try a.alloc(skry.String, row.items.items.len);
            for (versions, row.items.items) |*to, *one| to.* = .from(one.version);
            row.versions = versions;
        }
        c.counts = try a.alloc(u32, c.kinds.items.len);
        if (c.left.of(title)) |left| try c.goOn(left);
        try c.find();
    }

    /// Restores where it was left, as far as that still exists.
    fn goOn(c: *Chooser, left: *const Left) !void {
        const a = c.arena.allocator();
        try c.text.set(gpa, left.text);
        c.last = try a.dupe(u8, left.row);
        switch (left.tab) {
            .all => {},
            .starred => c.tab = .starred,
            .recent => c.tab = .recent,
            .kind => for (c.kinds.items, 0..) |kind, i| if (std.mem.eql(u8, kind, left.kind)) {
                c.tab = .{ .kind = @intCast(i) };
                for (try c.groupsOf(a, @intCast(i))) |group| if (std.mem.eql(u8, group, left.group)) {
                    c.group = group;
                }
            },
        }
    }

    fn leaveOff(c: *Chooser) void {
        c.left.put(c, .{
            .title = c.title,
            .text = c.text.get(),
            .tab = c.tab,
            .kind = if (c.tab == .kind) c.kinds.items[c.tab.kind] else "",
            .group = c.group,
            .row = if (c.at < c.found.items.len) c.rows.items[c.found.items[c.at].row].key else "",
        }) catch {};
    }

    fn find(c: *Chooser) !void {
        c.found.clearRetainingCapacity();
        @memset(c.counts, 0);
        const typed = std.mem.trim(u8, c.text.get(), " \t");
        var lower: std.ArrayList(u8) = .empty;
        defer lower.deinit(gpa);
        try lower.appendSlice(gpa, typed);
        _ = std.ascii.lowerString(lower.items, lower.items);
        rows: for (c.rows.items, 0..) |*row, i| {
            var words = std.mem.tokenizeAny(u8, lower.items, " \t");
            const first = words.peek() orelse "";
            while (words.next()) |word| if (std.mem.find(u8, row.words.items, word) == null) continue :rows;
            c.counts[row.kind] += 1;
            if (!c.lists(row, typed.len > 0)) continue;
            const is_exact = numbered(row, typed) != null;
            const rank: u32 = if (typed.len == 0 or is_exact) 0 else 1 + (ranking.of(row.name, typed) orelse if (ranking.of(row.name, first)) |fits| 10 + fits else 30);
            try c.found.append(gpa, .{ .row = @intCast(i), .rank = switch (c.tab) {
                .recent => @intCast(c.recent.keys.items.len - c.recent.at(row.key).?),
                else => rank + @as(u32, if (row.is_minor and !is_exact) 100 else 0),
            } });
        }
        std.mem.sort(Found, c.found.items, {}, Found.before);
        c.light();
    }

    /// The version with exactly this number.
    fn numbered(row: *const Row, number: []const u8) ?usize {
        if (number.len == 0) return null;
        return for (row.items.items, 0..) |*one, i| {
            if (std.ascii.eqlIgnoreCase(one.number, number)) break i;
        } else null;
    }

    /// The version picked with its row: the one whose number is typed, or the first.
    fn foremost(c: *const Chooser, row: *const Row) *const Item {
        return &row.items.items[numbered(row, std.mem.trim(u8, c.text.get(), " \t")) orelse 0];
    }

    fn lists(c: *const Chooser, row: *const Row, is_typed: bool) bool {
        return switch (c.tab) {
            .all => is_typed or !row.is_minor,
            .kind => |kind| row.kind == kind and (c.group.len == 0 or for (row.groups) |group| {
                if (std.mem.eql(u8, group, c.group)) break true;
            } else false),
            .starred => c.starred.at(row.key) != null,
            .recent => c.recent.at(row.key) != null,
        };
    }

    /// Highlights the picked row, or the last highlighted, or the first.
    fn light(c: *Chooser) void {
        if (c.lightNow()) return;
        c.at = for (c.found.items, 0..) |f, i| {
            if (c.last.len > 0 and std.mem.eql(u8, c.rows.items[f.row].key, c.last)) break i;
        } else 0;
    }

    fn lightNow(c: *Chooser) bool {
        const id = c.now orelse return false;
        c.at = for (c.found.items, 0..) |f, i| {
            if (c.rows.items[f.row].has(id) != null) break i;
        } else return false;
        return true;
    }

    // Showing it

    fn build(c: *Chooser, ui: Ui.View) !void {
        const a = c.said.allocator();
        const key = try std.fmt.allocPrint(a, "chooser {d}", .{c.opened});
        const in = ui.with(.{ .key = .from(key) }).aside(c.size, .owned(c.held(), leave, letGo));
        const top = in.row();
        top.with(.{ .grow = 1, .cut = true }).heading(c.title);
        top.with(.{ .icon = .from("x"), .size = .small, .tip = .from("Close (Enter)") }).button("", .owned(c.held(), close, letGo));
        try c.tabs(in);
        try c.narrowing(in);
        in.with(.{ .on = true }).finder(c.hint, c.text.get(), .{
            .count = c.found.items.len,
            .height = if (c.has_about or c.has_pictures) 46 else 30,
            .at = c.at,
            .seen = 0,
            .none = .from(if (c.tab == .starred) "Star one to have it here." else "No matches."),
        }, .owned(c.held(), described, letGo), .owned(c.held(), typedText, letGo), .owned(c.held(), moved, letGo), .owned(c.held(), taken, letGo));
        const under = in.row();
        under.with(.{ .grow = 1, .tone = .quiet, .size = .small, .cut = true }).text("Up and Down try each");
        under.with(.{ .size = .small, .enabled = c.has_tried, .tip = .from("Close as it was (Escape)") }).button("Put back", .owned(c.held(), escape, letGo));
    }

    fn tabs(c: *Chooser, ui: Ui.View) !void {
        const a = c.said.allocator();
        const saved = [_]struct { Tab, []const u8, *const Saved }{ .{ .starred, "Starred", &c.starred }, .{ .recent, "Recent", &c.recent } };
        // Items without a kind are only under `All`
        const has_kinds = c.kinds.items.len - @intFromBool(for (c.kinds.items) |kind| {
            if (kind.len == 0) break true;
        } else false) > 1;
        var shown: [2]bool = undefined;
        for (saved, &shown) |one, *is| is.* = for (c.rows.items) |*row| {
            if (one[2].at(row.key) != null) break true;
        } else false;
        if (!has_kinds and !shown[0] and !shown[1]) return;
        if (c.kinds.items.len > most_buttons) {
            var choices: std.ArrayList(Ui.Choice) = try .initCapacity(a, c.kinds.items.len + 3);
            choices.appendAssumeCapacity(.{ .value = -1, .label = .from("All"), .note = .from(try std.fmt.allocPrint(a, "{d}", .{all: {
                var n: u32 = 0;
                for (c.counts) |one| n += one;
                break :all n;
            }})) });
            for (saved, shown, 0..) |one, is, i| if (is) choices.appendAssumeCapacity(.{ .value = -2 - @as(i64, @intCast(i)), .label = .from(one[1]), .note = .from("") });
            const first = choices.items.len;
            for (c.kinds.items, c.counts, 0..) |kind, count, i| if (kind.len > 0)
                choices.appendAssumeCapacity(.{ .value = @intCast(i), .label = .from(kind), .note = .from(try std.fmt.allocPrint(a, "{d}", .{count})) });
            std.mem.sort(Ui.Choice, choices.items[first..], {}, struct {
                fn before(_: void, one: Ui.Choice, two: Ui.Choice) bool {
                    return std.ascii.lessThanIgnoreCase(one.label.slice(), two.label.slice());
                }
            }.before);
            return ui.pick("Kind", @as([]const Ui.Choice, choices.items), switch (c.tab) {
                .all => -1,
                .starred => -2,
                .recent => -3,
                .kind => |kind| kind,
            }, .owned(c.held(), pickTab, letGo));
        }
        const bar = ui.with(.{ .spacing = 4 }).flow();
        bar.with(.{ .size = .small, .on = c.tab == .all }).button("All", c.press(setTab, all_tab));
        if (has_kinds) for (c.kinds.items, c.counts, 0..) |kind, count, i| if (kind.len > 0) {
            const label = try std.fmt.allocPrint(a, "{s} {d}", .{ kind, count });
            bar.with(.{ .size = .small, .on = c.tab == .kind and c.tab.kind == i }).button(label, c.press(setTab, i));
        }
        for (saved, shown, 0..) |one, is, i| if (is) {
            bar.with(.{ .size = .small, .on = std.meta.activeTag(c.tab) == std.meta.activeTag(one[0]) }).button(one[1], c.press(setTab, saved_tab + @as(u64, i)));
        }
    }

    /// More kinds than this go in a dropdown.
    const most_buttons = 8;

    const all_tab = std.math.maxInt(u64);
    const saved_tab = std.math.maxInt(u64) - 2;

    /// The listed kind's groups, as buttons if there are only a few.
    fn narrowing(c: *Chooser, ui: Ui.View) !void {
        if (c.tab != .kind) return;
        const a = c.said.allocator();
        const groups = try c.groupsOf(a, c.tab.kind);
        if (groups.len < 2) return;
        if (groups.len <= 5) {
            const bar = ui.with(.{ .spacing = 4 }).flow();
            bar.with(.{ .size = .small, .on = c.group.len == 0 }).button("Every", c.press(setGroup, 0));
            for (groups, 1..) |group, i| bar.with(.{ .size = .small, .on = std.mem.eql(u8, group, c.group) }).button(group, c.press(setGroup, i));
            return;
        }
        const choices = try a.alloc(Ui.Choice, groups.len + 1);
        choices[0] = .{ .value = 0, .label = .from("Every"), .note = .from("") };
        var now: i64 = 0;
        for (groups, choices[1..], 1..) |group, *to, i| {
            to.* = .{ .value = @intCast(i), .label = .from(group) };
            if (std.mem.eql(u8, group, c.group)) now = @intCast(i);
        }
        ui.pick("Only", @as([]const Ui.Choice, choices), now, .owned(c.held(), pickGroup, letGo));
    }

    /// In the items' order, or by name for a dropdown.
    fn groupsOf(c: *const Chooser, a: std.mem.Allocator, kind: u32) ![]const []const u8 {
        var all: std.array_hash_map.String(void) = .empty;
        for (c.rows.items) |*row| if (row.kind == kind) for (row.groups) |group| try all.put(a, group, {});
        if (all.count() > 5) std.mem.sort([]const u8, all.keys(), {}, struct {
            fn before(_: void, one: []const u8, two: []const u8) bool {
                return std.ascii.lessThanIgnoreCase(one, two);
            }
        }.before);
        return all.keys();
    }

    /// Row `i`, which the panel can ask for at any time.
    fn described(c: *Chooser, ui: Ui.View, i: u64) void {
        if (i >= c.found.items.len) return;
        const at = c.found.items[@intCast(i)].row;
        const row = &c.rows.items[at];
        const picked_at = if (c.now) |id| row.has(id) else null;
        const item = if (picked_at) |one| &row.items.items[one] else c.foremost(row);
        ui.doubled(.owned(c.held(), close, letGo));
        if (c.has_pictures) if (Tile.make(c, item.picture, row.name)) |tile| ui.with(.{ .width = 34 }).canvas(34, .owned(tile, Tile.draw, Tile.drop));
        const said = ui.with(.{ .grow = 1, .spacing = 1, .cut = true }).column();
        // These only get the room that's left
        said.with(.{ .grow = 1, .cut = true, .tone = if (picked_at != null) .main else .plain }).text(row.name);
        if (item.about.len > 0 or item.number.len > 0) {
            const under = said.with(.{ .spacing = 6 }).row();
            if (item.about.len > 0) under.with(.{ .cut = true, .size = .small, .tone = .quiet }).text(item.about);
            if (item.number.len > 0) under.with(.{ .size = .small, .tone = .quiet }).text(item.bracketed);
        }
        if (row.versions.len > 0) ui.with(.{ .size = .small, .on = picked_at != null }).choice("", row.versions, @intCast(picked_at orelse 0), c.versionPick(at));
        if (item.detail.len > 0) ui.with(.{ .size = .small, .tone = .quiet }).text(item.detail);
        const is_starred = c.starred.at(row.key) != null;
        ui.with(.{ .size = .small, .icon = .from("star"), .on = is_starred, .tip = .from(if (is_starred) "Remove the star" else "Star") }).button("", c.press(star, at));
    }

    /// A row's picture, or the start of its name.
    const Tile = struct {
        c: *Chooser,
        key: u64,
        start: [4]u8,
        len: u8,

        fn make(c: *Chooser, key: u64, name: []const u8) ?*Tile {
            const t = c.tiles.take() catch return null;
            const len = if (name.len == 0) 0 else @min(std.unicode.utf8ByteSequenceLength(name[0]) catch 0, name.len);
            t.* = .{ .c = c, .key = key, .start = undefined, .len = @intCast(len) };
            @memcpy(t.start[0..len], name[0..len]);
            c.thing.ref();
            return t;
        }

        fn drop(t: *Tile) void {
            const c = t.c;
            c.tiles.give(t);
            c.thing.unref();
        }

        fn draw(t: *Tile, d: Ui.Draw, size: Vec2f) void {
            if (t.key != 0 and t.c.pictures.table != null and t.c.pictures.draw(d, t.key, .zero, size)) return;
            const colors = d.colors();
            d.rect(.zero, size, colors.well, 4, 0);
            if (t.key == 0) _ = d.text(.{ .x = 0, .y = (size.y - 18) / 2 }, t.start[0..t.len], .{ .size = 14, .color = colors.dim, .room = size.x, .@"align" = .center });
        }
    };

    // Using it

    fn typedText(c: *Chooser, text: []const u8) void {
        c.text.set(gpa, text) catch return;
        c.last = "";
        c.find() catch return;
        c.at = 0;
    }

    fn setTab(c: *Chooser, to: u64) void {
        c.tab = switch (to) {
            all_tab => .all,
            saved_tab => .starred,
            saved_tab + 1 => .recent,
            else => .{ .kind = @intCast(to) },
        };
        c.group = "";
        c.find() catch {};
    }

    fn pickTab(c: *Chooser, to: i64) void {
        c.setTab(switch (to) {
            -1 => all_tab,
            -2 => saved_tab,
            -3 => saved_tab + 1,
            else => std.math.cast(u64, to) orelse return,
        });
    }

    fn pickGroup(c: *Chooser, to: i64) void {
        c.setGroup(std.math.cast(u64, to) orelse return);
    }

    /// 0 for all, then each in order.
    fn setGroup(c: *Chooser, to: u64) void {
        if (c.tab != .kind) return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const groups = c.groupsOf(arena.allocator(), c.tab.kind) catch return;
        if (to > groups.len) return;
        c.group = if (to == 0) "" else groups[@intCast(to - 1)];
        c.find() catch {};
    }

    fn star(c: *Chooser, row: u64) void {
        if (row >= c.rows.items.len) return;
        const key = c.rows.items[@intCast(row)].key;
        if (c.starred.at(key) != null) c.starred.remove(c, key) else c.starred.add(c, key, null);
        if (c.tab == .starred) c.find() catch {};
    }

    /// By Up or Down.
    fn moved(c: *Chooser, at: u64) void {
        c.choose(c.firstOf(at) orelse return);
    }

    fn taken(c: *Chooser, one: Ui.FinderPick) void {
        // Enter keeps what was tried
        if (c.firstOf(one.at)) |id| c.choose(id);
        if (!one.clicked) c.close();
    }

    /// The version to pick for a found row. Null if it's already picked.
    fn firstOf(c: *Chooser, at: u64) ?u64 {
        if (at >= c.found.items.len) return null;
        const row = &c.rows.items[c.found.items[@intCast(at)].row];
        c.at = @intCast(at);
        if (c.now) |id| if (row.has(id) != null) return null;
        return c.foremost(row).id;
    }

    fn pickId(c: *Chooser, id: u64) void {
        c.choose(id);
    }

    fn choose(c: *Chooser, id: u64) void {
        c.now = id;
        c.has_tried = true;
        _ = c.lightNow();
        c.picked.call(.{@as(?u64, id)});
    }

    /// `escaped` undoes what was picked.
    fn leave(c: *Chooser, escaped: bool) void {
        if (escaped) c.escape() else c.close();
    }

    fn escape(c: *Chooser) void {
        c.is_open.store(false, .release);
        c.leaveOff();
        if (c.has_tried) c.picked.call(.{@as(?u64, null)});
    }

    fn letGo(c: *Chooser) void {
        c.thing.unref();
    }

    /// For a handler that the panel lets go of with `letGo`.
    fn held(c: *Chooser) *Chooser {
        c.thing.ref();
        return c;
    }

    /// Calls `func` with `value`, and the pick if it's a choice.
    const Press = struct {
        c: *Chooser,
        func: *const fn (c: *Chooser, value: u64, picked: u32) void,
        value: u64,

        fn make(c: *Chooser, func: *const fn (c: *Chooser, value: u64, picked: u32) void, value: u64) ?*Press {
            const h = c.presses.take() catch return null;
            h.* = .{ .c = c, .func = func, .value = value };
            c.thing.ref();
            return h;
        }

        fn run(h: *Press) void {
            h.func(h.c, h.value, 0);
        }

        fn pick(h: *Press, picked: u32) void {
            h.func(h.c, h.value, picked);
        }

        fn drop(h: *Press) void {
            const c = h.c;
            c.presses.give(h);
            c.thing.unref();
        }
    };

    fn versionPick(c: *Chooser, at: u32) Given("choice", 4) {
        return .owned(Press.make(c, pickVersion, at) orelse return .none, Press.pick, Press.drop);
    }

    fn pickVersion(c: *Chooser, at: u64, version: u32) void {
        if (at >= c.rows.items.len) return;
        const items = c.rows.items[@intCast(at)].items.items;
        if (version < items.len) c.choose(items[version].id);
    }

    fn press(c: *Chooser, comptime func: fn (c: *Chooser, value: u64) void, value: u64) Given("button", 2) {
        const call = struct {
            fn call(x: *Chooser, of: u64, _: u32) void {
                func(x, of);
            }
        }.call;
        return .owned(Press.make(c, call, value) orelse return .none, Press.run, Press.drop);
    }
};

/// Keys of starred or recent rows, saved for every game.
const Saved = struct {
    part: []const u8,
    keys: std.ArrayList([]const u8) = .empty,

    fn deinit(s: *Saved) void {
        for (s.keys.items) |key| gpa.free(key);
        s.keys.deinit(gpa);
    }

    fn at(s: *const Saved, key: []const u8) ?usize {
        for (s.keys.items, 0..) |one, i| if (std.mem.eql(u8, one, key)) return i;
        return null;
    }

    /// Adds `key` as the newest, and removes the oldest past `most`.
    fn add(s: *Saved, c: *Chooser, key: []const u8, most: ?usize) void {
        s.put(key) catch return;
        if (most) |n| while (s.keys.items.len > n) gpa.free(s.keys.orderedRemove(0));
        s.write(c);
    }

    fn put(s: *Saved, key: []const u8) error{OutOfMemory}!void {
        if (s.at(key)) |i| return s.keys.appendAssumeCapacity(s.keys.orderedRemove(i));
        const copy = try gpa.dupe(u8, key);
        errdefer gpa.free(copy);
        try s.keys.append(gpa, copy);
    }

    fn remove(s: *Saved, c: *Chooser, key: []const u8) void {
        gpa.free(s.keys.orderedRemove(s.at(key) orelse return));
        s.write(c);
    }

    fn read(s: *Saved, c: *const Chooser) void {
        const chosen = c.thing.things.settings.store.chosen;
        const text = (chosen.read(gpa, .{ .in = .all, .path = &.{ "choosers", c.thing.things.id, c.key, s.part } }) catch return) orelse return;
        defer gpa.free(text);
        const keys = std.json.parseFromSlice([]const []const u8, gpa, text, .{}) catch return;
        defer keys.deinit();
        for (keys.value) |key| s.put(key) catch return;
    }

    fn write(s: *const Saved, c: *const Chooser) void {
        const text = std.json.Stringify.valueAlloc(gpa, s.keys.items, .{}) catch return;
        defer gpa.free(text);
        c.thing.things.settings.store.chosen.write(.{ .in = .all, .path = &.{ "choosers", c.thing.things.id, c.key, s.part } }, text) catch {};
    }
};

/// Where one title was left. Owns its strings.
const Left = struct {
    title: []const u8,
    text: []const u8 = "",
    tab: std.meta.Tag(Tab) = .all,

    /// The kind it was narrowed to, or empty.
    kind: []const u8 = "",
    group: []const u8 = "",

    row: []const u8 = "",

    fn copy(from: Left) error{OutOfMemory}!Left {
        var to: Left = .{ .title = "", .tab = from.tab };
        errdefer to.deinit();
        inline for (texts) |name| @field(to, name) = try gpa.dupe(u8, @field(from, name));
        return to;
    }

    fn deinit(x: *const Left) void {
        inline for (texts) |name| gpa.free(@field(x, name));
    }

    const texts = .{ "title", "text", "kind", "group", "row" };
};

/// Where each title was left, saved for this game.
const LeftOff = struct {
    all: std.ArrayList(Left) = .empty,

    fn deinit(x: *LeftOff) void {
        for (x.all.items) |*one| one.deinit();
        x.all.deinit(gpa);
    }

    fn of(x: *const LeftOff, title: []const u8) ?*Left {
        return for (x.all.items) |*one| {
            if (std.mem.eql(u8, one.title, title)) break one;
        } else null;
    }

    fn put(x: *LeftOff, c: *const Chooser, left: Left) !void {
        try x.set(left);
        const text = try std.json.Stringify.valueAlloc(gpa, x.all.items, .{});
        defer gpa.free(text);
        try c.thing.things.settings.store.chosen.write(.{ .in = .game, .path = &.{ "choosers", c.thing.things.id, c.key, "left" } }, text);
    }

    fn set(x: *LeftOff, left: Left) error{OutOfMemory}!void {
        const to = try left.copy();
        errdefer to.deinit();
        if (x.of(left.title)) |was| {
            was.deinit();
            was.* = to;
        } else try x.all.append(gpa, to);
    }

    fn read(x: *LeftOff, c: *const Chooser) void {
        const text = (c.thing.things.settings.store.chosen.read(gpa, .{ .in = .game, .path = &.{ "choosers", c.thing.things.id, c.key, "left" } }) catch return) orelse return;
        defer gpa.free(text);
        const all = std.json.parseFromSlice([]const Left, gpa, text, .{ .ignore_unknown_fields = true }) catch return;
        defer all.deinit();
        for (all.value) |one| x.set(one) catch return;
    }
};

const tests = struct {
    const testing = std.testing;
    const kit = @import("lib_ui");
    const Harness = @import("../Harness.zig");

    const Test = struct {
        h: Harness = undefined,
        c: *Chooser = undefined,
        picked: ?u64 = null,
        picks: u32 = 0,

        const items = [_]W.ChooserItem{
            .{ .id = 1, .name = .from("Wave"), .version = .from("Loop"), .kind = .from("Emotes"), .groups = .from(&[_]skry.String{.from("General")}), .about = .from("emote/wave_loop") },
            .{ .id = 2, .name = .from("Wave"), .version = .from("Start"), .kind = .from("Emotes"), .about = .from("emote/wave_start") },
            .{ .id = 3, .name = .from("Heat Wave"), .kind = .from("Actions"), .groups = .from(&[_]skry.String{ .from("BLM"), .from("RDM") }), .words = .from("Calor") },
            .{ .id = 4, .name = .from("Bow"), .kind = .from("Emotes"), .groups = .from(&[_]skry.String{.from("Special")}) },
            .{ .id = 5, .name = .from("wave"), .kind = .from("Files"), .number = .from("41"), .isMinor = true },
            .{ .id = 6, .name = .from("Nod"), .version = .from("Loop"), .kind = .from("Emotes"), .about = .from("emote/nod41"), .number = .from("7") },
            .{ .id = 7, .name = .from("Nod"), .version = .from("Start"), .kind = .from("Emotes"), .number = .from("8") },
        };

        fn init(t: *Test) !void {
            try t.h.init(true);
            t.c = try .create(&t.h.plugins[0].things, .{ .key = .from("test") }, .init(t, pick), .none);
            t.c.open("Body", &items);
        }

        fn pick(t: *Test, id: ?u64) void {
            t.picked = id;
            t.picks += 1;
        }

        fn expect(t: *Test, comptime want: []const []const u8) !void {
            try testing.expectEqual(want.len, t.c.found.items.len);
            for (want, t.c.found.items) |name, f| try testing.expectEqualStrings(name, t.c.rows.items[f.row].name);
        }
    };

    test "a search finds by every word, the nearest names first and the minor last" {
        var t: Test = .{};
        try t.init();
        defer t.h.deinit();
        try t.expect(&.{ "Wave", "Heat Wave", "Bow", "Nod" });
        try testing.expectEqual(2, t.c.rows.items[0].items.items.len);
        t.c.typedText("wave");
        try t.expect(&.{ "Wave", "Heat Wave", "wave" });
        t.c.typedText("BLM wave");
        try t.expect(&.{"Heat Wave"});
        t.c.typedText("calor");
        try t.expect(&.{"Heat Wave"});
        t.c.typedText("start");
        try t.expect(&.{ "Wave", "Nod" });
        t.c.typedText("");
        t.c.setTab(0);
        try t.expect(&.{ "Wave", "Bow", "Nod" });
        t.c.setGroup(2);
        try t.expect(&.{"Bow"});
        t.c.setTab(2);
        try t.expect(&.{"wave"});
        // An exact number comes first, even a file's, and picks that version
        t.c.setTab(Chooser.all_tab);
        t.c.typedText("41");
        try t.expect(&.{ "wave", "Nod" });
        t.c.typedText("8");
        t.c.moved(0);
        try testing.expectEqual(7, t.picked);
    }

    test "each title's goes on from where it was left, the next time too" {
        var t: Test = .{};
        try t.init();
        defer t.h.deinit();
        t.c.typedText("e");
        t.c.setTab(0);
        t.c.setGroup(1);
        try t.expect(&.{"Wave"});
        // The other title has its own state
        t.c.open("Face", &Test.items);
        try t.expect(&.{ "Wave", "Heat Wave", "Bow", "Nod" });
        t.c.moved(2);
        t.c.close();
        t.c.drop();
        t.c = try .create(&t.h.plugins[0].things, .{ .key = .from("test") }, .init(&t, Test.pick), .none);
        t.c.open("Body", &Test.items);
        try testing.expectEqualStrings("e", t.c.text.get());
        try testing.expectEqualStrings("General", t.c.group);
        try t.expect(&.{"Wave"});
        t.c.open("Face", &Test.items);
        try testing.expectEqualStrings("", t.c.text.get());
        try testing.expectEqual(2, t.c.at);
        // Its kind is gone
        t.c.open("Body", Test.items[2..3]);
        try testing.expectEqual(.all, std.meta.activeTag(t.c.tab));
        try t.expect(&.{"Heat Wave"});
    }

    test "one's tried and put back, and starred and recent ones are there the next time" {
        var t: Test = .{};
        try t.init();
        defer t.h.deinit();
        t.c.moved(1);
        try testing.expectEqual(3, t.picked);
        t.c.escape();
        try testing.expectEqual(null, t.picked);
        try testing.expectEqual(2, t.picks);
        try testing.expect(!t.c.isOpen());

        t.c.open("Body", &Test.items);
        t.c.star(2);
        t.c.pickId(2);
        // Enter on the picked row only closes it
        t.c.taken(.{ .at = 0, .clicked = false, .ctrl = false });
        try testing.expectEqual(3, t.picks);
        t.c.drop();
        t.c = try .create(&t.h.plugins[0].things, .{ .key = .from("test") }, .init(&t, Test.pick), .none);
        t.c.open("Body", &Test.items);
        t.c.setTab(Chooser.saved_tab);
        try t.expect(&.{"Bow"});
        t.c.setTab(Chooser.saved_tab + 1);
        try t.expect(&.{"Wave"});
        t.c.star(2);
        t.c.setTab(Chooser.saved_tab);
        try t.expect(&.{});
    }

    test "many kinds are picked from a dropdown" {
        var t: Test = .{};
        try t.init();
        defer t.h.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var many: [12]W.ChooserItem = undefined;
        for (&many, 0..) |*to, i| to.* = .{ .id = i, .name = .from("Axe"), .kind = .from(try std.fmt.allocPrint(arena.allocator(), "Kind {d}", .{i})) };
        t.c.open("Body", &many);
        const Shown = struct {
            fn build(c: *Chooser, ui: Ui.View) void {
                c.show(ui, null);
            }
            fn rang(_: *anyopaque) void {}
        };
        const panel: *kit.Panel = try .create(.{ .a = testing.allocator, .build = .init(t.c, Shown.build), .wake = .{ .ctx = &t, .func = Shown.rang } });
        defer panel.destroy();
        panel.run();
        t.c.pickTab(3);
        try testing.expectEqual(1, t.c.found.items.len);
        t.c.star(3);
        t.c.pickTab(-2);
        try testing.expectEqual(1, t.c.found.items.len);
        panel.changed();
        panel.run();
        t.c.pickTab(-1);
        try testing.expectEqual(12, t.c.found.items.len);
    }

    test "it's shown while it's open, and let go of after" {
        var t: Test = .{};
        try t.init();
        defer t.h.deinit();
        const Shown = struct {
            var now: ?u64 = 4;

            fn build(c: *Chooser, ui: Ui.View) void {
                c.show(ui, now);
            }
            fn rang(_: *anyopaque) void {}
        };
        const panel: *kit.Panel = try .create(.{ .a = testing.allocator, .build = .init(t.c, Shown.build), .wake = .{ .ctx = &t, .func = Shown.rang } });
        {
            defer panel.destroy();
            panel.run();
            try testing.expect(t.c.thing.refs.load(.acquire) > 1);
            try testing.expectEqual(2, t.c.at);
            // Stays there with nothing picked
            Shown.now = null;
            panel.changed();
            panel.run();
            try testing.expectEqual(2, t.c.at);
            t.c.close();
            panel.changed();
            panel.run();
        }
        try testing.expectEqual(1, t.c.thing.refs.load(.acquire));
    }
};

test {
    _ = tests;
}
