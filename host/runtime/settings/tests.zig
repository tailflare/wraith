//! Plugins' saved settings: read when declared, changed by them and the player, heard, bound and saved.

const std = @import("std");
const testing = std.testing;
const io = testing.io;
const lib = @import("host_input");
const wraith = @import("wraith");
const os = @import("lib_os");
const Answers = @import("../game/Answers.zig");
const Harness = @import("../Harness.zig");
const PluginSettings = @import("PluginSettings.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;

/// As `example_skry` has them.
const Look = extern struct { scale: f32, sides: i32, place: i32, title: skry.String, tags: skry.Slice(u16), fast: bool };
const Keys = extern struct { hide: skry.ConstSlice(Ui.Chord), next: skry.ConstSlice(Ui.Chord) };
const Corner = extern struct { mine: skry.Opt(i32), other: skry.Opt(i32), size: skry.Opt(f32), on: skry.Opt(bool) };
const Spot = extern struct { x: i32, y: i32 };

const example_skry =
    \\namespace Example;
    \\use Wraith;
    \\enum Place { top, bottomLeft, [Label("Off")] none }
    \\/// How it looks.
    \\[Saved] struct Look {
    \\    /// How big.
    \\    [Range(0.5, 3), Step(0.25)] scale: f32 = 1.5,
    \\    [Range(min: 3), Scope(game)] sides: i32 = 4,
    \\    [Label("Where")] place: Place = bottomLeft,
    \\    [File("png jpg")] title: string = "none",
    \\    tags: []u16 = { 1, 2 },
    \\    [Hidden] fast: bool = true,
    \\}
    \\[Saved, Label("Shortcuts")] struct Keys { [Key("Ctrl+F8, Pad1.Back")] hide: []const Wraith.Ui.Chord, next: []const Wraith.Ui.Chord }
    \\[Saved] struct Corner { [Nothing("As the game has it")] mine: ?Place, other: ?Place, [Range(1, 4), StartsAt(9), Nothing("Any")] size: ?f32, on: ?bool }
    \\[Saved, Order(1)] struct Later { [Order(2)] last: bool, [Control(stepper)] first: i32 }
    \\[Saved, Order(-1)] struct Sooner { is: bool }
    \\struct Point { x: i32, y: i32 }
    \\[Saved, Hidden] struct Spot { at: Point = { x: 1, y: 2 } }
;

const Test = struct {
    h: Harness,
    tmp: testing.TmpDir,
    path: [:0]const u8,

    fn init(t: *Test) !void {
        t.tmp = testing.tmpDir(.{});
        t.path = try t.tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        try t.tmp.dir.writeFile(io, .{ .sub_path = "skry.json", .data = "{ \"name\": \"Example\", \"libraries\": { \"Wraith\": {} } }" });
        try t.tmp.dir.writeFile(io, .{ .sub_path = "example.skry", .data = example_skry });
        try t.start();
    }

    fn start(t: *Test) !void {
        try t.h.init(true);
        try t.h.chosen.begin(.in(t.path), "steam.1");
        try t.h.plugins[0].declare(io, t.path, &.{});
    }

    fn deinit(t: *Test) void {
        t.h.deinit();
        t.tmp.cleanup();
        testing.allocator.free(t.path);
    }

    fn setting(t: *Test, comptime T: type, plugin: usize, name: []const u8) W.Setting(T) {
        const s = &t.h.plugins[plugin].settings;
        const u = s.sees[0].declared.unit;
        return skry.cast(W.Setting(T), s.of(.{ .name = .from(name), .hash = u.decl(u.find(name).?).hash }));
    }

    fn look(t: *Test) W.Setting(Look) {
        return t.setting(Look, 0, "Example.Look");
    }

    fn set(t: *Test, comptime group: []const u8, field: []const u8, value: W.SettingValue.Value) !void {
        return t.h.plugins[1].settings.set(named(group, field), .of(value)).check();
    }

    fn saved(t: *Test, file: []const u8) ![]const u8 {
        return t.tmp.dir.readFileAlloc(io, file, testing.allocator, .unlimited);
    }
};

fn named(group: []const u8, field: []const u8) W.SettingName {
    return .{ .plugin = .from("example.first"), .group = .from(group), .setting = .from(field) };
}

test "as they're declared, then as they're changed, for this game or all, and back once it's loaded again" {
    defer Answers.letGo();
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    {
        const now = t.look().get();
        try testing.expectEqual(1.5, now.scale);
        try testing.expectEqual(4, now.sides);
        try testing.expectEqual(1, now.place);
        try testing.expectEqualStrings("none", now.title.slice());
        try testing.expectEqualSlices(u16, &.{ 1, 2 }, now.tags.slice());
        try testing.expect(now.fast);
        const keys = t.setting(Keys, 0, "Example.Keys").get();
        try testing.expectEqual(2, keys.hide.slice().len);
        try testing.expectFmt("Ctrl+F8", "{f}", .{lib.Chord.of(keys.hide.slice()[0]).?});
        try testing.expectFmt("Pad1.Back", "{f}", .{lib.Chord.of(keys.hide.slice()[1]).?});
        try testing.expectEqual(0, keys.next.slice().len);
    }

    // Within its range, whole, and only of its kind
    try t.set("Example.Look", "scale", .{ .number = 9 });
    try t.set("Example.Look", "sides", .{ .number = 1 });
    try testing.expectError(error.Invalid, t.set("Example.Look", "scale", .{ .toggle = true }));
    try testing.expectError(error.Invalid, t.set("Example.Look", "place", .{ .choice = 3 }));
    try testing.expectError(error.Invalid, t.set("Example.Keys", "next", .{ .keys = .from(&[_]Ui.Chord{.{ .control = .of(.{ .mouseAxis = .wheelY }) }}) }));
    try testing.expectError(error.NotFound, t.set("Example.Look", "size", .{ .number = 1 }));
    try t.set("Example.Keys", "hide", .{ .keys = .empty });
    var now = t.look().get();
    try testing.expectEqual(3, now.scale);
    try testing.expectEqual(3, now.sides);

    // From its own code, where only differences are saved
    now.title = .from("shot.png");
    now.tags = .empty;
    t.look().set(now);

    for (0..2) |_| {
        const again = t.look().get();
        try testing.expectEqual(3, again.scale);
        try testing.expectEqual(3, again.sides);
        try testing.expectEqual(1, again.place);
        try testing.expectEqualStrings("shot.png", again.title.slice());
        try testing.expectEqual(0, again.tags.len);
        try testing.expectEqual(0, t.setting(Keys, 0, "Example.Keys").get().hide.slice().len);
        t.h.deinit();
        try t.start();
    }
    const global = try t.saved("chosen/wraith/global.json");
    defer testing.allocator.free(global);
    try testing.expectEqualStrings(
        \\{
        \\  "settings": {
        \\    "example.first": {
        \\      "values": {
        \\        "Example.Look": {
        \\          "scale": 3,
        \\          "title": "shot.png",
        \\          "tags": []
        \\        },
        \\        "Example.Keys": {
        \\          "hide": []
        \\        }
        \\      }
        \\    }
        \\  }
        \\}
    , global);
    const game = try t.saved("chosen/wraith/games/steam.1.json");
    defer testing.allocator.free(game);
    try testing.expectEqualStrings("{\n  \"settings\": {\n    \"example.first\": {\n      \"values\": {\n        \"Example.Look\": {\n          \"sides\": 3\n        }\n      }\n    }\n  }\n}", game);

    // The game's value is kept when switching to global, and returns when switching back
    try t.h.plugins[0].settings.setScope(named("Example.Look", "sides"), .global).check();
    try testing.expectEqual(4, t.look().get().sides);
    try t.set("Example.Look", "sides", .{ .number = 5 });
    try t.h.plugins[0].settings.setScope(named("Example.Look", "sides"), .game).check();
    try testing.expectEqual(3, t.look().get().sides);
    try t.h.plugins[0].settings.reset(named("Example.Look", "sides")).check();
    try testing.expectEqual(5, t.look().get().sides);
}

test "what doesn't fit is as if it wasn't there, and what isn't known stays" {
    defer Answers.letGo();
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    t.h.deinit();
    try t.tmp.dir.createDirPath(io, "chosen/wraith");
    const file = "chosen/wraith/global.json";
    try t.tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{\"settings\":{\"example.first\":{\"values\":{\"Example.Look\":{\"scale\":\"big\",\"place\":\"none\",\"old\":[1]},\"Example.Spot\":{\"at\":{\"x\":5,\"y\":6,\"added\":7}},\"Example.gone\":3}}}}" });
    try t.start();
    const now = t.look().get();
    try testing.expectEqual(1.5, now.scale);
    try testing.expectEqual(2, now.place);
    try testing.expectEqual(Spot{ .x = 5, .y = 6 }, t.setting(Spot, 0, "Example.Spot").get());
    try t.set("Example.Look", "scale", .{ .number = 2 });
    t.h.chosen.flush();
    const text = try t.saved(file);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"old\": [") != null and std.mem.indexOf(u8, text, "\"Example.gone\": 3") != null and std.mem.indexOf(u8, text, "\"scale\": 2") != null);
}

test "as they're shown" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    try t.set("Example.Look", "scale", .{ .number = 1.1 });
    defer @import("../Tasks.zig").letGo();
    const groups = t.h.plugins[1].settings.list();
    try testing.expectEqual(5, groups.len);
    try testing.expectEqualStrings("Sooner", groups.slice()[0].label.slice());
    const later = groups.slice()[4];
    try testing.expectEqualStrings("Later", later.label.slice());
    try testing.expectEqualStrings("First", later.settings.slice()[0].label.slice());
    try testing.expectEqual(.stepper, later.settings.slice()[0].control.get());
    const look = groups.slice()[1];
    try testing.expectEqualStrings("example.first", look.plugin.slice());
    try testing.expectEqualStrings("Look", look.label.slice());
    try testing.expectEqualStrings("Shortcuts", groups.slice()[2].label.slice());
    // A list can't be shown, and one is hidden
    const all = look.settings.slice();
    try testing.expectEqual(4, all.len);
    try testing.expectEqualStrings("How big.", all[0].help.slice());
    try testing.expectEqual(1.1, all[0].value.get().?.number);
    try testing.expectEqual(0.25, all[0].step.get());
    try testing.expect(!all[0].isDefault and !all[0].whole and all[1].whole and all[1].isDefault);
    try testing.expectEqual(3, all[1].min.get());
    try testing.expectEqual(null, all[1].max.get());
    try testing.expectEqual(.game, all[1].scope);
    try testing.expectEqualStrings("Where", all[2].label.slice());
    try testing.expectEqual(1, all[2].value.get().?.choice);
    for ([_][]const u8{ "Top", "Bottom left", "Off" }, all[2].choices.slice()) |want, got| try testing.expectEqualStrings(want, got.slice());
    try testing.expectEqual(.file, all[3].path.get());
    try testing.expectEqualStrings("jpg", all[3].extensions.slice()[1].slice());
}

test "a choice that can be null has none of them as its first" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const corner = t.setting(Corner, 0, "Example.Corner");
    try testing.expectEqual(null, corner.get().mine.get());
    try t.set("Example.Corner", "mine", .{ .choice = 3 });
    try testing.expectEqual(2, corner.get().mine.get().?);
    try testing.expectError(error.Invalid, t.set("Example.Corner", "mine", .{ .choice = 4 }));
    {
        defer @import("../Tasks.zig").letGo();
        const groups = t.h.plugins[1].settings.list();
        const all = groups.slice()[3].settings.slice();
        for ([_][]const u8{ "As the game has it", "Top", "Bottom left", "Off" }, all[0].choices.slice()) |want, got| try testing.expectEqualStrings(want, got.slice());
        try testing.expectEqualStrings("None", all[1].choices.slice()[0].slice());
        try testing.expectEqual(3, all[0].value.get().?.choice);
        try testing.expectEqual(0, all[1].value.get().?.choice);
    }
    try t.set("Example.Corner", "mine", .{ .choice = 0 });
    try testing.expectEqual(null, corner.get().mine.get());
}

test "a number or toggle that can be null says so, and what it is once it isn't" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const corner = t.setting(Corner, 0, "Example.Corner");
    {
        defer @import("../Tasks.zig").letGo();
        const groups = t.h.plugins[1].settings.list();
        const all = groups.slice()[3].settings.slice();
        for (all[2..]) |*x| try testing.expect(x.value.get().? == .none and x.optional and x.isDefault);
        try testing.expectEqualStrings("Any", all[2].nothing.slice());
        try testing.expectEqual(4, all[2].start.get().?.get().?.number);
        try testing.expect(!all[3].start.get().?.get().?.toggle);
        // A choice has its own
        try testing.expect(all[0].start.get() == null);
    }
    try t.set("Example.Corner", "size", .{ .number = 0 });
    try t.set("Example.Corner", "on", .{ .toggle = false });
    try testing.expectEqual(1, corner.get().size.get());
    try testing.expectEqual(false, corner.get().on.get());
    for ([_][]const u8{ "size", "on" }) |x| try t.set("Example.Corner", x, .none);
    try testing.expectEqual(null, corner.get().size.get());
    try testing.expectEqual(null, corner.get().on.get());
    try testing.expectError(error.Invalid, t.set("Example.Look", "scale", .none));
}

const Hearing = struct {
    scale: os.atomic.Value(f32) = .init(0),
    times: os.atomic.Value(u32) = .init(0),

    fn look(x: *Hearing, now: Look) void {
        x.scale.store(now.scale, .release);
        x.any();
    }

    fn any(x: *Hearing) void {
        _ = x.times.fetchAdd(1, .acq_rel);
    }

    fn wait(x: *Hearing, scale: f32) !void {
        for (0..500) |_| {
            if (x.scale.load(.acquire) == scale) return;
            os.thread.sleepMs(10);
        }
        return error.NotHeard;
    }

    fn waitTimes(x: *Hearing, times: u32) !void {
        for (0..500) |_| {
            if (x.times.load(.acquire) >= times) return;
            os.thread.sleepMs(10);
        }
        return error.NotHeard;
    }
};

test "changes are heard by who asked, its own plugin or one that depends on it, till they drop it" {
    defer Answers.letGo();
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    try t.h.plugins[1].declare(io, t.path, &.{&t.h.plugins[0].settings});
    // Each has its own, the second its own first
    try testing.expect(t.look().self != t.setting(Look, 1, "Example.Look").self);
    var first: Hearing = .{};
    var any: Hearing = .{};
    const on = t.look().changed(.init(&first, Hearing.look));
    try testing.expect(on.table != null);
    try testing.expect(t.h.plugins[1].settings.changed(.init(&any, Hearing.any)).table != null);
    try t.set("Example.Look", "scale", .{ .number = 2 });
    try first.wait(2);
    // Two before it's heard the first are heard as one
    try any.waitTimes(1);
    on.drop();
    const times = first.times.load(.acquire);
    try t.set("Example.Look", "scale", .{ .number = 3 });
    try any.waitTimes(2);
    try testing.expectEqual(times, first.times.load(.acquire));
    t.h.plugins[0].settings.things.close();
    try testing.expectEqual(null, t.look().changed(.init(&first, Hearing.look)).table);
}

const Pressed = struct {
    times: u32 = 0,

    fn heard(x: *Pressed, e: W.InputEvent) void {
        if (e.what.get().? == .press) x.times += 1;
    }
};

test "a binding follows the key a setting holds" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    var pressed: Pressed = .{};
    const context = t.h.plugins[0].input().context(false);
    context.enable(true);
    try testing.expectError(error.Invalid, context.bindKeyNamed("Example.Look.scale", .{}, .init(&pressed, Pressed.heard)));
    try testing.expectError(error.Invalid, context.bindKeyNamed("Example.Keys.gone", .{}, .init(&pressed, Pressed.heard)));
    _ = try context.bindKeyNamed("Example.Keys.next", .{}, .init(&pressed, Pressed.heard));
    const router = t.h.display.input.router();
    for ([_][]const Ui.Chord{ &.{}, &.{.{ .control = .of(.{ .key = .f7 }) }}, &.{.{ .control = .of(.{ .key = .f9 }) }}, &.{ .{ .control = .of(.{ .key = .f9 }) }, .{ .control = .of(.{ .key = .f7 }) } } }, [_]u32{ 0, 1, 1, 2 }) |keys, times| {
        try t.set("Example.Keys", "next", .{ .keys = .from(keys) });
        for ([_]bool{ true, false }) |down| _ = router.press(.{}, .key(.f7), down, false);
        t.h.present();
        try testing.expectEqual(times, pressed.times);
    }
}

test "one that's disabled has its default, says why, and is as it was after" {
    defer Answers.letGo();
    defer @import("../Tasks.zig").letGo();
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    try t.set("Example.Look", "scale", .{ .number = 2 });
    const first = t.h.plugins[1].settings.disable(named("Example.Look", "scale"), "It's broken here.");
    const second = t.h.plugins[1].settings.disable(named("Example.Look", "scale"), "Still.");
    try testing.expectEqual(1.5, t.look().get().scale);
    try testing.expectEqual(4, t.look().get().sides);
    const groups = t.h.plugins[1].settings.list();
    const all = groups.slice()[1].settings.slice();
    try testing.expectEqualStrings("Still.", all[0].disabled.slice());
    try testing.expectEqual(0, all[1].disabled.len);
    // Saved for once it can be used
    try t.set("Example.Look", "scale", .{ .number = 3 });
    second.drop();
    try testing.expectEqual(1.5, t.look().get().scale);
    first.drop();
    try testing.expectEqual(3, t.look().get().scale);
    // One that isn't there yet
    const later = t.h.plugins[1].settings.disable(named("Example.Look", "nothing"), "No.");
    try testing.expect(later.table != null);
    later.drop();
}
