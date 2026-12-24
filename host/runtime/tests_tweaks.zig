//! A `.wrs`'s tweaks going in and out of a running game's code.

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const testing = std.testing;
const Tasks = @import("Tasks.zig");
const Trial = @import("tests_script_files.zig").Trial;
const Harness = @import("tests_plugins.zig").Harness;
const W = @import("wraith").Wraith;

const path = @import("tests_script_files.zig").path;

/// `mov eax, 1` and `ret`, for a file to patch.
const Page = struct {
    bytes: os.memory.PageSlice,

    fn init() !Page {
        const p: Page = .{ .bytes = try os.memory.allocAny(64) };
        @memcpy(p.bytes[0..6], "\xb8\x01\x00\x00\x00\xc3");
        return p;
    }

    fn run(p: Page) u32 {
        return @as(*const fn () callconv(.c) u32, @ptrCast(p.bytes.ptr))();
    }
};

const Playing = struct {
    t: Trial,
    page: Page,

    fn init(x: *Playing) !void {
        x.page = try .init();
        try x.t.initWith(.{ "lua", "js" });
    }

    fn deinit(x: *Playing) void {
        x.t.deinit();
        os.memory.free(x.page.bytes);
    }

    /// The file, with `@` as where the page is.
    fn write(x: *Playing, text: []const u8) !void {
        const a = x.t.h.arena.allocator();
        const at = try std.fmt.allocPrint(a, "0x{x}", .{@intFromPtr(x.page.bytes.ptr)});
        try x.t.h.player.project.write(path, try std.mem.replaceOwned(u8, a, text, "@", at));
    }

    fn one(x: *Playing, name: []const u8) !?W.TweakInfo {
        for (try x.t.h.player.tweaks.list(x.t.h.arena.allocator())) |i| if (std.mem.endsWith(u8, i.id.slice(), name)) return i;
        return null;
    }

    /// Steps until the tweak whose id ends with `name` is in `state`.
    fn becomes(x: *Playing, name: []const u8, state: W.TweakState) !W.TweakInfo {
        var last: ?W.TweakInfo = null;
        for (0..1000) |_| {
            x.t.h.plugins.step();
            last = try x.one(name);
            if (last) |i| if (i.state == state) return i;
            os.thread.sleepMs(5);
        }
        std.debug.print("{s} is {?t}, not {t}: {s}\n", .{ name, if (last) |i| i.state else null, state, if (last) |i| i.problem.slice() else "" });
        for ((try x.t.h.player.problems.get(x.t.h.arena.allocator())).slice()) |p| std.debug.print("{d}: {s}\n", .{ p.line, p.message.slice() });
        return error.TestUnexpectedResult;
    }

    fn set(x: *Playing, name: []const u8, on: bool) !void {
        try x.t.h.player.tweaks.setOn((try x.one(name)).?.id.slice(), on, null);
    }
};

const source =
    \\use Wraith;
    \\[Group("Fun")] namespace Fun {
    \\    static much: i32 = 3;
    \\    code lua { print('fun on') function stop() print('fun off') end }
    \\
    \\    [Tweak] namespace Five {
    \\        [Range(1, 50)] static to: i32 = 5;
    \\        static ran: i32 = 0;
    \\        [At("@+1")] static value;
    \\        [Patch("value-1", expect: "B8 01 00 00 00")] code asm {
    \\            inc dword ptr [ran]
    \\            mov eax, dword ptr [to]
    \\            add eax, dword ptr [much]
    \\        }
    \\    }
    \\
    \\    [Tweak] namespace Seven {
    \\        [Patch("@")] code bytes { B8 07 00 00 00 }
    \\    }
    \\
    \\    [Tweak] namespace Bad {
    \\        code lua {
    \\            error('no')
    \\        }
    \\    }
    \\
    \\    [Tweak(mode: once)] namespace go {
    \\        code js { print(`went ${data.much}`); }
    \\    }
    \\    [Tweak(mode: once)] namespace fails {
    \\        code lua { error('cannot') }
    \\    }
    \\    [Tweak] namespace Wrong {
    \\        [Patch("@")] code asm {
    \\            mov eax, 2
    \\            mov eax, dword ptr [gone]
    \\        }
    \\        [At("nothere.dll+4")] static gone;
    \\    }
    \\}
;

test "tweaks patch the game while they're on, with the groups they're in" {
    var x: Playing = undefined;
    try x.init();
    defer x.deinit();
    errdefer x.t.h.show();
    const tweaks = &x.t.h.player.tweaks;
    const page = x.page;
    try x.write(source);
    _ = try x.becomes("Five", .off);
    try testing.expectEqual(1, page.run());
    try testing.expectEqual(0, x.t.scripts.files().len);

    try x.set("Five", true);
    const five = try x.becomes("Five", .running);
    try testing.expectEqual(8, page.run());
    _ = try x.becomes("Fun", .running);
    try x.t.h.heard("fun on");
    try tweaks.set(five.id.slice(), "to", .of(.{ .number = 9 }));
    try testing.expectEqual(12, page.run());
    // The game's current value
    const values = (try x.one("Five")).?.values.slice();
    try testing.expectEqual(9, values[0].value.get().?.number);
    try testing.expectEqual(2, values[1].value.get().?.number);

    // Only one can be there, and the other fails alone
    try x.set("Seven", true);
    const seven = try x.becomes("Seven", .failed);
    try testing.expect(!seven.on and seven.problem.len > 0);
    try testing.expectEqual(12, page.run());

    try x.set("Five", false);
    _ = try x.becomes("Fun", .off);
    try testing.expectEqual(1, page.run());
    try x.t.h.heard("fun off");
    try x.set("Seven", true);
    _ = try x.becomes("Seven", .running);
    try testing.expectEqual(7, page.run());

    try x.set("Bad", true);
    const bad = try x.becomes("Bad", .failed);
    try testing.expectEqualStrings("no (line 23)", bad.problem.slice());
    try testing.expectEqual(7, page.run());

    try tweaks.press((try x.one("/go")).?.id.slice());
    for (0..1000) |_| {
        x.t.h.plugins.step();
        if (x.t.h.times("went 3") > 0) break;
        os.thread.sleepMs(5);
    } else return error.TestUnexpectedResult;
    try tweaks.run((try x.one("fails")).?.id.slice());
    try testing.expect(std.mem.startsWith(u8, (try x.becomes("fails", .failed)).problem.slice(), "cannot"));

    tweaks.allOff(null);
    _ = try x.becomes("Fun", .off);
    try testing.expectEqual(1, page.run());

    try x.set("Wrong", true);
    const wrong = try x.becomes("Wrong", .failed);
    errdefer std.debug.print("it said {s}\n", .{wrong.problem.slice()});
    try testing.expect(std.mem.find(u8, wrong.problem.slice(), "nothere.dll") != null and std.mem.endsWith(u8, wrong.problem.slice(), "(line 36)"));
    try testing.expectEqual(1, page.run());
    Tasks.letGo();
}

const lifetime_lua =
    \\    code lua { function changed() print('group ' .. data.much) end }
    \\    [Tweak] namespace Stays {
    \\        static n: i32 = 1;
    \\        code lua {
    \\            print('body')
    \\            function start() print('start ' .. data.n) end
    \\            function changed() print('n ' .. data.n .. ' ' .. data.much) if data.n == 13 then error('unlucky') end end
    \\            function stop() print('stop') end
    \\        }
    \\    }
    \\    [Tweak(mode: once)] namespace Runs {
    \\        [Patch("@")] code bytes { B8 05 00 00 00 }
    \\        code lua { function start() print('once') end function changed() print('never') end function stop() print('undone') end }
    \\    }
;

const lifetime_js =
    \\    code js { function changed() { print(`group ${data.much}`); } }
    \\    [Tweak] namespace Stays {
    \\        static n: i32 = 1;
    \\        code js {
    \\            print('body');
    \\            async function start() { await null; print(`start ${data.n}`); }
    \\            function changed() { print(`n ${data.n} ${data.much}`); if (data.n === 13) throw new Error('unlucky'); }
    \\            function stop() { print('stop'); }
    \\        }
    \\    }
    \\    [Tweak(mode: once)] namespace Runs {
    \\        [Patch("@")] code bytes { B8 05 00 00 00 }
    \\        code js { function start() { print('once'); } function changed() { print('never'); } function stop() { print('undone'); } }
    \\    }
;

test "a tweak's code starts, hears of its values and its group's, and stops, and one that runs once is undone" {
    inline for (.{ lifetime_lua, lifetime_js }) |code| {
        var x: Playing = undefined;
        try x.init();
        defer x.deinit();
        errdefer x.t.h.show();
        const h = &x.t.h;
        const tweaks = &h.player.tweaks;
        try x.write("use Wraith;\n[Group] namespace G {\n    static much: i32 = 1;\n" ++ code ++ "\n}");
        const stays = (try x.becomes("/Stays", .off)).id.slice();
        try tweaks.setOn(stays, true, null);
        _ = try x.becomes("/Stays", .running);
        try tweaks.set(stays, "n", .of(.{ .number = 2 }));
        try h.heard("n 2 1");
        try testing.expectEqual(0, h.times("group 1"));
        // Its own first, then what's in it
        try tweaks.set("/G", "much", .of(.{ .number = 3 }));
        try h.heard("group 3");
        try h.heard("n 2 3");

        const runs = (try x.one("/Runs")).?.id.slice();
        for (1..3) |n| {
            try tweaks.press(runs);
            for (0..1000) |_| {
                h.plugins.step();
                if (h.times("undone") == n and (try x.one("/Runs")).?.state == .off) break;
                os.thread.sleepMs(5);
            } else return error.TestUnexpectedResult;
            try testing.expectEqual(n, h.times("once"));
            try testing.expectEqual(1, x.page.run());
        }
        try testing.expectEqual(0, h.times("never"));
        _ = try x.becomes("/Stays", .running);

        try tweaks.set(stays, "n", .of(.{ .number = 13 }));
        const failed = try x.becomes("/Stays", .failed);
        try testing.expect(std.mem.find(u8, failed.problem.slice(), "unlucky") != null);
        try h.heard("stop");

        const wanted = [_][]const u8{ "body", "start 1", "n 2 1", "group 3", "n 2 3", "once", "undone", "once", "undone", "n 13 3", "stop" };
        var n: usize = 0;
        var i: usize = 0;
        while (h.log.at(i)) |e| : (i += 1) for (wanted) |text| if (std.mem.eql(u8, e.message, text)) {
            try testing.expect(n < wanted.len);
            try testing.expectEqualStrings(wanted[n], text);
            n += 1;
            break;
        };
        try testing.expectEqual(wanted.len, n);
        Tasks.letGo();
    }
}

test "an edit waits for what's on to be run again, and what's set to start with the game does" {
    var x: Playing = undefined;
    try x.init();
    defer x.deinit();
    errdefer x.t.h.show();
    const page = x.page;
    try x.t.h.player.chosen.write(.tweaks, "{\"atLaunch\":[\"" ++ path ++ "/A\"]}");
    try x.write("use Wraith;\n[Tweak] namespace A {\n[Patch(\"@\")] code bytes { B8 02 00 00 00 }\n}\n[Tweak] namespace B { static n: i32 = 0; }");
    _ = try x.becomes("/A", .running);
    try testing.expectEqual(2, page.run());

    try x.write("use Wraith;\n[Tweak] namespace A {\n[Patch(\"@\")] code bytes { B8 03 00 00 00 }\n}\n[Tweak] namespace B { static n: i32 = 0; }");
    for (0..80) |_| {
        x.t.h.plugins.step();
        os.thread.sleepMs(5);
    }
    try testing.expectEqual(2, page.run());
    x.t.scripts.run(path);
    for (0..1000) |_| {
        x.t.h.plugins.step();
        if (page.run() == 3) break;
        os.thread.sleepMs(5);
    } else return error.TestUnexpectedResult;

    // Starting one applies all its current values, unless they're invalid
    try x.write("use Wraith;\n[Tweak] namespace A {\n[Patch(\"@\")] code bytes { B8 04 00 00 00 }\n}\n[Tweak] namespace B { static n: Gone = 0; }");
    _ = try x.becomes("/A", .running);
    try x.set("/B", true);
    _ = try x.becomes("/B", .failed);
    try testing.expectEqual(3, page.run());
    try x.write("use Wraith;\n[Tweak] namespace A {\n[Patch(\"@\")] code bytes { B8 04 00 00 00 }\n}\n[Tweak] namespace B { static n: i32 = 0; }");
    try x.set("/B", true);
    _ = try x.becomes("/B", .running);
    _ = try x.becomes("/A", .running);
    try testing.expectEqual(4, page.run());

    x.t.scripts.stop(path);
    _ = try x.becomes("/A", .off);
    try x.t.becomes(null);
    try testing.expectEqual(1, page.run());
    Tasks.letGo();
}

test "tweaks start in the order they were turned on, each once all of its groups' code is done" {
    var x: Playing = undefined;
    try x.init();
    defer x.deinit();
    errdefer x.t.h.show();
    const h = &x.t.h;
    try h.player.chosen.write(.tweaks, "{\"atLaunch\":[\"" ++ path ++ "/Second/B\",\"" ++ path ++ "/First/A\",\"" ++ path ++ "/Second/C\"]}");
    try x.write(
        \\use Wraith;
        \\[Group] namespace First {
        \\    [Tweak] namespace A {
        \\        code lua { print('in A') }
        \\    }
        \\    namespace Later {
        \\        code lua { print('in First') }
        \\    }
        \\}
        \\[Group] namespace Second {
        \\    [Tweak] namespace C {
        \\        code lua { print('in C') }
        \\    }
        \\    [Tweak] namespace B {
        \\        code lua { print('in B') }
        \\    }
        \\    namespace Later {
        \\        code lua { wraith:tasks():delay(50) print('in Second') }
        \\    }
        \\}
        \\namespace Shared {
        \\    code lua { print('in all') }
        \\}
    );
    _ = try x.becomes("/C", .running);
    const wanted = [_][]const u8{ "in all", "in Second", "in B", "in First", "in A", "in C" };
    var n: usize = 0;
    var i: usize = 0;
    while (h.log.at(i)) |e| : (i += 1) if (std.mem.startsWith(u8, e.message, "in ")) {
        try testing.expect(n < wanted.len);
        try testing.expectEqualStrings(wanted[n], e.message);
        n += 1;
    };
    try testing.expectEqual(wanted.len, n);
    Tasks.letGo();
}

test "what a tweak's tasks were waiting for as it goes off isn't logged as an error" {
    inline for (.{
        "code lua { local t = wraith:tasks() t:spawn(function() print('waits') t:delay(600000) end) }",
        "code js { const t = wraith.tasks(); t.spawn(async () => { print('waits'); await t.delay(600000); }); }",
    }) |code| {
        var x: Playing = undefined;
        try x.init();
        defer x.deinit();
        errdefer x.t.h.show();
        try x.write("use Wraith;\n[Tweak] namespace A {\n" ++ code ++ "\n}");
        _ = try x.becomes("/A", .off);
        try x.set("/A", true);
        _ = try x.becomes("/A", .running);
        try x.t.h.heard("waits");
        try x.set("/A", false);
        _ = try x.becomes("/A", .off);
        x.t.h.plugins.idle();
        var i: usize = 0;
        while (x.t.h.log.at(i)) |e| : (i += 1) try testing.expect(e.level != .err);
        Tasks.letGo();
    }
}

test "one turned off while it's starting is stopped, and holds up nothing" {
    var x: Playing = undefined;
    try x.init();
    defer x.deinit();
    errdefer x.t.h.show();
    try x.write(
        \\use Wraith;
        \\[Tweak] namespace A {
        \\    code lua { print('waits') wraith:tasks():delay(600000) }
        \\}
        \\[Tweak] namespace B {
        \\    code lua { print('ran') }
        \\}
    );
    _ = try x.becomes("/A", .off);
    try x.set("/A", true);
    try x.t.h.heard("waits");
    try x.set("/B", true);
    try x.set("/A", false);
    _ = try x.becomes("/B", .running);
    const off = try x.becomes("/A", .off);
    try testing.expectEqual(0, off.problem.len);
    Tasks.letGo();
}

test "code outside a file's tweaks runs with them all off, till the file's stopped" {
    var x: Playing = undefined;
    try x.init();
    defer x.deinit();
    errdefer x.t.h.show();
    try x.write(
        \\use Wraith;
        \\static n: i32 = 0;
        \\code lua { data.n = data.n + 1 print('root on ' .. data.n) function stop() print('root off') end }
        \\[Tweak] namespace A {
        \\    code lua { print('A on') function stop() print('A off') end }
        \\}
    );
    _ = try x.becomes("/A", .off);
    // One that isn't run is only in for its tweaks
    try x.set("/A", true);
    try x.t.h.heard("A on");
    try x.set("/A", false);
    try x.t.h.heard("root off");

    x.t.scripts.run(path);
    try x.t.becomes(.running);
    try testing.expectEqual(2, x.t.h.times("root on 1"));
    try testing.expectEqual(.off, (try x.one("/A")).?.state);
    for (0..2) |_| {
        try x.set("/A", true);
        _ = try x.becomes("/A", .running);
        try x.set("/A", false);
        _ = try x.becomes("/A", .off);
    }
    try x.t.becomes(.running);
    try testing.expectEqual(3, x.t.h.times("A on"));
    try testing.expectEqual(1, x.t.h.times("root off"));
    x.t.scripts.stop(path);
    try x.t.becomes(null);
    try testing.expectEqual(2, x.t.h.times("root off"));
    Tasks.letGo();
}

test "a plugin's file finds its tweaks as it starts, and they go on after its code" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const folder = try h.folder("finds", "example.finds", "title: \"Finds\", wrs: { \"items.wrs\", \"last.wrs\" }", null);
    try h.write("finds", "items.wrs",
        \\use Wraith;
        \\code lua {
        \\    local all = wraith:tweaks():list()
        \\    print('found ' .. #all)
        \\    wraith:tweaks():setOn(all[1].id, true)
        \\    print('it is ' .. wraith:tweaks():list()[1].state)
        \\}
        \\[Tweak] namespace A {
        \\    code lua { print('A on') }
        \\}
    );
    try h.write("finds", "last.wrs", "code lua { print('last') }");
    try h.plugins.read(testing.io, folder, .{});
    try h.plugins.read(testing.io, try h.shipped("lua", @import("test_plugins").lua), .{ .source = .builtin });
    try h.plugins.start();
    h.plugins.idle();
    _ = try becomes(&h, "example.finds:items.wrs/A", .running);
    const wanted = [_][]const u8{ "found 1", "it is starting", "last", "A on" };
    var n: usize = 0;
    var i: usize = 0;
    while (h.log.at(i)) |e| : (i += 1) for (wanted) |text| if (std.mem.eql(u8, e.message, text)) {
        try testing.expectEqualStrings(wanted[n], text);
        n += 1;
    };
    try testing.expectEqual(wanted.len, n);
    Tasks.letGo();
}

test "a plugin's tweaks are there while it runs, and come out as it stops" {
    var page: Page = try .init();
    defer os.memory.free(page.bytes);
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const plugins = &h.plugins;
    const tweaks = &h.player.tweaks;
    const at = try std.fmt.allocPrint(a, "0x{x}", .{@intFromPtr(page.bytes.ptr)});
    const folder = try h.folder("patches", "example.patches", "title: \"Patches\"", null);
    try h.write("patches", "items.wrs", try std.mem.replaceOwned(u8, a, "use Wraith;\n[Tweak] namespace Nine {\n    [Patch(\"@\")] code bytes { B8 09 00 00 00 }\n}", "@", at));
    try plugins.read(testing.io, folder, .{});
    try plugins.start();
    plugins.idle();
    const id = "example.patches:items.wrs/Nine";
    try testing.expectEqualStrings(id, (try tweaks.list(a))[0].id.slice());

    for (0..2) |_| {
        try tweaks.setOn(id, true, null);
        for (0..1000) |_| {
            plugins.step();
            if (page.run() == 9) break;
            os.thread.sleepMs(5);
        }
        try testing.expectEqual(9, page.run());
        // It's the player's, so it's on again as the plugin is
        try testing.expect(plugins.set("example.patches", false));
        plugins.idle();
        try testing.expectEqual(1, page.run());
        try testing.expectEqual(0, (try tweaks.list(a)).len);
        try testing.expect(plugins.set("example.patches", true));
        plugins.idle();
    }
}

/// A plugin with `script`, in `name`'s language, that attaches to its tweaks.
fn startAttaching(h: *Harness, comptime runner: []const u8, name: []const u8, script: []const u8) !void {
    const a = h.arena.allocator();
    const folder = try h.folder("does", "example.does", try std.fmt.allocPrint(a, "title: \"Does\", wrs: {{ \"{s}\" }}", .{name}), null);
    try h.write("does", "items.skry",
        \\namespace Example;
        \\use Wraith;
        \\[Group("Items")] namespace Items {
        \\    [Tweak("More"), Key("F6")] struct More { [Range(1, 100)] times: f32 = 2, [Choices({ "1: One", "2: Two" })] which: i32 = 2 }
        \\    [Tweak(mode: once)] struct Give { [Choices({})] item: i32 = 7 }
        \\    [Tweak] struct Never {}
        \\}
    );
    try h.write("does", name, script);
    try h.plugins.read(testing.io, folder, .{});
    try h.plugins.read(testing.io, try h.shipped(runner, @field(@import("test_plugins"), runner)), .{ .source = .builtin });
    try h.plugins.start();
    h.plugins.idle();
}

fn becomes(h: *Harness, id: []const u8, state: W.TweakState) !W.TweakInfo {
    for (0..1000) |_| {
        h.plugins.step();
        for (try h.player.tweaks.list(h.arena.allocator())) |i| if (std.mem.eql(u8, i.id.slice(), id) and i.state == state) return i;
        os.thread.sleepMs(5);
    }
    for (try h.player.tweaks.list(h.arena.allocator())) |i| std.debug.print("{s} is {t}, {s}\n", .{ i.id.slice(), i.state, i.problem.slice() });
    return error.TestUnexpectedResult;
}

const more = "example.does:items.skry/Example/Items/More";
const give = "example.does:items.skry/Example/Items/Give";

const does_lua =
    \\local giving = wraith:tweaks():of(Example.Items.Give)
    \\local code = {}
    \\function code:start(v)
    \\    print('on ' .. v.times .. ' ' .. v.which)
    \\end
    \\function code:changed(v)
    \\    print('now ' .. v.times .. ' ' .. v.which)
    \\    if v.times == 13 then error('unlucky') end
    \\end
    \\function code:stop() print('off') end
    \\more = wraith:tweaks():of(Example.Items.More):attach(code)
    \\give = giving:attach({ start = function(_, v) print('gave ' .. v.item) end })
    \\giving:setChoices('item', { '5: Potion', '9: Elixir' })
;

const does_js =
    \\const giving = wraith.tweaks().of(Example.Items.Give);
    \\let more = wraith.tweaks().of(Example.Items.More).attach({
    \\    start(v) { print(`on ${v.times} ${v.which}`); },
    \\    changed(v) {
    \\        print(`now ${v.times} ${v.which}`);
    \\        if (v.times === 13) throw new Error('unlucky');
    \\    },
    \\    stop() { print('off'); },
    \\});
    \\let give = giving.attach({ start(v) { print(`gave ${v.item}`); } });
    \\giving.setChoices('item', ['5: Potion', '9: Elixir']);
;

test "a plugin's code does its tweaks: as they start, change and stop, and one it can't goes off" {
    inline for (.{ "lua", "js" }, .{ "main.lua", "main.js" }, .{ does_lua, does_js }) |runner, name, script| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        try startAttaching(&h, runner, name, script);
        const tweaks = &h.player.tweaks;
        const a = h.arena.allocator();
        const all = try tweaks.list(a);
        // The one without a handler isn't listed
        try testing.expectEqual(3, all.len);
        try testing.expectEqualStrings("Does", all[0].pluginTitle.slice());
        try testing.expectEqualStrings("More", all[1].title.slice());
        try testing.expect(all[1].key.get() != null and all[1].values.len == 2 and all[2].mode == .once);

        try tweaks.setOn(more, true, null);
        _ = try becomes(&h, more, .running);
        _ = try becomes(&h, "example.does:/Example/Items", .running);
        const first = if (comptime std.mem.eql(u8, runner, "lua")) "on 2.0 2" else "on 2 2";
        try testing.expectEqual(1, h.times(first));
        try tweaks.set(more, "which", .of(.{ .choice = 0 }));
        try h.heard(if (comptime std.mem.eql(u8, runner, "lua")) "now 2.0 1" else "now 2 1");
        // Turning another on tells it nothing
        try tweaks.run(give);
        try h.heard("gave 5");
        try tweaks.set(give, "item", .of(.{ .choice = 1 }));
        _ = try becomes(&h, give, .off);
        try tweaks.run(give);
        try h.heard("gave 9");
        try testing.expectEqual(1, h.times(first));

        // It was on, so it's told it's off
        try tweaks.set(more, "times", .of(.{ .number = 13 }));
        const failed = try becomes(&h, more, .failed);
        try testing.expect(std.mem.find(u8, failed.problem.slice(), "unlucky") != null);
        try h.heard("off");
        try tweaks.set(more, "times", .of(.{ .number = 4 }));
        try tweaks.setOn(more, true, null);
        _ = try becomes(&h, more, .running);
        // However soon after it failed, it's only running once its code's been told
        try testing.expectEqual(1, h.times(if (comptime std.mem.eql(u8, runner, "lua")) "on 4.0 1" else "on 4 1"));

        // It's off before the plugin stops, and on again with it
        try testing.expect(h.plugins.set("example.does", false));
        h.plugins.idle();
        try testing.expectEqual(2, h.times("off"));
        try testing.expectEqual(0, (try tweaks.list(a)).len);
        try testing.expect(h.plugins.set("example.does", true));
        h.plugins.idle();
        _ = try becomes(&h, more, .running);
        Tasks.letGo();
    }
}

test "code attaches to a tweak of asm by its id, and hears of it once it's in" {
    var page: Page = try .init();
    defer os.memory.free(page.bytes);
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const tweaks = &h.player.tweaks;
    try h.tmp.dir.createDirPath(testing.io, "does");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "does/made.wrs", .data = try std.fmt.allocPrint(a,
        \\use Wraith;
        \\[Tweak("Made")] namespace Made {{
        \\    static n: i32 = 3;
        \\    [Patch("0x{x}")] code bytes {{ B8 09 00 00 00 }}
        \\}}
    , .{@intFromPtr(page.bytes.ptr)}) });
    try startAttaching(&h, "lua", "main.lua",
        \\local id = 'example.does:made.wrs/Made'
        \\made = wraith:tweaks():attach(id, { start = function(_, values) print('made on ' .. values[1].name) end, stop = function() print('made off') end })
    );
    const id = "example.does:made.wrs/Made";
    try tweaks.setOn(id, true, null);
    _ = try becomes(&h, id, .running);
    try testing.expectEqual(9, page.run());
    try testing.expectEqual(1, h.times("made on n"));
    try tweaks.setOn(id, false, null);
    _ = try becomes(&h, id, .off);
    try testing.expectEqual(1, page.run());
    try testing.expectEqual(1, h.times("made off"));
    Tasks.letGo();
}

noinline fn patched(x: u32) callconv(.c) u32 {
    var n = x;
    asm volatile (""
        : [n] "+r" (n),
    );
    return n *% 3 +% 1;
}

/// 7, with room for a patch in place.
fn roomy() callconv(.naked) u32 {
    asm volatile (
        \\mov $7, %%eax
        \\.rept 12
        \\nop
        \\.endr
        \\ret
    );
}

test "asm and its data go far away together, with no memory free near the game's code" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const tweaks = &h.player.tweaks;
    mem.Placement.tiers = .initMany(&.{ .cave, .far, .anywhere });
    defer mem.Placement.tiers = .full;
    try h.tmp.dir.createDirPath(testing.io, "does");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "does/made.wrs", .data = try std.fmt.allocPrint(a,
        \\use Wraith;
        \\[Tweak("Made")] namespace Made {{
        \\    static first: i32 = 40;
        \\    static blank: [4]i32 = {{}};
        \\    static second: i32 = 2;
        \\    [Patch("0x{x}")] code asm {{
        \\        mov eax, [first]
        \\        add eax, [blank]
        \\        add eax, [second]
        \\        ret
        \\    }}
        \\    [Patch("0x{x}", size: 12)] code asm {{
        \\        add eax, [first]
        \\    }}
        \\}}
    , .{ @intFromPtr(&patched), @intFromPtr(&roomy) + 5 }) });
    // Not known until it runs, or it's inlined and its `ret` leaves this
    var at = @intFromPtr(&roomy);
    std.mem.doNotOptimizeAway(&at);
    const seven: *const fn () callconv(.c) u32 = @ptrFromInt(at);
    try startAttaching(&h, "lua", "main.lua", "print('started')");
    const id = "example.does:made.wrs/Made";
    try testing.expectEqual(16, patched(5));
    try testing.expectEqual(7, seven());
    try tweaks.setOn(id, true, null);
    _ = try becomes(&h, id, .running);
    try testing.expectEqual(42, patched(5));
    try testing.expectEqual(47, seven());
    try tweaks.setOn(id, false, null);
    _ = try becomes(&h, id, .off);
    try testing.expectEqual(16, patched(5));
    try testing.expectEqual(7, seven());
    Tasks.letGo();
}

/// How often an ended `wraith` refused a call from `language`.
fn refusals(h: *Harness, language: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (h.log.at(i)) |e| : (i += 1) n += @intFromBool(std.mem.startsWith(u8, e.message, language) and std.mem.endsWith(u8, e.message, "this Wraith.Api is gone, its script has stopped"));
    return n;
}

test "a script of the project's can reserve and patch its file's statics" {
    var x: Playing = undefined;
    try x.init();
    defer x.deinit();
    errdefer x.t.h.show();
    try x.write(
        \\use Wraith;
        \\[Tweak] namespace Fill {
        \\    static room: [16]u8 = {};
        \\    code lua {
        \\        local at = wraith:addresses():get('Fill.room')
        \\        held = wraith:code():reserve({ { address = at, size = 8 } }, {})
        \\        wraith:code():patchBytes(at + 8, '\x02', {})
        \\        print('filled')
        \\    }
        \\}
    );
    _ = try x.becomes("/Fill", .off);
    try x.set("/Fill", true);
    _ = try x.becomes("/Fill", .running);
    try testing.expectEqual(1, x.t.h.times("filled"));
    try x.set("/Fill", false);
    _ = try x.becomes("/Fill", .off);
}

test "what a tweak's own code makes goes as it goes off, and what it left of its `wraith` is no use" {
    var x: Playing = undefined;
    try x.init();
    defer x.deinit();
    errdefer x.t.h.show();
    const tweaks = &x.t.h.player.tweaks;
    try x.write(
        \\use Wraith;
        \\static there: bool = true;
        \\code lua { left = {} }
        \\code js { const left = {}; }
        \\[Tweak] namespace Stay { static n: i32 = 0; }
        \\[Tweak] namespace Lua {
        \\    code lua {
        \\        left.wraith = wraith
        \\        wraith:code():patchBytes(@, '\xB8\x02\x00\x00\x00', {})
        \\        wraith:tasks():spawn(function() print('lua in') wraith:tasks():sleep(1000000000000) print('after') wraith:id() print('out') end)
        \\        function stop() wraith:id() print('lua stop') end
        \\    }
        \\}
        \\[Tweak] namespace Js {
        \\    code js {
        \\        left.wraith = wraith;
        \\        wraith.code().patchBytes(@, new Uint8Array([0xB8, 3, 0, 0, 0]), {});
        \\        wraith.tasks().spawn(async () => { print('js in'); await wraith.tasks().sleep(1000000000000); print('out'); });
        \\        function stop() { wraith.id(); print('js stop'); }
        \\    }
        \\}
        \\[Tweak(mode: once)] namespace lua_after {
        \\    code lua { print('lua ' .. select(2, pcall(function() return left.wraith:id() end))) }
        \\}
        \\[Tweak(mode: once)] namespace js_after {
        \\    code js { try { left.wraith.id(); print('js has it'); } catch (e) { print(`js ${e.message}`); } }
        \\}
    );
    _ = try x.becomes("/Stay", .off);
    try x.set("/Stay", true);
    inline for (.{ "/Lua", "/Js" }, .{ "lua", "js" }, .{ 2, 3 }) |name, language, value| {
        // Again is as the first time
        for (1..3) |n| {
            try x.set(name, true);
            _ = try x.becomes(name, .running);
            try testing.expectEqual(value, x.page.run());
            for (0..1000) |_| {
                if (x.t.h.times(language ++ " in") == n) break;
                os.thread.sleepMs(2);
            } else return error.TestUnexpectedResult;
            try x.set(name, false);
            _ = try x.becomes(name, .off);
            try testing.expectEqual(1, x.page.run());
            try testing.expectEqual(n, x.t.h.times(language ++ " stop"));
            try tweaks.press((try x.one(language ++ "_after")).?.id.slice());
            for (0..1000) |_| {
                x.t.h.plugins.step();
                if (refusals(&x.t.h, language) == n) break;
                os.thread.sleepMs(2);
            } else return error.TestUnexpectedResult;
        }
        try testing.expectEqual(0, x.t.h.times(language ++ " has it"));
        try testing.expectEqual(0, x.t.h.times("out"));
    }
    _ = try x.becomes("/Stay", .running);
    Tasks.letGo();
}
