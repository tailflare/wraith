//! Tests plugins in script languages: the same fake in each, and errors.

const std = @import("std");
const os = @import("lib_os");
const testing = std.testing;
const io = testing.io;
const fakes = @import("test_plugins");
const Plugins = @import("Plugins.zig");
const Harness = @import("tests_plugins.zig").Harness;
const drawing = @import("graphics/tests.zig");

const languages = .{ "lua", "js" };

/// Loads a plugin in script `language`, with the `.skry` in `skry`.
pub fn script(h: *Harness, comptime language: []const u8, skry: ?[]const u8) ![]const u8 {
    return h.folder(language ++ "-script", "example." ++ language, "title: \"Example\", wrs: { \"main." ++ language ++ "\" }", skry);
}

test "plugins in script languages, run by the plugin that runs each" {
    // One after the other, as the oracle's statics are both's
    inline for (languages) |language| try expectWhole(language);
}

fn expectWhole(comptime language: []const u8) !void {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const plugins = &h.plugins;
    const cwd = std.Io.Dir.cwd();

    const oracle = try os.Library.open(testing.allocator, fakes.oracle);
    defer oracle.close();
    const at = try script(&h, language, "tests/plugins/skry");
    inline for (.{ "main", "util", "oracle" }) |n| {
        const file = n ++ "." ++ language;
        try cwd.copyFile("tests/plugins/" ++ language ++ "/" ++ file, h.tmp.dir, language ++ "-script/" ++ file, io, .{});
    }
    try plugins.read(io, at, .{});
    try plugins.read(io, try h.shipped(language, @field(fakes, language)), .{ .source = .builtin });
    try plugins.read(io, try h.folder("other", "example.other", "title: \"Example\", wrs: { \"main.basic\" }", null), .{});
    try plugins.start();
    plugins.idle();
    const id = "example." ++ language;
    try testing.expectEqual(.running, plugins.named(id).?.state);
    try testing.expectEqual(.skipped, plugins.named("example.other").?.state);
    // Running since its first wait
    try h.heard("worked");
    drawing.drawFrames(&h.display.graphics);
    try drawing.drawTillHopped(&h.display.graphics, &h.log, id);
    plugins.stop();
    plugins.idle();
    try testing.expectEqual(.stopped, plugins.named(id).?.state);

    // The one error is a function the oracle called back, with nobody but the log to tell
    var said: std.ArrayList(u8) = .empty;
    var errors: usize = 0;
    var entries = h.log.entries.iterator();
    while (entries.next()) |e| {
        if (!std.mem.eql(u8, e.scope, id)) continue;
        if (e.level != .err) {
            try said.print(a, "{s}\n", .{e.message});
            continue;
        }
        try testing.expect(std.mem.indexOf(u8, e.message, ": no") != null);
        errors += 1;
    }
    const lines = [_][]const u8{ "started", "oracle done", "worked" } ++ drawing.drawn_lines ++ [_][]const u8{"stopped"};
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ try std.mem.join(a, "\n", &lines), "\n" }), said.items);
    try testing.expectEqual(1, errors);
}

/// A script's code in each language.
const Code = struct { lua: []const u8, js: []const u8 };

const Case = struct {
    main: Code,

    /// Files it requires or imports, by name with no extension.
    files: []const struct { []const u8, Code } = &.{},

    /// Its `.skry`, if it's not empty.
    skry: []const u8 = "namespace Mine;\n",

    /// What it is once it's started.
    state: Plugins.State = .failed,

    /// Text in an error it should log, if any.
    says: ?Code,
};

fn expectCase(comptime language: []const u8, case: Case) !void {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const plugins = &h.plugins;
    try h.tmp.dir.createDirPath(io, "skry");
    try h.tmp.dir.writeFile(io, .{ .sub_path = "skry/skry.json", .data = "{ \"name\": \"Mine\" }" });
    try h.tmp.dir.writeFile(io, .{ .sub_path = "skry/mine.skry", .data = case.skry });
    const at = try script(&h, language, try h.tmp.dir.realPathFileAlloc(io, "skry", a));
    try h.tmp.dir.writeFile(io, .{ .sub_path = language ++ "-script/main." ++ language, .data = @field(case.main, language) });
    for (case.files) |f| try h.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}-script/{s}.{s}", .{ language, f[0], language }), .data = @field(f[1], language) });
    try plugins.read(io, at, .{});
    try plugins.read(io, try h.shipped(language, @field(fakes, language)), .{ .source = .builtin });
    try plugins.start();

    const id = "example." ++ language;
    if (case.state == .starting) {
        try h.heard("looping");
        try testing.expectEqual(.starting, plugins.named(id).?.state);
        try testing.expect(plugins.set(id, false));
        plugins.idle();
        try testing.expectEqual(.off, plugins.named(id).?.state);
    } else {
        plugins.idle();
        try testing.expectEqual(case.state, plugins.named(id).?.state);
        if (case.state == .running) if (case.says) |s| try h.heard(@field(s, language));
    }
    plugins.stop();
    plugins.idle();
    if (case.says) |s| return h.heard(@field(s, language));
    var entries = h.log.entries.iterator();
    while (entries.next()) |e| try testing.expect(e.level != .err);
}

test "a script that can't start says where and why" {
    const cases = [_]Case{
        .{ .main = .{ .lua = "\nerror('broken')", .js = "\nthrow new Error('broken')" }, .says = .{ .lua = "main.lua:2: broken", .js = "main.js:2:" } },
        .{ .main = .{ .lua = "\nx = = 1", .js = "\nlet x = = 1" }, .says = .{ .lua = "main.lua:2: unexpected symbol", .js = "main.js:2:" } },
        .{ .main = .{ .lua = "require('./gone')", .js = "await import('./gone')" }, .says = .{ .lua = "gone.lua", .js = "gone.js" } },
        .{ .main = .{ .lua = "require('example.gone')", .js = "await import('example.gone')" }, .says = .{ .lua = "can't require \"example.gone\"", .js = "can't import \"example.gone\"" } },
        .{
            .main = .{ .lua = "require('./a')", .js = "await import('./a')" },
            .files = &.{.{ "a", .{ .lua = "\nerror('broken')", .js = "\nthrow new Error('broken')" } }},
            .says = .{ .lua = "a.lua:2: broken", .js = "a.js:2:" },
        },
        .{ .main = .{ .lua = "", .js = "" }, .skry = "namespace Mine;\nstruct S { x: Missing }\n", .state = .skipped, .says = .{ .lua = "mine.skry:2:", .js = "mine.skry:2:" } },
    };
    inline for (languages) |language| for (cases) |case| try expectCase(language, case);
    try expectCase("lua", .{
        .main = .{ .lua = "require('./a')", .js = "" },
        .files = &.{ .{ "a", .{ .lua = "require('./b')", .js = "" } }, .{ "b", .{ .lua = "require('./a')", .js = "" } } },
        .says = .{ .lua = "a.lua requires itself", .js = "" },
    });
}

test "JS modules import each other, again once one's failed, and while another's running" {
    const cases = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "await import('./a')", "import { b } from './b'; export const a = 1; print('a saw ' + b);", "import { a } from './a'; export const b = 2;", "a saw 2" },
        // What it loaded goes with it, so the second try's the same
        .{ "for (const n of [1, 2]) await import('./a').catch((e) => print(n + ' ' + e.message));", "import './b'; import './gone';", "import './a';", "2 gone.js" },
        .{ "for (const n of [1, 2]) await import('./a').catch((e) => print(n + ' ' + e.message));", "import { c } from './b';", "export const b = 1;", "2 Could not find export 'c'" },
        .{
            "globalThis.done = false; wraith.tasks().spawn(async () => { const p = import('./b'); done = true; print('b has ' + (await p).b); }); await import('./a');",
            "while (!done) wraith.time().real(); export const a = 3;",
            "import { a } from './a'; export const b = a + 1;",
            "b has 4",
        },
    };
    for (cases) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        try expectCase("js", .{
            .main = .{ .lua = "", .js = x[0] },
            .files = &.{ .{ "a", .{ .lua = "", .js = x[1] } }, .{ "b", .{ .lua = "", .js = x[2] } } },
            .state = .running,
            .says = .{ .lua = "", .js = x[3] },
        });
    }
}

test "what a script plugin provides is had by one that depends on it, in any language" {
    const provides: Code = .{
        .lua = "local n = 0\nheld = wraith:plugins():provide(Mine.Counter, { add = function(_, by) n = n + by return n end })\nassert(held)",
        .js = "let n = 0; globalThis.held = wraith.plugins().provide(Mine.Counter, { add: (by) => n += by }); if (!held) throw new Error('not provided');",
    };
    const gets: Code = .{
        .lua = "local c = wraith:plugins():get(Mine.Counter)\nprint('counted ' .. c:add(2) .. ' ' .. c:add(3))",
        .js = "const c = wraith.plugins().get(Mine.Counter); print(`counted ${c.add(2)} ${c.add(3)}`);",
    };
    inline for (languages) |from| inline for (languages) |to| {
        errdefer std.debug.print("{s} to {s}\n", .{ from, to });
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const plugins = &h.plugins;
        const a = h.arena.allocator();
        try h.tmp.dir.createDirPath(io, "skry");
        try h.write("skry", "skry.json", "{ \"name\": \"Mine\" }");
        try h.write("skry", "mine.skry", "namespace Mine;\ntrait Counter { fn add(by: u32) u32; }\n");
        const provider = try h.folder("provider", "example.provider", "title: \"Provider\", wrs: { \"main." ++ from ++ "\" }", try h.tmp.dir.realPathFileAlloc(io, "skry", a));
        try h.write("provider", "main." ++ from, @field(provides, from));
        const getter = try h.folder("getter", "example.getter", "title: \"Getter\", wrs: { \"main." ++ to ++ "\" }, depends: { { id: \"example.provider\" } }", null);
        try h.write("getter", "main." ++ to, @field(gets, to));
        for ([_][]const u8{ getter, provider }) |f| try plugins.read(io, f, .{});
        inline for (languages) |l| try plugins.read(io, try h.shipped(l, @field(fakes, l)), .{ .source = .builtin });
        try plugins.start();
        try h.heard("counted 2 5");
        plugins.stop();
        plugins.idle();
    };
}

test "the project's code has what any plugin provides, and ends if that stops" {
    inline for (languages) |language| {
        errdefer std.debug.print("{s}\n", .{language});
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const plugins = &h.plugins;
        const a = h.arena.allocator();
        const provides: Code = .{
            .lua = "held = wraith:plugins():provide(Mine.Counter, { add = function(_, by) return by + 1 end })\nassert(held)",
            .js = "globalThis.held = wraith.plugins().provide(Mine.Counter, { add: (by) => by + 1 }); if (!held) throw new Error('not provided');",
        };
        const gets: Code = .{
            .lua = "print('counted ' .. wraith:plugins():get(Mine.Counter):add(2))",
            .js = "print(`counted ${wraith.plugins().get(Mine.Counter).add(2)}`);",
        };
        try h.tmp.dir.createDirPath(io, "skry");
        try h.write("skry", "skry.json", "{ \"name\": \"Mine\" }");
        try h.write("skry", "mine.skry", "namespace Mine;\ntrait Counter { fn add(by: u32) u32; }\n");
        const provider = try h.folder("provider", "example.provider", "title: \"Provider\", wrs: { \"main." ++ language ++ "\" }", try h.tmp.dir.realPathFileAlloc(io, "skry", a));
        try h.write("provider", "main." ++ language, @field(provides, language));
        try h.player.project.write("plugin.skry", "namespace Own;\nuse Wraith;\nconst plugin: Plugin = { title: \"Own\", version: \"1.0\", wrs: { \"a.wrs\" } };");
        try h.player.project.write("a.wrs", "namespace A;\ncode " ++ language ++ " { " ++ @field(gets, language) ++ " }");
        try plugins.read(io, provider, .{});
        inline for (languages) |l| try plugins.read(io, try h.shipped(l, @field(fakes, l)), .{ .source = .builtin });
        try plugins.start();
        try h.heard("counted 3");
        plugins.idle();
        try testing.expect(plugins.set("example.provider", false));
        try h.heard("example.provider, which it uses, stopped");
        plugins.idle();
        try testing.expect(!plugins.running(plugins.named("example.provider").?));
        plugins.stop();
        plugins.idle();
    }
}

test "a script's ended whatever it's doing" {
    const cases = [_]Case{
        // In its main file, with nothing else to run
        .{ .main = .{ .lua = "print('looping') while true do end", .js = "print('looping'); while (true) {}" }, .state = .starting, .says = null },
        // In a task, its `stop` run all the same. Only once the main file's done, as it holds up the rest
        .{
            .main = .{
                .lua = "local t, done = wraith:tasks(), false t:spawn(function() while not done do t:delay(1) end while true do end end) function stop() print('stopping now') end done = true",
                .js = "const t = wraith.tasks(); let done = false; t.spawn(async () => { while (!done) await t.delay(1); while (true) {} }); function stop() { print('stopping now'); } done = true;",
            },
            .state = .running,
            .says = null,
        },
        // Waiting
        .{
            .main = .{
                .lua = "wraith:tasks():spawn(function() wraith:tasks():delay(600000) end)",
                .js = "await wraith.tasks().delay(600000)",
            },
            .state = .running,
            .says = null,
        },
    };
    inline for (languages) |language| for (cases) |case| try expectCase(language, case);
}

test "what JS throws once it's started is logged, unless it's handled" {
    const later = "await wraith.tasks().delay(1);\n";
    try expectCase("js", .{ .main = .{ .lua = "", .js = later ++ "throw new Error('broken later')" }, .state = .running, .says = .{ .lua = "", .js = "broken later" } });
    try expectCase("js", .{ .main = .{ .lua = "", .js = "(async () => { throw new Error('unheard'); })()" }, .state = .running, .says = .{ .lua = "", .js = "unheard" } });
    const handled = "const p = (async () => { throw new Error('heard'); })(); try { await p; } catch {}\n";
    try expectCase("js", .{ .main = .{ .lua = "", .js = handled }, .state = .running, .says = null });
}

test "what runs scripts stops with none to run, and before one it's yet to run" {
    inline for (languages) |language| for ([_]bool{ false, true }) |waiting| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const plugins = &h.plugins;
        if (waiting) try plugins.read(io, try script(&h, language, null), .{});
        try plugins.read(io, try h.shipped(language, @field(fakes, language)), .{ .source = .builtin });
        try plugins.start();
        // Not moved on once it's running, so its script isn't started
        while (!plugins.running(plugins.named("wraith." ++ language).?)) os.thread.sleepMs(1);
        plugins.stop();
        plugins.idle();
        try testing.expectEqual(.stopped, plugins.named("wraith." ++ language).?.state);
        if (waiting) try testing.expectEqual(.skipped, plugins.named("example." ++ language).?.state);
    };
}

/// Log lines from `id`, in order.
fn saidBy(h: *Harness, id: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var entries = h.log.entries.iterator();
    while (entries.next()) |e| if (std.mem.eql(u8, e.scope, id)) try out.print(h.arena.allocator(), "{s}\n", .{e.message});
    return out.items;
}

/// Runs game ticks until `text` is logged.
fn tickTill(h: *Harness, text: []const u8) !void {
    for (0..1000) |_| {
        h.plugins.step();
        h.display.graphics.phases.beforePresent();
        h.display.graphics.phases.afterPresent();
        if (h.times(text) > 0) return;
        os.thread.sleepMs(2);
    }
    std.debug.print("not heard: {s}\n", .{text});
    return error.TestUnexpectedResult;
}

test "a plugin's scripts start in order in any language, share what's its own, tick, and stop last first" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    const at = try h.folder("many", "example.many", "title: \"Many\", wrs: { \"one.lua\", \"more/two.js\", \"three.wrs\" }", null);
    try h.tmp.dir.createDirPath(io, "many/more");
    try h.write("many", "own.skry", "namespace Example.Many;\nconst much: i32 = 4;\n[Wraith.Saved] struct Options { n: i32 = 3 }");
    try h.write("many", "util.lua", "return { word = 'util' }");
    try h.write("many", "one.lua", "print('one ' .. require('./util').word .. ' ' .. wraith:settings():of(Example.Many.Options):get().n)\nfunction tick() if not told then told = true print('one ticks') end end\nfunction stop() print('one stops') end");
    try h.write("many", "more/two.js", "print(`two ${wraith.settings().of(Example.Many.Options).get().n}`);\nlet told = false;\nfunction tick() { if (!told) { told = true; print('two ticks'); } }\nfunction stop() { print('two stops'); }");
    try h.write("many", "three.wrs", "namespace Three;\nstatic n: i32 = 2;\ncode js { print(`three ${data.n}`); function stop() { print('three stops'); } }");
    try plugins.read(io, at, .{});
    inline for (languages) |l| try plugins.read(io, try h.shipped(l, @field(fakes, l)), .{ .source = .builtin });
    try plugins.start();
    plugins.idle();
    const e = plugins.named("example.many").?;
    try testing.expectEqual(.running, e.state);
    try testing.expectEqualStrings("one util 3\ntwo 3\nthree 2\n", try saidBy(&h, e.id()));
    try tickTill(&h, "one ticks");
    try tickTill(&h, "two ticks");

    // Each is there to run code in
    const a = h.arena.allocator();
    const listed = try plugins.listScripts(a);
    try testing.expectEqual(3, listed.len);
    for (listed, [_][]const u8{ "example.many:one.lua", "example.many:more/two.js", "example.many:three.wrs" }) |x, id| try testing.expectEqualStrings(id, x.id.slice());

    try testing.expect(plugins.set(e.id(), false));
    plugins.idle();
    try testing.expectEqual(.off, e.state);
    try testing.expect(std.mem.endsWith(u8, try saidBy(&h, e.id()), "three stops\ntwo stops\none stops\n"));
    try testing.expectEqual(0, (try plugins.listScripts(a)).len);

    // Again, with the files' new contents
    try h.write("many", "three.wrs", "namespace Three;\ncode lua { error('not three') }");
    try testing.expect(plugins.set(e.id(), true));
    plugins.idle();
    try testing.expectEqual(.failed, e.state);
    try testing.expectEqualStrings("example.many didn't start: three.wrs:2: not three", e.problem.?);
    try testing.expectEqual(2, h.times("two stops"));
    try testing.expectEqual(2, h.times("one stops"));
}

test "a plugin's Lua or JS file gives its PluginMain, which starts before its wrs and stops after" {
    try expectMain("lua", .{
        .main = "local p = { word = require('./word') }\nfunction p:start(wraith) wraith:log():write('info', self.word) end\nfunction p:stop() print('stopped') end\nreturn p",
        .word = "return 'started'",
        .after = "print('after')\nfunction stop() print('after stops') end",
        .none = "return 5",
        .problem = "expected a table as a Wraith.PluginMain, not number",
    });
    try expectMain("js", .{
        .main = "import { word } from './word';\nawait null;\nexport default new (class { word = word; start(wraith) { wraith.log().write('info', this.word); } async stop() { print('stopped'); } })();",
        .word = "export const word = 'started';",
        .after = "print('after');\nfunction stop() { print('after stops'); }",
        .none = "export const start = 5;",
        .problem = "src/plugin.js has no default export",
    });
}

fn expectMain(comptime language: []const u8, code: struct { main: []const u8, word: []const u8, after: []const u8, none: []const u8, problem: []const u8 }) !void {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    const at = try h.folder("moon", "example.moon", "title: \"Moon\", " ++ language ++ ": \"src/plugin." ++ language ++ "\", wrs: { \"after." ++ language ++ "\" }", null);
    try h.tmp.dir.createDirPath(io, "moon/src");
    try h.write("moon", "src/plugin." ++ language, code.main);
    try h.write("moon", "src/word." ++ language, code.word);
    try h.write("moon", "after." ++ language, code.after);
    try plugins.read(io, at, .{});
    try plugins.read(io, try h.shipped(language, @field(fakes, language)), .{ .source = .builtin });
    try plugins.start();
    plugins.idle();
    const e = plugins.named("example.moon").?;
    try testing.expectEqual(.running, e.state);
    try testing.expectEqualStrings("started\nafter\n", try saidBy(&h, e.id()));
    try testing.expect(plugins.set(e.id(), false));
    plugins.idle();
    try testing.expectEqualStrings("started\nafter\nafter stops\nstopped\n", try saidBy(&h, e.id()));

    // One whose file gives none
    try h.write("moon", "src/plugin." ++ language, code.none);
    try testing.expect(plugins.set(e.id(), true));
    plugins.idle();
    try testing.expectEqual(.skipped, e.state);
    try h.heard(code.problem);
}

test "the project's scripts run with the game, one that can't holding up no other, and one's run as it's asked for" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    const project = &h.player.project;
    try project.write("plugin.skry", "namespace Mine;\nuse Wraith;\nconst plugin: Plugin = { title: \"Mine\", version: \"1.0\", wrs: { \"gone.lua\", \"a.lua\", \"b.wrs\" } };");
    try project.write("shared.skry", "namespace Shared;\nconst much: i32 = 7;");
    try project.write("a.lua", "print('a ' .. require('./c').word .. ' ' .. Shared.much)\nfunction stop() print('a stops') end");
    try project.write("b.wrs", "namespace B;\ncode js { print(`b ${Shared.much}`); }");
    try project.write("c.lua", "return { word = 'c' }");
    // It's after every plugin, so it can use any
    try plugins.read(io, try h.folder("slow", "example.slow", "title: \"Slow\", wrs: { \"main.js\" }", null), .{});
    try h.write("slow", "main.js", "const until = Date.now() + 200; while (Date.now() < until) {} print('slow is up');");
    inline for (languages) |l| try plugins.read(io, try h.shipped(l, @field(fakes, l)), .{ .source = .builtin });
    try plugins.start();
    try h.heard("can't find gone.lua in the project");
    try testing.expectEqual(1, h.times("slow is up"));
    try h.heard("a c 7");
    try h.heard("b 7");
    const a = h.arena.allocator();
    const runnable = try plugins.files.listRunnable(a);
    try testing.expect(runnable.len >= 2);
    for (runnable[0..2], [_][]const u8{ "a.lua", "c.lua" }) |x, path| try testing.expectEqualStrings(path, x.slice());
    plugins.files.stop("a.lua");
    try h.heard("a stops");
    try plugins.files.run("c.lua");
    for (0..1000) |_| {
        plugins.step();
        const files = try plugins.files.list(a);
        for (files) |f| if (std.mem.eql(u8, f.path.slice(), "c.lua") and f.state == .running) return;
        os.thread.sleepMs(5);
    }
    return error.TestUnexpectedResult;
}
