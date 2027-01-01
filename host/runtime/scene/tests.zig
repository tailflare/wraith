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
const WorkedOutBounds = @import("WorkedOutBounds.zig");
const PluginDetails = @import("PluginDetails.zig");
const ToolDetails = @import("ToolDetails.zig");
const PluginScene = @import("PluginScene.zig");
const Scene = @import("Scene.zig");
const Made = @import("Made.zig");
const Types = @import("../types/Types.zig");
const lang = @import("skry_lang");
const PluginTime = @import("../time/PluginTime.zig").PluginTime;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Mat4d = @import("lib_math").Mat4d;
const Vec3d = @import("lib_math").Vec3d;
const skry = wraith.skry;

const game = W.game_entity;

/// Must match `example_skry`.
const Weather = extern struct { rain: bool = false, wind: f32 = 0.5, name: skry.String = .empty };
const Pace = extern struct { scale: f32 = 1 };
const Mix = extern struct { rate: f64 = 1, stopped: bool = false, n: i32 = 0 };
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
    \\[Component(state)] struct Mix { [Combine(multiply)] rate: f64 = 1, [Combine(any)] stopped: bool, n: i32 }
    \\[Component(state), Listed("Marks"), Order(-2)] struct Marked {}
    \\[Component(cached)] struct Place { name: string }
    \\struct Plain { n: i32 }
    \\[Component(state), Needs(Plain)] struct Lost { n: i32 }
    \\struct Slot { bag: string, n: i32 }
    \\struct Item { name: string, count: i32 }
    \\struct Bag { items: []const Item, raw: []const u8, best: ?Item }
    \\struct Pointer { at: ?*Plain }
    \\struct Joints { first: ?*u32, n: u32 }
    \\[Component(state)] struct Pointing { text: cstring, at: ?*Plain }
    \\[Component(live, filters: true), Icon("heart"), Hidden] struct Health { now: i32, most: i32 = 100 }
    \\[Component(live)] struct Saying { text: string }
    \\struct Hurt { entity: EntityId, health: Health, mark: ?Marked }
    \\struct Talking { saying: Saying }
    \\struct Spot { x: f32, y: f32 }
    \\[Component(live)] struct Trail { n: i32, spots: Collections.List<Spot> }
    \\[Pipeline] struct Skinning { entity: EntityId }
    \\[Phase(Skinning)] struct Bones {}
    \\[Component(state), Needs(Health)] struct Follow { [Has(Camera)] camera: EntityId, [Has(Health, Marked)] target: ?EntityId, any: ?EntityId }
;

pub const Test = struct {
    h: Harness,
    tmp: testing.TmpDir,
    api: Api,
    scene: Scene,
    history: History,
    plugins: [2]Plugin,
    names: Names,

    held: W.SceneView = .none,

    held_by: usize = 0,

    is_updating: bool = false,

    const Plugin = struct {
        skry: PluginSkry,
        checked: *PluginSkry.Checked,
        scene: PluginScene,
        history: PluginHistory,

        /// Only used to find components' addresses.
        game: Game,

        unloaded: bool = false,
    };

    pub fn init(t: *Test) !void {
        return t.initWith(.{ example_skry, example_skry });
    }

    /// Each plugin declares its own library.
    pub fn initWith(t: *Test, skrys: [2][]const u8) !void {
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
        t.scene.follow(&t.h.display.graphics.phases);
        t.is_updating = false;
        for (&t.plugins, &t.h.plugins, skrys) |*p, *in, text| {
            try t.tmp.dir.writeFile(io, .{ .sub_path = "example.skry", .data = text });
            p.* = .{ .skry = .{ .id = in.things.id, .api = &t.api, .bridges = &t.h.bridges, .targets = null }, .checked = undefined, .history = .{ .history = &t.history, .things = &in.things, .pending = .{ .a = a } }, .scene = .{ .history = &p.history, .scene = &t.scene, .views = .init(a), .drawn = .init(a), .selected = .{ .scene = &t.scene, .things = &in.things }, .things = &in.things, .game = &p.game, .arena = .init(a) }, .game = .{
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

    pub fn deinit(t: *Test) void {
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

    /// Starts the game's update.
    pub fn ticking(t: *Test) void {
        t.begin(W.Update);
        t.is_updating = true;
    }

    /// Ends the update, which reads the scene.
    pub fn tick(t: *Test) void {
        if (!t.is_updating) t.ticking();
        t.end(W.Update);
        t.is_updating = false;
    }

    pub fn begin(t: *Test, comptime P: type) void {
        const phases = &t.h.display.graphics.phases;
        phases.begin(phases.phaseOf(P));
    }

    pub fn end(t: *Test, comptime P: type) void {
        const phases = &t.h.display.graphics.phases;
        phases.end(phases.phaseOf(P));
    }

    /// `T` must match the type `name`.
    pub fn components(t: *Test, comptime T: type, plugin: usize, name: []const u8) W.Components(T) {
        return skry.cast(W.Components(T), t.plugins[plugin].scene.components(t.idOf(plugin, name)));
    }

    fn query(t: *Test, comptime T: type, plugin: usize, name: []const u8) W.Query(T) {
        return skry.cast(W.Query(T), t.plugins[plugin].scene.query(t.idOf(plugin, name)));
    }

    pub fn idOf(t: *Test, plugin: usize, name: []const u8) Skry.TypeId {
        const u = t.plugins[plugin].checked.seen().?.unit;
        return .{ .name = .from(name), .hash = if (u.find(name)) |d| u.decl(d).hash else 0 };
    }

    pub fn all(t: *Test, plugin: usize) W.Scene {
        return .from(&t.plugins[plugin].scene);
    }

    /// A view for a loaded plugin, valid until the next call.
    pub fn view(t: *Test) W.SceneView {
        t.letGo();
        t.held_by = if (t.plugins[0].unloaded) 1 else 0;
        t.held = t.all(t.held_by).view();
        return t.held;
    }

    fn letGo(t: *Test) void {
        t.held.drop();
        t.held = .none;
    }

    /// `entity`'s `T` in a new view, valid until the next call of `view`.
    pub fn now(t: *Test, comptime T: type, of: W.Components(T), entity: W.EntityId) ?T {
        return if (of.read(t.view(), entity)) |x| x.* else null;
    }
};

/// Collects events, each as a letter or number.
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

    fn is(h: *Heard, text: []const u8) !void {
        for (0..1000) |_| {
            if (h.now().len >= text.len) break;
            os.thread.sleepMs(2);
        }
        try testing.expectEqualStrings(text, h.now());
    }
};

const Applier = struct {
    heard: *Heard,
    name: []const u8,
    fails: bool = false,

    fn pace(x: *Applier, entity: W.EntityId, to: ?Pace) W.SceneError {
        std.debug.assert(entity == game);
        if (to) |p| x.heard.add("{s}{d} ", .{ x.name, p.scale }) else x.heard.add("{s}- ", .{x.name});
        return if (x.fails) .Failed else @fromBackingInt(0);
    }

    fn hud(x: *Applier, _: W.EntityId, to: ?W.HideHud) W.SceneError {
        x.heard.add("{s}{s} ", .{ x.name, if (to != null) "on" else "-" });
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
    try mine.set(game, .{ .rain = true, .wind = 0.25, .name = .from("wet") });
    const now = t.now(Weather, theirs, game).?;
    try testing.expect(now.rain and now.wind == 0.25);
    try testing.expectEqualStrings("wet", now.name.slice());
    try testing.expectError(error.NotFound, mine.set(@fromBackingInt(7), now));
    try theirs.remove(game);
    try testing.expect(t.now(Weather, mine, game) == null);

    const tag = t.components(Marked, 0, "Example.Marked");
    try tag.set(game, .{});
    try testing.expect(t.now(Marked, tag, game) != null);
    try testing.expectError(error.ReadOnly, t.components(extern struct { name: skry.String }, 0, "Example.Place").set(game, .{ .name = .from("x") }));
    for ([_][]const u8{ "Example.Plain", "Example.Nowhere" }) |name| {
        const None = extern struct { n: i32 };
        const none = t.components(None, 0, name);
        try testing.expectError(error.NotFound, none.set(game, .{ .n = 1 }));
        try testing.expect(t.now(None, none, game) == null);
        try testing.expect(none.apply(.none).table == null);
    }
    try testing.expectEqualStrings("can't get Example.Plain: not a Component", t.h.log.at(0).?.message);

    _ = t.components(extern struct { n: i32 }, 0, "Example.Lost");
    try testing.expectEqualStrings("can't get Example.Lost: it needs Example.Plain, which isn't a component", t.h.log.at(2).?.message);
}

test "a component's shown in a panel to change, with its steps to undo, and why it can't be" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const weather = t.components(Weather, 0, "Example.Weather");
    try weather.set(game, .{ .rain = true, .name = .from("wet") });
    t.plugins[0].history.step("Rain");
    const Showing = struct {
        t: *Test,
        field: [16]u8 = undefined,
        len: usize = 0,
        failed: bool = false,

        fn build(x: *@This(), ui: Ui.View) void {
            x.t.all(0).showNamed(ui, &[_]W.EntityId{game}, "Example.Weather", .init(x, changed));
        }

        fn changed(x: *@This(), field: []const u8, problem: []const u8) void {
            x.len = field.len;
            @memcpy(x.field[0..x.len], field);
            x.failed = problem.len > 0;
        }

        fn woken(_: *anyopaque) void {}
    };
    var x: Showing = .{ .t = &t };
    const panel: *kit.Panel = try .create(.{ .a = testing.allocator, .build = .init(&x, Showing.build), .wake = .{ .ctx = &x, .func = Showing.woken } });
    defer panel.destroy();
    panel.run();
    const Rows = struct {
        /// The row's editor, and its restore button if it's changed.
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
    // Already its default, so there's nothing to restore
    try testing.expect(!gusts.last.?.enabled);
    Rows.does(panel, gusts.first.?, .{ .value = 0.75 });
    const now = t.now(Weather, weather, game).?;
    try testing.expect(now.wind == 0.75 and now.rain);
    try testing.expectEqualStrings("wet", now.name.slice());
    try testing.expectEqualStrings("Gusts", x.field[0..x.len]);
    try testing.expect(!x.failed);
    try testing.expectEqualStrings("Gusts", t.plugins[0].history.undoes().slice());
    Rows.does(panel, Rows.of(panel, "Name").last.?, .clicked);
    try testing.expectEqualStrings("calm", t.now(Weather, weather, game).?.name.slice());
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
    try mine.set(game, .{ .rain = true, .wind = 0.25, .name = .from("wet") });
    {
        const now = t.now(Newer, theirs, game).?;
        try testing.expect(now.rain and now.sun == 3 and now.wind == 0.25);
        try testing.expectEqualStrings("wet", now.name.slice());
    }
    try theirs.set(game, .{ .sun = 1, .name = .from("dry"), .wind = 0.75, .rain = false });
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
    try mine.set(game, .{ .rain = true });
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    try testing.expectEqual(null, t.now(Other, theirs, game));
}

test "a component with a pointer in it isn't one" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectError(error.NotFound, t.components(Marked, 0, "Example.Pointing").add(game, .{}));
    try testing.expectStringStartsWith(t.h.log.at(0).?.message, "can't get Example.Pointing: it contains a pointer");
}

test "what a view's read is there till it's dropped, and what's changed has a new generation" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const mine = t.components(Weather, 0, "Example.Weather");
    const tag = t.components(Marked, 1, "Example.Marked");
    try mine.set(game, .{ .name = .from("before") });
    try tag.set(game, .{});
    const s = t.all(0);
    const v = s.view();
    defer v.drop();
    const was = mine.read(v, game).?;
    const generation = mine.changes(v, game);
    const tagged = tag.changes(v, game);
    try mine.set(game, .{ .name = .from("after") });
    // The view keeps its value through this epoch and later ones, until it's dropped
    t.tick();
    t.tick();
    try testing.expectEqualStrings("before", was.name.slice());
    try testing.expectEqualStrings("after", mine.read(v, game).?.name.slice());
    try testing.expect(mine.changes(v, game) != generation);
    try testing.expectEqual(tagged, tag.changes(v, game));
    try testing.expectEqual(0, mine.changes(v, @fromBackingInt(7)));
    // A new value isn't a change of contents
    const later = s.view();
    defer later.drop();
    try testing.expectEqual(v.changes(), later.changes());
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
    try mine.set(game, .{ .scale = 2 });
    try testing.expectEqual(W.Applied.no, mine.applied());
    const held = mine.apply(.init(&first, Applier.pace));
    try heard.is("a2 ");
    try testing.expectEqual(W.Applied.yes, theirs.applied());
    _ = theirs.apply(.init(&second, Applier.pace));
    try heard.is("a2 a- b2 ");
    try theirs.set(game, .{ .scale = 3 });
    try heard.is("a2 a- b2 b3 ");

    // Unloading without dropping it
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

test "what depends on another plugin counts as newer, like a game's on its engine's" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    t.h.plugins[1].things.depends = &.{&t.h.plugins[0].things};
    const engine = t.components(Pace, 0, "Example.Pace");
    var heard: Heard = .{};
    var first: Applier = .{ .heard = &heard, .name = "a" };
    var second: Applier = .{ .heard = &heard, .name = "b" };
    _ = t.components(Pace, 1, "Example.Pace").apply(.init(&second, Applier.pace));
    try engine.set(game, .{ .scale = 2 });
    try heard.is("b2 ");
    _ = engine.apply(.init(&first, Applier.pace));
    try engine.set(game, .{ .scale = 3 });
    try heard.is("b2 b3 ");
    t.unload(1);
    try heard.is("b2 b3 b- a3 ");
}

test "the newest saying it's unneeded takes the place of what applies it, until it's dropped" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const mine = t.components(Pace, 0, "Example.Pace");
    const theirs = t.components(Pace, 1, "Example.Pace");
    var heard: Heard = .{};
    var first: Applier = .{ .heard = &heard, .name = "a" };
    try mine.set(game, .{ .scale = 2 });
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

test "fields a plugin says the game lacks aren't shown, until it's dropped" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const weather = t.components(Weather, 0, "Example.Weather");
    try weather.set(game, .{});
    const Seen = struct {
        fn of(in: *Test) !usize {
            for (try in.view().components(game)) |*x| if (std.mem.eql(u8, x.name.slice(), "Example.Weather")) return x.values.len;
            return error.NotThere;
        }
    };
    try testing.expectEqual(3, try Seen.of(&t));
    const lacks = weather.lacks(&.{ .from("wind"), .from("rain") });
    try testing.expectEqual(1, try Seen.of(&t));
    lacks.drop();
    try testing.expectEqual(3, try Seen.of(&t));
    const hidden = weather.hide();
    try testing.expectError(error.NotThere, Seen.of(&t));
    try testing.expect(t.now(Weather, weather, game) != null);
    hidden.drop();
    try testing.expectEqual(3, try Seen.of(&t));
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
    try plugins.set(game, .{ .scale = 2 });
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
    const read_only = b.health.map(.init(&b, Bodies.read));
    try testing.expectEqual(W.Applied.no, hosts.applied());
    read_only.drop();
    const written = b.health.map(.init(&b, Bodies.read));
    putAfter(written, &b, Bodies.write);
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
    try mine.set(game, .{ .wind = 1 });

    const first = mine.drive(game, "");
    try testing.expectEqual(1, t.now(Weather, mine, game).?.wind);
    first.set(Weather{ .wind = 2, .name = .from("flown") });
    try testing.expectEqual(2, t.now(Weather, theirs, game).?.wind);
    try testing.expectEqualStrings("flown", mine.raw(game).?.name.slice());
    const second = theirs.drive(game, "");
    second.set(Weather{ .wind = 3 });
    first.set(Weather{ .wind = 4 });
    try testing.expectEqual(3, t.now(Weather, mine, game).?.wind);
    second.set(null);
    try testing.expectEqual(4, t.now(Weather, mine, game).?.wind);

    // A value set while driven shows once the drive ends, here by unloading
    second.set(Weather{ .wind = 5 });
    try mine.set(game, .{ .wind = 6, .name = .from("set") });
    try testing.expectEqual(5, t.now(Weather, mine, game).?.wind);
    t.unload(1);
    try testing.expectEqual(4, t.now(Weather, mine, game).?.wind);
    first.drop();
    try testing.expectEqual(6, t.now(Weather, mine, game).?.wind);
    try testing.expectEqualStrings("set", t.now(Weather, mine, game).?.name.slice());

    // With no set value, it ends up with none. Removing a driven entity is safe
    const alone = mine.drive(other, "");
    alone.set(Weather{});
    try testing.expect(mine.read(t.view(), other) != null);
    alone.set(null);
    try testing.expect(mine.read(t.view(), other) == null);
    alone.set(Weather{});
    all.removeEntity(.of(.{ .number = 1 }));
    alone.set(Weather{});
    alone.drop();
    try testing.expect(mine.read(t.view(), other) == null);
    const none = mine.drive(other, "");
    none.set(Weather{});
    none.drop();
}

test "drives combine with what's set by field, which is still what's edited" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const mine = t.components(Mix, 0, "Example.Mix");
    const theirs = t.components(Mix, 1, "Example.Mix");
    try mine.set(game, .{ .rate = 0.5, .n = 1 });
    const slow = mine.drive(game, "Slow");
    const stop = theirs.drive(game, "");
    slow.set(Mix{ .rate = 0.5, .n = 2 });
    stop.set(Mix{ .stopped = true, .n = 3 });
    try testing.expectEqual(Mix{ .rate = 0.25, .stopped = true, .n = 3 }, t.now(Mix, mine, game).?);
    try testing.expectEqual(Mix{ .rate = 0.5, .n = 1 }, mine.undriven(game).?);

    const by = theirs.drivers(game);
    try testing.expectEqual(2, by.len);
    try testing.expectEqualStrings("Slow", by[0].title.slice());
    try testing.expectEqual(1, by[0].fields.len);
    try testing.expectEqualStrings("rate", by[0].fields.slice()[0].slice());
    try testing.expectEqualStrings(by[1].plugin.slice(), by[1].title.slice());
    try testing.expectEqual(2, by[1].fields.len);

    try t.all(0).setNamed(game, "Example.Mix", "rate", .of(.{ .number = 2 }));
    try testing.expectEqual(Mix{ .rate = 2, .n = 1 }, mine.undriven(game).?);
    try testing.expectEqual(1, t.now(Mix, mine, game).?.rate);

    stop.drop();
    try testing.expectEqual(Mix{ .rate = 1, .n = 2 }, t.now(Mix, mine, game).?);
    try mine.remove(game);
    try testing.expectEqual(Mix{ .rate = 0.5, .n = 2 }, t.now(Mix, mine, game).?);
    try testing.expectEqual(null, mine.undriven(game));
    slow.drop();
    try testing.expectEqual(null, t.now(Mix, mine, game));
    try testing.expectEqual(0, mine.drivers(game).len);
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
    try t.all(0).addNamed(game, "Wraith.HideHud");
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
    t.tick();
    try testing.expect(t.now(W.ActiveCamera, active, game) == null);
    const first = t.all(0).pushActiveCamera(cameras[0]);
    _ = t.all(1).pushActiveCamera(cameras[1]);
    const inside = t.all(0).pushActiveCamera(cameras[2]);
    t.tick();
    try testing.expectEqual(cameras[1], t.now(W.ActiveCamera, active, game).?.camera);
    try testing.expectEqual(cameras[2], t.now(W.ActiveCamera, active, inner).?.camera);
    t.unload(1);
    inside.drop();
    t.tick();
    try testing.expectEqual(cameras[0], t.now(W.ActiveCamera, active, game).?.camera);
    try testing.expect(t.now(W.ActiveCamera, active, inner) == null);
    first.drop();
    t.tick();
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
    _ = views.map(.init(&lens, Lens.read));
    var ends: [2]Actor = .{ .{ .id = 2 }, .{ .id = 3 } };
    var cameras: [2]W.EntityId = undefined;
    for (&cameras, &ends) |*c, *x| {
        c.* = try reader.add(x);
        try views.add(c.*, .{});
    }
    const pushed = t.all(0).pushActiveCamera(cameras[0]);
    defer pushed.drop();
    try instead.set(game, .{ .camera = cameras[1] });
    // The first read makes it wanted
    _ = t.scene.camera();
    t.tick();
    try testing.expectEqual(3, t.scene.camera().?.fov);
    try testing.expectEqual(cameras[0], t.now(W.ActiveCamera, active, game).?.camera);
    try testing.expectEqual(cameras[1], t.all(0).drawnFrom(cameras[0]));
    try testing.expectEqual(cameras[1], t.all(0).drawnFrom(cameras[1]));
    try instead.remove(game);
    t.tick();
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
        // Wraith's own first, then both plugins', without duplicates
        const kinds = t.view().kinds();
        try testing.expectEqual(13, kinds.len);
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
    try s.addNamed(game, weather.slice());
    try s.setNamed(game, weather.slice(), wind.slice(), .of(.{ .number = 0.75 }));
    try s.setNamed(game, weather.slice(), wind.slice(), .of(.{ .number = 9 }));
    {
        const now = (try t.view().components(game));
        try testing.expectEqual(1, now.len);
        const gusts = now[0].values.slice()[1];
        try testing.expectEqualStrings("Gusts", gusts.label.slice());
        try testing.expect(gusts.value.get().?.number == 1 and !gusts.isDefault and now[0].values.slice()[2].isDefault);
        try testing.expectEqualStrings("Example.Weather", now[0].name.slice());
    }
    try testing.expectError(error.NotFound, s.setNamed(game, weather.slice(), "sun", .of(.{ .number = 1 })));
    try testing.expectError(error.NotFound, s.setNamed(game, "Example.Plain", "n", .of(.{ .number = 1 })));
    try testing.expectError(error.Invalid, s.setNamed(game, weather.slice(), wind.slice(), .of(.{ .toggle = true })));
    try testing.expectError(error.ReadOnly, s.addNamed(game, "Example.Place"));

    const h = &t.plugins[0].history;
    // Another plugin's step doesn't include it
    t.plugins[1].history.step("Nothing");
    try testing.expect(h.undoes().optional() == null);
    h.step("Weather");
    try s.setNamed(game, weather.slice(), wind.slice(), .of(.{ .number = 0.1 }));
    h.step("Gusts");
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
    try s.removeNamed(game, weather.slice());
    h.step("Gone");
    try testing.expect(h.redoes().optional() == null);
    h.undo();
    try testing.expectEqual(1, t.now(Weather, mine, game).?.wind);

    // It stays after its last user is gone
    t.unload(1);
    t.plugins[0].scene.scene.undeclare(&t.plugins[0].scene.declared[0]);
    try testing.expectEqual(0, (try t.view().components(game)).len);
    try t.scene.declare(&t.plugins[0].scene.declared[0]);
    try testing.expectEqual(1, (try t.view().components(game)).len);
}

test "what a plugin sets as it starts isn't in its first step" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const s = t.all(0);
    const h = &t.plugins[0].history;
    const wind: skry.String = .from("wind");
    try s.setNamed(game, "Example.Weather", wind.slice(), .of(.{ .number = 0.75 }));
    h.pending.forgetAll();
    h.step("Nothing");
    try testing.expect(h.undoes().optional() == null);
    try s.setNamed(game, "Example.Weather", wind.slice(), .of(.{ .number = 0.1 }));
    h.step("Gusts");
    h.undo();
    try testing.expectEqual(0.75, t.now(Weather, t.components(Weather, 1, "Example.Weather"), game).?.wind);
}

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
            for ((try in.view().components(game))) |*x| if (std.mem.eql(u8, x.name.slice(), "Example.Follow")) return x.values.slice();
            return error.NotThere;
        }
    };
    try s.addNamed(game, follow.slice());
    {
        const v = try Seen.of(&t);
        for (t.held.kinds()) |*k| if (std.mem.eql(u8, k.name.slice(), "Example.Follow")) {
            try testing.expectEqual(1, k.has.len);
            try testing.expectEqualStrings("Example.Health", k.has.slice()[0].slice());
        }
        try testing.expectEqual(3, v.len);
        for (v) |*x| try testing.expect(x.value.get().?.entity.get() == null and x.isDefault);
        try testing.expect(!v[0].optional and v[1].optional and v[2].optional);
        try testing.expectEqual(1, v[0].has.len);
        try testing.expectEqualStrings("Wraith.Camera", v[0].has.slice()[0].slice());
        try testing.expectEqual(2, v[1].has.len);
        try testing.expectEqualStrings("Example.Marked", v[1].has.slice()[1].slice());
        try testing.expectEqual(0, v[2].has.len);
    }
    try s.setNamed(game, follow.slice(), "camera", .of(.{ .entity = .from(one) }));
    try s.setNamed(game, follow.slice(), "target", .of(.{ .entity = .from(one) }));
    {
        const v = try Seen.of(&t);
        for (v[0..2]) |*x| try testing.expectEqual(one, x.value.get().?.entity.get());
        try testing.expect(v[2].isDefault and !v[1].isDefault);
    }
    for ([_][]const u8{ "camera", "target" }) |x| try s.setNamed(game, follow.slice(), x, .of(.{ .entity = .none }));
    for (try Seen.of(&t)) |*x| try testing.expect(x.value.get().?.entity.get() == null and x.isDefault);
    try testing.expectError(error.Invalid, s.setNamed(game, follow.slice(), "target", .of(.{ .number = 1 })));
}

fn at(comptime T: type, scene: W.Scene, entity: W.EntityId) ?*T {
    return @ptrCast(@alignCast((scene.fromId(entity) orelse return null).get().?.pointer));
}

/// A game plugin that reads its actors.
const Reader = struct {
    scene: W.Scene,
    names: W.Components(W.Name),
    parents: W.Components(W.Parent),
    worlds: W.Components(W.World),

    /// How many times a name was read.
    asked: usize = 0,

    /// An actor with its own world.
    level: ?*const Actor = null,

    /// Lasts until the first plugin unloads.
    fn start(x: *Reader, t: *Test) void {
        x.* = .{
            .scene = t.all(0),
            .names = t.components(W.Name, 0, "Wraith.Name"),
            .parents = t.components(W.Parent, 0, "Wraith.Parent"),
            .worlds = t.components(W.World, 0, "Wraith.World"),
        };
        _ = x.names.map(.init(x, name));
        _ = x.parents.map(.init(x, parent));
        _ = x.worlds.map(.init(x, world));
    }

    fn add(x: *Reader, actor: *Actor) !W.EntityId {
        const e = x.scene.addEntity(handleOf(actor));
        try x.names.add(e, .{});
        try x.parents.add(e, .{});
        try x.worlds.add(e, .{});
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

test "a component given a value has it until it's given another or removed" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const worlds = t.components(W.World, 0, "Wraith.World");
    const other = t.components(W.World, 1, "Wraith.World");
    try testing.expectError(error.NotFound, worlds.give(@fromBackingInt(999), .{}));
    try worlds.give(game, .{ .up = .z, .forward = .minusX });
    t.tick();
    try testing.expectEqual(.z, t.now(W.World, other, game).?.up);
    try testing.expectError(error.ReadOnly, other.set(game, .{}));
    try worlds.give(game, .{ .up = .y });
    t.tick();
    try testing.expectEqual(.y, t.now(W.World, other, game).?.up);
    try worlds.remove(game);
    t.tick();
    try testing.expectEqual(null, t.now(W.World, other, game));
}

test "one that's read on demand is empty until something asks for it" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var hand: Actor = .{ .id = 2, .name = "Hand" };
    var sword: Actor = .{ .id = 3, .name = "Sword" };
    var reader: Reader = undefined;
    reader.start(&t);
    const names = t.components(W.Name, 1, "Wraith.Name");
    const held = reader.scene.addEntity(handleOf(&hand));
    const blade = reader.scene.addEntity(handleOf(&sword));
    for ([_]W.EntityId{ held, blade }) |e| try reader.names.add(e, .{ .onDemand = true });
    const asked = reader.asked;
    t.tick();
    reader.names.reread(held);
    t.tick();
    try testing.expectEqual(asked, reader.asked);
    try testing.expectEqual(2, t.view().having(W.Name).len);

    try testing.expectEqualStrings("", t.now(W.Name, names, held).?.text.slice());
    t.tick();
    try testing.expectEqual(asked + 1, reader.asked);
    try testing.expectEqualStrings("Hand", t.now(W.Name, names, held).?.text.slice());
    hand.name = "Fist";
    reader.names.reread(held);
    t.tick();
    try testing.expectEqualStrings("Fist", t.now(W.Name, names, held).?.text.slice());
    try testing.expectEqual(asked + 2, reader.asked);

    // Removed before anything asked for it
    reader.scene.removeEntity(handleOf(&sword));
    t.tick();
    try testing.expectEqual(null, t.now(W.Name, names, blade));
    try testing.expectEqual(asked + 2, reader.asked);
}

test "a game's own come and go, named and under one another as it has them" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var hand: Actor = .{ .id = 2, .name = "Hand" };
    var sword: Actor = .{ .id = 3, .over = &hand };
    var reader: Reader = undefined;
    reader.start(&t);
    const actors = reader.scene;

    // Added before its parent, which already has an id
    const blade = try reader.add(&sword);
    try testing.expectEqual(blade, actors.addEntity(handleOf(&sword)));
    t.tick();
    const held = actors.fromHandle(handleOf(&hand));
    try testing.expectError(error.NotFound, reader.names.add(held, .{}));
    try testing.expectEqual(held, t.now(W.Parent, t.components(W.Parent, 1, "Wraith.Parent"), blade).?.entity);
    var s = t.held;
    try testing.expect(!s.exists(held) and s.exists(blade));
    try testing.expectEqualSlices(W.EntityId, &.{blade}, s.children(game));
    try testing.expectEqual(2, s.entities().len);
    try testing.expectEqual(held, try reader.add(&hand));
    try testing.expect(t.view().exists(held));
    t.tick();
    s = t.view();
    try testing.expectEqualSlices(W.EntityId, &.{held}, s.children(game));
    try testing.expectEqualSlices(W.EntityId, &.{blade}, s.children(held));
    {
        const all = s.entities();
        try testing.expectEqual(3, all.len);
        try testing.expectEqualStrings("Entity 2", all[1].name.slice());
        try testing.expectEqual(held, all[1].parent);
        try testing.expectEqualStrings("Hand", all[2].name.slice());
    }

    // Another plugin reads it too, and only changed values are read again
    const names = t.components(W.Name, 1, "Wraith.Name");
    try testing.expectEqualStrings("Hand", t.now(W.Name, names, held).?.text.slice());
    try testing.expectError(error.ReadOnly, names.set(held, .{ .text = .from("x") }));
    const asked = reader.asked;
    hand.name = "Fist";
    t.tick();
    try testing.expectEqual(asked, reader.asked);
    reader.names.reread(held);
    t.tick();
    try testing.expectEqual(asked + 1, reader.asked);
    try testing.expectEqualStrings("Fist", t.now(W.Name, names, held).?.text.slice());

    // Any plugin can use the game's own
    const others = t.all(1);
    try testing.expectEqual(&hand, at(Actor, others, held).?);
    try testing.expect(others.fromId(game) == null);

    // Its state components go when it does
    const weather = t.components(Weather, 1, "Example.Weather");
    try weather.set(blade, .{ .rain = true });
    try testing.expect(t.now(Weather, weather, blade).?.rain);
    actors.removeEntity(handleOf(&hand));
    try testing.expect(t.now(W.Name, names, held) == null and others.fromId(held) == null);
    s = t.held;
    try testing.expectEqualSlices(W.EntityId, &.{blade}, s.children(game));
    try testing.expectError(error.NotFound, s.components(held));
    hand.over = &sword;
    sword.over = null;
    const again = try reader.add(&hand);
    try testing.expect(again != held);
    t.tick();
    try testing.expectEqualSlices(W.EntityId, &.{again}, t.view().children(blade));

    sword.over = &hand;
    reader.parents.reread(blade);
    t.tick();
    try testing.expectEqualStrings("entity 2 can't go there, it's already below it", t.h.log.at(0).?.message);
    t.unload(0);
    try testing.expectEqual(1, t.view().entities().len);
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
                }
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
    try testing.expectEqual(1, t.view().entities().len);
}

test "the game's world is as its plugin reads it, till that stops" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var reader: Reader = undefined;
    reader.start(&t);
    try reader.worlds.add(game, .{});
    const world = t.components(W.World, 1, "Wraith.World");
    try testing.expect(t.now(W.World, world, game) == null);
    try testing.expectEqual(W.World{}, t.held.worldOf(game));
    t.tick();
    const now = t.now(W.World, world, game).?;
    try testing.expect(now.up == .z and now.forward == .minusX and !now.leftHanded and now.unitsPerMetre == 100);

    // Dragging a length uses it
    {
        try t.components(Weather, 0, "Example.Weather").set(game, .{});
        const panel: *kit.Panel = try .create(.{ .a = testing.allocator, .build = .init(&t, struct {
            fn build(x: *Test, ui: Ui.View) void {
                x.all(0).showNamed(ui, &[_]W.EntityId{game}, "Example.Weather", .init(x, changed));
            }

            fn changed(_: *Test, _: []const u8, _: []const u8) void {}
        }.build), .wake = .{ .ctx = &t, .func = struct {
            fn woken(_: *anyopaque) void {}
        }.woken } });
        defer panel.destroy();
        panel.run();
        var n = panel.tree.?.root.first.?.what.live.part.?.root.first;
        while (n) |row| : (n = row.next) if (std.mem.eql(u8, row.what.named, "Gusts")) break;
        try testing.expectApproxEqAbs(0.2, n.?.first.?.what.slider.range.speed, 1e-6);
    }

    // Entities in another world use that one, and the rest the game's
    var level: Actor = .{ .id = 1 };
    var hand: Actor = .{ .id = 2, .over = &level };
    var sword: Actor = .{ .id = 3, .over = &hand };
    const held = try reader.add(&sword);
    for ([_]*Actor{ &hand, &level }) |x| _ = try reader.add(x);
    t.tick();
    try testing.expectEqual(now, t.view().worldOf(held));
    reader.level = &level;
    reader.worlds.reread(reader.scene.fromHandle(handleOf(&level)));
    t.tick();
    try testing.expectEqual(1, t.view().worldOf(held).unitsPerMetre);
    try testing.expectEqual(now, t.held.worldOf(game));
    try testing.expectEqual(1, t.held.toWraith(game, .{ .position = .init(0, 0, 100) }).position.y);
    t.unload(0);
    try testing.expect(t.now(W.World, world, game) == null);
}

/// The worlds whose speed can change, from `min` up.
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
    t.tick();
    t.scene.time.last = second;

    // Nothing says it can change
    try speed.set(game, .{ .simulation = 0.5 });
    try testing.expectEqual(1, time.speed(game));
    const from = .{ time.simulation(game), time.simulation(held) };
    t.scene.time.tick(2 * second);
    try testing.expectApproxEqAbs(1, time.simulation(game) - from[0], 1e-9);

    var ranges: Ranges = .{};
    const can = t.components(W.SpeedRange, 0, "Wraith.SpeedRange");
    _ = can.map(.init(&ranges, Ranges.read));
    for ([_]W.EntityId{ game, inner, held }) |e| try can.add(e, .{});
    t.tick();
    t.scene.time.last = second;
    try speed.set(inner, .{ .simulation = 9 });
    try testing.expectEqual(0.5, time.speed(game));
    try testing.expectEqual(2, time.speed(held));
    const then = .{ time.simulation(game), time.simulation(held) };
    t.scene.time.tick(3 * second);
    try testing.expectApproxEqAbs(1, time.simulation(game) - then[0], 1e-9);
    try testing.expectApproxEqAbs(4, time.simulation(held) - then[1], 1e-9);

    // Pauses everything in it, but not its parent
    try speed.set(inner, .{ .paused = true });
    t.scene.time.tick(4 * second);
    try testing.expectApproxEqAbs(1.5, time.simulation(game) - then[0], 1e-9);
    try testing.expectApproxEqAbs(4, time.simulation(held) - then[1], 1e-9);
    try speed.set(game, .{ .paused = true });
    try testing.expectEqual(0, time.speed(game));
    try testing.expect(time.real() > 0);

    // The plugin that could change it is gone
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
    t.tick();
    try testing.expectEqual(3, t.scene.known.count());
    const named = actors.fromHandle(handleOf(&hand));
    actors.removeEntity(handleOf(&swords[0]));
    try testing.expectEqual(2, t.scene.known.count());
    try testing.expectEqual(named, actors.fromHandle(handleOf(&hand)));
    swords[1].over = null;
    reader.parents.reread(actors.fromHandle(handleOf(&swords[1])));
    t.tick();
    try testing.expectEqual(1, t.scene.known.count());
    try testing.expect(named != actors.fromHandle(handleOf(&hand)));
}

/// Puts edits on after an update, and takes them off before the next.
fn putAfter(map: anytype, of: anytype, comptime write: anytype) void {
    map.apply(W.Update, .after, .init(of, write)) catch unreachable;
    map.rollback(W.Update, .before, .init(of, write)) catch unreachable;
}

const Body = struct {
    health: i32,

    /// Its value after an update in which the game sets it to `now`.
    fn after(b: *Body, t: *Test, now: i32) i32 {
        t.ticking();
        b.health = now;
        t.tick();
        return b.health;
    }
};

const Bodies = struct {
    scene: W.Scene,
    health: W.Components(Health),
    asked: usize = 0,

    /// Lasts until the first plugin unloads.
    fn start(b: *Bodies, t: *Test) void {
        b.* = .{ .scene = t.all(0), .health = t.components(Health, 0, "Example.Health") };
        putAfter(b.health.map(.init(b, read)), b, write);
    }

    fn add(b: *Bodies, body: *Body) !W.EntityId {
        const e = b.scene.addEntity(handleOf(body));
        try b.health.add(e, .{});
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
    try testing.expectError(error.Failed, b.health.add(e, .{}));
    try testing.expectError(error.ReadOnly, health.set(e, .{ .now = 1 }));

    const read_only = b.health.map(.init(&b, Bodies.read));
    try b.health.add(e, .{});
    try testing.expectError(error.ReadOnly, health.set(e, .{ .now = 1 }));
    read_only.drop();
    b.start(&t);
    try b.health.add(e, .{ .readOnly = true });
    try testing.expectError(error.ReadOnly, health.set(e, .{ .now = 1 }));
    try testing.expect(!health.canSet(e));
    _ = try b.add(&body);
    try testing.expect(health.canSet(e));
    _ = try b.add(&other);

    // Read only from the update after something asks
    for (0..3) |_| t.tick();
    try testing.expectEqual(0, b.asked);
    try testing.expect(t.now(Health, health, e) == null);
    t.tick();
    try testing.expectEqual(1, b.asked);
    try testing.expectEqual(Health{ .now = 5 }, t.now(Health, health, e).?);
    body.health = 4;
    try testing.expectEqual(5, t.now(Health, health, e).?.now);
    t.tick();
    try testing.expectEqual(4, t.now(Health, health, e).?.now);
    try testing.expectEqualStrings("Example.Health", (try t.held.components(e))[0].name.slice());

    // `raw` reads it right now
    body.health = 3;
    try testing.expectEqual(3, health.raw(e).?.now);
    try testing.expectEqual(4, t.now(Health, health, e).?.now);
    try testing.expect(health.raw(game) == null);
    try testing.expectEqual(4, health.undriven(e).?.now);

    try health.set(e, .{ .now = 7 });
    try health.set(e, .{ .now = 8 });
    try testing.expectEqual(3, body.health);

    // The next edit starts from the last one, not from the game's value
    try testing.expectEqual(4, t.now(Health, health, e).?.now);
    try testing.expectEqual(8, health.undriven(e).?.now);
    t.tick();
    try testing.expectEqual(8, health.undriven(e).?.now);
    try testing.expectEqual(8, body.health);
    try t.all(1).setNamed(e, "Example.Health", "now", .of(.{ .number = 6 }));
    t.tick();
    try testing.expectEqual(6, body.health);

    // Nothing's read once nothing reads
    const kind = try t.scene.kindNamed("Example.Health");
    t.letGo();
    t.tick();
    const asked = b.asked;
    for (0..2) |_| t.tick();
    try testing.expectEqual(asked, b.asked);
    try testing.expect(kind.live.current.raw == null);

    try b.health.remove(e);
    try testing.expect(health.raw(e) == null);

    const Said = struct {
        fn read(_: W.EntityId, _: *Saying) bool {
            return false;
        }
    };
    try testing.expect(t.components(Saying, 0, "Example.Saying").map(.from(Said.read)).table == null);
    try testing.expectEqualStrings("can't map Example.Saying, live components can't have text or slices", t.h.log.at(t.h.log.entries.len - 1).?.message);
}

test "what's live is listed before it's read, and not once it's known to have no value" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const Some = struct {
        has: bool = true,

        fn read(x: *@This(), _: W.EntityId, to: *Health) bool {
            to.* = .{ .now = 5 };
            return x.has;
        }
    };
    var some: Some = .{};
    const health = t.components(Health, 0, "Example.Health");
    var body: Body = .{ .health = 5 };
    const e = t.all(0).addEntity(handleOf(&body));
    try health.map(.init(&some, Some.read)).add(e, .{});
    const Listed = struct {
        /// Null if it isn't listed.
        fn of(x: *Test, entity: W.EntityId) !?usize {
            for (try x.view().components(entity)) |c| if (std.mem.eql(u8, c.name.slice(), "Example.Health")) return c.values.slice().len;
            return null;
        }
    };
    for (0..2) |_| {
        try testing.expectEqual(0, try Listed.of(&t, e));
        t.letGo();
        t.tick();
        try testing.expect((try Listed.of(&t, e)).? > 0);
        // Nothing has read it for a while
        t.letGo();
        for (0..3) |_| t.tick();
    }

    // Read again once its contents change
    some.has = false;
    const first = t.view().changes();
    _ = try Listed.of(&t, e);
    t.letGo();
    t.tick();
    try testing.expect(t.view().changes() != first);
    for (0..2) |_| {
        try testing.expectEqual(null, try Listed.of(&t, e));
        t.letGo();
        for (0..3) |_| t.tick();
    }
}

test "an edit too small for the game to store is gone once it's let go" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const Zoom = struct {
        fov: f32 = 0.95,

        fn read(x: *@This(), _: W.EntityId, to: *W.Camera) bool {
            to.* = std.mem.zeroes(W.Camera);
            to.fov = x.fov;
            return true;
        }

        fn write(x: *@This(), _: W.EntityId, from: W.Camera) !void {
            x.fov = @floatCast(from.fov);
        }
    };
    var zoom: Zoom = .{};
    var body: Body = .{ .health = 5 };
    const e = t.all(0).addEntity(handleOf(&body));
    const cameras = t.components(W.Camera, 0, "Wraith.Camera");
    const map = cameras.map(.init(&zoom, Zoom.read));
    putAfter(map, &zoom, Zoom.write);
    try map.add(e, .{ .held = .onTop });
    _ = t.now(W.Camera, cameras, e);
    t.tick();
    var to = t.now(W.Camera, cameras, e).?;
    to.fov += 1e-10;
    try cameras.set(e, to);
    try cameras.hold(e, .pinned);
    t.tick();
    try testing.expectEqual(.pinned, cameras.held(e));
    try testing.expectEqual(0.95, zoom.fov);
    _ = t.now(W.Camera, cameras, e);
    t.tick();
    try cameras.letGo(e);
    try testing.expectEqual(null, cameras.held(e));
}

test "a held edit waits while there's nothing to put it on" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const Zoom = struct {
        fov: f32 = 1,
        is_there: bool = true,

        fn read(x: *@This(), _: W.EntityId, to: *W.Camera) bool {
            to.* = std.mem.zeroes(W.Camera);
            to.fov = x.fov;
            return true;
        }

        fn write(x: *@This(), _: W.EntityId, from: W.Camera) !void {
            if (!x.is_there) return error.NotFound;
            x.fov = @floatCast(from.fov);
        }
    };
    var zoom: Zoom = .{};
    var body: Body = .{ .health = 5 };
    const e = t.all(0).addEntity(handleOf(&body));
    const cameras = t.components(W.Camera, 0, "Wraith.Camera");
    const map = cameras.map(.init(&zoom, Zoom.read));
    putAfter(map, &zoom, Zoom.write);
    try map.add(e, .{ .held = .onTop });
    _ = t.now(W.Camera, cameras, e);
    t.tick();
    var to = t.now(W.Camera, cameras, e).?;
    to.fov = 2;
    try cameras.set(e, to);
    try cameras.hold(e, .pinned);
    t.tick();
    try testing.expectEqual(2, zoom.fov);
    zoom.is_there = false;
    t.tick();
    t.tick();
    try testing.expectEqual(.pinned, cameras.held(e));
    zoom.is_there = true;
    zoom.fov = 1;
    t.tick();
    try testing.expectEqual(2, zoom.fov);
    try cameras.letGo(e);
}

test "held edits are put on the game's after each update, and drives are pinned" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const health = t.components(Health, 1, "Example.Health");
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = b.scene.addEntity(handleOf(&body));
    try b.health.add(e, .{ .held = .onTop });
    _ = t.now(Health, health, e);
    t.tick();

    // On top of the game's new value
    try health.set(e, .{ .now = 8 });
    t.ticking();
    try testing.expectEqual(5, body.health);
    body.health = 10;
    t.tick();
    try testing.expectEqual(13, body.health);
    try testing.expectEqual(13, t.now(Health, health, e).?.now);

    // Pinned, it goes back to the value from then
    try health.hold(e, .pinned);
    body.health = 1;
    t.tick();
    try testing.expectEqual(13, body.health);

    // Unpinned, it stays there, then follows the game
    try testing.expectEqual(13, body.after(&t, 20));
    try health.hold(e, .onTop);
    try testing.expectEqual(13, body.after(&t, 20));
    try testing.expectEqual(18, body.after(&t, 25));
    try testing.expectEqual(23, body.after(&t, 30));

    // With `once`, the game can change it again
    try health.hold(e, .once);
    body.health = 2;
    t.tick();
    try testing.expectEqual(2, body.health);

    // The Inspector pins by name. Null goes back to what `add` said, and so does letting go
    const s = t.all(1);
    try s.holdNamed(e, "Example.Health", .pinned);
    try testing.expectEqual(W.Held.pinned, health.held(e).?);
    const infos = (try t.view().components(e));
    for (infos) |x| if (std.mem.eql(u8, x.name.slice(), "Example.Health")) try testing.expectEqual(W.Held.pinned, x.held.get().?);
    try health.hold(e, null);
    try testing.expectEqual(W.Held.onTop, health.held(e).?);
    try health.hold(e, .pinned);
    try s.letGoNamed(e, "Example.Health");
    try testing.expect(health.held(e) == null);
    try health.set(e, .{ .now = 1 });
    try testing.expectEqual(W.Held.onTop, health.held(e).?);

    // Driven, then set from the game's value before that
    var other: Body = .{ .health = 2 };
    const o = b.scene.addEntity(handleOf(&other));
    try b.health.add(o, .{});
    const drive = health.drive(o, "");
    drive.set(Health{ .now = 50 });
    t.tick();
    t.tick();
    try testing.expectEqual(50, other.health);
    try testing.expectEqual(2, health.undriven(o).?.now);
    try health.set(o, .{ .now = 60 });
    try health.hold(o, .onTop);
    drive.drop();
    t.ticking();
    other.health = 0;
    t.tick();
    try testing.expectEqual(58, other.health);

    try testing.expectEqual(W.Held.onTop, health.held(o).?);
    try health.letGo(o);
    try testing.expect(health.held(o) == null);
    t.ticking();
    try testing.expectEqual(0, other.health);
    t.tick();
    try testing.expectEqual(0, other.health);
    try testing.expectError(error.ReadOnly, t.components(Weather, 1, "Example.Weather").hold(game, .pinned));
}

test "an edit on top is off while the game updates, so what the game leaves alone isn't moved twice" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const health = t.components(Health, 1, "Example.Health");
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = b.scene.addEntity(handleOf(&body));
    try b.health.add(e, .{ .held = .onTop });
    _ = t.now(Health, health, e);
    t.tick();

    // Dragged between taking edits off and putting them on
    for ([_]i32{ 6, 7, 9, 8 }) |to| {
        t.ticking();
        try testing.expectEqual(5, body.health);
        try health.set(e, .{ .now = to });
        t.tick();
        try testing.expectEqual(to, body.health);
    }

    // The game's own changes add up
    for (1..4) |i| {
        t.ticking();
        body.health += 10;
        t.tick();
        try testing.expectEqual(8 + 10 * @as(i32, @intCast(i)), body.health);
    }

    // Let go, it has the game's value. Edited once, it stays
    try health.letGo(e);
    t.ticking();
    try testing.expectEqual(35, body.health);
    t.tick();
    try testing.expectEqual(35, body.health);
    _ = t.now(Health, health, e);
    t.tick();
    try health.set(e, .{ .now = 40 });
    t.tick();
    try testing.expectEqual(40, body.health);
    try health.hold(e, .once);
    t.ticking();
    try testing.expectEqual(40, body.health);
}

test "edits go in and come out where a plugin says, and are what's read all along" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const health = t.components(Health, 1, "Example.Health");
    var b: Bodies = .{ .scene = t.all(0), .health = t.components(Health, 0, "Example.Health") };
    var body: Body = .{ .health = 5 };
    const e = b.scene.addEntity(handleOf(&body));
    const drawn = b.health.map(.init(&b, Bodies.read));
    try testing.expectError(error.Failed, drawn.rollback(W.DrawUi, .after, .init(&b, Bodies.write)));
    try drawn.apply(W.DrawUi, .before, .init(&b, Bodies.write));
    try testing.expectError(error.Failed, drawn.apply(W.DrawUi, .on, .init(&b, Bodies.write)));
    try drawn.rollback(W.DrawUi, .after, .init(&b, Bodies.write));
    try drawn.add(e, .{ .held = .onTop });
    try testing.expectError(error.Failed, drawn.apply(W.DrawUi, .before, .init(&b, Bodies.write)));
    _ = t.now(Health, health, e);
    t.tick();
    try health.set(e, .{ .now = 8 });
    for ([_]i32{ 5, 20, 20 }) |now| {
        t.ticking();
        try testing.expect(body.health == 5 or body.health == 20);
        body.health = now;
        t.tick();
        try testing.expectEqual(now, body.health);
        t.begin(W.DrawUi);
        try testing.expectEqual(now + 3, body.health);
        t.end(W.DrawUi);
        try testing.expectEqual(now, body.health);
        _ = t.now(Health, health, e);
        t.tick();
        try testing.expectEqual(now, body.health);
        try testing.expectEqual(now + 3, t.now(Health, health, e).?.now);
        try testing.expectEqual(now + 3, health.raw(e).?.now);
    }

    // The game's change while an edit is on stays. Pinned edits come off too
    t.begin(W.DrawUi);
    body.health = 50;
    t.end(W.DrawUi);
    try testing.expectEqual(50, body.health);
    try health.hold(e, .pinned);
    t.begin(W.DrawUi);
    try testing.expectEqual(23, body.health);
    t.end(W.DrawUi);
    try testing.expectEqual(50, body.health);

    // On in one phase and off in another
    try health.hold(e, .onTop);
    const between = b.health.map(.init(&b, Bodies.read));
    try between.apply(W.Update, .after, .init(&b, Bodies.write));
    try between.rollback(W.DrawUi, .before, .init(&b, Bodies.write));
    try between.add(e, .{ .held = .onTop });
    body.health = 60;
    t.ticking();
    try testing.expectEqual(60, body.health);
    t.tick();
    const on = body.health;
    try testing.expect(on != 60);
    t.begin(W.DrawUi);
    try testing.expectEqual(60, body.health);
    t.end(W.DrawUi);

    // Not taken off in a round, so not put on twice
    for (0..2) |_| {
        t.tick();
        try testing.expectEqual(on, body.health);
    }

    between.drop();
    try testing.expectEqual(60, body.health);
}

test "applied and never taken out, it stays, and it's put on what the game works out anew" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = .{ .scene = t.all(0), .health = t.components(Health, 0, "Example.Health") };
    var body: Body = .{ .health = 5 };
    const e = b.scene.addEntity(handleOf(&body));
    const x = b.health.map(.init(&b, Bodies.read));
    try x.apply(W.DrawUi, .on, .init(&b, Bodies.write));
    try x.add(e, .{ .held = .pinned });
    _ = t.now(Health, b.health, e);
    t.tick();
    try b.health.set(e, .{ .now = 8 });
    for ([_]i32{ 5, 6 }) |now| {
        body.health = now;
        t.tick();
        try testing.expectEqual(now, body.health);
        t.begin(W.DrawUi);
        t.end(W.DrawUi);
        try testing.expectEqual(8, body.health);
    }

    try b.health.letGo(e);
    t.begin(W.DrawUi);
    t.end(W.DrawUi);
    try testing.expectEqual(6, body.health);
}

test "a held one that nothing reads is held when it's set, each time" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = .{ .scene = t.all(0), .health = t.components(Health, 0, "Example.Health") };
    var body: Body = .{ .health = 5 };
    const e = b.scene.addEntity(handleOf(&body));
    const x = b.health.map(.init(&b, Bodies.read));
    try x.apply(W.DrawUi, .on, .init(&b, Bodies.write));
    try x.add(e, .{ .held = .pinned });
    for ([_]i32{ 8, 9 }) |to| {
        // Long enough for the value to stop updating
        for (0..200) |_| t.tick();
        try b.health.set(e, .{ .now = to });
        for ([_]i32{ 5, 6 }) |now| {
            body.health = now;
            t.tick();
            t.begin(W.DrawUi);
            t.end(W.DrawUi);
            try testing.expectEqual(to, body.health);
        }
    }

    try b.health.letGo(e);
    t.begin(W.DrawUi);
    t.end(W.DrawUi);
    try testing.expectEqual(6, body.health);
}

/// Must match `example_skry`.
const Bones = extern struct {
    pub const skry_type: Skry.TypeId = .{ .name = .from("Example.Bones"), .hash = 1 };
};

test "a round of a pipeline with fields only has the edits of its own entities, whatever others are doing" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    try t.h.plugins[0].things.phases.see(&t.h.plugins[0].things, t.plugins[0].checked.seen());
    const phases = t.h.plugins[0].phases();
    const skinning = phases.table.?.providePipeline(phases.self, t.idOf(0, "Example.Skinning"));
    const bones = phases.provide(Bones);
    var b: Bodies = .{ .scene = t.all(0), .health = t.components(Health, 0, "Example.Health") };
    const x = b.health.map(.init(&b, Bodies.read));
    try x.apply(Bones, .on, .init(&b, Bodies.write));
    try x.rollback(Bones, .after, .init(&b, Bodies.write));
    var bodies: [2]Body = .{ .{ .health = 5 }, .{ .health = 50 } };
    var entities: [2]W.EntityId = undefined;
    for (&bodies, &entities) |*body, *e| {
        e.* = b.scene.addEntity(handleOf(body));
        try x.add(e.*, .{ .held = .onTop });
        _ = t.now(Health, b.health, e.*);
    }
    t.tick();
    try b.health.set(entities[0], .{ .now = 8 });
    try b.health.set(entities[1], .{ .now = 60 });
    try testing.expect(b.scene.readIn(Bones, .on).table == null);

    const Skinner = struct {
        skinning: @TypeOf(skinning),
        bones: W.ProvidedPhase,
        body: *Body,
        entity: W.EntityId,
        game: i32,
        by: i32,
        wrong: u32 = 0,

        fn run(k: *@This()) void {
            for (0..100) |_| {
                k.skinning.table.?.begin(k.skinning.self, @ptrCast(&k.entity));
                if (k.body.health != k.game) k.wrong += 1;
                k.bones.begin();
                if (k.body.health != k.game + k.by) k.wrong += 1;
                k.bones.end();
                k.skinning.table.?.end(k.skinning.self);
                if (k.body.health != k.game) k.wrong += 1;
            }
        }
    };
    var skinners: [2]Skinner = undefined;
    for (&skinners, &bodies, entities, [_]i32{ 3, 10 }) |*k, *body, e, by| k.* = .{ .skinning = skinning, .bones = bones, .body = body, .entity = e, .game = body.health, .by = by };
    // Only one of them, so the other is unchanged
    skinning.table.?.begin(skinning.self, @ptrCast(&entities[0]));
    bones.begin();
    try testing.expectEqual(8, bodies[0].health);
    try testing.expectEqual(50, bodies[1].health);
    bones.end();
    skinning.table.?.end(skinning.self);
    try testing.expectEqual(5, bodies[0].health);

    const other = try std.Thread.spawn(.{}, Skinner.run, .{&skinners[1]});
    skinners[0].run();
    other.join();
    for (skinners) |k| try testing.expectEqual(0, k.wrong);
    // Edits are off, but reads still include them
    t.tick();
    try testing.expectEqual(8, t.now(Health, b.health, entities[0]).?.now);
    x.drop();
    try testing.expectEqual(5, bodies[0].health);
}

test "the game's value without its edits is what it had, moved by what it did since" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = try b.add(&body);
    _ = t.now(Health, b.health, e);
    t.tick();
    try testing.expectEqual(null, b.health.unedited(t.view(), e));
    try b.health.set(e, .{ .now = 8 });
    t.tick();
    _ = t.now(Health, b.health, e);
    t.tick();
    try testing.expectEqual(8, t.now(Health, b.health, e).?.now);
    try testing.expectEqual(5, b.health.unedited(t.view(), e).?.now);
    const all = t.view().edits();
    try testing.expectEqual(1, all.len);
    try testing.expectEqual(e, all[0].entity);
    try testing.expectEqualStrings("Example.Health", all[0].component.slice());
    body.health = 9;
    t.tick();
    try testing.expectEqual(9, t.now(Health, b.health, e).?.now);
    try testing.expectEqual(6, b.health.unedited(t.view(), e).?.now);
    try b.health.set(e, b.health.unedited(t.view(), e).?);
    t.tick();
    _ = t.now(Health, b.health, e);
    t.tick();
    _ = t.now(Health, b.health, e);
    try testing.expectEqual(null, b.health.unedited(t.view(), e));
}

test "the scene's read where the newest says" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = try b.add(&body);
    _ = t.now(Health, b.health, e);
    t.tick();
    const later = t.all(1).readIn(W.DrawUi, .on);
    body.health = 6;
    t.tick();
    try testing.expectEqual(5, t.now(Health, b.health, e).?.now);
    t.begin(W.DrawUi);
    t.end(W.DrawUi);
    try testing.expectEqual(6, t.now(Health, b.health, e).?.now);
    later.drop();
    body.health = 7;
    t.tick();
    try testing.expectEqual(7, t.now(Health, b.health, e).?.now);
}

test "what's unpinned follows the game from where it was, also once driven again, and undoing all of it is the game's" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const health = t.components(Health, 1, "Example.Health");
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = b.scene.addEntity(handleOf(&body));
    try b.health.add(e, .{ .held = .onTop });
    _ = t.now(Health, health, e);
    t.tick();

    // Dropped twice, while the game's value moves
    for ([_]i32{ 50, 70 }, [_]i32{ 10, 30 }) |to, game_| {
        const drive = health.drive(e, "");
        drive.set(Health{ .now = to });
        try testing.expectEqual(to, body.after(&t, game_));
        try health.set(e, .{ .now = to });
        try health.hold(e, .pinned);
        drive.drop();
        try testing.expectEqual(to, body.after(&t, game_ + 5));
    }
    try health.hold(e, null);
    try testing.expectEqual(70, body.after(&t, 35));
    try testing.expectEqual(72, body.after(&t, 37));

    // Pinned where it is now, then follows from there
    try health.hold(e, .pinned);
    try testing.expectEqual(72, body.after(&t, 50));
    try health.hold(e, null);
    try testing.expectEqual(74, body.after(&t, 52));

    // Edited once, it's pinned at the game's current value
    try health.hold(e, .once);
    t.ticking();
    _ = t.now(Health, health, e);
    body.health = 90;
    t.tick();
    try testing.expectEqual(90, t.now(Health, health, e).?.now);
    try health.hold(e, .pinned);
    try testing.expectEqual(90, body.after(&t, 95));

    try health.letGo(e);
    try testing.expectEqual(37, body.after(&t, 37));
}

const Spot = extern struct { x: f32 = 0, y: f32 = 0 };
const Trail = extern struct { n: i32 = 0, spots: W.Collections.List(Spot) };

const Trails = struct {
    scene: W.Scene,
    asked: usize = 0,

    fn read(x: *Trails, entity: W.EntityId, into: *Trail) bool {
        const spots = (at([]const Spot, x.scene, entity) orelse return false).*;
        x.asked += 1;
        into.n = @intCast(spots.len);
        if (!into.spots.resize(spots.len)) return false;
        @memcpy(into.spots.items(), spots);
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
    const trails = mine.map(.init(&x, Trails.read));
    try testing.expectError(error.ReadOnly, trails.apply(W.Update, .after, .init(&x, Trails.write)));
    const e = x.scene.addEntity(handleOf(&there));
    try mine.add(e, .{});
    _ = t.now(Trail, theirs, e);
    t.tick();

    const before = t.now(Trail, theirs, e).?;
    try testing.expectEqualSlices(Spot, there, before.spots.items());
    // The frame owns the list, so it can't be resized
    try testing.expect(!before.spots.resize(0));
    there = &spots;
    t.tick();
    try testing.expectEqual(3, before.spots.items().len);
    try testing.expectEqual(40, t.now(Trail, theirs, e).?.spots.items().len);

    // Once every frame was used, they have the room they need
    for (0..8) |_| {
        t.tick();
        _ = t.now(Trail, theirs, e);
    }
    there = spots[0..5];
    t.tick();
    const now = t.now(Trail, theirs, e).?;
    try testing.expectEqual(5, now.n);
    try testing.expectEqualSlices(Spot, there, now.spots.items());

    there = spots[0..7];
    const raw = theirs.raw(e).?;
    try testing.expectEqual(7, raw.n);
    try testing.expectEqualSlices(Spot, there, raw.spots.items());
    try testing.expectEqual(5, now.spots.items().len);

    // Its list is a copy, so the next read doesn't change it
    there = spots[0..2];
    try testing.expectEqual(2, theirs.raw(e).?.spots.items().len);
    try testing.expectEqualSlices(Spot, spots[0..7], raw.spots.items());

    // A panel has its own copy, even once it's gone from the scene
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = @import("../collections/list.zig");
    var shown = (try t.scene.shownNow(arena.allocator(), &.{e}, "Example.Trail")).?;
    defer shown.release();
    there = spots[0..0];
    for (0..8) |_| {
        _ = t.now(Trail, theirs, e);
        t.tick();
    }
    const in = try shown.value.field(1);
    try testing.expectEqual(5, list.lenOf(in).?);
    try testing.expectEqual(2, try (try list.elementOf(in, 4).?.field(1)).decimal());
    try testing.expect(list.elementOf(in, 5) == null);
}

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
    try groups.add(game, .{});

    try testing.expect(groups.raw(game) == null);
    Groups.at = &Groups.one;
    _ = t.now(Groups, groups, game);
    t.tick();
    const values = (try t.view().components(game))[0].values.slice();
    const names = [_][]const u8{ "groups[0].rate", "groups[0].step", "groups[1].rate", "groups[1].step", "count" };
    try testing.expectEqual(names.len, values.len);
    for (names, values) |name, v| try testing.expectEqualStrings(name, v.name.slice());
    try testing.expectEqualStrings("Groups 1 Rate", values[2].label.slice());
    try testing.expectEqual(3, t.now(Groups, groups, game).?.count);

    // Writes only what changed
    try t.all(1).setNamed(game, "Example.Groups", "groups[1].rate", .of(.{ .number = 0.5 }));
    Groups.one.groups[1].secret = 9;
    t.tick();
    try testing.expectEqual(0.5, Groups.one.groups[1].rate);
    try testing.expectEqual(1, Groups.one.groups[0].rate);
    try testing.expectEqual(9, Groups.one.groups[1].secret);
    try testing.expectEqual(77, Groups.one.before);

    try groups.add(game, .{ .readOnly = true });
    try testing.expectError(error.ReadOnly, groups.set(game, .{}));
    try groups.remove(game);
    try testing.expect(groups.raw(game) == null);
}

test "what's live only counts as changed once its value is another" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = try b.add(&body);
    _ = t.now(Health, b.health, e);
    t.tick();
    _ = t.now(Health, b.health, e).?;
    const first = b.health.changes(t.held, e);
    try testing.expect(first != 0);
    for (0..4) |_| {
        t.tick();
        _ = t.now(Health, b.health, e).?;
        try testing.expectEqual(first, b.health.changes(t.held, e));
    }
    body.health = 6;
    t.tick();
    _ = t.now(Health, b.health, e).?;
    try testing.expect(b.health.changes(t.held, e) != first);

    var spots: [3]Spot = @splat(.{ .x = 1, .y = 2 });
    var there: []const Spot = &spots;
    var x: Trails = .{ .scene = t.all(0) };
    const trails = t.components(Trail, 0, "Example.Trail");
    _ = trails.map(.init(&x, Trails.read));
    const other = x.scene.addEntity(handleOf(&there));
    try trails.add(other, .{});
    _ = t.now(Trail, trails, other);
    t.tick();
    _ = t.now(Trail, trails, other).?;
    const listed = trails.changes(t.held, other);
    t.tick();
    _ = t.now(Trail, trails, other).?;
    try testing.expectEqual(listed, trails.changes(t.held, other));
    spots[2].y = 3;
    t.tick();
    _ = t.now(Trail, trails, other).?;
    try testing.expect(trails.changes(t.held, other) != listed);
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
    t.tick();
    try testing.expect(t.now(Health, b.health, e) == null);
    for (0..3) |n| {
        body.health = @intCast(n);
        for (0..4) |_| t.tick();
        try testing.expectEqual(body.health, t.now(Health, b.health, e).?.now);
        try testing.expectEqual(1, (try t.held.components(e)).len);
    }
}

test "what's live stays there while a panel shows it, though it isn't looked at" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    t.scene.beat_ns = 0;
    var b: Bodies = undefined;
    b.start(&t);
    var body: Body = .{ .health = 5 };
    const e = try b.add(&body);
    const kind = try t.scene.kindNamed("Example.Health");
    try t.scene.show(kind, &.{ e, e });
    t.scene.hide(kind, &.{e});
    for (0..8) |_| t.tick();
    try testing.expectEqual(5, t.now(Health, b.health, e).?.now);
    t.scene.hide(kind, &.{e});
    for (0..8) |_| t.tick();
    try testing.expect(t.now(Health, b.health, e) == null);
}

test "tools list each thing once, by kind, without what's not drawn or not for players" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const scene = t.all(0);
    var bodies: [4]u8 = undefined;
    var all: [4]W.EntityId = undefined;
    for (&bodies, &all) |*body, *to| to.* = scene.addEntity(handleOf(body));
    const player, const other, const unsafe, const under = all;
    const characters = scene.components(W.Character);
    for (all[0..3]) |one| try characters.give(one, .{});
    try scene.components(W.PlayerCharacter).give(player, .{});
    try characters.give(under, .{});
    try scene.components(W.Parent).give(under, .{ .entity = unsafe });
    const unsafes = scene.components(W.NotForPlayers);
    try unsafes.give(unsafe, .{ .isAllowed = true });

    const listed = struct {
        fn of(t_: *Test, options: W.ListOptions, want: []const W.EntityId) !void {
            t_.tick();
            const v = t_.view();
            const got = v.listed(options);
            try testing.expectEqual(want.len, got.len);
            for (got, want) |*x, y| try testing.expectEqual(y, x.entity);
            for (want) |y| try testing.expect(v.canList(y, options));
        }
    }.of;
    try listed(&t, .{}, &.{ player, other });
    try testing.expectEqualStrings("Wraith.PlayerCharacter", t.view().listed(.{})[0].component.slice());
    try testing.expectEqualStrings("Characters", t.view().listed(.{})[1].group.slice());
    try listed(&t, .{ .unsafe = .allowed }, &all);

    const undrawn = scene.components(W.NotDrawn);
    try undrawn.give(other, .{});
    try listed(&t, .{}, &.{player});
    try testing.expect(!t.view().canList(other, .{}));
    try listed(&t, .{ .notDrawn = true }, &.{ player, other });
    try undrawn.remove(other);
    try unsafes.give(unsafe, .{});
    try listed(&t, .{ .unsafe = .allowed }, &.{ player, other });
    try listed(&t, .{ .unsafe = .all }, &all);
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
    try t.components(Marked, 0, "Example.Marked").set(other, .{});
    t.tick();
    const v = t.view();
    try testing.expectEqualSlices(W.EntityId, &.{one}, v.havingNamed("Example.Health"));
    try testing.expectEqualSlices(W.EntityId, &.{other}, v.havingNamed("Example.Marked"));
    try testing.expectEqual(0, v.havingNamed("Example.Missing").len);
    try testing.expect(v.hasNamed(one, "Example.Health") and !v.hasNamed(other, "Example.Health"));
    try testing.expect(!v.hasNamed(one, "Example.Missing"));
    var seen: usize = 0;
    for (v.types()) |x| {
        if (std.mem.eql(u8, x.name.slice(), "Example.Health")) {
            try testing.expectEqualStrings("heart", x.icon.slice());
            try testing.expect(x.filters and x.hidden and x.entities == 1 and !x.listed and x.order == 0);
            seen += 1;
        }
        if (std.mem.eql(u8, x.name.slice(), "Example.Marked")) {
            try testing.expect(x.icon.len == 0 and !x.filters and !x.hidden and x.entities == 1 and x.listed and x.order == -2);
            try testing.expectEqualStrings("Marks", x.group.slice());
            seen += 1;
        }
    }
    try testing.expectEqual(2, seen);
    t.tick();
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

    // Read from the first update after it's used. A view keeps its values
    const v = t.all(1).view();
    try testing.expect(health.read(v, all[0]) == null);
    t.tick();
    const read = health.read(v, all[0]).?;
    for (1..4) |n| {
        bodies[0].health = @intCast(n);
        t.tick();
        _ = health.read(v, all[0]);
    }
    try testing.expectEqual(0, read.now);
    try testing.expectEqual(3, kind.live.waiting().count);

    v.drop();
    const w = t.all(1).view();
    defer w.drop();
    _ = health.read(w, all[0]);
    t.tick();
    try testing.expectEqual(1, kind.live.waiting().count);
    try testing.expectEqual(3, health.read(w, all[0]).?.now);
    const frames = kind.live.spare.items.len + kind.live.retired.items.len;
    for (0..3) |_| {
        t.tick();
        _ = health.read(w, all[0]);
    }
    try testing.expectEqual(frames, kind.live.spare.items.len + kind.live.retired.items.len);

    // Not read once nothing asks
    for (0..2) |_| t.tick();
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
    for (0..2) |_| t.tick();
    const kind = try t.scene.kindNamed("Example.Health");
    try testing.expectEqual(600, kind.live.count());
    for (&bodies) |*x| b.scene.removeEntity(handleOf(x));
    try testing.expectEqual(0, kind.live.count());
    for (&bodies) |*x| _ = try b.add(x);
    for (0..2) |_| t.tick();
    try testing.expectEqual(600, kind.live.count());
    try testing.expectEqual(600, rows.all().len);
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
    try t.components(Marked, 1, "Example.Marked").set(all[1], .{});

    const rows = t.query(Hurt, 1, "Example.Hurt").open(.frame);
    try testing.expect(rows.table != null);
    try testing.expectEqual(0, rows.all().len);
    // Opening the query asks for live values, which arrive with the next update
    for (0..2) |_| t.tick();
    const first = rows.changes();
    var seen = rows.all();
    try testing.expectEqual(3, seen.len);
    for (seen) |row| {
        const i = std.mem.findScalar(W.EntityId, &all, row.entity).?;
        try testing.expectEqual(bodies[i].health, row.health.now);
        try testing.expectEqual(i == 1, row.mark.get() != null);
    }

    bodies[0].health = 1;
    b.scene.removeEntity(handleOf(&bodies[2]));
    t.tick();
    try testing.expect(rows.changes() != first);
    seen = rows.all();
    try testing.expectEqual(2, seen.len);
    for (seen) |row| if (row.entity == all[0]) try testing.expectEqual(1, row.health.now);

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
    try testing.expectEqual(3, s.fromId(next).?.get().?.number);
    try testing.expectEqual(next, t.all(1).fromHandle(.of(.{ .number = 3 })));

    // It exists until both plugins remove it
    try testing.expectEqual(one, t.all(1).addEntity(.of(.{ .number = 2 })));
    s.removeEntity(.of(.{ .number = 2 }));
    try testing.expectEqual(2, s.fromId(one).?.get().?.number);
    t.unload(1);
    try testing.expect(s.fromId(one) == null);

    // Found by the text's contents, not its address
    var text = "town".*;
    const town = s.addEntity(.of(.{ .text = .from(&text) }));
    text = "cave".*;
    try testing.expectEqual(town, s.fromHandle(.of(.{ .text = .from("town") })));
    try testing.expectEqualStrings("town", s.fromId(town).?.get().?.text.slice());
    try testing.expect(s.addEntity(.of(.{ .text = .from(&text) })) != town);
}

const Placed = struct {
    scene: W.Scene,
    places: W.Components(W.Transform),

    fn start(p: *Placed, t: *Test) void {
        p.* = .{ .scene = t.all(0), .places = t.components(W.Transform, 0, "Wraith.Transform") };
        putAfter(p.places.map(.init(p, read)), p, write);
    }

    fn read(p: *Placed, entity: W.EntityId, into: *W.Transform) bool {
        into.* = (at(W.Transform, p.scene, entity) orelse return false).*;
        return true;
    }

    fn write(p: *Placed, entity: W.EntityId, to: W.Transform) !void {
        (at(W.Transform, p.scene, entity) orelse return error.NotFound).* = to;
    }
};

test "an entity whose object's freed waits for the next one, with what's on it" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var p: Placed = undefined;
    p.start(&t);
    const s = p.scene;
    const away = t.components(W.Detached, 0, "Wraith.Detached");
    const names = t.components(W.Name, 0, "Wraith.Name");
    const Named = struct {
        var asked: usize = 0;

        var scene: W.Scene = .none;

        fn read(_: W.EntityId, into: *W.Name) bool {
            asked += 1;
            const text: [*]u8 = @ptrCast(scene.lent().alloc(2, 1, 0) orelse return false);
            text[0..2].* = "it".*;
            into.* = .{ .text = .from(text[0..2]) };
            return true;
        }
    };
    Named.asked = 0;
    Named.scene = s;
    try testing.expect(s.lent().table == null);
    _ = names.map(.from(Named.read));
    var places = [_]W.Transform{ .{ .position = .init(1, 0, 0) }, .{ .position = .init(5, 0, 0) } };
    const e = s.addEntity(handleOf(&places[0]));
    try p.places.add(e, .{ .held = .onTop });
    try names.add(e, .{});
    // Read once something asks
    _ = p.places.read(t.view(), e);
    t.tick();
    var moved = p.places.read(t.view(), e).?.*;
    moved.position.x += 2;
    try p.places.set(e, moved);
    t.tick();
    try testing.expectEqual(3, places[0].position.x);
    try testing.expectEqual(1, Named.asked);

    // It exists without a handle, and its object isn't read
    s.detachHandle(W.Update, handleOf(&places[0]), 2);
    places[0].position.x = 100;
    try testing.expect(s.fromId(e) == null and s.find(handleOf(&places[0])) == null);
    // Visible at once, as the game can make another object this frame
    try testing.expectEqualSlices(W.EntityId, &.{e}, t.view().having(W.Detached));
    try testing.expect(t.view().has(W.Detached, e));
    t.tick();
    try testing.expectEqual(100, places[0].position.x);
    try testing.expect(away.read(t.view(), e) != null);
    try testing.expectEqualStrings("it", names.read(t.view(), e).?.text.slice());
    names.reread(e);
    t.tick();
    try testing.expectEqualStrings("it", names.read(t.view(), e).?.text.slice());
    try testing.expectEqual(1, Named.asked);

    // The next object gets its edit, on top of its own position
    try s.attachHandle(e, handleOf(&places[1]));
    try testing.expectEqual(e, s.fromHandle(handleOf(&places[1])));
    t.tick();
    try testing.expect(away.read(t.view(), e) == null);
    try testing.expectEqual(7, places[1].position.x);
    try testing.expectEqual(100, places[0].position.x);
    try testing.expectEqual(2, Named.asked);

    // Another entity has that object, so it isn't moved to it
    const other = s.addEntity(handleOf(&places[0]));
    try testing.expectError(error.Failed, s.attachHandle(e, handleOf(&places[0])));
    try testing.expectError(error.NotFound, s.attachHandle(@fromBackingInt(9999), .of(.{ .number = 5 })));
    try testing.expectEqual(handleOf(&places[1]).get().?.pointer, s.fromId(e).?.get().?.pointer);
    // An entity only asked for gives way
    _ = s.fromHandle(.of(.{ .number = 5 }));
    try testing.expect(s.find(.of(.{ .number = 5 })) == null);
    try s.attachHandle(other, .of(.{ .number = 5 }));
    try testing.expectEqual(other, s.find(.of(.{ .number = 5 })).?);
    try testing.expectEqual(5, s.fromId(other).?.get().?.number);

    // Not attached again, so it's removed after two whole rounds
    s.detachHandle(W.Update, handleOf(&places[1]), 2);
    for (0..2) |_| t.tick();
    try testing.expect(t.view().exists(e));
    t.tick();
    try testing.expect(!t.view().exists(e));
    try testing.expect(t.view().exists(other));
}

/// Must match `example_skry`.
const Joints = extern struct { first: ?*u32 = null, n: u32 = 0 };

const Joined = struct {
    data: W.EntityData(Joints) = .none,
    gone: u32 = 0,
    seen: u32 = 0,

    fn start(j: *Joined, t: *Test, plugin: usize) void {
        j.data = skry.cast(W.EntityData(Joints), t.plugins[plugin].scene.entityData(t.idOf(plugin, "Example.Joints")));
        j.data.removed(.init(j, wentAway));
    }

    fn wentAway(j: *Joined, _: W.EntityId, x: *Joints) void {
        j.gone += x.n;
    }

    fn see(j: *Joined, entity: W.EntityId, x: *Joints) void {
        j.seen += x.n;
        if (x.n == 2) j.data.remove(entity);
    }
};

test "an entity's data stays where it is until the entity goes, or what has it does" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const s = t.all(0);
    var mine: Joined = .{};
    mine.start(&t, 0);
    var theirs: Joined = .{};
    theirs.start(&t, 1);
    try testing.expect(mine.data.table != null);
    var number: u32 = 7;
    var bodies: [4]u8 = undefined;
    var all: [4]W.EntityId = undefined;
    for (&bodies, &all, 1..) |*body, *e, n| {
        e.* = s.addEntity(handleOf(body));
        try mine.data.add(e.*, .{ .first = &number, .n = @intCast(n) });
    }
    try theirs.data.add(all[0], .{ .n = 100 });
    {
        const figures = s.figures().data.slice();
        try testing.expectEqual(2, figures.len);
        try testing.expectEqualStrings("Example.Joints", figures[0].type.slice());
        try testing.expectEqualStrings(t.plugins[0].scene.things.id, figures[0].plugin.slice());
        try testing.expectEqual(@sizeOf(Joints), figures[0].bytes);
        try testing.expectEqualSlices(W.EntityId, &all, figures[0].entities.slice());
        try testing.expectEqualSlices(W.EntityId, all[0..1], figures[1].entities.slice());
        const said = s.dataOf(all[0]);
        try testing.expectEqual(2, said.len);
        try testing.expectEqualStrings("{\"first\": null, \"n\": 100}", said[1].value.slice());
        try testing.expectEqual(1, s.dataOf(all[1]).len);
    }
    const one = mine.data.get(all[0]).?;
    try testing.expectEqual(&number, one.first);
    one.n = 10;
    try testing.expectEqual(10, mine.data.get(all[0]).?.n);
    try testing.expectError(error.Failed, mine.data.add(all[0], .{}));
    try testing.expectError(error.NotFound, mine.data.add(@fromBackingInt(9999), .{}));

    // The second removes itself during the call
    mine.data.each(.init(&mine, Joined.see));
    try testing.expectEqual(10 + 2 + 3 + 4, mine.seen);
    try testing.expectEqual(2, mine.gone);
    try testing.expectEqual(null, mine.data.get(all[1]));
    try testing.expectEqual(one, mine.data.get(all[0]).?);

    // Detached, so its data stays until it's removed
    s.detachHandle(W.Update, handleOf(&bodies[2]), 1);
    try testing.expectEqual(3, mine.data.get(all[2]).?.n);
    for (0..2) |_| t.tick();
    try testing.expectEqual(null, mine.data.get(all[2]));
    try testing.expectEqual(5, mine.gone);

    s.removeEntity(handleOf(&bodies[0]));
    try testing.expectEqual(null, mine.data.get(all[0]));
    try testing.expectEqual(15, mine.gone);
    try testing.expectEqual(100, theirs.gone);

    // The other plugin's data goes with the entity
    try theirs.data.add(all[3], .{ .n = 1 });
    t.unload(0);
    try testing.expectEqual(19, mine.gone);
    try testing.expectEqual(101, theirs.gone);
    try testing.expectEqual(null, theirs.data.get(all[3]));
}

test "detaching waits for reads on other threads, not its own" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const Slow = struct {
        scene: W.Scene,
        started: os.sync.Signal = .{},
        go: os.sync.Signal = .{},
        done: os.atomic.Value(bool) = .init(false),
        frees: ?W.GameHandle = null,

        fn read(x: *@This(), entity: W.EntityId, into: *W.Transform) bool {
            // The game can free the object while it's read
            if (x.frees) |handle| {
                x.scene.detachHandle(W.Update, handle, 1);
                return x.scene.fromId(entity) != null;
            }
            x.started.set();
            _ = x.go.wait(null);
            into.* = .{};
            x.done.store(true, .release);
            return true;
        }

        fn run(places: W.Components(W.Transform), entity: W.EntityId) void {
            _ = places.raw(entity);
        }

        fn later(x: *@This()) void {
            io.sleep(.fromMilliseconds(20), .awake) catch {};
            x.go.set();
        }
    };
    var slow: Slow = .{ .scene = t.all(0) };
    const places = t.components(W.Transform, 0, "Wraith.Transform");
    _ = places.map(.init(&slow, Slow.read));
    var body: u8 = 0;
    const e = slow.scene.addEntity(handleOf(&body));
    try places.add(e, .{});
    const reader = try std.Thread.spawn(.{}, Slow.run, .{ places, e });
    _ = slow.started.wait(null);
    const letting = try std.Thread.spawn(.{}, Slow.later, .{&slow});
    slow.scene.detachHandle(W.Update, handleOf(&body), 1);
    try testing.expect(slow.done.load(.acquire));
    reader.join();
    letting.join();

    try slow.scene.attachHandle(e, handleOf(&body));
    slow.frees = handleOf(&body);
    Slow.run(places, e);
    try testing.expect(slow.scene.fromId(e) == null);
}

test "what's pointed at is all that's ahead with what's asked for, the nearest first" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var p: Placed = undefined;
    p.start(&t);
    var places = [_]W.Transform{ .{ .position = .init(0, 0, 5) }, .{ .position = .init(0, 0, 9) }, .{ .position = .init(3, 0, 4) } };
    var all: [places.len]W.EntityId = undefined;
    for (&places, &all) |*x, *e| {
        e.* = p.scene.addEntity(handleOf(x));
        try p.places.add(e.*, .{});
    }
    try t.components(Marked, 1, "Example.Marked").set(all[1], .{});
    const ray: W.Ray = .{ .from = .init(0, 0, 0), .direction = .init(0, 0, 1) };
    const any: skry.ConstSlice(skry.String) = .empty;
    const marked: []const skry.String = &.{.from("Example.Marked")};
    {
        // Requested now, and there after the next update
        const v = t.view();
        try testing.expectEqual(0, v.hitNamed(ray, any.slice()).len);
    }
    t.tick();
    const v = t.view();
    try testing.expectEqualSlices(W.EntityId, all[0..2], v.hitNamed(ray, any.slice()));
    try testing.expectEqualSlices(W.EntityId, all[1..2], v.hitNamed(ray, marked));
    try testing.expectEqualSlices(W.EntityId, all[0..2], v.hit(W.Transform, ray));

    // Ones with a box come first, however far away
    try t.components(W.Bounds, 0, "Wraith.Bounds").give(all[1], .{ .min = .init(-1, -1, 8), .max = .init(1, 1, 10) });
    _ = t.view().hitNamed(ray, any.slice());
    t.tick();
    const later = t.view();
    try testing.expectEqualSlices(W.EntityId, &.{ all[1], all[0] }, later.hitNamed(ray, any.slice()));
    try testing.expectEqualSlices(W.EntityId, &all, v.having(W.Transform));
    try testing.expect(v.hitNamed(.{ .from = .init(0, 0, 0), .direction = .init(0, 1, 0) }, any.slice()).len == 0);
}

test "what's pointed at among many is read a part at a time, and as it was till its turn" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var p: Placed = undefined;
    p.start(&t);
    var places: [100]W.Transform = undefined;
    for (&places, 0..) |*x, i| {
        x.* = .{ .position = .init(0, 0, @floatFromInt(i + 1)) };
        try p.places.add(p.scene.addEntity(handleOf(x)), .{});
    }
    const ray: W.Ray = .{ .from = .init(0, 0, 0), .direction = .init(0, 0, 1) };
    const Seen = struct {
        fn count(of: *Test, at_: W.Ray) usize {
            const v = of.view();
            return v.hitNamed(at_, &.{}).len;
        }
    };
    try testing.expectEqual(0, Seen.count(&t, ray));
    t.tick();
    try testing.expectEqual(places.len / 2, Seen.count(&t, ray));
    t.tick();
    try testing.expectEqual(places.len, Seen.count(&t, ray));
    // They leave the ray in turns
    for (&places) |*x| x.position.x = 50;
    t.tick();
    try testing.expectEqual(places.len / 2, Seen.count(&t, ray));
    t.tick();
    try testing.expectEqual(0, Seen.count(&t, ray));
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
    try p.places.add(e, .{});
    _ = t.now(W.Transform, places, e);
    t.tick();

    // Dragged while the game keeps moving it
    for ([_]f64{ 1.7, 4.3, 10.1 }) |x| {
        var to = t.now(W.Transform, places, e).?;
        to.position.x = x;
        try places.set(e, to);
        t.tick();
        try testing.expectEqual(x, body.position.x);
        body.position.z += 1;
        _ = t.now(W.Transform, places, e);
        t.tick();
    }
    h.step("Move");
    try testing.expectEqual(6, body.position.z);
    h.undo();
    h.redo();
    h.undo();
    t.tick();
    try testing.expectEqual(0.1, body.position.x);
    try testing.expectEqual(6, body.position.z);
    t.tick();

    // From where the game has moved it since
    h.redo();
    t.tick();
    t.tick();
    try testing.expectEqual(10.1, body.position.x);
    body.position.x += 5;
    t.tick();
    h.undo();
    t.tick();
    try testing.expectApproxEqAbs(5.1, body.position.x, 1e-5);
    try testing.expectEqual(6, body.position.z);
    t.tick();

    // Redo turns it by the same amount, whichever way it faces now
    const math = @import("lib_math");
    const quarter: math.Quatd = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 1);
    _ = t.now(W.Transform, places, e);
    t.tick();
    var to = t.now(W.Transform, places, e).?;
    to.rotation = quarter;
    try places.set(e, to);
    h.step("Turn");
    t.tick();
    const over: math.Quatd = .fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, 0.5);
    body.rotation = quarter.mul(over);
    t.tick();
    h.undo();
    t.tick();
    try testing.expectApproxEqAbs(1, @abs(body.rotation.dot(over)), 1e-5);
    t.tick();

    // Nothing to undo on a removed entity
    _ = t.now(W.Transform, places, e);
    t.tick();
    to = t.now(W.Transform, places, e).?;
    to.position = first.position;
    try places.set(e, to);
    h.step("Back");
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
    if (try t.scene.shownNow(a, &both, "Example.Health")) |x| {
        var first = x;
        first.release();
    }
    t.tick();
    for ([_]bool{ true, false }, [_][2]@TypeOf(body.health){ .{ 80, 50 }, .{ 80, 80 } }) |dragged, ends| {
        var now = (try t.scene.shownNow(a, &both, "Example.Health")).?;
        defer now.release();
        try testing.expectEqual(1, now.others.len);
        const to = try @import("skry_dyn").fill.make(a, now.value.unit, now.value.variant, now.value.type);
        const field = try to.field(0);
        try field.setInt(80);
        // Typed, it starts from a value it no longer has
        if (!dragged) {
            try b.health.set(both[1], .{ .now = 70 });
            t.tick();
            for (both) |one| _ = t.now(Health, b.health, one);
            t.tick();
        }
        try t.scene.alter(&both, "Example.Health", &.{ .label = "Now", .of = .of(now.value), .path = &.{0}, .to = .{ .value = field }, .dragged = dragged }, by);
        t.tick();
        for (both) |one| _ = t.now(Health, b.health, one);
        t.tick();
        try testing.expectEqual(ends, .{ body.health, other.health });
    }
}

test "a part's the same each time it's added, and gone with its entity" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = t.all(0);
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
    const is = p.part(arm).?;
    try testing.expectEqual(one, is.entity);
    try testing.expectEqualStrings("Example.Health", is.component.slice());
    try testing.expectEqual(5, is.handle.get().?.number);

    p.removeEntity(handleOf(&bodies[0]));
    try testing.expect(p.part(arm) == null);
}

test "a part that isn't listed any more is gone for its plugin, and comes back as the same, with its edits" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = t.all(0);
    var body: Body = .{ .health = 1 };
    const e = p.addEntity(handleOf(&body));
    const Model = struct {
        ids: [3]W.PartId = undefined,
        count: usize = 2,
        is_loading: bool = false,
        bones: [3]W.Bone = undefined,

        fn read(m: *@This(), _: W.EntityId, into: *W.Skeleton) bool {
            if (m.is_loading) return false;
            for (&m.bones, m.ids) |*to, id| to.* = .{ .id = id, .name = .from("bone"), .parent = .none };
            into.bones = .from(m.bones[0..m.count]);
            return true;
        }
    };
    var model: Model = .{};
    const mine = t.components(W.Skeleton, 0, "Wraith.Skeleton");
    const theirs = t.components(W.Skeleton, 1, "Wraith.Skeleton");
    const handles = [_]W.GameHandle{ .of(.{ .number = 1 }), .of(.{ .number = 2 }), .of(.{ .number = 3 }) };
    for (&model.ids, handles) |*id, h| id.* = mine.addPart(e, h);
    const hip, const knee, const foot = model.ids;
    const reads = mine.map(.init(&model, Model.read));
    defer reads.drop();
    try mine.add(e, .{});
    t.tick();
    // A part that isn't listed yet may have been added after the read
    try testing.expect(p.part(foot) != null);
    const overrides = t.components(W.SkeletonOverride, 0, "Wraith.SkeletonOverride");
    try overrides.set(e, .{ .bones = .from(&[_]W.BoneOverride{.{ .bone = knee, .position = .from(Vec3d.init(1, 2, 3)) }}) });

    model.count = 1;
    mine.reread(e);
    t.tick();
    try testing.expect(p.part(hip) != null);
    try testing.expect(p.part(knee) == null);
    try testing.expect(p.part(foot) == null);

    // Back with the same id, so the edit still applies
    try testing.expectEqual(knee, mine.addPart(e, handles[1]));
    model.count = 2;
    mine.reread(e);
    t.tick();
    const of = (t.now(W.SkeletonOverride, overrides, e) orelse return error.NoOverride).bones.slice()[0].bone;
    try testing.expectEqual(knee, of);
    try testing.expect(p.part(of) != null);

    // None for now, like while loading, keeps them. Another plugin's stay too
    _ = theirs.addPart(e, handles[1]);
    model.is_loading = true;
    mine.reread(e);
    t.tick();
    try testing.expect(p.part(hip) != null);
    model = .{ .ids = model.ids, .count = 1 };
    mine.reread(e);
    t.tick();
    try testing.expect(p.part(knee) != null);

    try mine.remove(e);
    try testing.expect(p.part(hip) == null);
}

test "the selection has what's picked in order, each once, without what's gone, the same for each plugin, and tells who watches it" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = t.all(0);
    var bodies: [2]Body = @splat(.{ .health = 1 });
    const one = p.addEntity(handleOf(&bodies[0]));
    const two = p.addEntity(handleOf(&bodies[1]));
    const selection = p.selection();
    const Watching = struct {
        n: os.atomic.Value(u32) = .init(0),

        fn hear(x: *@This()) void {
            _ = x.n.fetchAdd(1, .acq_rel);
        }

        fn wait(x: *@This(), n: u32) !void {
            for (0..2500) |_| {
                if (x.n.load(.acquire) >= n) return;
                os.thread.sleepMs(2);
            }
            return error.NotHeard;
        }
    };
    var heard: Watching = .{};
    const watch = selection.changed(.init(&heard, Watching.hear));
    const arm: W.Pick = .{ .entity = one, .part = .from(t.components(Health, 0, "Example.Health").addPart(one, .of(.{ .number = 5 }))) };
    selection.set(&[_]W.Pick{ .{ .entity = one }, .{ .entity = two }, .{ .entity = one } });
    try heard.wait(1);
    const times = heard.n.load(.acquire);
    selection.toggle(arm);
    try heard.wait(times + 1);
    try testing.expectEqual(3, selection.all().len);
    try testing.expectEqual(3, t.all(1).selection().all().len);
    try testing.expectEqual(arm.part.get().?, selection.all()[2].part.get().?);
    selection.toggle(.{ .entity = one });
    try testing.expectEqual(two, selection.all()[0].entity);
    const changes = selection.changes();
    selection.set(&[_]W.Pick{ .{ .entity = two }, arm });
    try testing.expectEqual(changes, selection.changes());
    watch.drop();
    const last = heard.n.load(.acquire);
    p.removeEntity(handleOf(&bodies[1]));
    try testing.expectEqual(1, selection.all().len);
    selection.set(&.{});
    try testing.expectEqual(0, selection.all().len);
    try testing.expectEqual(last, heard.n.load(.acquire));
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
    try t.components(Marked, 0, "Example.Marked").set(one, .{});
    try t.components(Marked, 0, "Example.Marked").set(two, .{});
    try t.components(Pace, 0, "Example.Pace").set(two, .{});

    const Section = struct {
        count: usize = 0,
        last: ?W.EntityId = null,
        clicks: u32 = 0,

        fn draw(x: *@This(), ui: Ui.View, picks: []const W.Pick) void {
            x.count = picks.len;
            x.last = picks[picks.len - 1].entity;
            ui.button("Do it", .init(x, click));
        }

        fn click(x: *@This()) void {
            x.clicks += 1;
        }
    };
    const Shower = struct {
        of: W.ToolDetails,
        picks: []const W.Pick,
        tab: []const u8 = "",

        fn build(x: *@This(), ui: Ui.View) void {
            x.of.show(ui, x.what(), x.tab);
        }

        fn what(x: *const @This()) W.Detailed {
            return .of(.{ .picks = .from(x.picks) });
        }
    };
    var shows: ToolDetails = .{ .things = &t.h.plugins[0].things, .scene = &t.plugins[0].scene, .arena = .init(testing.allocator) };
    defer shows.deinit();
    shows.takes(W.Player.skry_type);
    var adds: PluginDetails = .{ .things = &t.h.plugins[1].things, .scene = &t.plugins[1].scene };
    const mine: W.ToolDetails = .from(&shows);
    const theirs: W.Details = .from(&adds);
    var late: Section = .{};
    var early: Section = .{};
    var parts: Section = .{};
    _ = theirs.addNamed(W.Player, "Example.Marked", .{ .title = .from("Late"), .order = 5 }, .init(&late, Section.draw));
    const first = theirs.addNamed(W.Player, "Example.Marked", .{ .without = .from("Example.Pace"), .title = .from("Early") }, .init(&early, Section.draw));
    _ = theirs.addNamed(W.Player, "Example.Health", .{ .title = .from("Parts"), .order = 9 }, .init(&parts, Section.draw));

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

    // For another audience
    var other: Section = .{};
    _ = theirs.addNamed(W.Author, "Example.Marked", .{ .title = .from("Other"), .tab = .from("Other") }, .init(&other, Section.draw));

    try testing.expectEqual(0, mine.tabs(shower.what()).len);
    try testing.expect(mine.hasNamed("Example.Health") and !mine.hasNamed("Example.Pace"));

    // Each tab once with its sections, titled unless there's only one with the same name
    var more: Section = .{};
    const second = theirs.addNamed(W.Player, "Example.Pace", .{ .title = .from("Speed"), .tab = .from("Speed"), .order = 9 }, .init(&more, Section.draw));
    const nothing: W.Detailed = .of(.{ .picks = .empty });
    const tabs = mine.tabs(shower.what());
    try testing.expectEqual(1, tabs.len);
    try testing.expectEqualStrings("Speed", tabs[0].slice());
    try testing.expectEqual(0, mine.tabs(nothing).len);
    late.count = 0;
    shower.tab = "Speed";
    panel.changed();
    panel.run();
    const titled = panel.tree.?.root.first.?;
    try testing.expect(titled.what != .section and titled.next == null);
    try testing.expectEqualStrings("1 of 2", titled.first.?.what.text);
    try testing.expectEqual(1, more.count);
    try testing.expectEqual(0, late.count);
    shower.tab = "";
    second.drop();

    const was = mine.changes(shower.what());
    try testing.expectEqual(was, mine.changes(shower.what()));
    first.changed();
    const now = mine.changes(shower.what());
    try testing.expect(now != was);
    // A bone goes to sections for its component, and its entity to the others, once
    shower.picks = &.{ .{ .entity = one }, arm };
    early.count = 0;
    early.last = null;
    panel.changed();
    panel.run();
    try testing.expectEqual(1, early.count);
    try testing.expectEqual(one, early.last);
    try testing.expectEqual(null, panel.tree.?.root.first.?.corner);
    early.count = 0;
    shower.picks = &.{arm};
    try testing.expect(mine.changes(shower.what()) != now);
    panel.changed();
    panel.run();
    try testing.expectEqual(1, early.count);
    try testing.expectEqualStrings("Early", panel.tree.?.root.first.?.what.section);
    const again = panel.tree.?.root.first.?.next.?.next.?;
    try testing.expectEqualStrings("Parts", again.what.section);
    try testing.expectEqual(1, parts.count);
    try testing.expect(mine.changes(shower.what()) != mine.changes(nothing));

    // Its click isn't called once the plugin is gone, though the button is still shown
    const button = again.first.?.id;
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
    try testing.expectEqual(mine.changes(nothing), mine.changes(shower.what()));
}

test "state isn't edited as the plugin that applies it set it, and goes back to that" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const Applies = struct {
        fn apply(_: *@This(), _: W.EntityId, _: ?Marked) W.SceneError {
            return @fromBackingInt(0);
        }
    };
    var applies: Applies = .{};
    const theirs = t.components(Marked, 1, "Example.Marked");
    const mine = t.components(Marked, 0, "Example.Marked");
    _ = theirs.apply(.init(&applies, Applies.apply));
    try theirs.set(game, .{});
    try testing.expectEqual(0, t.view().edits().len);
    try mine.remove(game);
    t.letGo();
    try testing.expectEqual(1, t.view().edits().len);
    try t.all(0).letGoNamed(game, "Example.Marked");
    t.letGo();
    try testing.expectEqual(0, t.view().edits().len);
    try testing.expect(t.now(Marked, mine, game) != null);

    // On other entities it's always an edit
    const e = t.all(1).addEntity(.of(.{ .text = .from("example.mob") }));
    try mine.set(e, .{});
    t.letGo();
    try testing.expectEqual(1, t.view().edits().len);
    try mine.letGo(e);
    t.letGo();
    try testing.expectEqual(0, t.view().edits().len);
    try testing.expectEqual(null, t.now(Marked, mine, e));
    t.unload(1);
}

test "a toggle gives the game its state, as a step, while something applies it, till its plugin unloads" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var shows: ToolDetails = .{ .things = &t.h.plugins[0].things, .scene = &t.plugins[0].scene, .arena = .init(testing.allocator) };
    defer shows.deinit();
    shows.takes(W.Player.skry_type);
    var adds: PluginDetails = .{ .things = &t.h.plugins[1].things, .scene = &t.plugins[1].scene };
    const mine: W.ToolDetails = .from(&shows);
    const theirs: W.Details = .from(&adds);
    const none = mine.toggleChanges();
    try testing.expect(theirs.addToggleNamed(W.Player, "Example.Pace", 1).table != null);
    try testing.expect(theirs.addToggleNamed(W.Player, "Example.Marked", 0).table != null);
    try testing.expectEqual(none, mine.toggleChanges());

    const Shower = struct {
        of: W.ToolDetails,

        fn build(x: *@This(), ui: Ui.View) void {
            x.of.showToggles(ui);
        }

        fn marked(_: *@This(), _: W.EntityId, _: ?Marked) W.SceneError {
            return @fromBackingInt(0);
        }

        fn woken(_: *anyopaque) void {}
    };
    var shower: Shower = .{ .of = mine };
    const marks = t.components(Marked, 1, "Example.Marked");
    _ = marks.apply(.init(&shower, Shower.marked));
    const off = mine.toggleChanges();
    try testing.expect(off != none);

    const panel = try kit.Panel.create(.{ .a = testing.allocator, .build = .init(&shower, Shower.build), .wake = .{ .ctx = &shower, .func = Shower.woken } });
    defer panel.destroy();
    panel.run();
    // One button with its command, as nothing applies the other
    const button = panel.tree.?.root.first.?;
    try testing.expectEqual(null, button.next.?.next);
    panel.lock.lock();
    _ = panel.say(button.id, .clicked, false);
    panel.lock.unlock();
    panel.run();
    try testing.expect(t.now(Marked, marks, game) != null);
    try testing.expect(mine.toggleChanges() != off);
    try testing.expectEqualStrings("Marked", t.plugins[0].history.undoes().slice());
    t.plugins[0].history.undo();
    try testing.expectEqual(off, mine.toggleChanges());
    t.letGo();
    t.unload(1);
    try testing.expectEqual(none, mine.toggleChanges());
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
            var now = (try x.scene.shownNow(in, &.{entity}, "Example.Health")).?;
            defer now.release();
            try x.scene.alter(&.{entity}, "Example.Health", &.{ .label = "Now", .of = .of(now.value), .path = &.{0}, .to = .{ .back = try now.start.?.field(0) } }, pending);
        }

        fn start(x: *Test, in: std.mem.Allocator, entity: W.EntityId) !?i128 {
            var now: Values.Now = (try x.scene.shownNow(in, &.{entity}, "Example.Health")).?;
            defer now.release();
            return try (try (now.start orelse return null).field(0)).int();
        }
    };
    if (try t.scene.shownNow(a, &.{e}, "Example.Health")) |x| {
        var first = x;
        first.release();
    }
    t.tick();
    try testing.expectEqual(null, try Put.start(&t, a, e));
    try b.health.set(e, .{ .now = 80 });
    try testing.expectEqual(50, try Put.start(&t, a, e));
    t.tick();
    _ = t.now(Health, b.health, e);
    body.health -= 10;
    t.tick();
    try testing.expectEqual(40, try Put.start(&t, a, e));
    t.plugins[0].history.step("Heal");
    body.health -= 5;
    t.tick();
    try Put.back(&t, a, e, by);
    t.tick();
    _ = t.now(Health, b.health, e);
    t.tick();
    try testing.expectEqual(35, body.health);
    try testing.expectEqual(null, try Put.start(&t, a, e));

    // Restoring is a step too
    t.plugins[0].history.step("Back");
    t.plugins[0].history.undo();
    t.tick();
    _ = t.now(Health, b.health, e);
    t.tick();
    try testing.expectEqual(65, body.health);
    try testing.expectEqual(35, try Put.start(&t, a, e));
    t.plugins[0].history.undo();
    t.tick();
    _ = t.now(Health, b.health, e);
    t.tick();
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
    try t.all(0).addNamed(game, name.slice());
    h.step("Add Hide HUD");
    try t.all(0).removeNamed(game, name.slice());
    h.step("Remove Hide HUD");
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

    // Adding and removing at once changes nothing
    try t.all(0).addNamed(game, name.slice());
    try t.all(0).removeNamed(game, name.slice());
    h.step("Nothing");
    try testing.expectEqualStrings("Remove Hide HUD", h.undoes().slice());
}

test "a plugin's steps are set aside and done again, but for those left out or under another's" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const h = &t.plugins[0].history;
    const mine = t.components(Weather, 0, "Example.Weather");
    const theirs = t.components(Weather, 1, "Example.Weather");
    const hud = t.components(W.HideHud, 0, "Wraith.HideHud");
    const speeds = t.components(W.Speed, 0, "Wraith.Speed");
    try mine.set(game, .{ .wind = 0.1, .name = .from("a") });
    h.step("First");
    try theirs.set(game, .{ .wind = 0.2, .name = .from("b") });
    t.plugins[1].history.step("Theirs");
    try mine.set(game, .{ .wind = 0.3, .name = .from("c") });
    h.step("Second");
    try hud.set(game, .{});
    h.step("Hide");
    try speeds.set(game, .{ .simulation = 0.5 });
    h.step("Slow");
    try speeds.set(game, .{ .simulation = 0.25 });
    h.step("Slower");
    h.undo();
    const but = [_]skry.String{.from("Wraith.HideHud")};
    for (0..2) |_| {
        h.setAside(&but);
        // The other plugin's value is over this one
        try testing.expectEqual(0.2, t.now(Weather, mine, game).?.wind);
        try testing.expect(t.now(W.HideHud, hud, game) != null);
        try testing.expect(speeds.undriven(game) == null);
        try testing.expectEqualStrings("Hide", h.undoes().slice());
        try testing.expect(h.redoes().optional() == null);
        try testing.expectEqual(3, h.steps().len);
        t.plugins[1].history.restore();
        try testing.expectEqual(3, h.steps().len);
        h.restore();
        try testing.expectEqual(0.3, t.now(Weather, mine, game).?.wind);
        try testing.expectEqual(0.5, speeds.undriven(game).?.simulation);
        try testing.expectEqualStrings("Slow", h.undoes().slice());
        try testing.expectEqualStrings("Slower", h.redoes().slice());
    }
    h.redo();
    try testing.expectEqual(0.25, speeds.undriven(game).?.simulation);
    h.setAside(&but);
    t.plugins[1].history.forgetAside();
    h.restore();
    try testing.expectEqual(0.25, speeds.undriven(game).?.simulation);
    h.setAside(&but);
    h.forgetAside();
    h.restore();
    try testing.expect(speeds.undriven(game) == null);
    try speeds.set(game, .{ .simulation = 0.5 });
    h.step("Slow");
    h.setAside(&but);
    t.letGo();
}

test "a mark is passed over by undo and redo, gone to, and replaced by one right after it" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const h = &t.plugins[0].history;
    const speeds = t.components(W.Speed, 0, "Wraith.Speed");
    h.mark("Closed");
    h.mark("Opened");
    try speeds.set(game, .{ .simulation = 0.5 });
    h.step("Slow");
    h.mark("Middle");
    try speeds.set(game, .{ .simulation = 0.25 });
    h.step("Slower");
    const marks = marks: {
        const all = h.steps().slice();
        try testing.expectEqual(4, all.len);
        for ([_][]const u8{ "Slower", "Middle", "Slow", "Opened" }, all) |title, x| try testing.expectEqualStrings(title, x.title.slice());
        try testing.expectEqual(0, all[1].changes.len);
        break :marks [_]u64{ all[1].id, all[3].id };
    };
    h.undo();
    try testing.expectEqual(0.5, speeds.undriven(game).?.simulation);
    try testing.expectEqualStrings("Slow", h.undoes().slice());
    h.undo();
    try testing.expect(speeds.undriven(game) == null);
    try testing.expect(h.undoes().optional() == null);

    // To one before it, then back to one after
    h.goTo(marks[0]);
    try testing.expectEqual(0.5, speeds.undriven(game).?.simulation);
    try testing.expect(!h.steps().slice()[0].isUndone);
    try testing.expectEqualStrings("Slower", h.redoes().slice());
    h.redo();
    try testing.expectEqual(0.25, speeds.undriven(game).?.simulation);
    h.goTo(marks[1]);
    try testing.expect(speeds.undriven(game) == null);
    h.goTo(marks[0]);
    try testing.expectEqual(0.5, speeds.undriven(game).?.simulation);

    // A mark doesn't clear what can be redone
    h.mark("Later");
    try testing.expectEqualStrings("Slower", h.redoes().slice());
    h.setAside(&.{});
    try testing.expect(speeds.undriven(game) == null);
    try testing.expectEqual(1, h.steps().len);
    h.restore();
    try testing.expectEqual(0.5, speeds.undriven(game).?.simulation);
    try testing.expectEqualStrings("Slower", h.redoes().slice());
}

test "what another plugin changes in a plugin's tool is set aside with it" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const speeds = t.components(W.Speed, 0, "Wraith.Speed");
    const weather = t.components(Weather, 0, "Example.Weather");
    const first = &t.plugins[0].history;
    const second = &t.plugins[1].history;
    try speeds.set(game, .{ .simulation = 0.5 });
    _ = try t.history.step(&first.pending, first.things.id, .{ .plugin = second.things.id, .key = "studio", .title = "Studio" }, "Slow", false);
    try weather.set(game, .{ .wind = 0.1, .name = .from("a") });
    first.step("Wind");
    {
        const all = first.steps().slice();
        try testing.expect(all[0].tool.get() == null);
        try testing.expectEqualStrings("Studio", all[1].tool.get().?.title.slice());
    }
    second.setAside(&.{});
    try testing.expect(speeds.undriven(game) == null);
    try testing.expectEqual(0.1, t.now(Weather, weather, game).?.wind);
    // Only the plugin that set it aside brings it back
    first.restore();
    try testing.expect(speeds.undriven(game) == null);
    second.restore();
    try testing.expectEqual(0.5, speeds.undriven(game).?.simulation);
}

const Slot = extern struct { bag: skry.String, n: i32 };
const Item = extern struct { name: skry.String, count: i32 };

const Bag = extern struct { items: skry.ConstSlice(Item), raw: skry.ConstSlice(u8), best: skry.Opt(Item) };

test "a step is gone to, back or on, and says what it made different" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const h = &t.plugins[0].history;
    const bags = skry.cast(W.Changes(Slot, Bag), h.of(t.idOf(0, "Example.Slot"), t.idOf(0, "Example.Bag")));
    var heard: Heard = .{};
    const handling = bags.handle(.init(&heard, struct {
        fn set(x: *Heard, _: Slot, _: ?Bag, to: ?Bag) void {
            x.add("{d} ", .{to.?.items.len});
        }
    }.set));
    defer handling.drop();
    const all = [_]Item{ .{ .name = .from("a"), .count = 1 }, .{ .name = .from("b"), .count = 2 }, .{ .name = .from("c"), .count = 3 } };
    const of: Slot = .{ .bag = .from("x"), .n = 1 };
    var ids: [3]u64 = undefined;
    for (&ids, 0..) |*id, n| {
        const was: Bag = .{ .items = .from(all[0..n]), .raw = .from(&[_]u8{ 1, 0xAB }), .best = .none };
        bags.changed(of, was, Bag{ .items = .from(all[0 .. n + 1]), .raw = was.raw, .best = .none });
        h.step("More");
        id.* = h.steps().slice()[0].id;
    }
    const seen = h.changes();
    h.goTo(ids[0]);
    try heard.is("2 1 ");
    try testing.expect(h.changes() != seen);
    h.goTo(ids[0]);
    h.goTo(ids[2]);
    h.goTo(0);
    try heard.is("2 1 2 3 2 1 0 ");
    h.goTo(99);
    h.goTo(ids[1]);
    try heard.is("2 1 2 3 2 1 0 1 2 ");
    try testing.expect(h.steps().slice()[0].id == ids[1] and h.steps().slice()[2].id == ids[2]);

    // Inserting in the middle doesn't change the items after it
    bags.changed(of, Bag{ .items = .from(all[1..]), .raw = .from(&[_]u8{ 1, 0xAB }), .best = .none }, Bag{ .items = .from(&[_]Item{ all[1], all[0], all[2] }), .raw = .from(&[_]u8{2}), .best = .from(all[2]) });
    h.step("Put in");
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
            return skry.cast(W.Changes(Of, V), x.plugins[0].history.of(x.idOf(0, of), x.idOf(0, v)));
        }
    };
    const items = Has.changes(&t, Slot, Item, "Example.Slot", "Example.Item");
    var heard: Heard = .{};
    const Set = struct {
        fn set(x: *Heard, of: Slot, from: ?Item, to: ?Item) void {
            x.add("{s}{d}:{d}>{d} ", .{ of.bag.slice(), of.n, if (from) |i| i.count else 0, if (to) |i| i.count else 0 });
        }
    };
    const one: Slot = .{ .bag = .from("a"), .n = 1 };
    const two: Slot = .{ .bag = .from("a"), .n = 2 };

    // Nothing handles it yet, so there's nothing to undo
    items.changed(one, null, Item{ .name = .from("x"), .count = 1 });
    h.step("Nothing");
    try testing.expect(h.undoes().optional() == null);
    const handling = items.handle(.init(&heard, Set.set));
    try testing.expect(items.handle(.init(&heard, Set.set)).table == null);

    // Repeating the same change is one step, and scene changes are included
    items.changed(one, null, Item{ .name = .from("x"), .count = 1 });
    items.changed(one, Item{ .name = .from("x"), .count = 1 }, Item{ .name = .from("x"), .count = 5 });
    items.changed(two, Item{ .name = .from("y"), .count = 2 }, null);
    try t.all(0).addNamed(game, "Wraith.HideHud");
    h.step("Pick up");
    const step = h.steps().slice()[0];
    try testing.expectEqual(3, step.changes.len);
    try testing.expectEqualStrings("Example.Slot", step.changes.slice()[0].kind.slice());
    try testing.expectEqualStrings("{\"bag\":\"a\",\"n\":1}", step.changes.slice()[0].of.slice());
    h.undo();
    try heard.is("a2:0>2 a1:5>0 ");
    try testing.expectEqualStrings("Pick up", h.redoes().slice());
    h.redo();
    try heard.is("a2:0>2 a1:5>0 a1:0>5 a2:2>0 ");

    // Typed letters merge into one step, until something else is done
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
        items.changed(one, was, now);
        if (i < 2) h.join("Type") else h.step("Type");
    }
    try testing.expectEqual(count + 2, h.steps().len);
    h.undo();
    h.undo();
    try heard.is("a2:0>2 a1:5>0 a1:0>5 a2:2>0 a1:13>12 a1:12>10 ");
    try went.is("Type- Type- ");
    items.changed(one, typed[0], typed[1]);
    h.join("Type");
    items.changed(one, typed[1], typed[0]);
    h.join("Type");
    try testing.expectEqual(count, h.steps().len);
    watching.drop();

    // Scene changes still work once the other kind is removed
    handling.drop();
    try testing.expectEqual(1, h.steps().slice()[0].changes.len);
    h.undo();
    try heard.is("a2:0>2 a1:5>0 a1:0>5 a2:2>0 a1:13>12 a1:12>10 ");
    try went.is("Type- Type- ");
    _ = items.handle(.init(&heard, Set.set));
    items.changed(one, null, Item{ .name = .from("x"), .count = 1 });
    h.step("Last");

    const Pointer = extern struct { at: ?*anyopaque };
    const none = Has.changes(&t, Slot, Pointer, "Example.Slot", "Example.Pointer");
    try testing.expect(none.handle(.none).table == null);
    try testing.expectEqualStrings("can't get Example.Slot with Example.Pointer: it contains a pointer, function or object, which can't be copied", t.h.log.at(t.h.log.entries.len - 1).?.message);
    t.unload(0);
    try testing.expect(t.plugins[1].history.undoes().optional() == null);
}

/// Records what a watch reports, as + or - and the entity.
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
    const watching = t.all(0).watchNamed("", .init(&entities, Ear.added), .init(&entities, Ear.removed));
    _ = t.all(1).watchNamed("Example.Health", .init(&healths, Ear.added), .init(&healths, Ear.removed));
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
    try testing.expectError(error.NotFound, scene.make("Example.Missing", "wraith", "Wraith.NoSuchType", .init(&place, Reading.read), .none));
    try testing.expectError(error.Invalid, scene.make("Example.not a name", "wraith", "Wraith.Transform", .init(&place, Reading.read), .none));
    const made = try scene.make("Example.Placed", "wraith", "Wraith.Transform", .init(&place, Reading.read), .none);
    const e = scene.addEntity(handleOf(&place));
    try made.add(e);
    // Read after the next update
    _ = try t.view().components(e);
    t.tick();
    const infos = (try t.view().components(e));
    try testing.expectEqualStrings("Example.Placed", infos[0].name.slice());
    for (infos[0].values.slice()) |v| if (std.mem.eql(u8, v.name.slice(), "position.y")) try testing.expectEqual(2, v.value.get().?.number);
    try testing.expect(for (infos[0].values.slice()) |v| {
        if (std.mem.eql(u8, v.name.slice(), "rotation.w")) break v.value.get().?.number == 1;
    } else false);
    made.drop();
    try testing.expectEqual(0, (try t.view().components(e)).len);
    scene.removeEntity(handleOf(&place));
}

/// A metre-wide box at each actor's id, and a model that uses its children's.
const Boxes = struct {
    reader: Reader,
    bounds: W.Components(W.Bounds),
    marks: W.Components(W.BoundsFromChildren),
    model: ?*const Actor = null,

    fn start(b: *Boxes, t: *Test) void {
        b.reader.start(t);
        b.bounds = t.components(W.Bounds, 0, "Wraith.Bounds");
        b.marks = t.components(W.BoundsFromChildren, 0, "Wraith.BoundsFromChildren");
        _ = b.bounds.map(.init(b, box));
        _ = b.marks.map(.init(b, marked));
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
    var host: WorkedOutBounds = .{};
    host.start(t.all(1));
    defer host.stop();
    const e = try b.reader.add(&model);
    try b.marks.add(e, .{});
    for ([_]*Actor{ &body, &face }) |x| try b.bounds.add(try b.reader.add(x), .{});
    const boxes = t.components(W.Bounds, 1, "Wraith.Bounds");
    // Takes a while, as watches run in the host's task and children's boxes come after the model's
    try expectBounds(&t, boxes, e, .{ .min = .init(2, 0, 0), .max = .init(6, 1, 1) });
    try b.marks.remove(e);
    try expectBounds(&t, boxes, e, null);
}

test "one marked for its pose's bounds has the box around its placed bones, with some for its skin" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const Posed = struct {
        fn read(_: W.EntityId, into: *W.Pose) bool {
            if (!into.bones.resize(3)) return false;
            @memcpy(into.bones.items(), &[_]Mat4d{ .translation(.init(1, 2, 3)), .identity, .translation(.init(-1, 4, 3)) });
            return true;
        }
    };
    var host: WorkedOutBounds = .{};
    host.start(t.all(1));
    defer host.stop();
    var body: Body = .{ .health = 1 };
    const e = t.all(0).addEntity(handleOf(&body));
    const poses = t.components(W.Pose, 0, "Wraith.Pose");
    _ = poses.map(.from(Posed.read));
    try poses.add(e, .{});
    const marks = t.components(W.BoundsFromPose, 0, "Wraith.BoundsFromPose");
    try marks.give(e, .{ .skin = 0.5 });
    const boxes = t.components(W.Bounds, 1, "Wraith.Bounds");
    try expectBounds(&t, boxes, e, .{ .min = .init(-1.5, 1.5, 2.5), .max = .init(1.5, 4.5, 3.5) });
    try marks.remove(e);
    try expectBounds(&t, boxes, e, null);
}

fn expectBounds(t: *Test, boxes: W.Components(W.Bounds), entity: W.EntityId, want: ?W.Bounds) !void {
    for (0..1000) |_| {
        if (std.meta.eql(t.now(W.Bounds, boxes, entity), want)) return;
        t.tick();
        os.thread.sleepMs(2);
    }
    try testing.expectEqual(want, t.now(W.Bounds, boxes, entity));
}

/// One clip of 2 seconds, on every entity with the actor.
const Clips = struct {
    reader: Reader,
    clips: W.Components(W.AnimationClips),
    id: W.PartId = @fromBackingInt(0),

    fn start(x: *Clips, t: *Test) void {
        x.reader.start(t);
        x.clips = t.components(W.AnimationClips, 0, "Wraith.AnimationClips");
        _ = x.clips.map(.init(x, read));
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
    try x.clips.add(e, .{});
    t.tick();
    const s = t.all(1);
    try testing.expectEqual(1, s.played(e, .{ .clip = x.id, .at = 3 }));
    try testing.expectEqual(2, s.played(e, .{ .clip = x.id, .at = 2 }));
    try testing.expectEqual(2, s.played(e, .{ .clip = x.id, .at = 3, .loops = false }));
    // Not one of its clips, so its length is unknown
    try testing.expectEqual(3, s.played(e, .{ .clip = @fromBackingInt(99), .at = 3 }));
    try testing.expectEqual(0.5, s.weightOf(e, .{ .clip = x.id, .at = 3, .weight = 0.5 }));
    try testing.expectEqual(0.25, s.weightOf(e, .{ .clip = x.id, .at = 1, .weight = 0.5, .blendIn = 2 }));
    try testing.expectEqual(1, s.weightOf(e, .{ .clip = x.id, .at = 3, .weight = 4, .blendIn = 2 }));
    const ran = s.played(e, .{ .clip = x.id, .loops = false, .rate = 2, .since = .from(t.scene.time.real() - 0.25), .source = .real });
    try testing.expect(ran >= 0.5 and ran < 2);
}

/// A model of three bones in a row, with two arrays the game swaps between.
const Puppet = struct {
    scene: W.Scene,
    model: Mat4d = .identity,

    /// Relative to `model`.
    arrays: [2][3]Mat4d = @splat(in_a_row),

    at: usize = 0,
    weights: [2]f64 = .{ 0.25, 0.5 },
    ids: [3]W.PartId = undefined,
    shapes: [2]W.PartId = undefined,
    bones: [3]W.Bone = undefined,
    blend_shapes: [2]W.BlendShape = undefined,
    maps: [4]Skry.Owned = undefined,
    written: usize = 0,

    const in_a_row = [_]Mat4d{ place(0, 0), place(1, 0), place(2, 0) };

    fn place(x: f64, y: f64) Mat4d {
        return .translation(.init(x, y, 0));
    }

    fn start(p: *Puppet, t: *Test, comptime P: type, when: W.When, back: ?W.When) !W.EntityId {
        p.* = .{ .scene = t.all(0) };
        const skeletons = t.components(W.Skeleton, 0, "Wraith.Skeleton");
        const poses = t.components(W.Pose, 0, "Wraith.Pose");
        const shapes = t.components(W.BlendShapes, 0, "Wraith.BlendShapes");
        const weights = t.components(W.BlendWeights, 0, "Wraith.BlendWeights");
        const e = p.scene.addEntity(handleOf(p));
        for (&p.bones, &p.ids, 0..) |*b, *id, i| {
            id.* = skeletons.addPart(e, .of(.{ .number = i + 1 }));
            b.* = .{ .id = id.*, .name = .from(([_][]const u8{ "hip", "knee", "foot" })[i]), .parent = if (i == 0) .none else .from(@as(u32, @intCast(i - 1))) };
        }
        for (&p.blend_shapes, &p.shapes, 0..) |*b, *id, i| {
            id.* = shapes.addPart(e, .of(.{ .number = i + 1 }));
            b.* = .{ .id = id.*, .name = .from("smile"), .mesh = .from("face") };
        }
        const pose = poses.map(.init(p, readPose));
        const weigh = weights.map(.init(p, readWeights));
        p.maps = .{ skeletons.map(.init(p, readBones)).asOwned(), shapes.map(.init(p, readShapes)).asOwned(), pose.asOwned(), weigh.asOwned() };
        try pose.apply(P, when, .init(p, writePose));
        try weigh.apply(P, when, .init(p, writeWeights));
        if (back) |b| {
            try pose.rollback(P, b, .init(p, writePose));
            try weigh.rollback(P, b, .init(p, writeWeights));
        }
        try skeletons.add(e, .{});
        try shapes.add(e, .{});
        try poses.add(e, .{});
        try weights.add(e, .{});
        // Read once something asks
        for (0..3) |_| {
            _ = t.now(W.Skeleton, skeletons, e);
            _ = t.now(W.BlendShapes, shapes, e);
            t.tick();
        }
        return e;
    }

    fn readBones(p: *Puppet, _: W.EntityId, into: *W.Skeleton) bool {
        into.bones = .from(&p.bones);
        return true;
    }

    fn readShapes(p: *Puppet, _: W.EntityId, into: *W.BlendShapes) bool {
        into.shapes = .from(&p.blend_shapes);
        return true;
    }

    fn readPose(p: *Puppet, _: W.EntityId, into: *W.Pose) bool {
        into.model = p.model;
        if (!into.bones.resize(3)) return false;
        for (into.bones.items(), p.arrays[p.at]) |*to, m| to.* = m.mul(p.model);
        return true;
    }

    fn writePose(p: *Puppet, _: W.EntityId, to: W.Pose) !void {
        p.written += 1;
        const from_world = p.model.inverse().?;
        for (&p.arrays[p.at], to.bones.items()) |*m, world| m.* = world.mul(from_world);
    }

    fn readWeights(p: *Puppet, _: W.EntityId, into: *W.BlendWeights) bool {
        if (!into.weights.resize(2)) return false;
        @memcpy(into.weights.items(), &p.weights);
        return true;
    }

    fn writeWeights(p: *Puppet, _: W.EntityId, to: W.BlendWeights) !void {
        @memcpy(&p.weights, to.weights.items());
    }

    /// The pose the game computes.
    fn moveTo(p: *Puppet, now: [3]Mat4d) void {
        p.arrays[p.at] = now;
    }

    fn expect(p: *const Puppet, want: [3]Mat4d) !void {
        for (want, p.arrays[p.at]) |x, y| if (!x.approxEql(y, 1e-4)) {
            std.debug.print("{any}\nnot\n{any}\n", .{ p.arrays[p.at], want });
            return error.TestExpectedEqual;
        }
    }

    fn override(p: *const Puppet, mode: W.Held, y: f64) W.BoneOverride {
        return .{ .bone = p.ids[1], .mode = mode, .position = .from(Vec3d.init(0, y, 0)) };
    }
};

test "a pose goes on the game's bones and comes off before its update, and so do blend shapes" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const overrides = t.components(W.SkeletonOverride, 0, "Wraith.SkeletonOverride");
    const shapes = t.components(W.BlendShapesOverride, 0, "Wraith.BlendShapesOverride");
    try testing.expectEqual(W.Applied.no, overrides.applied());
    var p: Puppet = undefined;
    const e = try p.start(&t, W.Update, .after, .before);
    try testing.expectEqual(W.Applied.yes, overrides.applied());
    try testing.expectEqual(W.Applied.yes, shapes.applied());
    try testing.expectEqual(0, p.written);

    try overrides.set(e, .{ .bones = .from(&[_]W.BoneOverride{p.override(.onTop, 1)}) });
    try shapes.set(e, .{ .shapes = .from(&[_]W.BlendShapeOverride{.{ .shape = p.shapes[1], .weight = 0.9 }}) });
    const place = Puppet.place;
    for ([_]f64{ 0, 0, 3 }) |x| {
        const now = [_]Mat4d{ place(x, 0), place(x + 1, 0), place(x + 2, 0) };
        t.ticking();
        try testing.expectEqual([2]f64{ 0.25, 0.5 }, p.weights);
        if (x == 0) try p.expect(now);
        p.moveTo(now);
        t.tick();
        try p.expect(.{ place(x, 0), place(x + 1, 1), place(x + 2, 1) });
        try testing.expectEqual([2]f64{ 0.25, 0.9 }, p.weights);
    }
    try overrides.remove(e);
    try shapes.remove(e);
    t.tick();
    try p.expect(.{ place(3, 0), place(4, 0), place(5, 0) });
    try testing.expectEqual([2]f64{ 0.25, 0.5 }, p.weights);

    // Nothing is written once nothing changes
    for (0..6) |_| t.tick();
    const written = p.written;
    for (0..3) |_| t.tick();
    try testing.expectEqual(written, p.written);

    // It comes off once its writer is gone
    try overrides.set(e, .{ .bones = .from(&[_]W.BoneOverride{p.override(.onTop, 1)}) });
    t.tick();
    try p.expect(.{ place(3, 0), place(4, 1), place(5, 1) });
    p.maps[2].drop();
    try p.expect(.{ place(3, 0), place(4, 0), place(5, 0) });
    try testing.expectEqual(W.Applied.no, overrides.applied());
}

test "a pose that stays never goes on twice, whether or not the game works its bones out again, and the game's are put back" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    try t.h.plugins[0].things.phases.see(&t.h.plugins[0].things, t.plugins[0].checked.seen());
    const phases = t.h.plugins[0].phases();
    const skinning = phases.table.?.providePipeline(phases.self, t.idOf(0, "Example.Skinning"));
    const phase = phases.provide(Bones);
    var p: Puppet = undefined;
    const e = try p.start(&t, Bones, .on, null);
    const overrides = t.components(W.SkeletonOverride, 0, "Wraith.SkeletonOverride");
    const Round = struct {
        fn run(on: @TypeOf(skinning), bones: W.ProvidedPhase, entity: *const W.EntityId) void {
            on.table.?.begin(on.self, @ptrCast(entity));
            bones.begin();
            bones.end();
            on.table.?.end(on.self);
        }
    };
    const place = Puppet.place;
    try overrides.set(e, .{ .bones = .from(&[_]W.BoneOverride{p.override(.onTop, 1)}) });
    // The game doesn't recompute it, like while paused, but moves the model
    for (0..7) |i| {
        p.at = i % 2;
        p.model = place(1000 * @as(f64, @floatFromInt(i)), 5);
        Round.run(skinning, phase, &e);
        try p.expect(.{ place(0, 0), place(1, 1), place(2, 1) });
    }

    // `unpose` takes the override off in world space
    var worlds: [3]Mat4d = undefined;
    for (&worlds, p.arrays[p.at]) |*w, m| w.* = m.mul(p.model);
    p.scene.unpose(e, p.model, &worlds);
    for (worlds, Puppet.in_a_row) |w, m| try testing.expect(w.approxEql(m.mul(p.model), 1e-4));

    p.moveTo(.{ place(0, 0), place(3, 0), place(6, 0) });
    Round.run(skinning, phase, &e);
    try p.expect(.{ place(0, 0), place(3, 1), place(6, 1) });

    try overrides.remove(e);
    for (0..2) |i| {
        p.at = i;
        Round.run(skinning, phase, &e);
        try p.expect(.{ place(0, 0), place(3, 0), place(6, 0) });
    }
    for (0..4) |_| Round.run(skinning, phase, &e);
    const written = p.written;
    Round.run(skinning, phase, &e);
    try testing.expectEqual(written, p.written);
}

test "a pose put once is the game's from then on" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var p: Puppet = undefined;
    const e = try p.start(&t, W.Update, .after, .before);
    const overrides = t.components(W.SkeletonOverride, 0, "Wraith.SkeletonOverride");
    const place = Puppet.place;
    try overrides.set(e, .{ .bones = .from(&[_]W.BoneOverride{.{ .bone = p.ids[1], .mode = .once, .position = .from(Vec3d.init(1, 2, 0)) }}) });
    t.tick();
    t.ticking();
    try p.expect(.{ place(0, 0), place(1, 2), place(2, 2) });
    p.moveTo(Puppet.in_a_row);
    t.tick();
    try p.expect(Puppet.in_a_row);
}
