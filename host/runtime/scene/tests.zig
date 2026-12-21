//! State: set, viewed, applied by one plugin or all, edited in a panel and undone.

const std = @import("std");
const testing = std.testing;
const io = testing.io;
const os = @import("lib_os");
const kit = @import("lib_ui");
const Api = @import("shared_units");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const Game = @import("../game/Game.zig");
const Names = @import("../game/Names.zig");
const Harness = @import("../Harness.zig");
const PluginSkry = @import("../PluginSkry.zig");
const History = @import("../history/History.zig");
const PluginHistory = @import("../history/PluginHistory.zig");
const BoundsFromChildren = @import("BoundsFromChildren.zig");
const PluginDetails = @import("PluginDetails.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Made = @import("Made.zig");
const Types = @import("../types/Types.zig");
const lang = @import("skry_lang");
const PluginTime = @import("../time/PluginTime.zig").PluginTime;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const game = W.game_entity;

/// As `example_skry` has them.
const Weather = extern struct { rain: bool = false, wind: f32 = 0.5, name: skry.String = .empty };
const Pace = extern struct { scale: f32 = 1 };
const Marked = extern struct { nothing: u8 = 0 };
const Saying = extern struct { text: skry.String };
const Health = extern struct { now: i32 = 0, most: i32 = 100 };
const Hurt = extern struct { entity: W.EntityId, health: Health, mark: skry.Opt(Marked) };

const example_skry =
    \\namespace Example;
    \\use Wraith;
    \\/// What it's like out.
    \\[Component(state)]
    \\struct Weather { rain: bool, [Label("Gusts"), Range(0, 1), Length] wind: f32 = 0.5, name: string = "calm" }
    \\[Component(state), AppliedByOne] struct Pace { scale: f32 = 1 }
    \\[Component(state)] struct Marked {}
    \\[Component(cached)] struct Place { name: string }
    \\struct Plain { n: i32 }
    \\struct Slot { bag: string, n: i32 }
    \\struct Item { name: string, count: i32 }
    \\struct Bag { items: []const Item, raw: []const u8, best: ?Item }
    \\struct Pointer { at: ?*Plain }
    \\[Component(state)] struct Pointing { text: cstring, at: ?*Plain }
    \\[Component(live, filters: true), Icon("heart"), Hidden] struct Health { now: i32, most: i32 = 100 }
    \\[Component(live)] struct Saying { text: string }
    \\struct Hurt { entity: EntityId, health: Health, mark: ?Marked }
    \\struct Talking { saying: Saying }
    \\struct Spot { x: f32, y: f32 }
    \\[Component(live)] struct Trail { n: i32, spots: Collections.List<Spot> }
    \\[Component(state), Needs(Health)] struct Follow { [Has(Camera)] camera: EntityId, [Has(Health, Marked)] target: ?EntityId, any: ?EntityId }
;

const Test = struct {
    h: Harness,
    tmp: testing.TmpDir,
    api: Api,
    scene: Scene,
    history: History,
    plugins: [2]Plugin,
    names: Names,

    /// The last result of `view`, and its plugin.
    held: W.SceneView = .none,

    held_by: usize = 0,

    const Plugin = struct {
        skry: PluginSkry,
        checked: *PluginSkry.Checked,
        scene: PluginScene,
        history: PluginHistory,

        /// Only for where its components are.
        game: Game,

        unloaded: bool = false,
    };

    fn init(t: *Test) !void {
        return t.initWith(.{ example_skry, example_skry });
    }

    /// With each plugin's own.
    fn initWith(t: *Test, skrys: [2][]const u8) !void {
        const a = testing.allocator;
        t.tmp = testing.tmpDir(.{});
        t.held = .none;
        t.held_by = 0;
        const path = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(path);
        try t.tmp.dir.writeFile(io, .{ .sub_path = "skry.json", .data = "{ \"name\": \"Example\", \"libraries\": { \"Wraith\": {} } }" });
        try t.h.init(true);
        t.api = try .init(a);
        try t.names.init(a);
        t.history = .{ .a = a, .log = &t.h.log };
        try t.scene.init(a, &t.h.log, &t.h.bridges, &t.api.unit, t.api.variant);
        // Each update, so unread values are released in the next one
        t.scene.beat_ns = 0;
        for (&t.plugins, &t.h.plugins, skrys) |*p, *in, text| {
            try t.tmp.dir.writeFile(io, .{ .sub_path = "example.skry", .data = text });
            p.* = .{ .skry = .{ .id = in.things.id, .api = &t.api, .bridges = &t.h.bridges, .targets = null }, .checked = undefined, .history = .{ .history = &t.history, .things = &in.things, .pending = .{ .a = a } }, .scene = .{ .pending = &p.history.pending, .scene = &t.scene, .views = .init(a), .things = &in.things, .game = &p.game, .arena = .init(a) }, .game = .{
                .a = a,
                .owner = .{ .id = in.things.id },
                .log = &t.h.log,
                .runtime = t.h.runtime,
                .tasks = &in.tasks,
                .names = &t.names,
                .player = undefined,
                .api = &t.api,
            } };
            var problem: []const u8 = "";
            defer a.free(problem);
            errdefer std.debug.print("{s}\n", .{problem});
            const sources = try p.skry.read(io, &.{.{ .id = "", .name = "Example", .path = path }}, null, a, &problem);
            defer sources.unref();
            p.checked = try sources.check(null);
            for (p.checked.problems) |x| std.debug.print("{s}\n", .{x.message});
            p.history.checked = p.checked.seen();
            try p.scene.see(p.checked.seen());
        }
    }

    fn deinit(t: *Test) void {
        t.unload(1);
        t.unload(0);
        t.history.deinit();
        t.scene.deinit();
        t.names.deinit();
        t.h.deinit();
        t.api.deinit();
        t.tmp.cleanup();
        Answers.letGo();
    }

    fn unload(t: *Test, i: usize) void {
        const p = &t.plugins[i];
        if (p.unloaded) return;
        p.unloaded = true;
        if (t.held_by == i) t.letGo();
        t.scene.release(&t.h.plugins[i].things);
        t.names.removeOwner(&p.game.owner);
        t.h.plugins[i].unload();
        p.scene.deinit();
        p.history.deinit();
        p.checked.unref();
        p.skry.deinit();
    }

    /// The components of the type `name`, which is `T` in code.
    fn components(t: *Test, comptime T: type, plugin: usize, name: []const u8) W.Components(T) {
        return skry.cast(W.Components(T), t.plugins[plugin].scene.components(t.idOf(plugin, name)));
    }

    fn query(t: *Test, comptime T: type, plugin: usize, name: []const u8) W.Query(T) {
        return skry.cast(W.Query(T), t.plugins[plugin].scene.query(t.idOf(plugin, name)));
    }

    fn idOf(t: *Test, plugin: usize, name: []const u8) Skry.TypeId {
        const u = t.plugins[plugin].checked.seen().?.unit;
        return .{ .name = .from(name), .hash = if (u.find(name)) |d| u.decl(d).hash else 0 };
    }

    fn all(t: *Test, plugin: usize) W.Scene {
        return .from(&t.plugins[plugin].scene);
    }

    /// A view for a loaded plugin, valid until the next call.
    fn view(t: *Test) W.SceneView {
        t.letGo();
        t.held_by = if (t.plugins[0].unloaded) 1 else 0;
        t.held = t.all(t.held_by).view();
        return t.held;
    }

    fn letGo(t: *Test) void {
        if (t.held.table != null) t.held.drop();
        t.held = .none;
    }

    /// `entity`'s `T` in a new view, valid until the next call of `view`.
    fn now(t: *Test, comptime T: type, of: W.Components(T), entity: W.EntityId) ?T {
        return if (of.read(t.view(), entity)) |x| x.* else null;
    }
};

/// What something hears, each as a letter or number.
const Heard = struct {
    lock: os.sync.Mutex = .{},
    text: [64]u8 = undefined,
    len: usize = 0,

    fn add(h: *Heard, comptime fmt: []const u8, args: anytype) void {
        h.lock.lock();
        defer h.lock.unlock();
        h.len += (std.fmt.bufPrint(h.text[h.len..], fmt, args) catch unreachable).len;
    }

    fn now(h: *Heard) []const u8 {
        h.lock.lock();
        defer h.lock.unlock();
        return h.text[0..h.len];
    }

    /// Waits until it has received exactly this.
    fn is(h: *Heard, text: []const u8) !void {
        for (0..1000) |_| {
            if (h.now().len >= text.len) break;
            os.thread.sleepMs(2);
        }
        try testing.expectEqualStrings(text, h.now());
    }
};

/// Two that apply, saying which they are.
const Applier = struct {
    heard: *Heard,
    name: []const u8,
    fails: bool = false,

    fn pace(x: *Applier, entity: W.EntityId, to: skry.Opt(Pace)) W.SceneError {
        std.debug.assert(entity == game);
        if (to.get()) |p| x.heard.add("{s}{d} ", .{ x.name, p.scale }) else x.heard.add("{s}- ", .{x.name});
        return if (x.fails) .Failed else @fromBackingInt(0);
    }

    fn hud(x: *Applier, _: W.EntityId, to: skry.Opt(W.HideHud)) W.SceneError {
        x.heard.add("{s}{s} ", .{ x.name, if (to.get() != null) "on" else "-" });
        return @fromBackingInt(0);
    }
};

test "state's had by everyone as one gives it, and what isn't a component is said" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const mine = t.components(Weather, 0, "Example.Weather");
    const theirs = t.components(Weather, 1, "Example.Weather");
    try testing.expect(t.now(Weather, theirs, game) == null);
    try mine.set(game, .{ .rain = true, .wind = 0.25, .name = .from("wet") }).check();
    const now = t.now(Weather, theirs, game).?;
    try testing.expect(now.rain and now.wind == 0.25);
    try testing.expectEqualStrings("wet", now.name.slice());
    try testing.expectError(error.NotFound, mine.set(@fromBackingInt(7), now).check());
    try theirs.remove(game).check();
    try testing.expect(t.now(Weather, mine, game) == null);

    const tag = t.components(Marked, 0, "Example.Marked");
    try tag.set(game, .{}).check();
    try testing.expect(t.now(Marked, tag, game) != null);
    try testing.expectError(error.ReadOnly, t.components(extern struct { name: skry.String }, 0, "Example.Place").set(game, .{ .name = .from("x") }).check());
    for ([_][]const u8{ "Example.Plain", "Example.Nowhere" }) |name| {
        const None = extern struct { n: i32 };
        const none = t.components(None, 0, name);
        try testing.expectError(error.NotFound, none.set(game, .{ .n = 1 }).check());
        try testing.expect(t.now(None, none, game) == null);
        try testing.expect(none.apply(.none).table == null);
    }
    try testing.expectEqualStrings("can't get Example.Plain: not a Component", t.h.log.at(0).?.message);
}

test "a component's shown in a panel to change, with its steps to undo, and why it can't be" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const weather = t.components(Weather, 0, "Example.Weather");
    try weather.set(game, .{ .rain = true, .name = .from("wet") }).check();
    t.plugins[0].history.step(.from("Rain"));
    const Showing = struct {
        t: *Test,
        field: [16]u8 = undefined,
        len: usize = 0,
        failed: bool = false,

        fn build(x: *@This(), ui: Ui.View) void {
            x.t.all(0).show(ui, .from(&[_]W.EntityId{game}), .from("Example.Weather"), .init(x, changed));
        }

        fn changed(x: *@This(), field: skry.String, problem: skry.String) void {
            x.len = field.len;
            @memcpy(x.field[0..x.len], field.slice());
            x.failed = problem.len > 0;
        }

        fn woken(_: *anyopaque) void {}
    };
    var x: Showing = .{ .t = &t };
    const panel: *kit.Panel = try .create(.{ .a = testing.allocator, .build = .init(&x, Showing.build), .wake = .{ .ctx = &x, .func = Showing.woken } });
    defer panel.destroy();
    panel.run();
    const Rows = struct {
        /// What changes the row called `label`, and what puts it back if it's changed.
        fn of(p: *kit.Panel, label: []const u8) *kit.Panel.Node {
            var n = p.tree.?.root.first.?.what.live.part.?.root.first;
            while (n) |row| : (n = row.next) if (std.mem.eql(u8, row.what.named, label)) return row;
            unreachable;
        }

        fn does(p: *kit.Panel, n: *const kit.Panel.Node, what: kit.Panel.Said.What) void {
            p.lock.lock();
            _ = p.say(n.id, what, false);
            p.lock.unlock();
            p.run();
        }
    };
    const gusts = Rows.of(panel, "Gusts");
    try testing.expectEqual(0.5, gusts.first.?.what.slider.value);
    // It has its default value, so there's nothing to restore
    try testing.expect(gusts.first == gusts.last);
    Rows.does(panel, gusts.first.?, .{ .value = 0.75 });
    const now = t.now(Weather, weather, game).?;
    try testing.expect(now.wind == 0.75 and now.rain);
    try testing.expectEqualStrings("wet", now.name.slice());
    try testing.expectEqualStrings("Gusts", x.field[0..x.len]);
    try testing.expect(!x.failed);
    t.plugins[0].history.step(.from("Gusts"));
    Rows.does(panel, Rows.of(panel, "Name").last.?, .clicked);
    try testing.expectEqualStrings("calm", t.now(Weather, weather, game).?.name.slice());
    t.plugins[0].history.step(.from("Name"));
    t.plugins[0].history.undo();
    t.plugins[0].history.undo();
    try testing.expectEqual(0.5, t.now(Weather, weather, game).?.wind);
    t.letGo();
}

test "a newer version of a component crosses the bridge both ways, and it outlives who set it" {
    var t: Test = undefined;
    try t.initWith(.{
        example_skry,
        \\namespace Example;
        \\use Wraith;
        \\[Component(state)] struct Weather { rain: bool, wind: f32 = 0.5, name: string = "calm", sun: u8 = 3 }
    });
    defer t.deinit();
    const Newer = extern struct { rain: bool, wind: f32, name: skry.String, sun: u8 };
    const mine = t.components(Weather, 0, "Example.Weather");
    const theirs = t.components(Newer, 1, "Example.Weather");
    try mine.set(game, .{ .rain = true, .wind = 0.25, .name = .from("wet") }).check();
    {
        const now = t.now(Newer, theirs, game).?;
        try testing.expect(now.rain and now.sun == 3 and now.wind == 0.25);
        try testing.expectEqualStrings("wet", now.name.slice());
    }
    try theirs.set(game, .{ .sun = 1, .name = .from("dry"), .wind = 0.75, .rain = false }).check();
    t.unload(1);
    const now = t.now(Weather, mine, game).?;
    try testing.expect(!now.rain and now.wind == 0.75);
    try testing.expectEqualStrings("dry", now.name.slice());
}

test "a version of a component that breaks with another has none of its value" {
    var t: Test = undefined;
    try t.initWith(.{
        example_skry,
        \\namespace Example;
        \\use Wraith;
        \\[Component(state)] struct Weather { sun: u8 = 3, wind: i32 = 7 }
    });
    defer t.deinit();
    const Other = extern struct { sun: u8, wind: i32 };
    const mine = t.components(Weather, 0, "Example.Weather");
    const theirs = t.components(Other, 1, "Example.Weather");
    try mine.set(game, .{ .rain = true }).check();
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    try testing.expectEqual(null, t.now(Other, theirs, game));
}

test "a component with a pointer in it isn't one" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectError(error.NotFound, t.components(Marked, 0, "Example.Pointing").add(game, .{}).check());
    try testing.expectStringStartsWith(t.h.log.at(0).?.message, "can't get Example.Pointing: it contains a pointer");
}

test "what a view's read is there till it's dropped, and what's changed has a new generation" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const mine = t.components(Weather, 0, "Example.Weather");
    const tag = t.components(Marked, 1, "Example.Marked");
    try mine.set(game, .{ .name = .from("before") }).check();
    try tag.set(game, .{}).check();
    const s = t.all(0);
    const v = s.view();
    defer v.drop();
    const was = mine.read(v, game).?;
    const generation = mine.generation(v, game);
    const tagged = tag.generation(v, game);
    try mine.set(game, .{ .name = .from("after") }).check();
    // Changes in the same epoch are kept for the view, and so are later epochs until it's dropped
    t.scene.tick();
    t.scene.tick();
    try testing.expectEqualStrings("before", was.name.slice());
    try testing.expectEqualStrings("after", mine.read(v, game).?.name.slice());
    try testing.expect(mine.generation(v, game) != generation);
    try testing.expectEqual(tagged, tag.generation(v, game));
    try testing.expectEqual(0, mine.generation(v, @fromBackingInt(7)));
    // Changing a value doesn't count as changing the contents
    const later = s.view();
    defer later.drop();
    try testing.expectEqual(v.generation(), later.generation());
    try testing.expectEqual(1, (try t.scene.kindNamed("Example.Weather")).values.waiting().count);
}

test "one applies it at a time, the newest, and each hears it's gone before the next has it" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const mine = t.components(Pace, 0, "Example.Pace");
    const theirs = t.components(Pace, 1, "Example.Pace");
    var heard: Heard = .{};
    var first: Applier = .{ .heard = &heard, .name = "a" };
    var second: Applier = .{ .heard = &heard, .name = "b" };
    try mine.set(game, .{ .scale = 2 }).check();
    try testing.expectEqual(W.Applied.no, mine.applied());
    const held = mine.apply(.init(&first, Applier.pace));
    try heard.is("a2 ");
    try testing.expectEqual(W.Applied.yes, theirs.applied());
    _ = theirs.apply(.init(&second, Applier.pace));
    try heard.is("a2 a- b2 ");
    try theirs.set(game, .{ .scale = 3 }).check();
    try heard.is("a2 a- b2 b3 ");

    // It unloads without dropping it
    t.unload(1);
    try heard.is("a2 a- b2 b3 b- a3 ");
    first.fails = true;
    held.drop();
    try heard.is("a2 a- b2 b3 b- a3 a- ");
    try testing.expectEqual(W.Applied.no, mine.applied());
    for (0..1000) |_| {
        if (t.h.log.at(0) != null) break;
        os.thread.sleepMs(2);
    }
    try testing.expectEqualStrings("can't apply Example.Pace: Failed", t.h.log.at(0).?.message);
}

test "the newest saying it's unneeded takes the place of what applies it, until it's dropped" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const mine = t.components(Pace, 0, "Example.Pace");
    const theirs = t.components(Pace, 1, "Example.Pace");
    var heard: Heard = .{};
    var first: Applier = .{ .heard = &heard, .name = "a" };
    try mine.set(game, .{ .scale = 2 }).check();
    const held = mine.apply(.init(&first, Applier.pace));
    defer held.drop();
    try heard.is("a2 ");
    const unneeded = theirs.unneeded();
    try testing.expectEqual(W.Applied.unneeded, mine.applied());
    try heard.is("a2 a- ");
    unneeded.drop();
    try testing.expectEqual(W.Applied.yes, mine.applied());
    try heard.is("a2 a- a2 ");
}

test "the host's applier gives way to any plugin's, older or newer, and counts only while a plugin writes what it needs" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    // The host's plugin has no id
    t.h.plugins[0].things.id = "";
    defer t.h.plugins[0].things.id = "example.first";
    const hosts = t.components(Pace, 0, "Example.Pace");
    const plugins = t.components(Pace, 1, "Example.Pace");
    var heard: Heard = .{};
    var host: Applier = .{ .heard = &heard, .name = "h" };
    var plugin: Applier = .{ .heard = &heard, .name = "p" };
    try plugins.set(game, .{ .scale = 2 }).check();
    const by_plugin = plugins.apply(.init(&plugin, Applier.pace));
    try heard.is("p2 ");
    const by_host = hosts.apply(.init(&host, Applier.pace));
    defer by_host.drop();
    try testing.expectEqual(W.Applied.yes, hosts.applied());
    by_plugin.drop();
    try heard.is("p2 p- h2 ");

    try testing.expectEqual(W.Applied.no, hosts.applied());
    (try t.scene.kindNamed("Example.Pace")).needs = try t.scene.kindNamed("Example.Health");
    var b: Bodies = .{ .scene = t.all(1), .health = t.components(Health, 1, "Example.Health") };
    const read_only = b.health.map(.init(&b, Bodies.read), .none, .none);
    try testing.expectEqual(W.Applied.no, hosts.applied());
    read_only.drop();
    const written = b.health.map(.init(&b, Bodies.read), .init(&b, Bodies.write), .none);
    try testing.expectEqual(W.Applied.yes, hosts.applied());
    written.drop();
    try testing.expectEqual(W.Applied.no, hosts.applied());

    const again = plugins.apply(.init(&plugin, Applier.pace));
    defer again.drop();
    try heard.is("p2 p- h2 h- p2 ");
}

test "what's driven is over what's set, the newest first, and that's back as it's dropped" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const mine = t.components(Weather, 0, "Example.Weather");
    const theirs = t.components(Weather, 1, "Example.Weather");
    const all = t.all(0);
    const other = all.addEntity(.of(.{ .number = 1 }));
    try mine.set(game, .{ .wind = 1 }).check();

    const first = mine.drive(game);
    try testing.expectEqual(1, t.now(Weather, mine, game).?.wind);
    first.set(.from(Weather{ .wind = 2, .name = .from("flown") }));
    try testing.expectEqual(2, t.now(Weather, theirs, game).?.wind);
    try testing.expectEqualStrings("flown", mine.raw(game).get().?.name.slice());
    const second = theirs.drive(game);
    second.set(.from(Weather{ .wind = 3 }));
    first.set(.from(Weather{ .wind = 4 }));
    try testing.expectEqual(3, t.now(Weather, mine, game).?.wind);
    second.set(.none);
    try testing.expectEqual(4, t.now(Weather, mine, game).?.wind);

    // Values set while driven show up after, and unloading ends a drive
    second.set(.from(Weather{ .wind = 5 }));
    try mine.set(game, .{ .wind = 6, .name = .from("set") }).check();
    try testing.expectEqual(5, t.now(Weather, mine, game).?.wind);
    t.unload(1);
    try testing.expectEqual(4, t.now(Weather, mine, game).?.wind);
    first.drop();
    try testing.expectEqual(6, t.now(Weather, mine, game).?.wind);
    try testing.expectEqualStrings("set", t.now(Weather, mine, game).?.name.slice());

    // Without a set value it ends up with none, and removing a driven entity is safe
    const alone = mine.drive(other);
    alone.set(.from(Weather{}));
    try testing.expect(mine.read(t.view(), other) != null);
    alone.set(.none);
    try testing.expect(mine.read(t.view(), other) == null);
    alone.set(.from(Weather{}));
    all.removeEntity(.of(.{ .number = 1 }));
    alone.set(.from(Weather{}));
    alone.drop();
    try testing.expect(mine.read(t.view(), other) == null);
    const none = mine.drive(other);
    none.set(.from(Weather{}));
    none.drop();
}

test "every plugin applies what's for all of them" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var mine: Heard = .{};
    var theirs: Heard = .{};
    var first: Applier = .{ .heard = &mine, .name = "a" };
    var second: Applier = .{ .heard = &theirs, .name = "b" };
    _ = t.components(W.HideHud, 0, "Wraith.HideHud").apply(.init(&first, Applier.hud));
    _ = t.components(W.HideHud, 1, "Wraith.HideHud").apply(.init(&second, Applier.hud));
    try t.all(0).add(game, .from("Wraith.HideHud")).check();
    try mine.is("aon ");
    try theirs.is("bon ");
    t.unload(1);
    try theirs.is("bon b- ");
    try testing.expectEqualStrings("aon ", mine.now());
}

test "a world's active camera is the newest pushed in it, till it's dropped or its plugin unloads" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const active = t.components(W.ActiveCamera, 0, "Wraith.ActiveCamera");
    var level: Actor = .{ .id = 1 };
    var ends: [3]Actor = .{ .{ .id = 2 }, .{ .id = 3 }, .{ .id = 4, .over = &level } };
    var reader: Reader = undefined;
    reader.start(&t);
    reader.level = &level;
    const inner = try reader.add(&level);
    var cameras: [3]W.EntityId = undefined;
    for (&cameras, &ends) |*c, *x| c.* = try reader.add(x);
    t.scene.tick();
    try testing.expect(t.now(W.ActiveCamera, active, game) == null);
    const first = t.all(0).pushActiveCamera(cameras[0]);
    _ = t.all(1).pushActiveCamera(cameras[1]);
    const inside = t.all(0).pushActiveCamera(cameras[2]);
    t.scene.tick();
    try testing.expectEqual(cameras[1], t.now(W.ActiveCamera, active, game).?.camera);
    try testing.expectEqual(cameras[2], t.now(W.ActiveCamera, active, inner).?.camera);
    t.unload(1);
    inside.drop();
    t.scene.tick();
    try testing.expectEqual(cameras[0], t.now(W.ActiveCamera, active, game).?.camera);
    try testing.expect(t.now(W.ActiveCamera, active, inner) == null);
    first.drop();
    t.scene.tick();
    try testing.expect(t.now(W.ActiveCamera, active, game) == null);
}

test "world drawings and plugins see from the camera its world's override names, while the active one stays the game's" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const active = t.components(W.ActiveCamera, 0, "Wraith.ActiveCamera");
    const instead = t.components(W.ActiveCameraOverride, 0, "Wraith.ActiveCameraOverride");
    const Lens = struct {
        scene: W.Scene,

        fn read(l: *@This(), entity: W.EntityId, into: *W.Camera) bool {
            into.fov = @floatFromInt((at(Actor, l.scene, entity) orelse return false).id);
            return true;
        }
    };
    var reader: Reader = undefined;
    reader.start(&t);
    var lens: Lens = .{ .scene = reader.scene };
    const views = t.components(W.Camera, 0, "Wraith.Camera");
    _ = views.map(.init(&lens, Lens.read), .none, .none);
    var ends: [2]Actor = .{ .{ .id = 2 }, .{ .id = 3 } };
    var cameras: [2]W.EntityId = undefined;
    for (&cameras, &ends) |*c, *x| {
        c.* = try reader.add(x);
        try views.add(c.*, .{}).check();
    }
    const pushed = t.all(0).pushActiveCamera(cameras[0]);
    defer pushed.drop();
    try instead.set(game, .{ .camera = cameras[1] }).check();
    // Read once to be wanted
    _ = t.scene.camera();
    t.scene.tick();
    try testing.expectEqual(3, t.scene.camera().?.fov);
    try testing.expectEqual(cameras[0], t.now(W.ActiveCamera, active, game).?.camera);
    try testing.expectEqual(cameras[1], t.all(0).drawnFrom(cameras[0]));
    try testing.expectEqual(cameras[1], t.all(0).drawnFrom(cameras[1]));
    try instead.remove(game).check();
    t.scene.tick();
    try testing.expectEqual(2, t.scene.camera().?.fov);
    try testing.expectEqual(cameras[0], t.all(0).drawnFrom(cameras[0]));
}

test "it's edited as it's shown, and what one plugin does is undone a step at a time" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const s = t.all(0);
    const weather: skry.String = .from("Example.Weather");
    const wind: skry.String = .from("wind");
    {
        // Wraith's own first, then both plugins', once each
        const kinds = t.view().kinds().slice();
        try testing.expectEqual(11, kinds.len);
        try testing.expectEqualStrings("Wraith.AnimationOverride", kinds[0].name.slice());
        try testing.expectEqualStrings("Wraith.BlendShapesOverride", kinds[1].name.slice());
        try testing.expectEqualStrings("Wraith.AddedCameras", kinds[2].name.slice());
        try testing.expectEqualStrings("Wraith.ActiveCameraOverride", kinds[3].name.slice());
        try testing.expectEqualStrings("Wraith.SkeletonOverride", kinds[4].name.slice());
        try testing.expectEqualStrings("Wraith.Speed", kinds[5].name.slice());
        try testing.expectEqualStrings("Wraith.HideHud", kinds[6].name.slice());
        try testing.expectEqualStrings("Hide HUD", kinds[6].label.slice());
        try testing.expectEqualStrings("What it's like out.", kinds[7].help.slice());
        try testing.expectEqualStrings("calm", kinds[7].values.slice()[2].value.get().?.text.slice());
    }
    try s.add(game, weather).check();
    try s.set(game, weather, wind, .of(.{ .number = 0.75 })).check();
    try s.set(game, weather, wind, .of(.{ .number = 9 })).check();
    {
        const now = (try t.view().components(game).get()).slice();
        try testing.expectEqual(1, now.len);
        const gusts = now[0].values.slice()[1];
        try testing.expectEqualStrings("Gusts", gusts.label.slice());
        try testing.expect(gusts.value.get().?.number == 1 and !gusts.isDefault and now[0].values.slice()[2].isDefault);
        try testing.expectEqualStrings("Example.Weather", now[0].name.slice());
    }
    try testing.expectError(error.NotFound, s.set(game, weather, .from("sun"), .of(.{ .number = 1 })).check());
    try testing.expectError(error.NotFound, s.set(game, .from("Example.Plain"), .from("n"), .of(.{ .number = 1 })).check());
    try testing.expectError(error.Invalid, s.set(game, weather, wind, .of(.{ .toggle = true })).check());
    try testing.expectError(error.ReadOnly, s.add(game, .from("Example.Place")).check());

    const h = &t.plugins[0].history;
    // Another's step has none of it
    t.plugins[1].history.step(.from("Nothing"));
    try testing.expect(h.undoes().optional() == null);
    h.step(.from("Weather"));
    try s.set(game, weather, wind, .of(.{ .number = 0.1 })).check();
    h.step(.from("Gusts"));
    const mine = t.components(Weather, 1, "Example.Weather");
    try testing.expectEqualStrings("Gusts", h.undoes().slice());
    h.undo();
    try testing.expectEqual(1, t.now(Weather, mine, game).?.wind);
    try testing.expectEqualStrings("Weather", h.undoes().slice());
    h.undo();
    try testing.expect(t.now(Weather, mine, game) == null);
    h.undo();
    h.redo();
    h.redo();
    try testing.expectEqual(0.1, t.now(Weather, mine, game).?.wind);
    try testing.expect(h.redoes().optional() == null);
    h.undo();
    try s.remove(game, weather).check();
    h.step(.from("Gone"));
    try testing.expect(h.redoes().optional() == null);
    h.undo();
    try testing.expectEqual(1, t.now(Weather, mine, game).?.wind);

    // It still exists after its last user is gone
    t.unload(1);
    t.plugins[0].scene.scene.undeclare(&t.plugins[0].scene.declared[0]);
    try testing.expectEqual(0, (try t.view().components(game).get()).len);
    try t.scene.declare(&t.plugins[0].scene.declared[0]);
    try testing.expectEqual(1, (try t.view().components(game).get()).len);
}

/// Something of a game's.
const Actor = struct { id: u32, over: ?*Actor = null, name: ?[]const u8 = null };

fn handleOf(x: anytype) W.GameHandle {
    return .of(.{ .pointer = @ptrCast(x) });
}

test "an entity in a component is edited as one, with what it's to have" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const s = t.all(0);
    const follow: skry.String = .from("Example.Follow");
    const one = s.addEntity(.of(.{ .number = 7 }));
    const Seen = struct {
        fn of(in: *Test) ![]const W.SettingInfo {
            for ((try in.view().components(game).get()).slice()) |*x| if (std.mem.eql(u8, x.name.slice(), "Example.Follow")) return x.values.slice();
            return error.NotThere;
        }
    };
    try s.add(game, follow).check();
    {
        const v = try Seen.of(&t);
        for (t.held.kinds().slice()) |*k| if (std.mem.eql(u8, k.name.slice(), "Example.Follow")) {
            try testing.expectEqual(1, k.has.len);
            try testing.expectEqualStrings("Example.Health", k.has.slice()[0].slice());
        };
        try testing.expectEqual(3, v.len);
        for (v) |*x| try testing.expect(x.value.get().?.entity.get() == null and x.isDefault);
        try testing.expect(!v[0].optional and v[1].optional and v[2].optional);
        try testing.expectEqual(1, v[0].has.len);
        try testing.expectEqualStrings("Wraith.Camera", v[0].has.slice()[0].slice());
        try testing.expectEqual(2, v[1].has.len);
        try testing.expectEqualStrings("Example.Marked", v[1].has.slice()[1].slice());
        try testing.expectEqual(0, v[2].has.len);
    }
    // `Has` only helps with choosing
    try s.set(game, follow, .from("camera"), .of(.{ .entity = .from(one) })).check();
    try s.set(game, follow, .from("target"), .of(.{ .entity = .from(one) })).check();
    {
        const v = try Seen.of(&t);
        for (v[0..2]) |*x| try testing.expectEqual(one, x.value.get().?.entity.get());
        try testing.expect(v[2].isDefault and !v[1].isDefault);
    }
    for ([_][]const u8{ "camera", "target" }) |x| try s.set(game, follow, .from(x), .of(.{ .entity = .none })).check();
    for (try Seen.of(&t)) |*x| try testing.expect(x.value.get().?.entity.get() == null and x.isDefault);
    try testing.expectError(error.Invalid, s.set(game, follow, .from("target"), .of(.{ .number = 1 })).check());
}

/// The entity with this handle, or null.
fn at(comptime T: type, scene: W.Scene, entity: W.EntityId) ?*T {
    return @ptrCast(@alignCast((scene.fromId(entity).get() orelse return null).get().?.pointer));
}

/// A game plugin's hold on its actors.
const Reader = struct {
    scene: W.Scene,
    names: W.Components(W.Name),
    parents: W.Components(W.Parent),
    worlds: W.Components(W.World),

    /// How many times a name's read.
    asked: usize = 0,

    /// One with its own world.
    level: ?*const Actor = null,

    /// Till the first plugin's unloaded.
    fn start(x: *Reader, t: *Test) void {
        x.* = .{
            .scene = t.all(0),
            .names = t.components(W.Name, 0, "Wraith.Name"),
            .parents = t.components(W.Parent, 0, "Wraith.Parent"),
            .worlds = t.components(W.World, 0, "Wraith.World"),
        };
        _ = x.names.map(.init(x, name), .none, .none);
        _ = x.parents.map(.init(x, parent), .none, .none);
        _ = x.worlds.map(.init(x, world), .none, .none);
    }

    fn add(x: *Reader, actor: *Actor) !W.EntityId {
        const e = x.scene.addEntity(handleOf(actor));
        try x.names.add(e, .{}).check();
        try x.parents.add(e, .{}).check();
        try x.worlds.add(e, .{}).check();
        return e;
    }

    fn name(x: *Reader, entity: W.EntityId, into: *W.Name) bool {
        x.asked += 1;
        const actor = at(Actor, x.scene, entity) orelse return false;
        into.text = .from(actor.name orelse return false);
        return true;
    }

    fn parent(x: *Reader, entity: W.EntityId, into: *W.Parent) bool {
        const actor = at(Actor, x.scene, entity) orelse return false;
        into.entity = x.scene.fromHandle(handleOf(actor.over orelse return false));
        return true;
    }

    fn world(x: *Reader, entity: W.EntityId, into: *W.World) bool {
        into.* = if (entity == game) .{ .up = .z, .forward = .minusX, .leftHanded = false, .unitsPerMetre = 100 } else .{};
        return entity == game or at(Actor, x.scene, entity) == x.level;
    }
};

test "a game's own come and go, named and under one another as it has them" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var hand: Actor = .{ .id = 2, .name = "Hand" };
    var sword: Actor = .{ .id = 3, .over = &hand };
    var reader: Reader = undefined;
    reader.start(&t);
    const actors = reader.scene;

    // Added before its parent, whose id it already has
    const blade = try reader.add(&sword);
    try testing.expectEqual(blade, actors.addEntity(handleOf(&sword)));
    t.scene.tick();
    const held = actors.fromHandle(handleOf(&hand));
    try testing.expectError(error.NotFound, reader.names.add(held, .{}).check());
    try testing.expectEqual(held, t.now(W.Parent, t.components(W.Parent, 1, "Wraith.Parent"), blade).?.entity);
    var s = t.held;
    try testing.expect(!s.exists(held) and s.exists(blade));
    try testing.expectEqualSlices(W.EntityId, &.{blade}, s.children(game).slice());
    try testing.expectEqual(2, s.entities().slice().len);
    try testing.expectEqual(held, try reader.add(&hand));
    try testing.expect(t.view().exists(held));
    t.scene.tick();
    s = t.view();
    try testing.expectEqualSlices(W.EntityId, &.{held}, s.children(game).slice());
    try testing.expectEqualSlices(W.EntityId, &.{blade}, s.children(held).slice());
    {
        const all = s.entities().slice();
        try testing.expectEqual(3, all.len);
        try testing.expectEqualStrings("Entity 2", all[1].name.slice());
        try testing.expectEqual(held, all[1].parent);
        try testing.expectEqualStrings("Hand", all[2].name.slice());
    }

    // Another plugin reads it too, and only changed values are read again
    const names = t.components(W.Name, 1, "Wraith.Name");
    try testing.expectEqualStrings("Hand", t.now(W.Name, names, held).?.text.slice());
    try testing.expectError(error.ReadOnly, names.set(held, .{ .text = .from("x") }).check());
    const asked = reader.asked;
    hand.name = "Fist";
    t.scene.tick();
    try testing.expectEqual(asked, reader.asked);
    reader.names.reread(held);
    t.scene.tick();
    try testing.expectEqual(asked + 1, reader.asked);
    try testing.expectEqualStrings("Fist", t.now(W.Name, names, held).?.text.slice());

    // The game's own, for any plugin
    const others = t.all(1);
    try testing.expectEqual(&hand, at(Actor, others, held).?);
    try testing.expect(others.fromId(game).get() == null);

    // They can have state components, which go when they do
    const weather = t.components(Weather, 1, "Example.Weather");
    try weather.set(blade, .{ .rain = true }).check();
    try testing.expect(t.now(Weather, weather, blade).?.rain);
    actors.removeEntity(handleOf(&hand));
    try testing.expect(t.now(W.Name, names, held) == null and others.fromId(held).get() == null);
    s = t.held;
    try testing.expectEqualSlices(W.EntityId, &.{blade}, s.children(game).slice());
    try testing.expectError(error.NotFound, s.components(held).get());
    hand.over = &sword;
    sword.over = null;
    const again = try reader.add(&hand);
    try testing.expect(again != held);
    t.scene.tick();
    try testing.expectEqualSlices(W.EntityId, &.{again}, t.view().children(blade).slice());

    // A loop is refused and logged
    sword.over = &hand;
    reader.parents.reread(blade);
    t.scene.tick();
    try testing.expectEqualStrings("entity 2 can't go there, it's already below it", t.h.log.at(0).?.message);
    t.unload(0);
    try testing.expectEqual(1, t.view().entities().slice().len);
    try testing.expect(t.now(Weather, weather, blade) == null);
}

test "entities are listed on another thread as they come and go, without the scene's lock" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var reader: Reader = undefined;
    reader.start(&t);
    const Lister = struct {
        scene: *Scene,
        id: []const u8,
        over: os.atomic.Value(bool) = .init(false),
        lists: os.atomic.Value(usize) = .init(0),
        wrong: usize = 0,

        fn run(l: *@This()) void {
            while (!l.over.load(.acquire)) {
                var arena: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena.deinit();
                const all = l.scene.entities(arena.allocator()) catch continue;
                if (all.len == 0 or all[0].entity != game) l.wrong += 1;
                for (all[1..]) |x| if (x.parent != game or !std.mem.eql(u8, x.plugin.slice(), l.id)) {
                    l.wrong += 1;
                };
                _ = l.lists.fetchAdd(1, .release);
            }
        }
    };
    var lister: Lister = .{ .scene = &t.scene, .id = t.h.plugins[0].things.id };
    const thread = try os.thread.spawn("test", &lister, Lister.run);
    while (lister.lists.load(.acquire) == 0) os.thread.sleepMs(1);
    var actors: [600]Actor = undefined;
    for (&actors, 0..) |*x, i| x.* = .{ .id = @intCast(i + 10) };
    for (0..3) |_| {
        for (&actors) |*x| _ = reader.scene.addEntity(handleOf(x));
        for (&actors) |*x| reader.scene.removeEntity(handleOf(x));
    }
    lister.over.store(true, .release);
    thread.join();
    try testing.expectEqual(0, lister.wrong);
    try testing.expectEqual(1, t.view().entities().slice().len);
}

test "the game's world is as its plugin reads it, till that stops" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var reader: Reader = undefined;
    reader.start(&t);
    try reader.worlds.add(game, .{}).check();
    const world = t.components(W.World, 1, "Wraith.World");
    try testing.expect(t.now(W.World, world, game) == null);
    try testing.expectEqual(W.World{}, t.held.worldOf(game));
    t.scene.tick();
    const now = t.now(W.World, world, game).?;
    try testing.expect(now.up == .z and now.forward == .minusX and !now.leftHanded and now.unitsPerMetre == 100);

    // A length's dragged by it
    {
        try t.components(Weather, 0, "Example.Weather").set(game, .{}).check();
        const panel: *kit.Panel = try .create(.{ .a = testing.allocator, .build = .init(&t, struct {
            fn build(x: *Test, ui: Ui.View) void {
                x.all(0).show(ui, .from(&[_]W.EntityId{game}), .from("Example.Weather"), .init(x, changed));
            }

            fn changed(_: *Test, _: skry.String, _: skry.String) void {}
        }.build), .wake = .{ .ctx = &t, .func = struct {
            fn woken(_: *anyopaque) void {}
        }.woken } });
        defer panel.destroy();
        panel.run();
        var n = panel.tree.?.root.first.?.what.live.part.?.root.first;
        while (n) |row| : (n = row.next) if (std.mem.eql(u8, row.what.named, "Gusts")) break;
        try testing.expectApproxEqAbs(0.2, n.?.first.?.what.slider.range.speed, 1e-6);
    }

    // Entities inside another world use that one, the rest use the game's
    var level: Actor = .{ .id = 1 };
    var hand: Actor = .{ .id = 2, .over = &level };
    var sword: Actor = .{ .id = 3, .over = &hand };
    const held = try reader.add(&sword);
    for ([_]*Actor{ &hand, &level }) |x| _ = try reader.add(x);
    t.scene.tick();
    try testing.expectEqual(now, t.view().worldOf(held));
    reader.level = &level;
    reader.worlds.reread(reader.scene.fromHandle(handleOf(&level)));
    t.scene.tick();
    try testing.expectEqual(1, t.view().worldOf(held).unitsPerMetre);
    try testing.expectEqual(now, t.held.worldOf(game));
    try testing.expectEqual(1, t.held.toWraith(game, .{ .position = .init(0, 0, 100) }).position.y);
    t.unload(0);
    try testing.expect(t.now(W.World, world, game) == null);
}

/// Where its speed can change: all of them, from `min` up.
const Ranges = struct {
    min: f32 = 0,

    fn read(x: *Ranges, _: W.EntityId, into: *W.SpeedRange) bool {
        into.* = .{ .min = x.min, .max = 4 };
        return true;
    }
};

test "a world's time goes at its speed and its parents', where that can change, and stops in a pause" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const second = std.time.ns_per_s;
    const time: W.Time = .from(@as(*PluginTime, @ptrCast(&t.plugins[0].scene)));
    try testing.expectEqual(0, time.clocks().len);
    const speed = t.components(W.Speed, 1, "Wraith.Speed");
    var level: Actor = .{ .id = 1 };
    var hand: Actor = .{ .id = 2, .over = &level };
    var reader: Reader = undefined;
    reader.start(&t);
    reader.level = &level;
    const inner = try reader.add(&level);
    const held = try reader.add(&hand);
    t.scene.tick();
    t.scene.time.last = second;

    // Nothing says it can change, so it doesn't
    try speed.set(game, .{ .simulation = 0.5 }).check();
    try testing.expectEqual(1, time.speed(game));
    const from = .{ time.simulation(game), time.simulation(held) };
    t.scene.time.tick(2 * second);
    try testing.expectApproxEqAbs(1, time.simulation(game) - from[0], 1e-9);

    var ranges: Ranges = .{};
    const can = t.components(W.SpeedRange, 0, "Wraith.SpeedRange");
    _ = can.map(.init(&ranges, Ranges.read), .none, .none);
    for ([_]W.EntityId{ game, inner, held }) |e| try can.add(e, .{}).check();
    t.scene.tick();
    t.scene.time.last = second;
    try speed.set(inner, .{ .simulation = 9 }).check();
    try testing.expectEqual(0.5, time.speed(game));
    try testing.expectEqual(2, time.speed(held));
    const then = .{ time.simulation(game), time.simulation(held) };
    t.scene.time.tick(3 * second);
    try testing.expectApproxEqAbs(1, time.simulation(game) - then[0], 1e-9);
    try testing.expectApproxEqAbs(4, time.simulation(held) - then[1], 1e-9);

    // Pausing one affects everything in it, but not its parent
    try speed.set(inner, .{ .paused = true }).check();
    t.scene.time.tick(4 * second);
    try testing.expectApproxEqAbs(1.5, time.simulation(game) - then[0], 1e-9);
    try testing.expectApproxEqAbs(4, time.simulation(held) - then[1], 1e-9);
    try speed.set(game, .{ .paused = true }).check();
    try testing.expectEqual(0, time.speed(game));
    try testing.expect(time.real() > 0);

    // Whoever could change it has gone
    t.unload(0);
    try testing.expectEqual(1, time.speed(game));
}

test "what's named is known till nothing names it, if it's never there" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var reader: Reader = undefined;
    reader.start(&t);
    const actors = reader.scene;
    var hand: Actor = .{ .id = 2 };
    var swords: [2]Actor = @splat(.{ .id = 3, .over = &hand });
    for (&swords) |*x| _ = try reader.add(x);
    t.scene.tick();
    try testing.expectEqual(3, t.scene.known.count());
    const named = actors.fromHandle(handleOf(&hand));
    actors.removeEntity(handleOf(&swords[0]));
    try testing.expectEqual(2, t.scene.known.count());
    try testing.expectEqual(named, actors.fromHandle(handleOf(&hand)));
    swords[1].over = null;
    reader.parents.reread(actors.fromHandle(handleOf(&swords[1])));
    t.scene.tick();
    try testing.expectEqual(1, t.scene.known.count());
    try testing.expect(named != actors.fromHandle(handleOf(&hand)));
}

/// A game object whose health the plugin reads and writes.
const Body = struct { health: i32 };

const Bodies = struct {
    scene: W.Scene,
    health: W.Components(Health),
    asked: usize = 0,

    /// Till the first plugin's unloaded.
    fn start(b: *Bodies, t: *Test) void {
        b.* = .{ .scene = t.all(0), .health = t.components(Health, 0, "Example.Health") };
        _ = b.health.map(.init(b, read), .init(b, write), .none);
    }

    fn add(b: *Bodies, body: *Body) !W.EntityId {
        const e = b.scene.addEntity(handleOf(body));
        try b.health.add(e, .{}).check();
        return e;
    }

    fn read(b: *Bodies, entity: W.EntityId, into: *Health) bool {
        b.asked += 1;
        into.* = .{ .now = (at(Body, b.scene, entity) orelse return false).health };
        return true;
    }

    fn write(b: *Bodies, entity: W.EntityId, to: Health) !void {
        if (to.now < 0) return error.Invalid;
        (at(Body, b.scene, entity) orelse return error.NotFound).health = to.now;
    }
};

test "what's live is read while anything reads the scene, and written before the next update or raw" {
    const saved = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved;
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const health = t.components(Health, 1, "Example.Health");
    var b: Bodies = .{ .scene = t.all(0), .health = t.components(Health, 0, "Example.Health") };
    var body: Body = .{ .health = 5 };
    var other: Body = .{ .health = 9 };
    const e = b.scene.addEntity(handleOf(&body));
    try testing.expectError(error.Failed, b.health.add(e, .{}).check());
    try testing.expectError(error.ReadOnly, health.set(e, .{ .now = 1 }).check());

    // Without a write function, and then with one
    const read_only = b.health.map(.init(&b, Bodies.read), .none, .none);
    try b.health.add(e, .{}).check();
    try testing.expectError(error.ReadOnly, health.set(e, .{ .now = 1 }).check());
    read_only.drop();
    b.start(&t);
    try b.health.add(e, .{ .readOnly = true }).check();
    try testing.expectError(error.ReadOnly, health.set(e, .{ .now = 1 }).check());
    try testing.expect(!health.canSet(e));
    _ = try b.add(&body);
    try testing.expect(health.canSet(e));
    _ = try b.add(&other);

    // Each plugin's one way to read it
    try testing.expect(b.health.map(.init(&b, Bodies.read), .none, .none).table == null);
    try testing.expectEqualStrings("Example.Health is already mapped. Each plugin can map it once", t.h.log.at(t.h.log.entries.len - 1).?.message);

    // Only once it's read, from the next update
    for (0..3) |_| t.scene.tick();
    try testing.expectEqual(0, b.asked);
    try testing.expect(t.now(Health, health, e) == null);
    t.scene.tick();
    try testing.expectEqual(1, b.asked);
    try testing.expectEqual(Health{ .now = 5 }, t.now(Health, health, e).?);
    body.health = 4;
    try testing.expectEqual(5, t.now(Health, health, e).?.now);
    t.scene.tick();
    try testing.expectEqual(4, t.now(Health, health, e).?.now);
    try testing.expectEqualStrings("Example.Health", (try t.held.components(e).get()).slice()[0].name.slice());

    // Raw is now
    body.health = 3;
    try testing.expectEqual(3, health.raw(e).get().?.now);
    try health.setRaw(e, .{ .now = 2 }).check();
    try testing.expectEqual(2, body.health);
    try testing.expectEqual(4, t.now(Health, health, e).?.now);
    try testing.expectError(error.Invalid, health.setRaw(e, .{ .now = -1 }).check());
    try testing.expect(health.raw(game).get() == null);

    // Writes wait for the update, and the last one wins
    try health.set(e, .{ .now = 7 }).check();
    try health.set(e, .{ .now = 8 }).check();
    try testing.expectEqual(2, body.health);
    t.scene.ticking();
    try testing.expectEqual(8, body.health);
    try t.all(1).set(e, .from("Example.Health"), .from("now"), .of(.{ .number = 6 })).check();
    t.scene.ticking();
    try testing.expectEqual(6, body.health);

    // Nothing's read once nothing reads
    const kind = try t.scene.kindNamed("Example.Health");
    t.letGo();
    t.scene.tick();
    const asked = b.asked;
    for (0..2) |_| t.scene.tick();
    try testing.expectEqual(asked, b.asked);
    try testing.expect(kind.live.current.raw == null);

    // Not once it's taken away
    try b.health.remove(e).check();
    try testing.expect(health.raw(e).get() == null);

    const Said = struct {
        fn read(_: W.EntityId, _: *Saying) bool {
            return false;
        }
    };
    try testing.expect(t.components(Saying, 0, "Example.Saying").map(.from(Said.read), .none, .none).table == null);
    try testing.expectEqualStrings("can't map Example.Saying, live components can't have text or slices", t.h.log.at(t.h.log.entries.len - 1).?.message);
}

test "held edits are put on the game's after each update, unless a plugin puts them on itself, and drives are pinned" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const health = t.components(Health, 1, "Example.Health");
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = b.scene.addEntity(handleOf(&body));
    try b.health.add(e, .{ .held = .onTop }).check();
    _ = t.now(Health, health, e);
    t.scene.tick();

    // On top of what the game works out again
    try health.set(e, .{ .now = 8 }).check();
    t.scene.ticking();
    try testing.expectEqual(8, body.health);
    body.health = 10;
    t.scene.tick();
    try testing.expectEqual(13, body.health);
    try testing.expectEqual(13, t.now(Health, health, e).?.now);

    // Put back as it was set
    try health.hold(e, .from(.pinned)).check();
    body.health = 1;
    t.scene.tick();
    try testing.expectEqual(8, body.health);

    // A hook puts them on itself, so the host leaves that update alone
    try testing.expectEqual(8, health.edited(e, .from(Health{ .now = 20 })).get().?.now);
    try health.hold(e, .from(.onTop)).check();
    try testing.expectEqual(23, health.edited(e, .from(Health{ .now = 20 })).get().?.now);
    body.health = 4;
    t.scene.tick();
    try testing.expectEqual(4, body.health);
    t.scene.tick();
    try testing.expectEqual(7, body.health);

    // Once, the game carries on
    try health.hold(e, .from(.once)).check();
    try testing.expect(health.edited(e, .none).get() == null);
    body.health = 2;
    t.scene.tick();
    try testing.expectEqual(2, body.health);

    // By name, as the Inspector pins it, then back to what its add said, as it does when let go
    const s = t.all(1);
    try s.hold(e, .from("Example.Health"), .from(.pinned)).check();
    try testing.expectEqual(W.Held.pinned, health.held(e).get().?);
    const infos = (try t.view().components(e).get()).slice();
    for (infos) |x| if (std.mem.eql(u8, x.name.slice(), "Example.Health")) try testing.expectEqual(W.Held.pinned, x.held.get().?);
    try health.hold(e, .none).check();
    try testing.expectEqual(W.Held.onTop, health.held(e).get().?);
    try health.hold(e, .from(.pinned)).check();
    try s.letGo(e, .from("Example.Health")).check();
    try testing.expect(health.held(e).get() == null);
    try health.set(e, .{ .now = 1 }).check();
    try testing.expectEqual(W.Held.onTop, health.held(e).get().?);

    // Driven, then set from what the game had before
    var other: Body = .{ .health = 2 };
    const o = b.scene.addEntity(handleOf(&other));
    try b.health.add(o, .{}).check();
    const drive = health.drive(o);
    drive.set(.from(Health{ .now = 50 }));
    try testing.expectEqual(50, health.edited(o, .none).get().?.now);
    t.scene.tick();
    t.scene.tick();
    try testing.expectEqual(50, other.health);
    try health.set(o, .{ .now = 60 }).check();
    try health.hold(o, .from(.onTop)).check();
    drive.drop();
    t.scene.ticking();
    other.health = 0;
    t.scene.tick();
    try testing.expectEqual(58, other.health);

    // Let go, back to what the game had
    try testing.expectEqual(W.Held.onTop, health.held(o).get().?);
    try health.letGo(o).check();
    try testing.expect(health.held(o).get() == null);
    t.scene.ticking();
    try testing.expectEqual(2, other.health);
    t.scene.tick();
    try testing.expectEqual(2, other.health);
    try testing.expectError(error.ReadOnly, t.components(Weather, 1, "Example.Weather").hold(game, .from(.pinned)).check());
}

const Spot = extern struct { x: f32 = 0, y: f32 = 0 };
const Trail = extern struct { n: i32 = 0, spots: W.Collections.List(Spot) };

/// A game object with a list of places it's been.
const Trails = struct {
    scene: W.Scene,
    asked: usize = 0,

    fn read(x: *Trails, entity: W.EntityId, into: *Trail) bool {
        const spots = (at([]const Spot, x.scene, entity) orelse return false).*;
        x.asked += 1;
        into.n = @intCast(spots.len);
        if (!into.spots.resize(spots.len)) return false;
        @memcpy(into.spots.items().slice(), spots);
        return true;
    }

    fn write(_: *Trails, _: W.EntityId, _: Trail) !void {}
};

test "a list in what's live is filled where it's read, is as it was while a view has it, and has its memory used again" {
    const saved = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved;
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const spots: [40]Spot = @splat(.{ .x = 1, .y = 2 });
    var there: []const Spot = spots[0..3];
    var x: Trails = .{ .scene = t.all(0) };
    const mine = t.components(Trail, 0, "Example.Trail");
    const theirs = t.components(Trail, 1, "Example.Trail");
    try testing.expect(mine.map(.init(&x, Trails.read), .init(&x, Trails.write), .none).table == null);
    try testing.expect(mine.map(.init(&x, Trails.read), .none, .none).table != null);
    const e = x.scene.addEntity(handleOf(&there));
    try mine.add(e, .{}).check();
    _ = t.now(Trail, theirs, e);
    t.scene.tick();

    const before = t.now(Trail, theirs, e).?;
    try testing.expectEqualSlices(Spot, there, before.spots.items().slice());
    // It's the frame's, so it's not to change
    try testing.expect(!before.spots.resize(0));
    there = &spots;
    t.scene.tick();
    try testing.expectEqual(3, before.spots.items().len);
    try testing.expectEqual(40, t.now(Trail, theirs, e).?.spots.items().len);

    // Once each frame's been used, they've the room they need
    for (0..8) |_| {
        t.scene.tick();
        _ = t.now(Trail, theirs, e);
    }
    there = spots[0..5];
    t.scene.tick();
    const now = t.now(Trail, theirs, e).?;
    try testing.expectEqual(5, now.n);
    try testing.expectEqualSlices(Spot, there, now.spots.items().slice());

    there = spots[0..7];
    const raw = theirs.raw(e).get().?;
    try testing.expectEqual(7, raw.n);
    try testing.expectEqualSlices(Spot, there, raw.spots.items().slice());
    try testing.expectEqual(5, now.spots.items().len);

    // A panel has all of it, its own after it's gone from the scene
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = @import("../collections/list.zig");
    const shown = (try t.scene.shownNow(arena.allocator(), &.{e}, "Example.Trail")).?;
    defer if (shown.checked) |c| c.unref();
    there = spots[0..0];
    for (0..8) |_| {
        _ = t.now(Trail, theirs, e);
        t.scene.tick();
    }
    const in = try shown.value.field(1);
    try testing.expectEqual(5, list.lenOf(in).?);
    try testing.expectEqual(2, try (try list.elementOf(in, 4).?.field(1)).decimal());
    try testing.expect(list.elementOf(in, 5) == null);
}

/// The game's layout, with unknown data between the fields.
const Groups = extern struct {
    before: u32 = 77,
    groups: [2]extern struct { rate: f32 = 1, secret: u32 = 5, step: f32 = 0 } = @splat(.{}),
    count: i32 = 3,

    var one: Groups = undefined;
    var at: ?*Groups = null;
};

test "a component that's at a place is read and written there with no map" {
    const saved = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved;
    const a = testing.allocator;
    const text = try std.fmt.allocPrint(a,
        \\namespace Example;
        \\use Wraith;
        \\struct Group {{ [Offset(0)] rate: f32, [Offset(8)] step: f32 }}
        \\[Component(live), At("[0x{x}]")] struct Groups {{ [Offset(4)] groups: [2]Group, count: i32 }}
    , .{@intFromPtr(&Groups.at)});
    defer a.free(text);
    Groups.one = .{};
    Groups.at = null;
    var t: Test = undefined;
    try t.initWith(.{ text, text });
    defer t.deinit();
    const groups = t.components(Groups, 0, "Example.Groups");
    try groups.add(game, .{}).check();

    // Not there yet
    try testing.expect(groups.raw(game).get() == null);
    try testing.expectError(error.Failed, groups.setRaw(game, .{}).check());
    Groups.at = &Groups.one;
    _ = t.now(Groups, groups, game);
    t.scene.tick();
    const values = (try t.view().components(game).get()).slice()[0].values.slice();
    const names = [_][]const u8{ "groups[0].rate", "groups[0].step", "groups[1].rate", "groups[1].step", "count" };
    try testing.expectEqual(names.len, values.len);
    for (names, values) |name, v| try testing.expectEqualStrings(name, v.name.slice());
    try testing.expectEqualStrings("Groups 1 Rate", values[2].label.slice());
    try testing.expectEqual(3, t.now(Groups, groups, game).?.count);

    // Only writes what changed, the rest stays the game's
    try t.all(1).set(game, .from("Example.Groups"), .from("groups[1].rate"), .of(.{ .number = 0.5 })).check();
    Groups.one.groups[1].secret = 9;
    t.scene.ticking();
    try testing.expectEqual(0.5, Groups.one.groups[1].rate);
    try testing.expectEqual(1, Groups.one.groups[0].rate);
    try testing.expectEqual(9, Groups.one.groups[1].secret);
    try testing.expectEqual(77, Groups.one.before);

    try groups.add(game, .{ .readOnly = true }).check();
    try testing.expectError(error.ReadOnly, groups.set(game, .{}).check());
    try groups.remove(game).check();
    try testing.expect(groups.raw(game).get() == null);
}

test "what's live stays there for who reads it slower than the game updates" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    t.scene.beat_ns = std.math.maxInt(u64);
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = try b.add(&body);
    t.scene.tick();
    try testing.expect(t.now(Health, b.health, e) == null);
    for (0..3) |n| {
        body.health = @intCast(n);
        for (0..4) |_| t.scene.tick();
        try testing.expectEqual(body.health, t.now(Health, b.health, e).?.now);
        try testing.expectEqual(1, (try t.held.components(e).get()).len);
    }
}

test "those with a component are found, whatever it is, without reading what's live" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var body: Body = .{ .health = 10 };
    var actor: Actor = .{ .id = 1 };
    var all: Bodies = undefined;
    all.start(&t);
    const one = try all.add(&body);
    const other = t.all(0).addEntity(handleOf(&actor));
    try t.components(Marked, 0, "Example.Marked").set(other, .{}).check();
    t.scene.tick();
    const v = t.view();
    try testing.expectEqualSlices(W.EntityId, &.{one}, v.having(.from("Example.Health")).slice());
    try testing.expectEqualSlices(W.EntityId, &.{other}, v.having(.from("Example.Marked")).slice());
    try testing.expectEqual(0, v.having(.from("Example.Missing")).len);
    var seen: usize = 0;
    for (v.types().slice()) |x| {
        if (std.mem.eql(u8, x.name.slice(), "Example.Health")) {
            try testing.expectEqualStrings("heart", x.icon.slice());
            try testing.expect(x.filters and x.hidden and x.entities == 1);
            seen += 1;
        }
        if (std.mem.eql(u8, x.name.slice(), "Example.Marked")) {
            try testing.expect(x.icon.len == 0 and !x.filters and !x.hidden and x.entities == 1);
            seen += 1;
        }
    }
    try testing.expectEqual(2, seen);
    t.scene.tick();
    try testing.expectEqual(0, all.asked);
}

test "what's live is a frame used again once no view could read it, so nothing's allocated once warm" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const health = t.components(Health, 1, "Example.Health");
    var b: Bodies = undefined;
    b.start(&t);
    var bodies: [8]Body = @splat(.{ .health = 0 });
    var all: [8]W.EntityId = undefined;
    for (&bodies, &all) |*x, *e| e.* = try b.add(x);
    const kind = try t.scene.kindNamed("Example.Health");

    // Read from the first update after it's used, and a view keeps its values
    const v = t.all(1).view();
    try testing.expect(health.read(v, all[0]) == null);
    t.scene.tick();
    const read = health.read(v, all[0]).?;
    for (1..4) |n| {
        bodies[0].health = @intCast(n);
        t.scene.tick();
        _ = health.read(v, all[0]);
    }
    try testing.expectEqual(0, read.now);
    try testing.expectEqual(3, kind.live.waiting().count);

    // After it's dropped, its frames are reused
    v.drop();
    const w = t.all(1).view();
    defer w.drop();
    _ = health.read(w, all[0]);
    t.scene.tick();
    try testing.expectEqual(1, kind.live.waiting().count);
    try testing.expectEqual(3, health.read(w, all[0]).?.now);
    const frames = kind.live.spare.items.len + kind.live.retired.items.len;
    for (0..3) |_| {
        t.scene.tick();
        _ = health.read(w, all[0]);
    }
    try testing.expectEqual(frames, kind.live.spare.items.len + kind.live.retired.items.len);

    // Nothing's touched once nothing reads it
    for (0..2) |_| t.scene.tick();
    try testing.expect(kind.live.current.raw == null);
}

test "more than fit in one chunk can all go at once" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = undefined;
    b.start(&t);
    var bodies: [600]Body = @splat(.{ .health = 1 });
    for (&bodies) |*x| _ = try b.add(x);
    const rows = t.query(Hurt, 1, "Example.Hurt").open(.frame);
    defer rows.drop();
    for (0..2) |_| t.scene.tick();
    const kind = try t.scene.kindNamed("Example.Health");
    try testing.expectEqual(600, kind.live.count());
    for (&bodies) |*x| b.scene.removeEntity(handleOf(x));
    try testing.expectEqual(0, kind.live.count());
    for (&bodies) |*x| _ = try b.add(x);
    for (0..2) |_| t.scene.tick();
    try testing.expectEqual(600, kind.live.count());
    try testing.expectEqual(600, rows.all().slice().len);
}

test "a query has every entity with what it asks for, read after each update, in one call" {
    const saved = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved;
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = undefined;
    b.start(&t);
    var bodies: [3]Body = .{ .{ .health = 5 }, .{ .health = 6 }, .{ .health = 7 } };
    var all: [3]W.EntityId = undefined;
    for (&bodies, &all) |*x, *e| e.* = try b.add(x);
    try t.components(Marked, 1, "Example.Marked").set(all[1], .{}).check();

    const rows = t.query(Hurt, 1, "Example.Hurt").open(.frame);
    try testing.expect(rows.table != null);
    try testing.expectEqual(0, rows.all().slice().len);
    // Live values are requested when the query opens, and arrive with the next update
    for (0..2) |_| t.scene.tick();
    const first = rows.changes();
    var seen = rows.all().slice();
    try testing.expectEqual(3, seen.len);
    for (seen) |row| {
        const i = std.mem.findScalar(W.EntityId, &all, row.entity).?;
        try testing.expectEqual(bodies[i].health, row.health.now);
        try testing.expectEqual(i == 1, row.mark.get() != null);
    }

    // Updated as they change, without removed ones
    bodies[0].health = 1;
    b.scene.removeEntity(handleOf(&bodies[2]));
    t.scene.tick();
    try testing.expect(rows.changes() != first);
    seen = rows.all().slice();
    try testing.expectEqual(2, seen.len);
    for (seen) |row| if (row.entity == all[0]) try testing.expectEqual(1, row.health.now);

    // Nothing's read for it once it's dropped
    rows.drop();
    try testing.expectEqual(0, (try t.scene.kindNamed("Example.Health")).queried);

    try testing.expect(t.query(Saying, 1, "Example.Talking").open(.frame).table == null);
    try testing.expectEqualStrings("can't get Example.Talking: Example.Saying has text or lists, which queries don't support yet", t.h.log.at(t.h.log.entries.len - 1).?.message);
}

test "a game's handles can be numbers or names" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const s = t.all(0);
    const one = s.addEntity(.of(.{ .number = 2 }));
    const next = s.addEntity(.of(.{ .number = 3 }));
    try testing.expect(one != next);
    try testing.expectEqual(3, s.fromId(next).get().?.get().?.number);
    try testing.expectEqual(next, t.all(1).fromHandle(.of(.{ .number = 3 })));

    // It exists until both plugins that added it remove it
    try testing.expectEqual(one, t.all(1).addEntity(.of(.{ .number = 2 })));
    s.removeEntity(.of(.{ .number = 2 }));
    try testing.expectEqual(2, s.fromId(one).get().?.get().?.number);
    t.unload(1);
    try testing.expect(s.fromId(one).get() == null);

    // Found by its message, wherever that is
    var text = "town".*;
    const town = s.addEntity(.of(.{ .text = .from(&text) }));
    text = "cave".*;
    try testing.expectEqual(town, s.fromHandle(.of(.{ .text = .from("town") })));
    try testing.expectEqualStrings("town", s.fromId(town).get().?.get().?.text.slice());
    try testing.expect(s.addEntity(.of(.{ .text = .from(&text) })) != town);
}

/// A game object with a position the plugin reads and writes.
const Placed = struct {
    scene: W.Scene,
    places: W.Components(W.Transform),

    fn start(p: *Placed, t: *Test) void {
        p.* = .{ .scene = t.all(0), .places = t.components(W.Transform, 0, "Wraith.Transform") };
        _ = p.places.map(.init(p, read), .init(p, write), .none);
    }

    fn read(p: *Placed, entity: W.EntityId, into: *W.Transform) bool {
        into.* = (at(W.Transform, p.scene, entity) orelse return false).*;
        return true;
    }

    fn write(p: *Placed, entity: W.EntityId, to: W.Transform) !void {
        (at(W.Transform, p.scene, entity) orelse return error.NotFound).* = to;
    }
};

test "what's pointed at is the nearest ahead that has what's asked for" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var p: Placed = undefined;
    p.start(&t);
    var places = [_]W.Transform{ .{ .position = .init(0, 0, 5) }, .{ .position = .init(0, 0, 9) }, .{ .position = .init(3, 0, 4) } };
    var all: [places.len]W.EntityId = undefined;
    for (&places, &all) |*x, *e| {
        e.* = p.scene.addEntity(handleOf(x));
        try p.places.add(e.*, .{}).check();
    }
    try t.components(Marked, 1, "Example.Marked").set(all[1], .{}).check();
    const ray: W.Ray = .{ .from = .init(0, 0, 0), .direction = .init(0, 0, 1) };
    const any: skry.ConstSlice(skry.String) = .empty;
    const marked: []const skry.String = &.{.from("Example.Marked")};
    {
        // They're asked for, and there from the update after
        const v = t.view();
        try testing.expect(v.hit(ray, any).get() == null);
    }
    t.scene.tick();
    const v = t.view();
    try testing.expectEqual(all[0], v.hit(ray, any).get().?);
    try testing.expectEqual(all[1], v.hit(ray, .from(marked)).get().?);
    try testing.expect(v.hit(.{ .from = .init(0, 0, 0), .direction = .init(0, 1, 0) }, any).get() == null);
}

test "a move's undone exactly, or by as much if the game's moved it since, and only what it changed" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var p: Placed = undefined;
    p.start(&t);
    const h = &t.plugins[1].history;
    const places = t.components(W.Transform, 1, "Wraith.Transform");
    var body: W.Transform = .{ .position = .{ .x = 0.1, .y = 2, .z = 3 } };
    const first = body;
    const e = p.scene.addEntity(handleOf(&body));
    try p.places.add(e, .{}).check();
    _ = t.now(W.Transform, places, e);
    t.scene.tick();

    // A drag, which the game's walked on through
    for ([_]f64{ 1.7, 4.3, 10.1 }) |x| {
        var to = t.now(W.Transform, places, e).?;
        to.position.x = x;
        try places.set(e, to).check();
        t.scene.ticking();
        try testing.expectEqual(x, body.position.x);
        body.position.z += 1;
        t.scene.tick();
    }
    h.step(.from("Move"));
    try testing.expectEqual(6, body.position.z);
    h.undo();
    h.redo();
    h.undo();
    t.scene.ticking();
    try testing.expectEqual(0.1, body.position.x);
    try testing.expectEqual(6, body.position.z);
    t.scene.tick();

    // Where the game's put it since counts
    h.redo();
    t.scene.ticking();
    t.scene.tick();
    try testing.expectEqual(10.1, body.position.x);
    body.position.x += 5;
    t.scene.tick();
    h.undo();
    t.scene.ticking();
    try testing.expectApproxEqAbs(5.1, body.position.x, 1e-5);
    try testing.expectEqual(6, body.position.z);
    t.scene.tick();

    // Redoes the same rotation, whichever way it faces by then
    const math = @import("lib_math");
    const quarter: math.Quatd = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 1);
    _ = t.now(W.Transform, places, e);
    t.scene.tick();
    var to = t.now(W.Transform, places, e).?;
    to.rotation = quarter;
    try places.set(e, to).check();
    h.step(.from("Turn"));
    t.scene.ticking();
    const over: math.Quatd = .fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, 0.5);
    body.rotation = quarter.mul(over);
    t.scene.tick();
    h.undo();
    t.scene.ticking();
    try testing.expectApproxEqAbs(1, @abs(body.rotation.dot(over)), 1e-5);
    t.scene.tick();

    // A removed entity leaves nothing to undo
    _ = t.now(W.Transform, places, e);
    t.scene.tick();
    to = t.now(W.Transform, places, e).?;
    to.position = first.position;
    try places.set(e, to).check();
    h.step(.from("Back"));
    try testing.expectEqualStrings("Back", h.undoes().slice());
    const turned = h.steps().slice()[0].changes.slice()[0];
    try testing.expectEqualStrings("Wraith.Transform", turned.kind.slice());
    try testing.expectEqual(e, turned.entity.get().?);
    p.scene.removeEntity(handleOf(&body));
    try testing.expect(h.undoes().optional() == null);
    h.undo();
}

test "what's changed of one is of others with it: dragged by as much, and typed to the same" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 50 };
    var other: Body = .{ .health = 20 };
    const both = [_]W.EntityId{ try b.add(&other), try b.add(&body) };
    const by = &t.plugins[0].history.pending;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try t.scene.shownNow(a, &both, "Example.Health");
    t.scene.tick();
    for ([_]bool{ true, false }, [_][2]@TypeOf(body.health){ .{ 80, 50 }, .{ 80, 80 } }) |dragged, ends| {
        const now = (try t.scene.shownNow(a, &both, "Example.Health")).?;
        defer if (now.checked) |c| c.unref();
        try testing.expectEqual(1, now.others.len);
        const to = try @import("skry_dyn").fill.make(a, now.value.unit, now.value.variant, now.value.type);
        const field = try to.field(0);
        try field.setInt(80);
        // Typed, it's from one it wasn't
        if (!dragged) {
            try b.health.set(both[1], .{ .now = 70 }).check();
            t.scene.ticking();
            t.scene.tick();
        }
        try t.scene.alter(&both, "Example.Health", &.{ .label = "Now", .of = .of(now.value), .path = &.{0}, .to = .{ .value = field }, .dragged = dragged }, by);
        t.scene.ticking();
        t.scene.tick();
        try testing.expectEqual(ends, .{ body.health, other.health });
    }
}

test "a part's the same each time it's added, till all who did have removed it or its entity's gone" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = t.all(0);
    const q = t.all(1);
    var bodies: [2]Body = @splat(.{ .health = 1 });
    const one = p.addEntity(handleOf(&bodies[0]));
    const two = p.addEntity(handleOf(&bodies[1]));
    const mine = t.components(Health, 0, "Example.Health");
    const theirs = t.components(Health, 1, "Example.Health");
    const joint: W.GameHandle = .of(.{ .number = 5 });
    const arm = mine.addPart(one, joint);
    try testing.expectEqual(arm, mine.addPart(one, joint));
    try testing.expectEqual(arm, theirs.addPart(one, joint));
    try testing.expect(arm != mine.addPart(two, joint));
    try testing.expect(arm != mine.addPart(one, .of(.{ .text = .from("arm") })));
    const is = p.part(arm).get().?;
    try testing.expectEqual(one, is.entity);
    try testing.expectEqualStrings("Example.Health", is.component.slice());
    try testing.expectEqual(5, is.handle.get().?.number);

    p.removePart(arm);
    p.removePart(arm);
    try testing.expect(p.part(arm).get() != null);
    q.removePart(arm);
    try testing.expect(p.part(arm).get() == null);
    const again = mine.addPart(one, joint);
    try testing.expect(again != arm);
    p.removeEntity(handleOf(&bodies[0]));
    try testing.expect(p.part(again).get() == null);
}

test "a picker has what's picked in order, each once, without what's gone, and tells who watches it" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = t.all(0);
    var bodies: [2]Body = @splat(.{ .health = 1 });
    const one = p.addEntity(handleOf(&bodies[0]));
    const two = p.addEntity(handleOf(&bodies[1]));
    const picker = p.picker();
    defer picker.drop();
    const Watching = struct {
        n: u32 = 0,

        fn hear(x: *@This()) void {
            x.n += 1;
        }
    };
    var heard: Watching = .{};
    const watch = picker.changed(.init(&heard, Watching.hear));
    const arm: W.Pick = .{ .entity = one, .part = .from(t.components(Health, 0, "Example.Health").addPart(one, .of(.{ .number = 5 }))) };
    picker.set(.from(&[_]W.Pick{ .{ .entity = one }, .{ .entity = two }, .{ .entity = one } }));
    picker.toggle(arm);
    try testing.expectEqual(3, picker.all().len);
    try testing.expectEqual(arm.part.get().?, picker.all().slice()[2].part.get().?);
    picker.toggle(.{ .entity = one });
    try testing.expectEqual(two, picker.all().slice()[0].entity);
    try testing.expectEqual(3, heard.n);
    const revision = picker.revision();
    picker.set(.from(&[_]W.Pick{ .{ .entity = two }, arm }));
    try testing.expectEqual(revision, picker.revision());
    watch.drop();
    p.removeEntity(handleOf(&bodies[1]));
    try testing.expectEqual(1, picker.all().len);
    picker.set(.empty);
    try testing.expectEqual(0, picker.all().len);
    try testing.expectEqual(3, heard.n);
}

test "details have each section that's for any of what's picked, with only those, in order, till its plugin unloads" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = t.all(0);
    var bodies: [2]Body = @splat(.{ .health = 1 });
    const one = p.addEntity(handleOf(&bodies[0]));
    const two = p.addEntity(handleOf(&bodies[1]));
    const health = t.components(Health, 0, "Example.Health");
    const arm: W.Pick = .{ .entity = one, .part = .from(health.addPart(one, .of(.{ .number = 5 }))) };
    try t.components(Marked, 0, "Example.Marked").set(one, .{}).check();
    try t.components(Marked, 0, "Example.Marked").set(two, .{}).check();
    try t.components(Pace, 0, "Example.Pace").set(two, .{}).check();

    const Section = struct {
        count: usize = 0,
        last: ?W.EntityId = null,
        clicks: u32 = 0,

        fn draw(x: *@This(), ui: Ui.View, picks: skry.ConstSlice(W.Pick)) void {
            x.count = picks.len;
            x.last = picks.slice()[picks.len - 1].entity;
            ui.button(.from("Do it"), .init(x, click));
        }

        fn click(x: *@This()) void {
            x.clicks += 1;
        }
    };
    const Shower = struct {
        of: W.Details,
        picks: []const W.Pick,

        fn build(x: *@This(), ui: Ui.View) void {
            x.of.show(ui, .from(x.picks));
        }
    };
    var shows: PluginDetails = .{ .things = &t.h.plugins[0].things, .scene = &t.plugins[0].scene };
    defer shows.deinit();
    var adds: PluginDetails = .{ .things = &t.h.plugins[1].things, .scene = &t.plugins[1].scene };
    defer adds.deinit();
    const mine = shows.named("studio");
    const theirs = adds.named("studio");
    var late: Section = .{};
    var early: Section = .{};
    var other: Section = .{};
    var parts: Section = .{};
    _ = theirs.add(.{ .component = .from("Example.Marked"), .title = .from("Late"), .order = 5 }, .init(&late, Section.draw));
    const first = theirs.add(.{ .component = .from("Example.Marked"), .without = .from("Example.Pace"), .title = .from("Early") }, .init(&early, Section.draw));
    _ = theirs.add(.{ .component = .from("Example.Health"), .title = .from("Parts"), .order = 9 }, .init(&parts, Section.draw));
    _ = adds.named("another").add(.{ .component = .from("Example.Marked"), .title = .from("Other") }, .init(&other, Section.draw));

    var shower: Shower = .{ .of = mine, .picks = &.{ .{ .entity = one }, .{ .entity = two } } };
    const panel = try kit.Panel.create(.{ .a = testing.allocator, .build = .init(&shower, Shower.build), .wake = .{ .ctx = &shower, .func = struct {
        fn woken(_: *anyopaque) void {}
    }.woken } });
    defer panel.destroy();
    panel.run();
    const sections = &panel.tree.?.root;
    try testing.expectEqualStrings("Early", sections.first.?.what.section);
    try testing.expectEqualStrings("Late", sections.first.?.next.?.what.section);
    try testing.expectEqual(null, sections.first.?.next.?.next);
    try testing.expectEqual(1, early.count);
    try testing.expectEqual(one, early.last);
    try testing.expectEqual(2, late.count);
    try testing.expectEqual(two, late.last);
    try testing.expectEqualStrings("1 of 2", sections.first.?.corner.?.first.?.what.text);
    try testing.expectEqual(0, other.count);

    const was = mine.generation(.from(shower.picks));
    try testing.expectEqual(was, mine.generation(.from(shower.picks)));
    first.changed();
    const now = mine.generation(.from(shower.picks));
    try testing.expect(now != was);
    // A bone's only the sections' that are for its component
    shower.picks = &.{arm};
    try testing.expect(mine.generation(.from(shower.picks)) != now);
    panel.changed();
    panel.run();
    const again = &panel.tree.?.root;
    try testing.expectEqualStrings("Parts", again.first.?.what.section);
    try testing.expectEqual(1, parts.count);
    try testing.expect(mine.generation(.from(shower.picks)) != mine.generation(.empty));

    // What it gave isn't called once it's gone, though it's still in the panel
    const button = again.first.?.first.?.id;
    const click = struct {
        fn click(x: *kit.Panel, id: u64) void {
            x.lock.lock();
            _ = x.say(id, .clicked, false);
            x.lock.unlock();
            x.run();
        }
    }.click;
    click(panel, button);
    try testing.expectEqual(1, parts.clicks);
    t.unload(1);
    click(panel, button);
    try testing.expectEqual(1, parts.clicks);
    try testing.expectEqual(mine.generation(.empty), mine.generation(.from(shower.picks)));
}

test "the game's is put back to what it'd be with nothing changed of it, once something is" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 50 };
    const e = try b.add(&body);
    const by = &t.plugins[0].history.pending;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Values = @import("../drawers/Values.zig");
    const Put = struct {
        fn back(x: *Test, in: std.mem.Allocator, entity: W.EntityId, pending: *History.Pending) !void {
            const now = (try x.scene.shownNow(in, &.{entity}, "Example.Health")).?;
            defer if (now.checked) |c| c.unref();
            try x.scene.alter(&.{entity}, "Example.Health", &.{ .label = "Now", .of = .of(now.value), .path = &.{0}, .to = .{ .back = try now.start.?.field(0) } }, pending);
        }

        /// What it can be put back to.
        fn start(x: *Test, in: std.mem.Allocator, entity: W.EntityId) !?i128 {
            const now: Values.Now = (try x.scene.shownNow(in, &.{entity}, "Example.Health")).?;
            defer if (now.checked) |c| c.unref();
            return try (try (now.start orelse return null).field(0)).int();
        }
    };
    _ = try t.scene.shownNow(a, &.{e}, "Example.Health");
    t.scene.tick();
    try testing.expectEqual(null, try Put.start(&t, a, e));
    try b.health.set(e, .{ .now = 80 }).check();
    try testing.expectEqual(50, try Put.start(&t, a, e));
    t.scene.ticking();
    body.health -= 10;
    t.scene.tick();
    try testing.expectEqual(40, try Put.start(&t, a, e));
    t.plugins[0].history.step(.from("Heal"));
    body.health -= 5;
    t.scene.tick();
    try Put.back(&t, a, e, by);
    t.scene.ticking();
    t.scene.tick();
    try testing.expectEqual(35, body.health);
    try testing.expectEqual(null, try Put.start(&t, a, e));

    // Which is a step too
    t.plugins[0].history.step(.from("Back"));
    t.plugins[0].history.undo();
    t.scene.ticking();
    t.scene.tick();
    try testing.expectEqual(65, body.health);
    try testing.expectEqual(35, try Put.start(&t, a, e));
    t.plugins[0].history.undo();
    t.scene.ticking();
    t.scene.tick();
    try testing.expectEqual(35, body.health);
    try testing.expectEqual(null, try Put.start(&t, a, e));
}

test "a component that's added and taken away again is undone as that" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const h = &t.plugins[0].history;
    const hud = t.components(W.HideHud, 1, "Wraith.HideHud");
    const name: skry.String = .from("Wraith.HideHud");
    try t.all(0).add(game, name).check();
    h.step(.from("Add Hide HUD"));
    try t.all(0).remove(game, name).check();
    h.step(.from("Remove Hide HUD"));
    const steps = h.steps().slice();
    try testing.expect(!steps[0].changes.slice()[0].has and !steps[1].changes.slice()[0].had);
    for ([_]bool{ true, false }) |there| {
        h.undo();
        try testing.expectEqual(there, t.now(W.HideHud, hud, game) != null);
    }
    for ([_]bool{ true, false }) |there| {
        h.redo();
        try testing.expectEqual(there, t.now(W.HideHud, hud, game) != null);
    }

    // Both at once come to nothing
    try t.all(0).add(game, name).check();
    try t.all(0).remove(game, name).check();
    h.step(.from("Nothing"));
    try testing.expectEqualStrings("Remove Hide HUD", h.undoes().slice());
}

const Slot = extern struct { bag: skry.String, n: i32 };
const Item = extern struct { name: skry.String, count: i32 };

const Bag = extern struct { items: skry.ConstSlice(Item), raw: skry.ConstSlice(u8), best: skry.Opt(Item) };

test "a step is gone to, back or on, and says what it made different" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const h = &t.plugins[0].history;
    const bags = skry.cast(W.Changes(Slot, Bag), h.changes(t.idOf(0, "Example.Slot"), t.idOf(0, "Example.Bag")));
    var heard: Heard = .{};
    const handling = bags.handle(.init(&heard, struct {
        fn set(x: *Heard, _: Slot, _: skry.Opt(Bag), to: skry.Opt(Bag)) void {
            x.add("{d} ", .{to.get().?.items.len});
        }
    }.set));
    defer handling.drop();
    const all = [_]Item{ .{ .name = .from("a"), .count = 1 }, .{ .name = .from("b"), .count = 2 }, .{ .name = .from("c"), .count = 3 } };
    const of: Slot = .{ .bag = .from("x"), .n = 1 };
    var ids: [3]u64 = undefined;
    for (&ids, 0..) |*id, n| {
        const was: Bag = .{ .items = .from(all[0..n]), .raw = .from(&[_]u8{ 1, 0xAB }), .best = .none };
        bags.changed(of, .from(was), .from(Bag{ .items = .from(all[0 .. n + 1]), .raw = was.raw, .best = .none }));
        h.step(.from("More"));
        id.* = h.steps().slice()[0].id;
    }
    const seen = h.revision();
    h.goTo(ids[0]);
    try heard.is("2 1 ");
    try testing.expect(h.revision() != seen);
    h.goTo(ids[0]);
    h.goTo(ids[2]);
    h.goTo(0);
    try heard.is("2 1 2 3 2 1 0 ");
    h.goTo(99);
    h.goTo(ids[1]);
    try heard.is("2 1 2 3 2 1 0 1 2 ");
    try testing.expect(h.steps().slice()[0].id == ids[1] and h.steps().slice()[2].id == ids[2]);

    // Inserting in the middle doesn't change the items after it
    bags.changed(of, .from(Bag{ .items = .from(all[1..]), .raw = .from(&[_]u8{ 1, 0xAB }), .best = .none }), .from(Bag{ .items = .from(&[_]Item{ all[1], all[0], all[2] }), .raw = .from(&[_]u8{2}), .best = .from(all[2]) }));
    h.step(.from("Put in"));
    try testing.expectEqual(3, h.steps().len);
    const said = h.differences(h.steps().slice()[0].id).slice();
    const Is = struct { []const u8, ?[]const u8, ?[]const u8 };
    const expected = [_]Is{ .{ "items[1].name", null, "a" }, .{ "items[1].count", null, "1" }, .{ "raw", "01 AB", "02" }, .{ "best.name", null, "c" }, .{ "best.count", null, "3" } };
    try testing.expectEqual(expected.len, said.len);
    for (expected, said) |x, is| {
        try testing.expectEqualStrings(x[0], is.field.slice());
        for ([_]?[]const u8{ x[1], x[2] }, [_]?[]const u8{ is.before.optional(), is.after.optional() }) |one, other| {
            try testing.expectEqual(one == null, other == null);
            if (one) |text| try testing.expectEqualStrings(text, other.?);
        }
    }
    try testing.expectEqual(0, h.differences(ids[2]).len);
}

test "a plugin's own changes are undone as it says, in order with the rest, till it stops" {
    const saved = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved;
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const h = &t.plugins[0].history;
    const Has = struct {
        fn changes(x: *Test, comptime Of: type, comptime V: type, of: []const u8, v: []const u8) W.Changes(Of, V) {
            return skry.cast(W.Changes(Of, V), x.plugins[0].history.changes(x.idOf(0, of), x.idOf(0, v)));
        }
    };
    const items = Has.changes(&t, Slot, Item, "Example.Slot", "Example.Item");
    var heard: Heard = .{};
    const Set = struct {
        fn set(x: *Heard, of: Slot, from: skry.Opt(Item), to: skry.Opt(Item)) void {
            x.add("{s}{d}:{d}>{d} ", .{ of.bag.slice(), of.n, if (from.get()) |i| i.count else 0, if (to.get()) |i| i.count else 0 });
        }
    };
    const one: Slot = .{ .bag = .from("a"), .n = 1 };
    const two: Slot = .{ .bag = .from("a"), .n = 2 };

    // With nothing to undo it
    items.changed(one, .none, .from(Item{ .name = .from("x"), .count = 1 }));
    h.step(.from("Nothing"));
    try testing.expect(h.undoes().optional() == null);
    const handling = items.handle(.init(&heard, Set.set));
    try testing.expect(items.handle(.init(&heard, Set.set)).table == null);

    // Repeating the same change is one step, and scene changes are included
    items.changed(one, .none, .from(Item{ .name = .from("x"), .count = 1 }));
    items.changed(one, .from(Item{ .name = .from("x"), .count = 1 }), .from(Item{ .name = .from("x"), .count = 5 }));
    items.changed(two, .from(Item{ .name = .from("y"), .count = 2 }), .none);
    try t.all(0).add(game, .from("Wraith.HideHud")).check();
    h.step(.from("Pick up"));
    const step = h.steps().slice()[0];
    try testing.expectEqual(3, step.changes.len);
    try testing.expectEqualStrings("Example.Slot", step.changes.slice()[0].kind.slice());
    try testing.expectEqualStrings("{\"bag\":\"a\",\"n\":1}", step.changes.slice()[0].of.slice());
    h.undo();
    try heard.is("a2:0>2 a1:5>0 ");
    try testing.expectEqualStrings("Pick up", h.redoes().slice());
    h.redo();
    try heard.is("a2:0>2 a1:5>0 a1:0>5 a2:2>0 ");

    // Typed letters make one step, until something else is done
    const Went = struct {
        fn heardIt(x: *Heard, s: W.HistoryStep) void {
            x.add("{s}{s} ", .{ s.title.slice(), if (s.isUndone) "-" else "+" });
        }
    };
    var went: Heard = .{};
    const watching = t.plugins[1].history.moved(.init(&went, Went.heardIt));
    const typed = [_]Item{ .{ .name = .empty, .count = 10 }, .{ .name = .empty, .count = 11 }, .{ .name = .empty, .count = 12 }, .{ .name = .empty, .count = 13 } };
    const count = h.steps().len;
    for (typed[0..3], typed[1..], 0..) |was, now, i| {
        items.changed(one, .from(was), .from(now));
        if (i < 2) h.join(.from("Type")) else h.step(.from("Type"));
    }
    try testing.expectEqual(count + 2, h.steps().len);
    h.undo();
    h.undo();
    try heard.is("a2:0>2 a1:5>0 a1:0>5 a2:2>0 a1:13>12 a1:12>10 ");
    try went.is("Type- Type- ");
    items.changed(one, .from(typed[0]), .from(typed[1]));
    h.join(.from("Type"));
    items.changed(one, .from(typed[1]), .from(typed[0]));
    h.join(.from("Type"));
    try testing.expectEqual(count, h.steps().len);
    watching.drop();

    // Scene changes still work after the other kind is removed
    handling.drop();
    try testing.expectEqual(1, h.steps().slice()[0].changes.len);
    h.undo();
    try heard.is("a2:0>2 a1:5>0 a1:0>5 a2:2>0 a1:13>12 a1:12>10 ");
    try went.is("Type- Type- ");
    _ = items.handle(.init(&heard, Set.set));
    items.changed(one, .none, .from(Item{ .name = .from("x"), .count = 1 }));
    h.step(.from("Last"));

    const Pointer = extern struct { at: ?*anyopaque };
    const none = Has.changes(&t, Slot, Pointer, "Example.Slot", "Example.Pointer");
    try testing.expect(none.handle(.none).table == null);
    try testing.expectEqualStrings("can't get Example.Slot with Example.Pointer: it contains a pointer, function or object, which can't be copied", t.h.log.at(t.h.log.entries.len - 1).?.message);
    t.unload(0);
    try testing.expect(t.plugins[1].history.undoes().optional() == null);
}

/// Hears what a watch says, as + and - with the entity.
const Ear = struct {
    heard: Heard = .{},

    fn added(e: *Ear, entity: W.EntityId) void {
        e.heard.add("+{d}", .{@backingInt(entity)});
    }

    fn removed(e: *Ear, entity: W.EntityId) void {
        e.heard.add("-{d}", .{@backingInt(entity)});
    }
};

test "a watch hears entities and components come and go, in order, till it's dropped" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var entities: Ear = .{};
    var healths: Ear = .{};
    const watching = t.all(0).watch(.from(""), .init(&entities, Ear.added), .init(&entities, Ear.removed));
    _ = t.all(1).watch(.from("Example.Health"), .init(&healths, Ear.added), .init(&healths, Ear.removed));
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const n = @backingInt(try b.add(&body));
    var buffer: [64]u8 = undefined;
    try entities.heard.is(try std.fmt.bufPrint(&buffer, "+{d}", .{n}));
    try healths.heard.is(try std.fmt.bufPrint(&buffer, "+{d}", .{n}));
    b.scene.removeEntity(handleOf(&body));
    try entities.heard.is(try std.fmt.bufPrint(&buffer, "+{d}-{d}", .{ n, n }));
    try healths.heard.is(try std.fmt.bufPrint(&buffer, "+{d}-{d}", .{ n, n }));
    watching.drop();
    var other: Body = .{ .health = 1 };
    const m = @backingInt(try b.add(&other));
    try healths.heard.is(try std.fmt.bufPrint(&buffer, "+{d}-{d}+{d}", .{ n, n, m }));
    try entities.heard.is(try std.fmt.bufPrint(&buffer, "+{d}-{d}", .{ n, n }));
}

test "what made units have of the API is the API's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var api: Api = try .init(testing.allocator);
    defer api.deinit();
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const made = try lang.check(arena.allocator(), &.{.{ .path = "wraith.skry", .source = Made.api }}, .{}, &diagnostics);
    for ([_][]const u8{ "Wraith.ComponentKind", "Wraith.Component" }) |name|
        try testing.expectEqual(api.unit.decl(api.unit.find(name).?).hash, made.decl(made.find(name).?).hash);
}

test "a component made from a type in Types is read like any live one" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var types: Types = undefined;
    try types.init(testing.allocator, &t.h.fibers, &t.names, &t.api);
    defer types.deinit();
    t.plugins[0].scene.types = &types;
    const scene = t.all(0);
    var place: W.Transform = .{ .position = .{ .x = 1, .y = 2, .z = 3 }, .rotation = .{ .x = 0, .y = 0, .z = 0, .w = 1 } };
    const Reading = struct {
        fn read(from: *W.Transform, _: W.EntityId, into: *anyopaque) bool {
            @as(*W.Transform, @ptrCast(@alignCast(into))).* = from.*;
            return true;
        }
    };
    try testing.expectError(error.NotFound, scene.make(.from("Example.Missing"), .from("wraith"), .from("Wraith.NoSuchType"), .init(&place, Reading.read), .none).get());
    try testing.expectError(error.Invalid, scene.make(.from("Example.not a name"), .from("wraith"), .from("Wraith.Transform"), .init(&place, Reading.read), .none).get());
    const made = try scene.make(.from("Example.Placed"), .from("wraith"), .from("Wraith.Transform"), .init(&place, Reading.read), .none).get();
    const e = scene.addEntity(handleOf(&place));
    try made.add(e).check();
    // Read from the update after it's wanted
    _ = try t.view().components(e).get();
    t.scene.tick();
    const infos = (try t.view().components(e).get()).slice();
    try testing.expectEqualStrings("Example.Placed", infos[0].name.slice());
    for (infos[0].values.slice()) |v| if (std.mem.eql(u8, v.name.slice(), "position.y")) try testing.expectEqual(2, v.value.get().?.number);
    try testing.expect(for (infos[0].values.slice()) |v| {
        if (std.mem.eql(u8, v.name.slice(), "rotation.w")) break v.value.get().?.number == 1;
    } else false);
    made.drop();
    try testing.expectEqual(0, (try t.view().components(e).get()).slice().len);
    scene.removeEntity(handleOf(&place));
}

/// Boxes around each actor's id, a metre wide, and a model marked for its children's.
const Boxes = struct {
    reader: Reader,
    bounds: W.Components(W.Bounds),
    marks: W.Components(W.BoundsFromChildren),
    model: ?*const Actor = null,

    fn start(b: *Boxes, t: *Test) void {
        b.reader.start(t);
        b.bounds = t.components(W.Bounds, 0, "Wraith.Bounds");
        b.marks = t.components(W.BoundsFromChildren, 0, "Wraith.BoundsFromChildren");
        _ = b.bounds.map(.init(b, box), .none, .none);
        _ = b.marks.map(.init(b, marked), .none, .none);
    }

    fn box(b: *Boxes, entity: W.EntityId, into: *W.Bounds) bool {
        const actor = at(Actor, b.reader.scene, entity) orelse return false;
        if (actor == b.model) return false;
        const x: f32 = @floatFromInt(actor.id);
        into.* = .{ .min = .init(x, 0, 0), .max = .init(x + 1, 1, 1) };
        return true;
    }

    fn marked(b: *Boxes, entity: W.EntityId, _: *W.BoundsFromChildren) bool {
        return at(Actor, b.reader.scene, entity) == b.model;
    }
};

test "one marked for its children's bounds has them all together, as it's read" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var model: Actor = .{ .id = 1 };
    var body: Actor = .{ .id = 2, .over = &model };
    var face: Actor = .{ .id = 5, .over = &body };
    var b: Boxes = undefined;
    b.start(&t);
    b.model = &model;
    var host: BoundsFromChildren = .{};
    host.start(t.all(1));
    defer host.stop();
    const e = try b.reader.add(&model);
    try b.marks.add(e, .{}).check();
    for ([_]*Actor{ &body, &face }) |x| try b.bounds.add(try b.reader.add(x), .{}).check();
    const boxes = t.components(W.Bounds, 1, "Wraith.Bounds");
    // Watches are heard in the host's task, and the model's read wants its children's, which come later
    try expectBounds(&t, boxes, e, .{ .min = .init(2, 0, 0), .max = .init(6, 1, 1) });
    try b.marks.remove(e).check();
    try expectBounds(&t, boxes, e, null);
}

/// Waits until it has these bounds.
fn expectBounds(t: *Test, boxes: W.Components(W.Bounds), entity: W.EntityId, want: ?W.Bounds) !void {
    for (0..1000) |_| {
        if (std.meta.eql(t.now(W.Bounds, boxes, entity), want)) return;
        t.scene.tick();
        os.thread.sleepMs(2);
    }
    try testing.expectEqual(want, t.now(W.Bounds, boxes, entity));
}

/// One clip of 2 seconds, on whatever has the actor.
const Clips = struct {
    reader: Reader,
    clips: W.Components(W.AnimationClips),
    id: W.PartId = @fromBackingInt(0),

    fn start(x: *Clips, t: *Test) void {
        x.reader.start(t);
        x.clips = t.components(W.AnimationClips, 0, "Wraith.AnimationClips");
        _ = x.clips.map(.init(x, read), .none, .none);
    }

    fn read(x: *Clips, _: W.EntityId, into: *W.AnimationClips) bool {
        const one = struct {
            var clip: [1]W.AnimationClip = undefined;
        };
        one.clip = .{.{ .id = x.id, .name = .from("Wave"), .length = 2 }};
        into.clips = .from(&one.clip);
        return true;
    }
};

test "a clip's played seconds loop, stop at its end, and run by the clock it's on" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var dancer: Actor = .{ .id = 1 };
    var x: Clips = undefined;
    x.start(&t);
    const e = try x.reader.add(&dancer);
    x.id = x.clips.addPart(e, handleOf(&dancer));
    try x.clips.add(e, .{}).check();
    t.scene.tick();
    const s = t.all(1);
    try testing.expectEqual(1, s.played(e, .{ .clip = x.id, .at = 3 }));
    try testing.expectEqual(2, s.played(e, .{ .clip = x.id, .at = 3, .loops = false }));
    // Not one of its clips, so it isn't held to a length
    try testing.expectEqual(3, s.played(e, .{ .clip = @fromBackingInt(99), .at = 3 }));
    const ran = s.played(e, .{ .clip = x.id, .loops = false, .rate = 2, .since = .from(t.scene.time.real() - 0.25), .source = .real });
    try testing.expect(ran >= 0.5 and ran < 2);
}
