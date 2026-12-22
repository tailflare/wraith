//! The project's `.wrs` files: code in each language in one file, and how running one ends.

const std = @import("std");
const os = @import("lib_os");
const testing = std.testing;
const io = testing.io;
const lang = @import("skry_lang");
const fakes = @import("test_plugins");
const Names = @import("game/Names.zig");
const Plugins = @import("Plugins.zig");
const Tasks = @import("Tasks.zig");
const Harness = @import("tests_plugins.zig").Harness;
const W = @import("wraith").Wraith;
const Skry = @import("wraith").Skry;

pub const path = "scripts/x.wrs";

/// The languages' runners, and a plugin that has the oracle's `.skry` and runs files.
pub const Trial = struct {
    h: Harness,
    scripts: W.Scripts,

    fn init(t: *Trial) !void {
        try t.initWith(.{ "lua", "js" });
    }

    pub fn initWith(t: *Trial, comptime runners: anytype) !void {
        try t.initWithout(runners);
        errdefer t.h.deinit();
        errdefer t.h.show();
        try t.start();
    }

    /// Before its plugins start, so there can be more.
    fn initWithout(t: *Trial, comptime runners: anytype) !void {
        const h = &t.h;
        try h.init(2);
        errdefer h.deinit();
        errdefer h.show();
        try h.plugins.read(io, try h.fake("asker", "example.asker", fakes.c, ""), .{});
        inline for (runners) |l| try h.plugins.read(io, try h.shipped(l, @field(fakes, l)), .{ .source = .builtin });
    }

    fn start(t: *Trial) !void {
        const h = &t.h;
        try h.plugins.start();
        h.plugins.idle();
        t.scripts = .from(&h.plugins.named("example.asker").?.plugin.?.lifetime.scripts);
    }

    pub fn deinit(t: *Trial) void {
        Tasks.letGo();
        t.h.deinit();
    }

    /// Steps until no file is running.
    fn stopped(t: *Trial) !void {
        for (0..1000) |_| {
            t.h.plugins.step();
            if (t.scripts.files().len == 0) return;
            os.thread.sleepMs(5);
        }
        return error.TestUnexpectedResult;
    }

    pub fn run(t: *Trial, code: []const u8) !void {
        try t.h.player.project.write(path, code);
        t.scripts.run(path);
    }

    /// Steps until it's in `state`, or gone if that's null.
    pub fn becomes(t: *Trial, state: ?W.ScriptFileState) !void {
        var last: ?W.ScriptFileState = null;
        for (0..1000) |_| {
            t.h.plugins.step();
            const files = t.scripts.files();
            last = if (files.len > 0) files[0].state else null;
            if (last == state) return;
            if (last == .failed) break;
            os.thread.sleepMs(5);
        }
        std.debug.print("it's {?t}, not {?t}\n", .{ last, state });
        return error.TestUnexpectedResult;
    }

    /// Log lines in order, from scopes containing `by`.
    pub fn said(t: *Trial, by: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (t.h.log.at(i)) |e| : (i += 1) if (std.mem.startsWith(u8, e.scope, by)) try out.print(t.h.arena.allocator(), "{s}\n", .{e.message});
        return out.items;
    }
};

test "a file's languages share its data and functions, hook, and stop last first" {
    const oracle = try os.Library.open(testing.allocator, fakes.oracle);
    defer oracle.close();
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    try t.run(
        \\namespace Mine;
        \\
        \\static hits: i32 = 3;
        \\static spot: Example.Oracle.Spot = { x: 0, y: 2 };
        \\
        \\fn twice(n: i32 = 4) i32 lua { return n * 2 }
        \\
        \\[Export("oracle.dll")]
        \\fn hurt(mob: *Example.Oracle.Mob, by: i32) ?*Example.Oracle.Mob js {
        \\    data.hits += by;
        \\    return original(mob, 1);
        \\}
        \\
        \\code lua {
        \\    data.hits = data.hits + 1
        \\    print('lua ' .. data.hits)
        \\    function stop() print('lua off ' .. data.hits) end
        \\}
        \\
        \\code js {
        \\    let there = 5;
        \\    data.spot.x = 1.5;
        \\    print(`js ${data.hits} ${twice(21)} ${twice()}`);
        \\    function stop() { print("js off"); }
        \\}
        \\
        \\namespace Inner {
        \\    static hits: i32 = 100;
        \\
        \\    fn name() string js { return `there ${there}`; }
        \\
        \\    code js { print(`inner ${there} ${data.hits} ${data.spot.x}`); }
        \\
        \\    code lua {
        \\        Example.Oracle.mob.hp = 50
        \\        Example.Oracle.hurt(Example.Oracle.mob, 10)
        \\        print('inner lua ' .. Example.Oracle.mob.hp .. ' ' .. twice(3) .. ' ' .. name())
        \\        function stop() print('inner lua off') end
        \\    }
        \\}
    );
    try t.becomes(.running);
    // The address list can use its data by name while it runs
    var why: Names.Problem = .init(testing.allocator);
    defer why.deinit();
    const hits = try t.h.names.eval(&.{ .id = "" }, "Mine.Inner.hits", &.{}, &why);
    try testing.expectEqual(100, @as(*const i32, @ptrFromInt(hits)).*);
    t.scripts.stop(path);
    try t.becomes(null);
    try testing.expectError(error.UnknownName, t.h.names.eval(&.{ .id = "" }, "Mine.Inner.hits", &.{}, &why));
    try testing.expectEqualStrings(
        \\lua 4
        \\js 4 42 8
        \\inner 5 100 1.5
        \\inner lua 49 6 there 5
        \\inner lua off
        \\js off
        \\lua off 14
        \\
    , try t.said(path));
}

/// Runs each, and checks where it says it's wrong, and how.
fn expectWrong(t: *Trial, cases: []const struct { []const u8, u32, []const u8 }) !void {
    for (cases) |c| {
        errdefer std.debug.print("running\n{s}\n", .{c[0]});
        try t.run(c[0]);
        for (0..2000) |_| {
            t.h.plugins.step();
            const files = t.scripts.files();
            if (files.len > 0 and files[0].state == .failed) break;
            os.thread.sleepMs(5);
        }
        const problems = t.scripts.files()[0].problems.slice();
        errdefer std.debug.print("it said {d}: {s}\n", .{ problems[0].line, problems[0].message.slice() });
        try testing.expectEqual(c[1], problems[0].line);
        try testing.expect(std.mem.find(u8, problems[0].message.slice(), c[2]) != null);
        try testing.expectEqualStrings(path, problems[0].file.slice());
    }
}

test "one that can't run says where and why, and can be run again" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    try expectWrong(&t, &.{
        .{ "namespace Mine;\nstatic x: Gone = 1;\ncode js { }", 2, "Gone" },
        .{ "namespace Mine;\n\ncode js {\n    throw new Error('broken');\n}", 4, "broken" },
        .{ "namespace Mine;\n\ncode lua {\n    error('broken')\n}", 4, "broken" },
        .{ "namespace Mine;\ncode js { let x = = 1; }", 2, "" },
        .{ "namespace Mine;\ncode lua { x = = 1 }", 2, "unexpected symbol" },
        .{ "namespace Mine;\nfn f() void lua {\n}\nnamespace Inner {\n    code js {\n        gone();\n    }\n}", 6, "gone" },
        .{ "namespace Mine;\ncode basic { }", 0, "no plugin here runs basic" },
        .{ "namespace Mine;\nstatic x: i32 = 1;", 0, "no code" },
    });
    try t.run("namespace Mine;\ncode js { print('well'); }");
    try t.becomes(.running);
    try testing.expectEqual(0, t.scripts.files()[0].problems.len);
    try t.h.heard("well");
}

test "one that's still starting stops, as does what's run over it" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    for ([_][]const u8{ "code js { print('loops'); for (;;) {} }", "code lua { print('loops') while true do end }", "code js { print('loops'); await wraith.tasks().delay(100000); }" }) |loops| {
        const before = t.h.times("loops");
        try t.run(try std.mem.concat(t.h.arena.allocator(), u8, &.{ "namespace Mine;\n", loops }));
        for (0..1000) |_| {
            t.h.plugins.step();
            if (t.h.times("loops") > before) break;
            os.thread.sleepMs(5);
        }
        try t.run("namespace Mine;\ncode js { print('after'); }");
        try t.becomes(.running);
        t.scripts.stop(path);
        try t.becomes(null);
    }
    try testing.expectEqual(3, t.h.times("after"));
}

test "one fails as what runs a language of its is turned off, and Wraith's end stops one" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const code = "namespace Mine;\ncode lua { function stop() print('lua off') end }\ncode js { function stop() { print('js off'); } }";
    try t.run(code);
    try t.becomes(.running);
    try testing.expect(t.h.plugins.set("wraith.js", false));
    for (0..1000) |_| {
        t.h.plugins.step();
        if (t.scripts.files()[0].state == .failed) break;
        os.thread.sleepMs(5);
    }
    try testing.expect(std.mem.find(u8, t.scripts.files()[0].problems.slice()[0].message.slice(), "js stopped") != null);
    try testing.expectEqual(1, t.h.times("lua off"));

    try testing.expect(t.h.plugins.set("wraith.js", true));
    t.h.plugins.idle();
    try t.run(code);
    try t.becomes(.running);
    t.h.plugins.stop();
    t.h.plugins.idle();
    // What ran it went once it had, the first time too
    try testing.expectEqual(2, t.h.times("js off"));
    try testing.expectEqual(2, t.h.times("lua off"));
}

test "one for a family of games asks which this is, and runs again as another's picked" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const code =
        \\targets Trails { Kai, Kuro }
        \\
        \\namespace Mine;
        \\
        \\struct Mob { [Offset(0)] hp: i32 = 0, [Offset(Kuro: 4)] extra: i32 = 0 }
        \\
        \\static mob: Mob = { hp: 5 };
        \\
        \\code js {
        \\    let extra;
        \\    try { extra = data.mob.extra; } catch { }
        \\    print("has " + (extra === undefined ? "hp" : "extra"));
        \\}
    ;
    try expectWrong(&t, &.{.{ code, 0, "can't tell which of Trails's games this is" }});

    const targets = &t.h.player.targets;
    try targets.pick("Trails", "Kai");
    t.scripts.run(path);
    try t.becomes(.running);
    try t.h.heard("has hp");
    try targets.pick("Trails", "Kuro");
    try t.h.heard("has extra");
    try t.becomes(.running);
}

test "what ran of a project ends as another takes its place, and starts again if its file is still there" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const project = &t.h.player.project;
    const targets = &t.h.player.targets;
    try targets.pick("Trails", "Kai");
    const code = "targets Trails {{ Kai, Kuro }}\ncode js {{ print('{s} runs'); function stop() {{ print('{s} ended'); }} }}";
    const a = t.h.arena.allocator();
    const first = try std.fmt.allocPrint(a, code, .{ "first", "first" });
    try t.run(first);
    try t.h.heard("first runs");
    try t.becomes(.running);

    // One that's the same goes on
    const other: @import("lib_files").File = .{ .path = "notes.txt", .data = "" };
    try project.replace(&.{ .{ .path = path, .data = first }, other });
    try t.becomes(.running);
    try testing.expectEqual(1, t.h.times("first runs"));
    try testing.expectEqual(0, t.h.times("first ended"));

    try project.replace(&.{ .{ .path = path, .data = try std.fmt.allocPrint(a, code, .{ "second", "second" }) }, other });
    try t.h.heard("first ended");
    try t.h.heard("second runs");
    try t.becomes(.running);

    // An empty one, then what would have run it again
    try project.replace(&.{});
    try targets.pick("Trails", "Kuro");
    try t.h.heard("second ended");
    try t.stopped();
    try testing.expectEqual(1, t.h.times("second runs"));
    var i: usize = 0;
    while (t.h.log.at(i)) |e| : (i += 1) try testing.expect(std.mem.find(u8, e.message, "isn't in the project") == null);
}

/// What `id` lists once it's `count`, or 0 for once it's gone.
fn listedIn(t: *Trial, id: []const u8, count: usize) ![]const W.Declared {
    const a = t.h.arena.allocator();
    var why: @import("game/Names.zig").Problem = .init(a);
    for (0..1000) |_| {
        if (t.h.types.list(a, id, &why)) |all| {
            if (count > 0 and all.len == count) return all;
        } else |_| if (count == 0) return &.{};
        os.thread.sleepMs(5);
    }
    return error.TestUnexpectedResult;
}

test "what's private to a file is a source of its own, where its names are its own" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const project = &t.h.player.project;
    const a = t.h.arena.allocator();
    var why: @import("game/Names.zig").Problem = .init(a);
    try project.write("a.skry", "struct Spot { x: i32 }\nstruct Hello { far: i64 }\nprivate struct Hidden { x: i32 }");
    try project.write("b.wrs", "struct Hello { test: u32, at: Spot }");
    try project.write("c.wrs", "struct Hello { c: u8 }");
    try testing.expectEqual(2, (try listedIn(&t, "project", 2)).len);
    try testing.expectEqualStrings("Hidden", (try listedIn(&t, "project/a.skry", 1))[0].name.slice());
    const hello = (try listedIn(&t, "project/b.wrs", 1))[0];
    try testing.expectEqualStrings("Hello", hello.name.slice());
    try testing.expectEqualStrings("b.wrs", hello.file.slice());
    for ([_][]const u8{ "project", "project/b.wrs", "project/c.wrs" }, [_]u32{ 8, 8, 1 }, [_][]const u8{ "far", "test", "c" }) |id, size, field| {
        if (id.len > "project".len) _ = try listedIn(&t, id, 1);
        const o = try t.h.types.outline(a, id, "Hello", &why);
        try testing.expectEqual(size, o.size.get().?);
        try testing.expectEqualStrings(field, o.rows.slice()[0].name.slice());
    }
    // Public declarations are included
    try testing.expectEqual(4, (try t.h.types.outline(a, "project/b.wrs", "Spot", &why)).size.get().?);

    // Checks text without saving it
    const checker = t.h.player.problems.checker.?;
    const wrong = try checker.check(checker.ctx, a, "b.wrs", "struct Hello {\n    test: health }");
    try testing.expectEqual(1, wrong.len);
    try testing.expectEqual(2, wrong[0].line);
    try testing.expectEqualStrings("nothing's named health", wrong[0].message.slice());
    try testing.expectEqual(0, (try checker.check(checker.ctx, a, "b.wrs", "struct Hello { test: Spot }")).len);
    try testing.expectError(error.NotFound, checker.check(checker.ctx, a, "d.wrs", ""));
    try testing.expectEqualStrings("struct Hello { test: u32, at: Spot }", try project.read(a, "b.wrs"));

    // With a syntax error it stays as it was
    try project.write("b.wrs", "struct Hello { test: u32, u }");
    _ = try wrongIn(&t, 1, "u needs a type");
    try testing.expectEqual(8, (try t.h.types.outline(a, "project/b.wrs", "Hello", &why)).size.get().?);

    // Removed when nothing private is left, or the file is gone
    try project.write("b.wrs", "public struct Other { x: i32 }");
    _ = try listedIn(&t, "project/b.wrs", 0);
    project.remove("c.wrs");
    _ = try listedIn(&t, "project/c.wrs", 0);
    try project.write("a.skry", "");
    try project.write("b.wrs", "");
    _ = try listedIn(&t, "project/a.skry", 0);
}

/// Steps until the project's last check found `count` problems, then returns them.
fn wrongIn(t: *Trial, count: usize, text: []const u8) ![]const W.FileProblem {
    const found = &t.h.player.problems;
    var last: []const W.FileProblem = &.{};
    for (0..1000) |_| {
        last = (try found.get(t.h.arena.allocator())).slice();
        if (last.len == count and (count == 0 or std.mem.find(u8, last[0].message.slice(), text) != null)) return last;
        os.thread.sleepMs(5);
    }
    for (last) |p| std.debug.print("{s}:{d}: {s}\n", .{ p.file.slice(), p.line, p.message.slice() });
    return error.TestUnexpectedResult;
}

test "files see what's public in another, and what's wrong in one is said as it's written" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const project = &t.h.player.project;
    const shares =
        \\public namespace Kai {
        \\    struct Pair { x: i32, y: i32 }
        \\    const Most: i32 = 9;
        \\    static hidden: i32 = 1;
        \\}
        \\namespace Mine;
        \\struct Own { x: i32 }
        \\code js { print("not run"); }
    ;
    const uses =
        \\namespace Mine;
        \\static at: Kai.Pair = { x: 2, y: 3 };
        \\code js { print(`sees ${data.at.y + Kai.Most}`); }
    ;
    try project.write("scripts/kai.wrs", shares);
    try t.run(uses);
    try t.becomes(.running);
    try t.h.heard("sees 12");
    try testing.expectEqual(0, t.h.times("not run"));

    // The project's types, public ones only
    const types = &t.h.types;
    const a = t.h.arena.allocator();
    var why: @import("game/Names.zig").Problem = .init(a);
    const listed = for (0..1000) |_| {
        if (types.list(a, "project", &why)) |all| break all else |_| os.thread.sleepMs(5);
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(3, listed.len);
    try testing.expectEqualStrings("Kai.Pair", listed[0].name.slice());
    try testing.expectEqualStrings("scripts/kai.wrs", listed[0].file.slice());

    // A broken file doesn't affect files that don't use it, and its types stay
    try project.write("types/a.skry", "namespace A;\nstruct Bad { x: Gone }");
    var wrong = try wrongIn(&t, 1, "Gone");
    try testing.expectEqualStrings("types/a.skry", wrong[0].file.slice());
    try testing.expectEqual(2, wrong[0].line);
    try testing.expectEqual(3, (try types.list(a, "project", &why)).len);
    try t.run(uses);
    try t.becomes(.running);

    // Private declarations can't be used elsewhere
    try project.write("types/a.skry", "");
    try project.write(path, "namespace Mine;\nstatic at: Own = { x: 1 };\ncode js { }");
    wrong = try wrongIn(&t, 1, "Mine.Own is private to scripts/kai.wrs");
    try testing.expectEqualStrings(path, wrong[0].file.slice());
    try project.write(path, uses);
    _ = try wrongIn(&t, 0, "");
    project.remove("scripts/kai.wrs");
    wrong = try wrongIn(&t, 1, "Kai");
    try testing.expectEqualStrings(path, wrong[0].file.slice());
}

test "a plugin's preludes run once, before the code of files that use it" {
    var t: Trial = undefined;
    try t.initWithout(.{ "lua", "js" });
    defer t.deinit();
    errdefer t.h.show();
    const h = &t.h;
    try h.plugins.read(io, try h.folder("tools", "Example.Tools", "title: \"Tools\", preludes: { \"lua/init.lua\", \"init.js\" }", null), .{});
    try h.tmp.dir.createDirPath(io, "tools/lua");
    try h.write("tools", "lua/init.lua", "print('lua prelude')\nlocal by = require('./by')\nfunction times(n) return n * by end");
    try h.write("tools", "lua/by.lua", "return 7");
    try h.write("tools", "init.js", "import { by } from './by';\nprint('js prelude');\nglobalThis.times = n => n * by;");
    try h.write("tools", "by.js", "export const by = 5;");
    try t.start();
    const uses =
        \\use Example.Tools;
        \\namespace Mine;
        \\code lua { print('lua ' .. times(2)) }
        \\code js { print(`js ${times(2)}`); }
        \\namespace Inner {
        \\    code lua { print('inner lua ' .. times(3)) }
        \\    code js { print(`inner js ${times(3)}`); }
        \\}
    ;
    try t.run(uses);
    try t.becomes(.running);
    for ([_][]const u8{ "lua prelude", "js prelude", "lua 14", "js 10", "inner lua 21", "inner js 15" }) |line| {
        try h.heard(line);
        try testing.expectEqual(1, h.times(line));
    }

    // One that doesn't use it has none
    try t.run("namespace Mine;\ncode lua { print('times is ' .. type(times)) }\ncode js { print(`times is ${typeof times}`); }");
    try h.heard("times is nil");
    try h.heard("times is undefined");
    try testing.expectEqual(1, h.times("lua prelude"));

    // What's wrong in one is the file's
    try h.write("tools", "lua/by.lua", "\nerror('broken')");
    try t.run(uses);
    try h.heard("example.tools:lua/by.lua:2: broken");
    try h.write("tools", "lua/by.lua", "return 7");
    try h.write("tools", "init.js", "\nthrow new Error('broken');");
    try t.run(uses);
    try h.heard("example.tools:init.js:2");
}

test "a plugin's script sees a built plugin that uses another one" {
    var t: Trial = undefined;
    try t.initWithout(.{"lua"});
    defer t.deinit();
    errdefer t.h.show();
    const h = &t.h;
    const a = h.arena.allocator();
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const far = try lang.check(a, &.{.{ .path = "far.skry", .source = "namespace Example.Far;\nstruct Size { x: i32 }" }}, .{ .name = "Example.Far" }, &diagnostics);
    const mid = try lang.check(a, &.{.{ .path = "mid.skry", .source = "namespace Example.Mid;\nstruct Box { size: Example.Far.Size }" }}, .{
        .name = "Example.Mid",
        .libraries = &.{.{ .name = "Example.Far", .unit = &far }},
    }, &diagnostics);
    try h.plugins.read(io, try h.folder("far", "Example.Far", "title: \"Far\"", null), .{});
    try h.plugins.read(io, try h.folder("mid", "Example.Mid", "title: \"Mid\", depends: { { id: \"example.far\" } }", null), .{});
    try h.plugins.read(io, try h.folder("top", "Example.Top", "title: \"Top\", depends: { { id: \"example.mid\" } }, wrs: { \"x.lua\" }", null), .{});
    try h.tmp.dir.createDirPath(io, "mid/deps");
    for ([_][]const u8{ "far/Example.Far.skb", "mid/deps/Example.Far.skb", "mid/Example.Mid.skb" }, [_]*const lang.Unit{ &far, &far, &mid }) |file, unit| {
        var text: std.Io.Writer.Allocating = .init(a);
        try lang.skb.write(a, unit.*, &text.writer);
        try h.tmp.dir.writeFile(io, .{ .sub_path = file, .data = text.written() });
    }
    try h.write("top", "x.lua", "print('top runs, ' .. type(Example.Mid.Box))");
    try t.start();
    try h.heard("top runs, ");
}

/// The API as it'd be with `changes` made to its text, each from and to.
fn otherApi(h: *Harness, changes: []const [2][]const u8) !*const lang.Unit {
    const a = h.arena.allocator();
    var files: std.ArrayList(lang.CheckInput) = .empty;
    var made: usize = 0;
    for (h.api.unit.files) |f| if (f.library == null) {
        var text = f.source;
        for (changes) |c| {
            made += std.mem.count(u8, text, c[0]);
            text = try std.mem.replaceOwned(u8, a, text, c[0], c[1]);
        }
        try files.append(a, .{ .path = f.path, .source = text });
    };
    try testing.expectEqual(changes.len, made);
    const all = try h.api.libraries(a);
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    errdefer for (diagnostics.items) |d| std.debug.print("{s}\n", .{d.message});
    const unit = try a.create(lang.Unit);
    unit.* = try lang.check(a, files.items, .{ .name = "Wraith", .libraries = all[0 .. all.len - 1], .defines = h.api.unit.defined }, &diagnostics);
    return unit;
}

/// A plugin called `name`, whose `source` was built with `api`.
fn builtWith(h: *Harness, name: []const u8, source: []const u8, api: *const lang.Unit) !void {
    const a = h.arena.allocator();
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    errdefer for (diagnostics.items) |d| std.debug.print("{s}\n", .{d.message});
    const unit = try lang.check(a, &.{.{ .path = "its.skry", .source = source }}, .{ .name = name, .libraries = try librariesWith(h, api) }, &diagnostics);
    try h.plugins.read(io, try h.folder(name, name, "title: \"Built\"", null), .{});
    try writeSkb(h, name, "deps/Wraith.skb", api);
    try writeSkb(h, name, try std.fmt.allocPrint(a, "{s}.skb", .{name}), &unit);
}

/// The API's libraries, with `api` for `Wraith`.
fn librariesWith(h: *Harness, api: *const lang.Unit) ![]const lang.CheckLibrary {
    const a = h.arena.allocator();
    const out = try a.dupe(lang.CheckLibrary, try h.api.libraries(a));
    out[out.len - 1].unit = api;
    return out;
}

fn writeSkb(h: *Harness, folder: []const u8, file: []const u8, unit: *const lang.Unit) !void {
    const a = h.arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    try lang.skb.write(a, unit.*, &text.writer);
    try h.write(folder, file, text.written());
}

/// Without `SyntaxPart`'s last field and `Syntax`'s last function.
fn olderApi(h: *Harness) !*const lang.Unit {
    return otherApi(h, &.{
        .{ "    /// The type of a field or variable as written, or empty.\n    type: string = \"\",\n", "" },
        .{ "    /// An empty struct called `name`, after `type`, which sees it.\n    fn addStruct(text: string, type: string, name: string, size: u32) SyntaxError!SyntaxEdit;\n", "" },
    });
}

test "what's provided crosses between plugins built with an older and a newer API, either way" {
    const square = "trait Square: Shape { fn side() f32; }";
    const more = "trait Square: Shape { fn side() f32; fn part() Wraith.SyntaxPart; }";
    for ([_]bool{ true, false }) |getter_older| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const a = h.arena.allocator();
        const plugins = &h.plugins;
        const older = try olderApi(&h);
        const base = try h.fake("base", "example.base", fakes.cpp, "");
        const top = try h.fake("top", "example.top", fakes.zig, "{ id: \"example.base\" }");
        const oracle = try std.mem.replaceOwned(u8, a, try std.Io.Dir.cwd().readFileAlloc(io, "tests/plugins/skry/oracle.skry", a, .unlimited), square, more);
        const units = [2]lang.Unit{ try h.example(oracle, try librariesWith(&h, older)), try h.example(oracle, try h.api.libraries(a)) };
        try h.write("base", "oracle.skry", oracle);
        try writeSkb(&h, "top", "deps/Example.skb", &units[if (getter_older) 0 else 1]);
        try writeSkb(&h, if (getter_older) "top" else "base", "deps/Wraith.skb", older);
        try plugins.read(io, base, .{});
        try plugins.read(io, top, .{});
        try plugins.start();
        plugins.idle();

        var of: [2]Skry.TypeId = undefined;
        for (&of, &units) |*x, *u| x.* = .{ .name = .from("Example.Oracle.Square"), .hash = u.decl(u.find("Example.Oracle.Square").?).hash };
        try testing.expect(of[0].hash != of[1].hash);
        const given = W.Api.from(&plugins.named("example.base").?.plugin.?.lifetime.handed).plugins();
        const getter = W.Api.from(&plugins.named("example.top").?.plugin.?.lifetime.handed).plugins();
        var one: Skry.Any = undefined;
        _ = given.table.?.provide(given.self, of[if (getter_older) 1 else 0], .{ .self = &one, .table = @ptrCast(&one) });
        try testing.expect(getter.table.?.get(getter.self, of[if (getter_older) 0 else 1]).table != null);
        plugins.stop();
        plugins.idle();
    }
}

test "a plugin built with an older API is used as it'd be built now, and one that broke is left out alone" {
    var t: Trial = undefined;
    try t.initWithout(.{"lua"});
    defer t.deinit();
    errdefer t.h.show();
    const h = &t.h;
    const older = try olderApi(h);
    try testing.expect(older.decl(older.find("Wraith.Syntax").?).hash != h.api.unit.decl(h.api.unit.find("Wraith.Syntax").?).hash);
    try builtWith(h, "Example.Older",
        \\namespace Example.Older;
        \\struct Holds { part: Wraith.SyntaxPart, after: i32 = 5 }
        \\struct Box<T> { it: T, all: []const T }
        \\struct Boxed { box: Box<Wraith.SyntaxPart> }
        \\trait Reads { fn with(syntax: Wraith.Syntax, holds: Holds) bool; }
    , older);
    const broke = try otherApi(h, &.{.{ "    quoted: bool = false,\n", "    quoted: i64 = 0,\n" }});
    try builtWith(h, "Example.Broke", "namespace Example.Broke;\nstruct Holds { value: Wraith.SyntaxValue }", broke);

    // Its struct can be used with this API's
    try h.player.project.write("a.wrs",
        \\namespace A;
        \\struct Both { theirs: Example.Older.Holds, ours: Wraith.SyntaxPart, boxed: Example.Older.Boxed, reads: ?*Example.Older.Reads }
        \\static both: ?*Both = null;
        \\code lua { print('older is ' .. type(Example.Older.Holds)) }
    );
    try h.player.project.write("b.wrs", "namespace B;\nstruct Uses { it: Example.Broke.Holds }\ncode lua { print('b runs') }");
    try t.start();
    t.scripts.run("a.wrs");
    try h.heard("older is ");
    try h.heard("Example.Broke has to be rebuilt before its types can be used: Example.Broke was built with another Wraith: ");

    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    t.scripts.run("b.wrs");
    try h.heard("Example.Broke");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const sources = try h.plugins.readSkry("project", a, &why);
    defer sources.unref();
    try testing.expectEqual(1, sources.problems.len);
    for (sources.files) |*f| {
        const checked = try sources.check(f);
        defer checked.unref();
        try testing.expectEqual(std.mem.eql(u8, f.path, "a.wrs"), checked.unit != null);
        const u = &(checked.unit orelse continue);
        // The whole of this API's, not what it was built with
        const part = u.decl(u.find("Wraith.SyntaxPart").?);
        try testing.expectEqual(h.api.unit.decl(h.api.unit.find("Wraith.SyntaxPart").?).hash, part.hash);
    }
}

test "the project takes the place of an installed plugin with its id, for what needs it too" {
    var t: Trial = undefined;
    try t.initWithout(.{"lua"});
    defer t.deinit();
    errdefer t.h.show();
    const h = &t.h;
    const project = &h.player.project;
    try h.plugins.read(io, try h.folder("base", "Example.Base", "title: \"Base\", wrs: { \"on.lua\" }", null), .{});
    try h.write("base", "base.skry", "namespace Example.Base;\nconst much: i32 = 1;");
    try h.write("base", "on.lua", "print('installed runs')");
    try h.plugins.read(io, try h.folder("top", "Example.Top", "title: \"Top\", depends: { { id: \"example.base\" } }, wrs: { \"on.wrs\" }", null), .{});
    try h.write("top", "on.wrs", "namespace Example.Top;\ncode lua { print('top has ' .. Example.Base.much) }");
    try t.start();
    try h.heard("top has 1");
    const base = h.plugins.named("example.base").?;
    const top = h.plugins.named("example.top").?;

    try project.replace(&.{
        .{ .path = "plugin.skry", .data = "namespace Example.Base;\nconst plugin: Wraith.Plugin = { title: \"Mine\", version: \"1.3\" };" },
        .{ .path = "base.skry", .data = "namespace Example.Base;\nconst much: i32 = 7;" },
        .{ .path = "mine.wrs", .data = "namespace Example.Base.Mine;\ncode lua { print('mine has ' .. Example.Base.much) }" },
    });
    try h.heard("top has 7");
    h.plugins.idle();
    try testing.expectEqual(.off, base.state);
    try testing.expectEqual(.running, top.state);
    try testing.expectEqual(1, h.times("installed runs"));
    t.scripts.run("mine.wrs");
    try h.heard("mine has 7");
    {
        const control: W.Plugins = .from(&h.plugins.control);
        defer @import("skry_rt").letGo();
        const infos = try @import("skry_rt_zig").await(io, control.list());
        try testing.expectEqual(h.plugins.list.items.len - 1, infos.len);
        for (infos) |info| if (std.mem.eql(u8, info.id.slice(), "example.base")) try testing.expectEqualStrings("The project is in its place", info.problem.optional().?);
    }

    // Gone, so the installed one is back
    try project.replace(&.{});
    for (0..500) |_| {
        h.plugins.step();
        if (h.times("installed runs") == 2 and h.times("top has 1") == 2) break;
        os.thread.sleepMs(10);
    }
    h.plugins.idle();
    try testing.expectEqual(2, h.times("top has 1"));
    try testing.expectEqual(.running, base.state);
    try testing.expectEqual(.running, top.state);

    // With it back, they all still stop in order
    try project.write("plugin.skry", "namespace Example.Base;\nconst plugin: Wraith.Plugin = { title: \"Mine\", version: \"1.3\" };");
    for (0..500) |_| {
        h.plugins.step();
        if (base.state == .off and h.plugins.settled) break;
        os.thread.sleepMs(10);
    }
    h.plugins.stop();
    h.plugins.idle();
    try testing.expect(h.plugins.settled);
}

test "a project file that failed runs again as a plugin it needs comes" {
    var t: Trial = undefined;
    try t.initWithout(.{ "lua", "js" });
    defer t.deinit();
    errdefer t.h.show();
    const h = &t.h;
    const late = try h.folder("late", "Example.Late", "title: \"Late\"", null);
    try h.write("late", "late.skry", "namespace Example.Late;\nconst much: i32 = 7;");
    try h.player.project.write("a.wrs", "namespace A;\nuse Example.Late;\ncode lua { print('has ' .. Example.Late.much) }");
    try t.start();
    t.scripts.run("a.wrs");
    try t.becomes(.failed);
    var found: std.ArrayList(Plugins.Found) = .empty;
    for (h.plugins.list.items) |e| if (e != h.plugins.project) try found.append(h.arena.allocator(), .{ .folder = e.folder, .read = .{ .source = e.source } });
    try found.append(h.arena.allocator(), .{ .folder = late, .read = .{} });
    try h.plugins.change(io, found.items, null);
    try h.heard("has 7");
}

test "a `.skry` runs too, and all but what's private in it is seen" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const project = &t.h.player.project;
    const skry_path = "types/a.skry";
    const tweaks = &t.h.player.tweaks;
    try project.write(skry_path,
        \\use Wraith;
        \\namespace A;
        \\struct Pair { x: i32 }
        \\private struct Hidden { x: i32 }
        \\static hits: i32 = 4;
        \\code js { print(`a has ${data.hits}`); }
    );
    _ = try wrongIn(&t, 0, "");
    t.scripts.run(skry_path);
    try t.h.heard("a has 4");

    // Another can't have an `A.hits` too, and has no `Hidden`
    try project.write(path, "namespace A;\nstatic at: Pair = { x: 2 };\ncode js { print(`sees ${data.at.x + A.hits}`); }");
    t.scripts.run(path);
    try t.h.heard("sees 6");
    t.scripts.stop(path);
    t.scripts.stop(skry_path);
    try t.stopped();
    try project.write(path, "namespace A;\nstatic at: Hidden = { x: 2 };\ncode js { }");
    _ = try wrongIn(&t, 1, "A.Hidden is private to types/a.skry");
    project.remove(path);

    // Problems in private declarations are reported, and the tweak can be turned on
    try project.write(skry_path, "namespace A;\nprivate struct Hidden { x: Gone }");
    const wrong = try wrongIn(&t, 1, "Gone");
    try testing.expectEqual(2, wrong[0].line);
    try project.write(skry_path, "use Wraith;\n[Tweak(\"XP\")] namespace Xp { static times: i32 = 10;\ncode js { print(`times ${data.times}`); }\n}");
    _ = try wrongIn(&t, 0, "");
    for (0..1000) |_| {
        if (tweaks.has(skry_path)) break;
        os.thread.sleepMs(5);
    }
    try testing.expect(tweaks.has(skry_path));
    try testing.expectEqual(1, t.scripts.runnable().len);
    try testing.expectEqualStrings(skry_path, t.scripts.runnable()[0].slice());
}

const shared_path = "scripts/shared.wrs";
const shared =
    \\public namespace Party {
    \\    static healed: i32 = 5;
    \\    fn twice(n: i32) i32 lua { return n * 2 }
    \\    code lua {
    \\        print('party on')
    \\        function stop() print('party off') end
    \\    }
    \\}
;

const using =
    \\namespace Mine;
    \\code js {
    \\    Party.healed += 1;
    \\    print(`js ${Party.healed} ${Party.twice(4)}`);
    \\    function stop() { print(`off ${Party.healed} ${Party.twice(1)}`); }
    \\}
    \\code lua {
    \\    Party.healed = Party.healed + 1
    \\    print('lua ' .. Party.healed .. ' ' .. Party.twice(5))
    \\}
;

test "using what another file's code makes runs it, and it stays while that does" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const project = &t.h.player.project;
    try project.write(shared_path, shared);
    try project.write("scripts/unused.wrs", "public namespace Unused {\n    static a: i32 = 1;\n    code js { print(`unused`); }\n}");
    try t.run(using);
    try t.h.heard("lua 7 10");
    t.scripts.stop(path);
    try t.stopped();
    try testing.expectEqualStrings("js 6 8\nlua 7 10\noff 7 2\n", try t.said(path));
    try testing.expectEqualStrings("party on\nparty off\n", try t.said(shared_path));
    try testing.expectEqual(0, t.h.times("unused"));
}

test "one that's run for itself stays, and starts again with what uses it" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    try t.h.player.project.write(shared_path, shared);
    t.scripts.run(shared_path);
    try t.h.heard("party on");
    try t.run(using);
    try t.h.heard("lua 7 10");
    t.scripts.stop(path);
    try t.h.heard("off 7 2");
    try testing.expectEqual(0, t.h.times("party off"));
    try t.run(using);
    try t.h.heard("lua 9 10");
    t.scripts.run(shared_path);
    for (0..1000) |_| {
        if (t.h.times("lua 7 10") == 2) break;
        os.thread.sleepMs(5);
    }
    try testing.expectEqual(2, t.h.times("lua 7 10"));
    try testing.expectEqual(1, t.h.times("off 9 2"));
    try testing.expectEqual(1, t.h.times("party off"));
    t.scripts.stop(shared_path);
    t.scripts.stop(path);
    try t.stopped();
}

test "what uses a file that fails says why, and two can use each other" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const project = &t.h.player.project;
    try project.write(shared_path, "public namespace Party {\n    static healed: i32 = 5;\n    code lua { error('oh no') }\n}");
    try t.run("namespace Mine;\ncode js { print(Party.healed); }");
    try t.becomes(.failed);
    const problems = t.scripts.files()[0].problems.slice();
    try testing.expect(std.mem.find(u8, problems[0].message.slice(), "scripts/shared.wrs: oh no (line 3)") != null);

    // One's statics are there before its code has run, for one it waits for
    try project.write(shared_path, "public namespace Party {\n    static healed: i32 = 5;\n    code lua { print('party ' .. Mine.count) }\n}");
    try t.run("public namespace Mine;\nstatic count: i32 = 2;\ncode js { print(`mine ${Party.healed}`); }");
    try t.h.heard("mine 5");
    try testing.expectEqual(1, t.h.times("party 2"));
    t.scripts.stop(path);
    t.scripts.stop(shared_path);
    try t.stopped();
}

test "what's used in a group goes on with it, and in a tweak only while that's on" {
    var t: Trial = undefined;
    try t.init();
    defer t.deinit();
    errdefer t.h.show();
    const project = &t.h.player.project;
    const tweaks = &t.h.player.tweaks;
    try project.write(shared_path,
        \\use Wraith;
        \\[Group("Combat")] public namespace Combat {
        \\    fn twice(n: i32) i32 lua { return n * 2 }
        \\    code lua {
        \\        print('combat on')
        \\        function stop() print('combat off') end
        \\    }
        \\    [Tweak("Bravery")] namespace Bravery {
        \\        fn most() i32 lua { return 9 }
        \\        code lua { print('bravery on') }
        \\    }
        \\}
    );
    for (0..1000) |_| {
        if (tweaks.has(shared_path)) break;
        os.thread.sleepMs(5);
    }
    try t.run(
        \\namespace Mine;
        \\code js {
        \\    print(`group ${Combat.twice(4)}`);
        \\    try { Combat.Bravery.most(); } catch (e) { print(e.message); }
        \\}
    );
    try t.h.heard("Combat.Bravery.most is in Bravery, which is off");
    try testing.expectEqual(1, t.h.times("group 8"));
    try testing.expectEqual(1, t.h.times("combat on"));
    try testing.expectEqual(0, t.h.times("bravery on"));
    t.scripts.stop(path);
    try t.h.heard("combat off");
    try t.stopped();
}
