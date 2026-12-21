//! Tests running code in scripts from another plugin, its results and how it ends.

const std = @import("std");
const os = @import("lib_os");
const testing = std.testing;
const io = testing.io;
const fakes = @import("test_plugins");
const rt = @import("skry_rt_zig");
const Tasks = @import("Tasks.zig");
const Harness = @import("tests_plugins.zig").Harness;
const script = @import("tests_scripts.zig").script;
const W = @import("wraith").Wraith;

const languages = .{ "lua", "js" };

/// Text in each language.
const Both = struct {
    lua: []const u8,
    js: []const u8,

    fn same(text: []const u8) Both {
        return .{ .lua = text, .js = text };
    }

    fn in(b: Both, comptime language: []const u8) []const u8 {
        return @field(b, language);
    }
};

/// A language's runner, a script with a global `mine` of 7, and a plugin using sessions.
pub const Trial = struct {
    h: Harness,
    scripts: W.Scripts,

    fn init(t: *Trial, comptime language: []const u8) !void {
        const h = &t.h;
        try h.init(2);
        errdefer h.deinit();
        errdefer h.show();
        const at = try script(h, language, null);
        try h.tmp.dir.writeFile(io, .{ .sub_path = language ++ "-script/main." ++ language, .data = (Both{ .lua = "mine = 7", .js = "globalThis.mine = 7;" }).in(language) });
        try h.plugins.read(io, at, .{});
        try h.plugins.read(io, try h.fake("asker", "example.asker", fakes.c, ""), .{});
        try h.plugins.read(io, try h.shipped(language, @field(fakes, language)), .{ .source = .builtin });
        try h.plugins.start();
        h.plugins.idle();
        for ([_][]const u8{ "example." ++ language, "example.asker" }) |id| try testing.expectEqual(.running, h.plugins.named(id).?.state);
        t.scripts = .from(&h.plugins.named("example.asker").?.plugin.?.lifetime.scripts);
    }

    pub fn deinit(t: *Trial) void {
        // What was awaited here
        Tasks.letGo();
        t.h.deinit();
    }

    pub fn console(t: *Trial, comptime language: []const u8) !W.ScriptSession {
        const s = t.scripts.open(.from(language));
        try testing.expect(s.table != null);
        t.h.plugins.idle();
        return s;
    }

    /// The results of `code`: `kind text` for each value, or its error.
    pub fn ran(t: *Trial, s: W.ScriptSession, code: []const u8) ![]const u8 {
        return t.told(s.run(.from(code)));
    }

    pub fn told(t: *Trial, p: anytype) ![]const u8 {
        const got = try (try rt.await(io, p)).get();
        if (got.raised.optional()) |why| return t.print("raised {s}", .{why});
        return t.lines(got.values.slice());
    }

    fn lines(t: *Trial, values: []const W.ScriptValue) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const a = t.h.arena.allocator();
        for (values) |v| {
            if (out.items.len > 0) try out.appendSlice(a, ", ");
            if (v.name.len > 0) try out.print(a, "{s}=", .{v.name.slice()});
            try out.appendSlice(a, v.kind.slice());
            if (v.text.len > 0) try out.print(a, " {s}", .{v.text.slice()});
        }
        return out.items;
    }

    fn print(t: *Trial, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(t.h.arena.allocator(), fmt, args);
    }

    pub fn expect(t: *Trial, s: W.ScriptSession, code: []const u8, gives: []const u8) !void {
        errdefer std.debug.print("running {s}\n", .{code});
        try testing.expectEqualStrings(gives, try t.ran(s, code));
    }

    /// The contents of the one value `code` returns.
    pub fn inside(t: *Trial, s: W.ScriptSession, code: []const u8) ![]const u8 {
        const got = try (try rt.await(io, s.run(.from(code)))).get();
        if (got.raised.optional()) |why| std.debug.print("{s}\n", .{why});
        try testing.expectEqual(1, got.values.len);
        return t.lines((try (try rt.await(io, s.expand(got.values.slice()[0].id))).get()).slice());
    }

    /// Waits until `id` is running this much code.
    pub fn running(t: *Trial, id: []const u8, much: u32) !void {
        for (0..500) |_| {
            for (t.scripts.list().slice()) |x| if (std.mem.eql(u8, x.id.slice(), id) and x.running == much) return;
            os.thread.sleepMs(10);
        }
        return error.TestUnexpectedResult;
    }
};

test "a console keeps what it's told, and shows what code gives" {
    inline for (languages) |language| {
        var t: Trial = undefined;
        try t.init(language);
        defer t.deinit();
        errdefer t.h.show();
        const s = try t.console(language);
        defer s.drop();
        try testing.expectEqualStrings(language ++ "-console-1", s.id().slice());

        const cases = [_]struct { Both, Both }{
            .{ .{ .lua = "x = 5", .js = "let x = 5" }, .same("") },
            .{ .same("x + 1"), .same("number 6") },
            .{ .{ .lua = "'a', nil, true", .js = "'a'" }, .{ .lua = "string \"a\", nil nil, boolean true", .js = "string \"a\"" } },
            .{ .{ .lua = "local y = 2 return y, x", .js = "{ const y = 2; y + x }" }, .{ .lua = "number 2, number 5", .js = "number 7" } },
            .{ .{ .lua = "wraith:tasks():delay(1)", .js = "await wraith.tasks().delay(1)" }, .same("") },
            .{ .{ .lua = "error('broken')", .js = "throw new Error('broken')" }, .{ .lua = "raised console:1: broken", .js = "raised " } },
            .{ .{ .lua = "x = = 1", .js = "x = = 1" }, .same("raised ") },
            .{ .{ .lua = "print('said here')", .js = "print('said here')" }, .same("") },
            .{ .same("Example.Oracle.answer"), .same("number 42") },
            .{ .{ .lua = "#{1, 2}", .js = "{a: 1, b: 2}" }, .{ .lua = "number 2", .js = "object {\"a\":1,\"b\":2}" } },
            .{ .{ .lua = "require('./util')", .js = "require('./util')" }, .same("raised ") },
        };
        for (cases) |c| {
            const want = c[1].in(language);
            const got = try t.ran(s, c[0].in(language));
            errdefer std.debug.print("{s} gave {s}\n", .{ c[0].in(language), got });
            if (std.mem.startsWith(u8, want, "raised ")) try testing.expect(std.mem.startsWith(u8, got, want)) else try testing.expectEqualStrings(want, got);
        }
        try t.h.heard("said here");

        const made = try t.inside(s, (Both{ .lua = "{ 10, 20, a = 1, b = {} }", .js = "({ a: 1, b: { c: 2 } })" }).in(language));
        const starts = (Both{ .lua = "[1]=number 10, [2]=number 20, a=number 1, b=table ", .js = "a=number 1, b=object {\"c\":2}" }).in(language);
        if (!std.mem.startsWith(u8, made, starts)) try testing.expectEqualStrings(starts, made);
        // By its type, its statics only named
        const oracle = try t.inside(s, "Example.Oracle");
        for ([_][]const u8{ "answer=number 42", "Mob=struct", "echo=function", "mob=static" }) |part| {
            errdefer std.debug.print("{s} in {s}\n", .{ part, oracle });
            try testing.expect(std.mem.indexOf(u8, oracle, part) != null);
        }
    }
}

test "a console knows what isn't all there, and what a word could be" {
    inline for (languages) |language| {
        var t: Trial = undefined;
        try t.init(language);
        defer t.deinit();
        errdefer t.h.show();
        const s = try t.console(language);
        defer s.drop();
        const whole: []const []const u8 = if (language[0] == 'l') &.{ "x = 1", "1 + 1", "for i = 1, 2 do end", "x = = 1", "" } else &.{ "let x = 1", "1 + 1", "for (;;) {}", "x = = 1", "", "await 1", "{a: 1, b: [1]}", "{ let z = 1; z }", "{a: 1, b = }" };
        const part: []const []const u8 = if (language[0] == 'l') &.{ "for i = 1, 2 do", "f(1,", "x =", "function f()" } else &.{ "for (;;) {", "f(1,", "x =", "function f() {", "/* so", "{a: 1, b: [1,", "{a: 1," };
        for (whole) |code| if (!s.isComplete(.from(code))) return unexpected(code);
        for (part) |code| if (s.isComplete(.from(code))) return unexpected(code);

        _ = try t.ran(s, (Both{ .lua = "thing = { first = 1, fifth = function() end, other = 2 }", .js = "globalThis.thing = { first: 1, fifth() {}, other: 2 }" }).in(language));
        const suggestions = [_]struct { Both, Both }{
            .{ .same("thin"), .same("thing") },
            .{ .same("thing.fi"), .same("thing.fifth thing.first") },
            .{ .same("Example.Oracle.an"), .same("Example.Oracle.answer") },
            .{ .{ .lua = "wraith:scrip", .js = "wraith.scrip" }, .{ .lua = "wraith:scripts", .js = "wraith.scripts" } },
            .{ .{ .lua = "thing:f", .js = "thing.fift" }, .{ .lua = "thing:fifth", .js = "thing.fifth" } },
            .{ .same("gone.x"), .same("") },
        };
        for (suggestions) |x| {
            const got = try (try rt.await(io, s.suggest(.from(x[0].in(language))))).get();
            var out: std.ArrayList(u8) = .empty;
            for (got.slice(), 0..) |w, i| try out.print(t.h.arena.allocator(), "{s}{s}", .{ if (i > 0) " " else "", w.slice() });
            try testing.expectEqualStrings(x[1].in(language), out.items);
        }
    }
}

fn unexpected(code: []const u8) error{TestUnexpectedResult} {
    std.debug.print("not expected of: {s}\n", .{code});
    return error.TestUnexpectedResult;
}

const endless: Both = .{ .lua = "while true do end", .js = "while (true) {}" };
const long: Both = .{ .lua = "wraith:tasks():delay(600000)", .js = "await wraith.tasks().delay(600000)" };

test "what a session runs can be interrupted, and it goes on" {
    inline for (languages) |language| {
        var t: Trial = undefined;
        try t.init(language);
        defer t.deinit();
        errdefer t.h.show();
        const s = try t.console(language);
        defer s.drop();
        for ([_]Both{ endless, long }) |code| {
            const p = s.run(.from(code.in(language)));
            try t.running(language ++ "-console-1", 1);
            // Other requests don't wait for it
            try testing.expect(s.isComplete(.from("1")));
            s.interrupt();
            try testing.expectEqualStrings("raised interrupted", try t.told(p));
            try t.expect(s, "1 + 1", "number 2");
        }
        // Cancelled, as what asked for it may be
        const p = s.run(.from(endless.in(language)));
        try t.running(language ++ "-console-1", 1);
        _ = p.cancel();
        try t.running(language ++ "-console-1", 0);
        try t.expect(s, "1 + 1", "number 2");
    }
}

test "a session's on a plugin's own script, till that stops" {
    inline for (languages) |language| {
        var t: Trial = undefined;
        try t.init(language);
        defer t.deinit();
        errdefer t.h.show();
        const id = "example." ++ language;
        try testing.expect(t.scripts.attach(.from("example.gone")).table == null);
        try testing.expect(t.scripts.attach(.from("example.asker")).table == null);

        const first = t.scripts.attach(.from(id));
        try t.expect(first, "mine", "number 7");
        _ = try t.ran(first, "mine = 8");
        first.drop();
        const s = t.scripts.attach(.from(id));
        defer s.drop();
        try t.expect(s, "mine", "number 8");

        // Its results exist until it's forgotten
        const got = (try (try rt.await(io, s.run(.from((Both{ .lua = "{ 1 }", .js = "[1]" }).in(language))))).get()).values.slice()[0].id;
        try testing.expect(got != 0);
        try testing.expectEqual(1, (try (try rt.await(io, s.expand(got))).get()).len);
        s.forget();
        for (0..500) |_| {
            if ((try rt.await(io, s.expand(got))).get()) |_| os.thread.sleepMs(10) else |err| {
                try testing.expectEqual(error.Forgotten, err);
                break;
            }
        } else return error.TestUnexpectedResult;

        const p = s.run(.from(endless.in(language)));
        try t.running(id, 1);
        try testing.expect(t.h.plugins.set(id, false));
        t.h.plugins.idle();
        try testing.expect(s.isOver());
        if ((try rt.await(io, p)).get()) |ran| try testing.expect(ran.raised.optional() != null) else |err| try testing.expectEqual(error.Stopped, err);
        try testing.expectError(error.Stopped, (try rt.await(io, s.run(.from("1")))).get());
        try testing.expect(s.isComplete(.from("f(")));
        s.interrupt();
        s.forget();
    }
}

test "consoles come and go, apart from plugins" {
    inline for (languages) |language| {
        var t: Trial = undefined;
        try t.init(language);
        defer t.deinit();
        errdefer t.h.show();
        const plugins = &t.h.plugins;
        try testing.expect(t.scripts.open(.from("basic")).table == null);
        const known = t.scripts.languages().slice();
        try testing.expectEqual(1, known.len);
        try testing.expectEqualStrings(language, known[0].id.slice());

        const before = (try plugins.infos(t.h.arena.allocator())).len;
        const one = try t.console(language);
        const two = try t.console(language);
        try testing.expectEqual(3, t.scripts.list().len);
        try testing.expectEqual(before, (try plugins.infos(t.h.arena.allocator())).len);
        try testing.expect(!plugins.set(language ++ "-console-1", false));
        _ = try t.ran(one, "x = 1");
        try t.expect(two, (Both{ .lua = "x", .js = "typeof x" }).in(language), (Both{ .lua = "nil nil", .js = "string \"undefined\"" }).in(language));

        // Its number's free again, running or not
        const p = one.run(.from(endless.in(language)));
        try t.running(language ++ "-console-1", 1);
        one.drop();
        _ = (try rt.await(io, p)).get() catch {};
        for (0..500) |_| {
            plugins.idle();
            if (t.scripts.list().len == 2) break;
            os.thread.sleepMs(10);
        } else return error.TestUnexpectedResult;
        const again = t.scripts.open(.from(language));
        try testing.expectEqualStrings(language ++ "-console-1", again.id().slice());

        // Asked before it's started, then dropped before it has
        const early = again.run(.from("1 + 1"));
        plugins.idle();
        try testing.expectEqualStrings("number 2", try t.told(early));
        again.drop();
        const never = t.scripts.open(.from(language));
        const asked = never.run(.from("1"));
        never.drop();
        plugins.idle();
        try testing.expect(std.meta.isError((try rt.await(io, asked)).get()));

        // By id, whoever it belongs to
        const ours = t.scripts.open(.from(language));
        defer ours.drop();
        plugins.idle();
        const other = t.scripts.attach(ours.id());
        defer other.drop();
        const busy = ours.run(.from(endless.in(language)));
        try t.running(language ++ "-console-1", 1);
        t.scripts.interrupt(ours.id());
        try testing.expectEqualStrings("raised interrupted", try t.told(busy));
        try testing.expect(!t.scripts.end(.from("example." ++ language)) and !t.scripts.end(.from("example.gone")));
        try testing.expect(t.scripts.end(ours.id()));
        for (0..500) |_| {
            plugins.idle();
            if (t.scripts.list().len == 2) break;
            os.thread.sleepMs(10);
        } else return error.TestUnexpectedResult;
        try testing.expect(ours.isOver() and other.isOver());

        // The runner stops first, then the script
        try testing.expect(plugins.set("wraith." ++ language, false));
        plugins.idle();
        try testing.expect(two.isOver());
        try testing.expectEqual(0, t.scripts.list().len);
        try testing.expectEqual(0, t.scripts.languages().len);
        try testing.expect(t.scripts.open(.from(language)).table == null);
        try testing.expectError(error.Stopped, (try rt.await(io, two.run(.from("1")))).get());
        two.drop();
    }
}

test "what asked for a session can unload with it open and running" {
    inline for (languages) |language| {
        var t: Trial = undefined;
        try t.init(language);
        defer t.deinit();
        errdefer t.h.show();
        const plugins = &t.h.plugins;
        const on = t.scripts.attach(.from("example." ++ language));
        on.run(.from(long.in(language))).drop();
        try t.running("example." ++ language, 1);
        (try t.console(language)).run(.from(endless.in(language))).drop();
        try t.running(language ++ "-console-1", 1);
        try testing.expect(plugins.set("example.asker", false));
        plugins.idle();
        try testing.expectEqual(.off, plugins.named("example.asker").?.state);
        try testing.expectEqual(.running, plugins.named("example." ++ language).?.state);
        for (0..500) |_| {
            plugins.idle();
            if (plugins.named(language ++ "-console-1") == null) break;
            os.thread.sleepMs(10);
        } else return error.TestUnexpectedResult;
    }
}
