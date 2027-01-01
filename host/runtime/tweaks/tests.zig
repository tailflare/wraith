//! Turning tweaks on and off, with a runner that starts everything right away.

const std = @import("std");
const wraith = @import("wraith");
const Api = @import("shared_units");
const Player = @import("../player/Player.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Bridges = @import("../Bridges.zig");
const ScriptFile = @import("../ScriptFile.zig");
const Definition = @import("Definition.zig");
const Providers = @import("../Providers.zig");
const Things = @import("../Things.zig");
const Tweaks = @import("Tweaks.zig");
const W = wraith.Wraith;
const testing = std.testing;

const path = "a.wrs";

const Trial = struct {
    h: Player.Harness,
    api: Api,
    bridges: Bridges,
    arena: std.heap.ArenaAllocator,
    tweaks: *Tweaks,

    /// The id that fails to start.
    broken: []const u8 = "",

    fn init(t: *Trial) !void {
        try t.h.init();
        t.api = try .init(testing.allocator);
        t.bridges = .{ .a = testing.allocator };
        t.arena = .init(testing.allocator);
        t.tweaks = &t.h.player.tweaks;
        t.broken = "";
        t.tweaks.begin(.{ .ctx = t, .wake = wake });
    }

    fn deinit(t: *Trial) void {
        t.tweaks.forget();
        t.h.deinit();
        t.bridges.deinit();
        t.api.deinit();
        t.arena.deinit();
    }

    fn define(t: *Trial, source: []const u8) ![]const Definition.Mistake {
        return t.defineAt(path, "Project", source);
    }

    fn defineAt(t: *Trial, at: []const u8, title: []const u8, source: []const u8) ![]const Definition.Mistake {
        const place: ScriptFile.Place = .of(at);
        const project = &t.h.player.project;
        const a = t.arena.allocator();
        try project.write(place.path, try std.fmt.allocPrint(a, "use Wraith;\n{s}", .{source}));
        defer project.remove(place.path);
        var why: []const u8 = "";
        var all: PluginSkry = .{ .id = place.plugin, .api = &t.api, .bridges = &t.bridges, .targets = null };
        defer all.deinit();
        const sources = try all.read(t.h.fibers.io(), &.{.{ .id = "", .name = "", .path = "" }}, project, a, &why);
        defer sources.unref();
        const checked = try sources.check(sources.named(place.path).?);
        defer checked.unref();
        if (checked.unit == null) {
            for (checked.problems) |p| std.debug.print("{s}\n", .{p.message});
            return error.CheckFailed;
        }
        const mistakes = try a.dupe(Definition.Mistake, checked.defined.mistakes);
        for (mistakes) |*m| m.message = try a.dupe(u8, m.message);
        if (mistakes.len == 0) try t.tweaks.define(at, title, checked, .ready);
        return mistakes;
    }

    fn wake(ctx: *anyopaque, p: []const u8) void {
        const t: *Trial = @ptrCast(@alignCast(ctx));
        const f = for (t.tweaks.files.items) |x| {
            if (std.mem.eql(u8, x.path, p)) break x;
        } else return;
        while (true) {
            var up: [16]bool = undefined;
            const on = up[0..f.defined.entries.len];
            _ = t.tweaks.wanted(p, f.defined.entries, on);
            for (f.defined.entries, on) |e, is| {
                if (is and std.mem.eql(u8, e.id, t.broken)) {
                    t.tweaks.failed(p, e.id, "broken");
                    break;
                }
            } else return t.tweaks.setUp(p, f.defined.entries, on);
        }
    }

    fn list(t: *Trial) ![]const W.TweakInfo {
        return t.tweaks.list(t.arena.allocator());
    }

    /// Compares each tweak's letter and state: `+` on, `~` partly on, `!` failed, `-` off, then `^` while running.
    fn expect(t: *Trial, want: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        const a = t.arena.allocator();
        for (try t.list()) |x| {
            const how: u8 = if (x.state == .failed) '!' else if (x.on) '+' else if (x.isPartOn) '~' else '-';
            try out.print(a, "{s}{s}{c}{s}", .{ if (out.items.len > 0) " " else "", x.title.slice(), how, if (x.state == .running) "^" else "" });
        }
        try testing.expectEqualStrings(want, out.items);
    }
};

test "a group's box does what its Children says, and what it shares is in while anything in it is" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectEqual(0, (try t.define(
        \\[Group] namespace G {
        \\    [Tweak] namespace A {}
        \\    [Group, Children(off)] namespace H { [Tweak] namespace B {} }
        \\    [Tweak(mode: once)] namespace Go {}
        \\}
        \\[Tweak("C")] namespace Other {}
    )).len);
    try t.expect("G- A- H- B- Go- C-");
    try t.tweaks.setOn("a.wrs/G/H/B", true, null);
    try t.expect("G~^ A- H~^ B+^ Go- C-");
    // Partly on, so this turns on the rest
    try t.tweaks.setOn("/G", true, null);
    try t.expect("G+^ A+^ H+^ B+^ Go- C-");
    try t.tweaks.setOn("a.wrs/G/A", false, null);
    try t.expect("G+^ A- H+^ B+^ Go- C-");
    // G is already on, but turning it on again turns on its contents
    try t.tweaks.setOn("/G", true, null);
    try t.expect("G+^ A+^ H+^ B+^ Go- C-");
    try t.tweaks.setOn("/G", false, null);
    try t.expect("G- A- H- B- Go- C-");
    try t.tweaks.setOn("/G/H", true, null);
    try t.expect("G~^ A- H+^ B- Go- C-");
    try t.tweaks.press("a.wrs/Other");
    try t.expect("G~^ A- H+^ B- Go- C+^");
    t.tweaks.allOff(null);
    try t.expect("G- A- H- B- Go- C-");
    try testing.expectEqual(0, t.tweaks.on.count());
    try testing.expectError(error.Invalid, t.tweaks.setOn("a.wrs/G/Go", true, null));
    try testing.expectError(error.Invalid, t.tweaks.run("/G"));
    try testing.expectError(error.NotFound, t.tweaks.setOn("a.wrs/X", true, null));
}

test "one that runs once has its groups in till it's done, and is never on" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.define("[Group] namespace G {\n[Tweak(\"Go\", once)] namespace go {}\n}");
    const id = "a.wrs/G/go";
    try testing.expect((try t.list())[1].mode == .once);
    try t.expect("G- Go-");
    try t.tweaks.press(id);
    try t.expect("G~^ Go-^");
    try testing.expect(!t.tweaks.isOn(id));
    t.tweaks.finished(path, id);
    Trial.wake(&t, path);
    try t.expect("G- Go-");
    t.broken = id;
    try t.tweaks.run(id);
    try t.expect("G- Go!");
    // Not run again by itself
    t.broken = "";
    t.tweaks.retry(path);
    Trial.wake(&t, path);
    try t.expect("G- Go-");
}

test "a struct's key can be every game's, and one with Provided is there while a plugin provides that" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.define("[Tweak, Provided(Wraith.HideHud), Scope(global), Key(\"F5\")] struct Hide;\n[Tweak] struct Fast;\n[Tweak, Provided(Wraith.HideHud)] namespace Own {}");
    const chosen = &t.h.player.chosen;
    const a = t.arena.allocator();
    const F9: Tweaks.Key = .{ .chord = (@import("host_input").Chord.parse("F9") orelse unreachable).api() };
    try t.tweaks.setKey("a.wrs/Hide", F9);
    try t.tweaks.setKey("a.wrs/Fast", F9);
    try testing.expectEqual(1, t.tweaks.saved.all.keys.map.count());
    try testing.expectEqualStrings("\"F9\"", (try chosen.read(a, .tweakKey(&.{ "tweakKeys", "a.wrs/Hide" }))).?);
    const f = t.tweaks.files.items[0];
    const at = f.defined.named("a.wrs/Hide").?;
    var hide = try t.tweaks.infoOf(a, .{ .file = f, .index = at });
    try testing.expect(!hide.isDefaultKey and hide.key.get() != null and hide.providers.len == 0);
    try t.tweaks.setKey("a.wrs/Hide", .default);
    // Listed only while it's provided, with who provides it. Until then its key does nothing
    try t.expect("");
    try testing.expectError(error.NotFound, t.tweaks.press("a.wrs/Hide"));
    var providers: Providers = .{ .a = testing.allocator };
    defer providers.deinit();
    t.tweaks.providers = &providers;
    defer t.tweaks.providers = null;
    var plugin: Things = undefined;
    plugin.id = "example.unreal";
    plugin.plugin = "";
    plugin.title = "Unreal";
    const before = t.tweaks.changesNow();
    const items = .{ (try providers.make(&plugin, .{ .kind = .applies, .name = "Wraith.HideHud" })).?, (try providers.make(&plugin, .{ .kind = .reads, .name = "Wraith.HideHud" })).? };
    providers.put(items[0]);
    providers.put(items[1]);
    providers.moved();
    try testing.expect(t.tweaks.changesNow() != before);
    try t.expect("Own-");
    hide = try t.tweaks.infoOf(a, .{ .file = f, .index = at });
    try testing.expect(hide.isDefaultKey and hide.key.get() != null);
    try testing.expectEqual(1, hide.providers.len);
    try testing.expectEqualStrings("Unreal", hide.providers.slice()[0].slice());
    providers.remove(items[0]);
    providers.remove(items[1]);
    try t.expect("");
}

test "a live one is a component, listed while it's read, with no switch, run or key" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    const id = "a.wrs/Purse";
    try testing.expectEqual(0, (try t.define("[Component(live), Tweak(\"Money\", live)] struct Purse { coins: u32 }\n[Tweak] namespace Own {}")).len);
    var providers: Providers = .{ .a = testing.allocator };
    defer providers.deinit();
    t.tweaks.providers = &providers;
    defer t.tweaks.providers = null;
    try t.expect("Own-");
    var plugin: Things = undefined;
    plugin.id = "example.game";
    plugin.plugin = "";
    plugin.title = "Game";
    const item = (try providers.make(&plugin, .{ .kind = .reads, .name = "Purse" })).?;
    providers.put(item);
    try t.expect("Money-^ Own-");
    const money = (try t.list())[0];
    try testing.expect(money.mode == .live and money.values.len == 0);
    try testing.expectEqualStrings("Purse", money.component.slice());
    const F9: Tweaks.Key = .{ .chord = (@import("host_input").Chord.parse("F9") orelse unreachable).api() };
    try testing.expectError(error.Invalid, t.tweaks.setOn(id, true, null));
    try testing.expectError(error.Invalid, t.tweaks.press(id));
    try testing.expectError(error.Invalid, t.tweaks.run(id));
    try testing.expectError(error.Invalid, t.tweaks.setAtLaunch(id, true));
    try testing.expectError(error.Invalid, t.tweaks.setKey(id, F9));
    providers.remove(item);
    try t.expect("Own-");

    for ([_][]const u8{ "[Tweak(mode: live)] struct A { x: u32 }", "[Tweak(mode: live)] namespace A {}", "[Component(live), Tweak(mode: live), Key(\"F5\")] struct A { x: u32 }" }) |wrong| {
        try testing.expectEqual(1, (try t.define(wrong)).len);
    }
}

test "what fails goes off alone, or with its group's, and stays on for when it can" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    const source =
        \\[Group] namespace G { [Tweak] namespace A {} [Tweak] namespace B {} }
        \\[Tweak] namespace C {}
    ;
    _ = try t.define(source);
    try t.tweaks.setOn("/G", true, null);
    try t.tweaks.setOn("a.wrs/C", true, null);
    t.broken = "a.wrs/G/A";
    t.tweaks.retry(path);
    Trial.wake(&t, path);
    try t.expect("G+^ A! B+^ C+^");
    t.broken = "/G";
    Trial.wake(&t, path);
    try t.expect("G! A! B! C+^");
    try testing.expectEqualStrings("broken", (try t.list())[2].problem.slice());
    try testing.expectEqual(4, t.tweaks.on.count());

    // Editing the file keeps their states
    _ = try t.define(source ++ "\n[Tweak] namespace D {}");
    try t.expect("G! A! B! C+^ D-");
    t.broken = "";
    try t.tweaks.setOn("a.wrs/G/B", true, null);
    try t.expect("G+^ A! B+^ C+^ D-");
}

test "one goes on by itself only as the game starts, if it's set to, and what a script turned on goes off with it" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    const source = "[Group] namespace G { [Tweak] namespace A {} [Tweak] namespace B {} }\n[Tweak] namespace C {}\n[Tweak(mode: once)] namespace D {}";
    try t.h.player.chosen.write(.tweaks, "{\"atLaunch\":[\"a.wrs/C\",\"/G\"]}");
    _ = try t.define(source);
    try t.expect("G+^ A+^ B+^ C+^ D-");
    try testing.expectEqualStrings("a.wrs/C", t.tweaks.on.keys()[0]);
    try testing.expect((try t.list())[0].atLaunch and !(try t.list())[1].atLaunch);
    // The player turned it off, so editing doesn't turn it on
    t.tweaks.allOff(null);
    _ = try t.define(source ++ " ");
    try t.expect("G- A- B- C- D-");
    try t.tweaks.setAtLaunch("a.wrs/G/A", true);
    try t.tweaks.setAtLaunch("/G", false);
    try t.expect("G- A- B- C- D-");
    try testing.expectError(error.Invalid, t.tweaks.setAtLaunch("a.wrs/D", true));
    const saved = t.tweaks.saved.all.atLaunch;
    try testing.expectEqual(2, saved.len);
    try testing.expectEqualStrings("a.wrs/G/A", saved[1]);

    const by: Tweaks.Caller = .{ .who = &t, .name = "Example" };
    try t.tweaks.setOn("a.wrs/C", true, null);
    try t.tweaks.setOn("a.wrs/C", true, by);
    try t.tweaks.setOn("/G", true, by);
    try testing.expectEqualStrings("Example", (try t.list())[1].onBy.slice());
    try testing.expectEqual(0, (try t.list())[3].onBy.len);
    // What the player also turned on stays on
    try t.tweaks.setOn("a.wrs/G/B", true, null);
    t.tweaks.turnOffBy(&t);
    try t.expect("G~^ A- B+^ C+^ D-");
    // Off once it's back, as it was removed from the project
    t.tweaks.undefine(path);
    _ = try t.define(source);
    try t.expect("G- A- B- C- D-");
}

test "tweaks and values go by their Order, then as they're declared, till the player moves them" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.define(
        \\[Tweak, Order(1)] namespace A { [Order(2)] static last: i32 = 0; static next: i32 = 0; [Order(-1), Control(stepper)] static first: i32 = 0; }
        \\[Tweak] namespace B {}
        \\[Group, Order(-1)] namespace C { [Tweak, Order(1)] struct D {} [Tweak] struct E {} [Tweak] namespace F {} }
    );
    try t.expect("C- F- B- A-");
    const all = try t.list();
    const values = all[3].values.slice();
    for ([_][]const u8{ "first", "next", "last" }, values) |want, v| try testing.expectEqualStrings(want, v.name.slice());
    try testing.expectEqual(.stepper, values[0].control.get());
}

test "values, keys and order are the player's, and none of it's in the project" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.define(
        \\[Tweak, Key("F5")] namespace A {
        \\    [Label("How much"), Range(1, 10)] static much: i32 = 3;
        \\    [Choices({ "5: Five", "Six" })] static one: u8 = 5;
        \\    [Hidden] static secret: i32 = 0;
        \\    namespace In { static scale: f32 = 1.5; }
        \\}
        \\[Tweak] namespace B {}
        \\[Tweak] namespace C {}
    );
    const id = "a.wrs/A";
    const changes = t.h.player.project.changes.load(.acquire);
    const was = (try t.list())[0];
    try testing.expectEqual(3, was.values.len);
    const v = was.values.slice();
    try testing.expectEqualStrings("How much", v[0].label.slice());
    try testing.expectEqualStrings("In.scale", v[2].name.slice());
    try testing.expect(v[0].value.get().?.number == 3 and v[0].isDefault and v[2].value.get().?.number == 1.5);
    try testing.expect(v[1].value.get().?.choice == 0 and v[1].choices.len == 2);
    try testing.expect(was.isDefaultKey and was.key.get() != null);

    try t.tweaks.set(id, "much", .of(.{ .number = 99 }));
    try t.tweaks.set(id, "one", .of(.{ .choice = 1 }));
    try testing.expectError(error.Invalid, t.tweaks.set(id, "much", .of(.{ .toggle = true })));
    try testing.expectError(error.NotFound, t.tweaks.set(id, "most", .of(.{ .number = 1 })));
    try t.tweaks.setKey(id, .none);
    try t.tweaks.move("a.wrs/C", "a.wrs/B");
    try t.expect("A- C- B-");
    const now = (try t.list())[0];
    try testing.expect(now.values.slice()[0].value.get().?.number == 10 and !now.values.slice()[0].isDefault);
    try testing.expectEqual(1, now.values.slice()[1].value.get().?.choice);
    try testing.expect(!now.isDefaultKey and now.key.get() == null);

    try testing.expectEqual(changes, t.h.player.project.changes.load(.acquire));
    const text = (try t.h.player.chosen.read(t.arena.allocator(), .tweaks)).?;
    try t.h.player.chosen.write(.tweaks, "nonsense");
    try testing.expectEqual(3, (try t.list())[0].values.slice()[0].value.get().?.number);
    try t.h.player.chosen.write(.tweaks, text);
    try testing.expectEqual(10, (try t.list())[0].values.slice()[0].value.get().?.number);

    try t.tweaks.set(id, "", null);
    try t.tweaks.setKey(id, .default);
    try t.tweaks.move("a.wrs/C", "");
    try t.expect("A- B- C-");
    const back = (try t.list())[0];
    try testing.expect(back.values.slice()[0].isDefault and back.key.get() != null);
}

test "what a file says of them that can't be is said, and where" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    for ([_][2][]const u8{
        .{ "[Tweak] namespace A { [Tweak] namespace B {} }", "B is in the tweak A" },
        .{ "[Tweak, Group] namespace A {}", "not both" },
        .{ "[Tweak, Children(on)] namespace A {}", "Children, which needs a Group" },
        .{ "[Key(\"F5\")] namespace A {}", "Key needs a Tweak or a Group" },
        .{ "[Tweak, Key(\"Nope\")] namespace A {}", "Nope isn't a valid key" },
        .{ "[Tweak] namespace A {\ncode asm { nop }\n}", "asm needs Patch or Inject" },
        .{ "[Tweak] namespace A {\n[Patch(\"1\")] code lua { x() }\n}", "Patch is for asm, not lua" },
        .{ "fn go() void asm { nop }", "isn't a function" },
        .{ "[Tweak] namespace A { [Tweak] struct X {} }", "X is in the tweak A" },
    }) |c| {
        errdefer std.debug.print("in {s}\n", .{c[0]});
        const wrong = try t.define(c[0]);
        try testing.expectEqual(1, wrong.len);
        try testing.expect(std.mem.find(u8, wrong[0].message, c[1]) != null);
        try testing.expect(wrong[0].at >= 12);
    }
}

test "each plugin's are by themselves, the project's first, and a handle isn't there till it's attached to" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.defineAt("example.b:x.skry", "Alpha", "[Tweak] namespace B1 {} [Tweak] namespace B2 {} [Group] namespace Empty {}");
    _ = try t.defineAt("example.a:x.skry", "Zed", "[Tweak] namespace A {}\n[Group] namespace G { [Tweak] struct One {} }\nnamespace H { [Tweak(mode: once)] struct Go {} }");
    _ = try t.define("[Tweak] namespace P {}");
    try t.expect("P- B1- B2- A-");
    const zed = t.tweaks.files.items[1].defined.entries;
    const ids = [_][]const u8{ "example.a:x.skry/A", "example.a:/G", "example.a:x.skry/G/One", "example.a:x.skry/H/Go" };
    try testing.expectEqual(ids.len, zed.len);
    for (ids, zed) |id, e| try testing.expectEqualStrings(id, e.id);
    try testing.expectError(error.NotFound, t.tweaks.run(ids[3]));
    const listed = try t.list();
    try testing.expectEqualStrings("", listed[0].plugin.slice());
    try testing.expectEqualStrings("example.b", listed[1].plugin.slice());
    try testing.expectEqualStrings("Alpha", listed[1].pluginTitle.slice());
    try testing.expectEqualStrings("x.skry", listed[1].places.slice()[0].file.slice());

    // Can't move out of its plugin
    try t.tweaks.move("example.b:x.skry/B2", "example.b:x.skry/B1");
    try t.expect("P- B2- B1- A-");
    try testing.expectError(error.Invalid, t.tweaks.move("example.b:x.skry/B2", "a.wrs/P"));
    try testing.expectError(error.Invalid, t.tweaks.move("a.wrs/P", "example.a:x.skry/A"));
}

test "a group of one name in two files is one, with one box, and each file's is in for what's on in it" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.define("[Group] namespace G {\n    static n: i32 = 1;\n    [Tweak] namespace A {}\n}");
    _ = try t.defineAt("b.wrs", "Project", "[Group(\"Other\"), Key(\"F5\")] namespace G {\n    static n: i32 = 1;\n    [Tweak] namespace B {}\n    [Group] namespace H { [Tweak] namespace C {} }\n}");
    _ = try t.defineAt("example.a:x.wrs", "Alpha", "[Group] namespace G { [Tweak] namespace Z {} }");
    try t.expect("G- A- B- H- C- G- Z-");
    const g = (try t.list())[0];
    try testing.expectEqualStrings("/G", g.id.slice());
    try testing.expectEqual(2, g.places.len);
    try testing.expectEqualStrings("b.wrs", g.places.slice()[1].file.slice());
    try testing.expect(g.values.len == 1 and g.key.get() != null);

    try t.tweaks.setOn("/G", true, null);
    try t.expect("G+^ A+^ B+^ H+^ C+^ G- Z-");
    try t.tweaks.setOn("/G", false, null);
    try t.tweaks.setOn("b.wrs/G/B", true, null);
    try t.expect("G~^ A- B+^ H- C- G- Z-");
    var up: [2]bool = undefined;
    try testing.expect(!t.tweaks.wanted(path, t.tweaks.files.items[0].defined.entries, &up));

    // A group fails if one file does, until it's turned on again
    t.broken = "b.wrs/G/B";
    try t.tweaks.setOn("/G", true, null);
    try t.expect("G+^ A+^ B! H+^ C+^ G- Z-");
    t.tweaks.failed("b.wrs", "/G", "broken");
    Trial.wake(&t, "b.wrs");
    try t.expect("G! A+^ B! H! C! G- Z-");
    t.broken = "";
    try t.tweaks.press("/G");
    try t.expect("G+^ A+^ B+^ H+^ C+^ G- Z-");

    // Both files' contents can be moved among each other, and get the group's values
    try t.tweaks.move("b.wrs/G/B", "a.wrs/G/A");
    try t.expect("G+^ B+^ A+^ H+^ C+^ G- Z-");
    try t.tweaks.set("/G", "n", .of(.{ .number = 4 }));
    try testing.expectEqual(4, (try t.list())[0].values.slice()[0].value.get().?.number);
    try t.tweaks.move("b.wrs/G/B", "");
    try t.expect("G+^ A+^ H+^ C+^ B+^ G- Z-");

    // Removing one file keeps the other's part of the group
    t.tweaks.undefine(path);
    try t.expect("Other+^ H+^ C+^ B+^ G- Z-");
}
