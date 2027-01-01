//! Values in panels, with drawers from other plugins, which can unload.

const std = @import("std");
const testing = std.testing;
const io = testing.io;
const kit = @import("lib_ui");
const Api = @import("shared_units");
const wraith = @import("wraith");
const Guest = @import("Guest.zig");
const Harness = @import("../Harness.zig");
const PluginDrawers = @import("PluginDrawers.zig");
const Relay = @import("Relay.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

/// As in `example_skry`.
const Stats = extern struct { might: f32 = 0, wit: f32 = 0 };
const Grid = extern struct { m: [4]f32 = @splat(0) };
const Deep = extern struct { n: i32 = 0, on: bool = false };
const Hero = extern struct {
    name: skry.String = .empty,
    stats: Stats = .{},
    copy: Stats = .{},
    far: Grid = .{},
    deep: Deep = .{},
    level: i32 = 0,
    maybe: skry.Opt(Stats) = .none,
    list: skry.ConstSlice(Stats) = .empty,
    note: skry.String = .empty,
    odds: skry.Opt(f32) = .none,
};

const example_skry =
    \\namespace Example;
    \\use Wraith;
    \\struct Stats { might: f32, wit: f32 }
    \\struct Grid { m: [4]f32 }
    \\[SameAs(Stats)] struct Pair { x: f32, y: f32 }
    \\struct Deep { [Control(stepper), Order(1)] n: i32, on: bool }
    \\struct Hero { [Aliased(BoneNames)] name: string, [Range(0, 10), Unit("pts"), Hdr] stats: Stats, copy: Pair, far: Grid, deep: Deep, [Range(1, 9)] level: i32, [Nothing("Nobody")] maybe: ?Stats, list: []const Stats, [Nothing("Nothing said")] note: ?string, [Range(null, 9), StartsAt(5)] odds: ?f32 }
;

const Test = struct {
    h: Harness,
    tmp: testing.TmpDir,
    api: Api,
    plugins: [2]struct { skry: PluginSkry, checked: *PluginSkry.Checked, drawers: PluginDrawers, unloaded: bool = false },
    panel: *kit.Panel,
    hero: Hero = .{},
    changes: u32 = 0,

    is_fixed: bool = false,

    listed: usize = 0,

    last: Stats = .{},
    noted: usize = 0,

    fn init(t: *Test) !void {
        const a = testing.allocator;
        t.tmp = testing.tmpDir(.{});
        t.hero = .{};
        t.changes = 0;
        t.is_fixed = false;
        t.listed = 0;
        t.last = .{};
        t.noted = 0;
        const path = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(path);
        try t.tmp.dir.writeFile(io, .{ .sub_path = "skry.json", .data = "{ \"name\": \"Example\", \"libraries\": { \"Wraith\": {} } }" });
        try t.tmp.dir.writeFile(io, .{ .sub_path = "example.skry", .data = example_skry });
        try t.h.init(true);
        t.api = try .init(a);
        for (&t.plugins, &t.h.plugins) |*p, *in| {
            p.* = .{ .skry = .{ .id = in.things.id, .api = &t.api, .bridges = &t.h.bridges, .targets = null }, .checked = undefined, .drawers = .{ .things = &in.things } };
            var problem: []const u8 = "";
            defer a.free(problem);
            errdefer std.debug.print("{s}\n", .{problem});
            const sources = try p.skry.read(io, &.{.{ .id = "", .name = "Example", .path = path }}, null, a, &problem);
            defer sources.unref();
            p.checked = try sources.check(null);
            for (p.checked.problems) |x| std.debug.print("{s}\n", .{x.message});
            p.drawers.checked = p.checked.seen();
        }
        t.panel = try .create(.{ .a = a, .build = .init(t, build), .wake = .{ .ctx = t, .func = woken } });
    }

    fn deinit(t: *Test) void {
        t.panel.destroy();
        t.unload(1);
        t.unload(0);
        t.h.deinit();
        t.api.deinit();
        t.tmp.cleanup();
    }

    fn unload(t: *Test, i: usize) void {
        const p = &t.plugins[i];
        if (p.unloaded) return;
        p.unloaded = true;
        t.h.plugins[i].unload();
        p.drawers.deinit();
        p.checked.unref();
        p.skry.deinit();
    }

    /// `name` is `T`'s in Skry.
    fn drawers(t: *Test, comptime T: type, plugin: usize, name: []const u8) W.Drawers(T) {
        const p = &t.plugins[plugin];
        const u = p.checked.seen().?.unit;
        return skry.cast(W.Drawers(T), p.drawers.drawersOf(.{ .name = .from(name), .hash = u.decl(u.find(name).?).hash }));
    }

    fn woken(_: *anyopaque) void {}

    /// In the first plugin's panel.
    fn build(t: *Test, ui: Ui.View) void {
        const u = t.plugins[0].checked.seen().?.unit;
        const id: Skry.TypeId = .{ .name = .from("Example.Hero"), .hash = u.decl(u.find("Example.Hero").?).hash };
        t.plugins[0].drawers.show(ui, .{ .type = id, .value = @ptrCast(&t.hero) }, if (t.is_fixed) .none else .init(t, set));
    }

    fn set(t: *Test, given: Skry.AnyStruct) void {
        const to: *const Hero = @ptrCast(@alignCast(given.value.?));
        t.hero = to.*;
        // Only valid in this call
        t.hero.name = .empty;
        t.hero.note = .empty;
        t.listed = to.list.len;
        t.last = if (to.list.len > 0) to.list.slice()[to.list.len - 1] else .{};
        t.noted = to.note.len;
        t.hero.list = .empty;
        t.changes += 1;
    }

    fn again(t: *Test) void {
        t.panel.changed();
        t.panel.run();
    }

    fn rows(t: *Test) ?*Node {
        return t.panel.tree.?.root.first.?.what.live.part.?.root.first;
    }

    fn at(t: *Test, label: []const u8) !*Node {
        return under(t.rows(), label) orelse error.NotThere;
    }

    fn under(first: ?*Node, label: []const u8) ?*Node {
        var n = first;
        while (n) |x| : (n = x.next) switch (x.what) {
            .section, .named => |l| if (std.mem.eql(u8, l, label)) return x,
            else => {},
        };
        return null;
    }

    fn do(t: *Test, n: *const Node, what: kit.Panel.Said.What) void {
        t.panel.lock.lock();
        _ = t.panel.say(n.id, what, false);
        t.panel.lock.unlock();
        t.panel.run();
    }
};

const Node = kit.Panel.Node;

/// Two numbers side by side, or a grid with several rows.
const Pairs = struct {
    says: []const u8,
    dropped: bool = false,
    unit: [8]u8 = undefined,
    unit_len: usize = 0,
    hdrs: u32 = 0,

    const One = struct {
        of: W.Shown(Stats),

        fn might(x: *One, to: f64) void {
            var now = x.of.get();
            now.might = @floatCast(to);
            x.of.set(now);
        }

        fn drop(x: *One) void {
            testing.allocator.destroy(x);
        }
    };

    pub fn draw(p: *Pairs, ui: Ui.View, value: W.Shown(Stats)) void {
        const range = value.range();
        p.unit_len = range.unit.len;
        p.hdrs += @intFromBool(value.isHdr());
        @memcpy(p.unit[0..p.unit_len], range.unit.slice());
        const one = testing.allocator.create(One) catch return;
        one.* = .{ .of = value };
        ui.with(.{ .grow = 1 }).number(p.says, value.get().might, range, .owned(one, One.might, One.drop));
    }

    pub fn summary(_: *Pairs, _: Stats) skry.String {
        return .from(null);
    }

    pub fn drop(p: *Pairs) void {
        p.dropped = true;
    }
};

const Grids = struct {
    pub fn draw(_: *Grids, ui: Ui.View, value: W.Shown(Grid)) void {
        ui.text(if (value.canSet()) "can be set" else "can't be");
    }

    pub fn summary(_: *Grids, value: Grid) skry.String {
        return .from(if (value.m[0] == 1) "One" else "");
    }

    pub fn drop(_: *Grids) void {}
};

test "a value's fields are each changed in a row of their own, and it's put back together" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    t.hero = .{ .name = .from("Ann"), .level = 3, .deep = .{ .n = 4 }, .list = .from(&[_]Stats{ .{ .might = 1 }, .{ .might = 2 } }) };
    t.panel.run();
    try testing.expectEqualStrings("Ann", (try t.at("Name")).first.?.first.?.what.field.text);
    const level = (try t.at("Level")).first.?;
    try testing.expectEqual(3, level.what.slider.value);
    const deep = try t.at("Deep");
    try testing.expect(deep.folded and deep.size == .small);
    try testing.expectEqualStrings("4, No", deep.corner.?.first.?.what.text);
    // In display order, not memory order
    var row = deep.first;
    while (row.?.what != .named) row = row.?.next;
    try testing.expectEqualStrings("On", row.?.what.named);
    try testing.expectEqual(4, Test.under(deep.first, "N").?.first.?.what.stepper.value);
    t.do(Test.under(deep.first, "On").?.first.?, .{ .on = true });
    try testing.expect(t.hero.deep.on and t.hero.deep.n == 4 and t.hero.level == 3);
    // Optionals have a checkbox
    const maybe = try t.at("Maybe");
    try testing.expect(!maybe.first.?.what.toggle.on);
    try testing.expectEqualStrings("Nobody", maybe.last.?.what.text);
    t.do(maybe.first.?, .{ .on = true });
    try testing.expect(t.hero.maybe.get() != null);
    t.do((try t.at("Maybe")).corner.?.first.?, .{ .on = false });
    try testing.expect(t.hero.maybe.get() == null);
    try testing.expectEqual(3, t.changes);
    t.do((try t.at("Odds")).first.?, .{ .on = true });
    try testing.expectEqual(5, t.hero.odds.get());
    const odds = try t.at("Odds");
    try testing.expect(odds.first.?.what.toggle.on);
    t.do(odds.last.?, .{ .number = 20 });
    try testing.expectEqual(9, t.hero.odds.get());
    t.do((try t.at("Odds")).first.?, .{ .on = false });
    try testing.expectEqual(null, t.hero.odds.get());
    t.hero.list = .from(&[_]Stats{ .{ .might = 1 }, .{ .might = 2 } });
    t.again();
    try testing.expectEqualStrings("2, 0", Test.under((try t.at("List")).first, "1").?.corner.?.first.?.what.text);

    // Add and remove list items
    t.do((try t.at("List")).corner.?.last.?, .clicked);
    try testing.expectEqual(3, t.listed);
    try testing.expectEqual(0, t.last.might);
    t.hero.list = .from(&[_]Stats{ .{ .might = 1 }, .{ .might = 2 } });
    t.again();
    t.do(Test.under((try t.at("List")).first, "0").?.corner.?.last.?, .clicked);
    try testing.expectEqual(1, t.listed);
    try testing.expectEqual(2, t.last.might);

    // Typing sets it, emptying clears it
    const note = (try t.at("Note")).first.?;
    try testing.expectEqualStrings("Nothing said", note.what.field.label);
    t.do(note, .{ .text = "Hi" });
    try testing.expectEqual(2, t.noted);
    t.hero.note = .from("Hi");
    t.again();
    const typed = (try t.at("Note")).first.?;
    try testing.expectEqualStrings("Hi", typed.what.field.text);
    t.do(typed, .{ .text = "" });
    try testing.expectEqual(0, t.noted);
}

test "a name's alias is shown with it, the newest there is, till its plugin unloads" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const aliases = &t.h.display.aliases;
    _ = try aliases.add(&t.h.plugins[0].things, "Wraith.BoneNames", &.{ .{ .name = .from("j_kao"), .alias = .from("Face") }, .{ .name = .from("j_te_l"), .alias = .from("Left hand") } });
    _ = try aliases.add(&t.h.plugins[1].things, "Wraith.BoneNames", &.{.{ .name = .from("j_kao"), .alias = .from("Head") }});
    _ = try aliases.add(&t.h.plugins[1].things, "Wraith.ShapeNames", &.{.{ .name = .from("j_te_l"), .alias = .from("A shape") }});
    const before = aliases.changes.load(.acquire);

    // The alias is beside the field, which doesn't change
    t.hero.name = .from("j_ka");
    t.panel.run();
    const field = (try t.at("Name")).first.?.first.?.id;
    t.hero.name = .from("j_kao");
    t.again();
    const typed = (try t.at("Name")).first.?.first.?;
    try testing.expectEqualStrings("Head", typed.what.text);
    try testing.expectEqualStrings("j_kao", typed.next.?.what.field.text);
    try testing.expectEqual(field, typed.next.?.id);

    t.is_fixed = true;
    t.again();
    const shown = (try t.at("Name")).first.?.first.?;
    try testing.expectEqualStrings("Head", shown.what.text);
    try testing.expectEqualStrings("j_kao", shown.next.?.what.text);

    t.unload(1);
    try testing.expect(aliases.changes.load(.acquire) != before);
    t.again();
    try testing.expectEqualStrings("Face", (try t.at("Name")).first.?.first.?.what.text);
    t.hero.name = .from("j_kubi");
    t.again();
    try testing.expectEqualStrings("j_kubi", (try t.at("Name")).first.?.what.text);
}

test "a long list that can't be changed only has the rows that are seen" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var many: [1000]Stats = undefined;
    for (&many, 0..) |*x, i| x.* = .{ .might = @floatFromInt(i) };
    t.hero.list = .from(&many);
    t.is_fixed = true;
    t.panel.run();
    const items = (try t.at("List")).last.?;
    try testing.expectEqual(many.len, items.what.list.count);
}

test "another plugin's drawer is used for its type and those that are the same, till it unloads" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    t.panel.run();
    try testing.expectEqualStrings("0, 0", (try t.at("Stats")).corner.?.first.?.what.text);
    var older: Pairs = .{ .says = "A" };
    var newer: Pairs = .{ .says = "B" };
    var grids: Grids = .{};
    const stats = t.drawers(Stats, 1, "Example.Stats");
    _ = stats.add(.from(&older));
    const added = stats.add(.from(&newer));
    _ = t.drawers(Grid, 1, "Example.Grid").add(.from(&grids));
    t.again();
    const drawn = (try t.at("Stats")).first.?;
    try testing.expectEqualStrings("B", drawn.what.number.label);
    added.drop();
    try testing.expect(newer.dropped);
    // Handlers work until the next draw
    t.do(drawn, .{ .number = 5 });
    try testing.expectEqual(5, t.hero.stats.might);
    const other = (try t.at("Stats")).first.?;
    try testing.expectEqualStrings("A", other.what.number.label);
    try testing.expectEqual(10, other.what.number.range.max);
    // Only the field asking for it
    try testing.expectEqual(1, older.hdrs);
    t.do(other, .{ .number = 7 });
    try testing.expectEqual(7, t.hero.stats.might);
    try testing.expectEqualStrings("A", (try t.at("Copy")).first.?.what.number.label);
    const far = try t.at("Far");
    try testing.expectEqualStrings("0, 0, 0, 0", far.corner.?.first.?.what.text);
    try testing.expectEqualStrings("can be set", far.first.?.next.?.what.text);
    try testing.expect(Test.under(far.first, "Fields") != null);

    const last = (try t.at("Stats")).first.?;
    t.unload(1);
    try testing.expect(older.dropped);
    t.do(last, .{ .number = 9 });
    try testing.expectEqual(7, t.hero.stats.might);
    t.again();
    try testing.expectEqualStrings("7, 0", (try t.at("Stats")).corner.?.first.?.what.text);
}

test "what a guest gave is freed as it's dropped, though the panel still has it" {
    const Theirs = struct {
        const Theirs = @This();

        clicks: u32 = 0,
        held: u32 = 0,

        fn build(x: *Theirs, ui: Ui.View) void {
            x.held += 2;
            ui.button("One", .owned(x, click, free));
            ui.list(3, 20, .owned(x, row, free));
        }

        fn row(x: *Theirs, ui: Ui.View, _: u64) void {
            x.held += 1;
            ui.button("In a row", .owned(x, click, free));
        }

        fn click(x: *Theirs) void {
            x.clicks += 1;
        }

        fn free(x: *Theirs) void {
            x.held -= 1;
        }
    };
    const Host = struct {
        guests: [2]W.Guest,
        theirs: [2]Theirs = .{ .{}, .{} },

        fn build(x: *@This(), ui: Ui.View) void {
            for (x.guests, &x.theirs, [_][]const u8{ "first", "second" }) |g, *one, key| if (g.table != null) g.build(ui.with(.{ .key = .from(key) }).column(), .init(one, Theirs.build));
        }
    };
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    const things = &h.plugins[0].things;
    var x: Host = .{ .guests = .{ .from(try Guest.make(things)), .from(try Guest.make(things)) } };
    const panel: *kit.Panel = try .create(.{ .a = testing.allocator, .build = .init(&x, Host.build), .wake = .{ .ctx = &x, .func = struct {
        fn woken(_: *anyopaque) void {}
    }.woken } });
    defer panel.destroy();
    panel.run();
    for (&x.theirs) |*one| try testing.expectEqual(5, one.held);
    const first = panel.tree.?.root.first.?;
    const one = first.first.?;
    const other = first.next.?.first.?;
    x.guests[0].drop();
    x.guests[0] = .none;
    try testing.expectEqual(0, x.theirs[0].held);
    try testing.expectEqual(5, x.theirs[1].held);
    panel.lock.lock();
    _ = panel.say(one.id, .clicked, false);
    _ = panel.say(other.id, .clicked, false);
    panel.lock.unlock();
    panel.run();
    try testing.expectEqual(0, x.theirs[0].clicks);
    try testing.expectEqual(1, x.theirs[1].clicks);
    x.guests[1].drop();
}

test "the host's own commands are added to a guest's menu" {
    const Host = struct {
        guest: W.Guest,

        fn build(x: *@This(), ui: Ui.View) void {
            x.guest.build(ui.column(), .init(x, theirs));
        }

        fn theirs(x: *@This(), ui: Ui.View) void {
            Relay.addCommands(ui.with(.{ .key = .from("more") }).menu("More"), .{ .ctx = x, .func = commands }, .none);
        }

        fn commands(_: *anyopaque, _: *kit.Menu) void {}
    };
    var h: Harness = undefined;
    try h.init(true);
    defer h.deinit();
    var x: Host = .{ .guest = .from(try Guest.make(&h.plugins[0].things)) };
    defer x.guest.drop();
    const panel: *kit.Panel = try .create(.{ .a = testing.allocator, .build = .init(&x, Host.build), .wake = .{ .ctx = &x, .func = struct {
        fn woken(_: *anyopaque) void {}
    }.woken } });
    defer panel.destroy();
    panel.run();
    try testing.expect(panel.tree.?.root.first.?.first.?.commands);
}
