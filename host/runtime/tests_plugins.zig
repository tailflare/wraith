//! Plugins read from folders, started in dependency order and stopped in reverse.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const testing = std.testing;
const io = testing.io;
const fakes = @import("test_plugins");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Log = @import("shared_log");
const Api = @import("shared_units");
const Plugins = @import("Plugins.zig");
const Tasks = @import("Tasks.zig");
const Game = @import("game/Game.zig");
const Types = @import("types/Types.zig");
const Display = @import("Display.zig");
const Runtime = @import("Runtime.zig");
const History = @import("history/History.zig");
const Scene = @import("scene/Scene.zig");
const Assets = @import("assets/Assets.zig");
const Store = @import("settings/Store.zig");
const HostPlugin = @import("HostPlugin.zig");
const Bridges = @import("Bridges.zig");
const Fibers = @import("host_fibers").Fibers;
const skry_rt = @import("skry_rt");
const lang = @import("skry_lang");
const rt = @import("skry_rt_zig");

/// Everything a test's plugins need.
pub const Harness = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    api: Api,
    log: Log,
    bridges: Bridges,
    names: Game.Names,
    player: Game.Player,
    types: Types,
    runtime: rt.Runtime,
    fibers: Fibers,
    display: Display,
    settings: Store,
    scene: Scene,
    history: History,
    assets: Assets,
    plugins: Plugins,
    host_plugin: HostPlugin,

    pub fn init(h: *Harness, workers: u16) !void {
        // A named heap, so leaks are reported
        const a = usage.heap.named("test");
        h.arena = .init(a);
        h.tmp = testing.tmpDir(.{});
        h.api = try .init(a);
        h.log = .init(a);
        h.log.lowest = .info;
        h.bridges = .{ .a = a };
        try h.names.init(a);
        h.runtime = .from(try skry_rt.Runtime.create(a));
        try h.fibers.init(a, .{ .workers = workers, .stack = Runtime.task_stack });
        try h.types.init(a, &h.fibers, &h.names, &h.api);
        h.player.init(a, &h.fibers, &h.log, &h.names);
        h.display.init(.of(a), &h.fibers);
        h.settings = .{ .a = a, .chosen = &h.player.chosen, .log = &h.log, .input = &h.display.input };
        h.history = .{ .a = a, .log = &h.log };
        try h.scene.init(a, &h.log, &h.bridges, &h.api.unit, h.api.variant);
        try h.display.graphics.declare(&h.api.unit, h.api.variant, &h.bridges);
        h.scene.follow(&h.display.graphics.phases);
        h.assets = try .init(a);
        h.host_plugin = .{};
        try h.plugins.init(h.runtime, .{ .a = a, .fibers = &h.fibers, .api = &h.api, .log = &h.log, .bridges = &h.bridges, .names = &h.names, .player = &h.player, .types = &h.types, .display = &h.display, .settings = &h.settings, .scene = &h.scene, .history = &h.history, .assets = &h.assets, .host_plugin = &h.host_plugin });
    }

    pub fn deinit(h: *Harness) void {
        // A failed test can leave plugins running
        h.plugins.stop();
        h.plugins.idle();
        h.plugins.deinit();
        h.settings.deinit();
        h.history.deinit();
        h.scene.deinit();
        h.assets.deinit();
        _ = h.display.deinit(null);
        h.types.deinit();
        h.player.deinit();
        h.fibers.deinit();
        h.runtime.drop();
        h.names.deinit();
        h.log.deinit();
        h.bridges.deinit();
        h.api.deinit();
        h.tmp.cleanup();
        h.arena.deinit();
    }

    pub fn show(h: *Harness) void {
        var entries = h.log.entries.iterator();
        while (entries.next()) |e| std.debug.print("{s}: {s}\n", .{ e.scope, e.message });
    }

    /// Makes a plugin folder for `id`, or a namespace like `Example.Top`. `library` gives it that library's files and name.
    pub fn folder(h: *Harness, name: []const u8, id: []const u8, fields: []const u8, library: ?[]const u8) ![]const u8 {
        const a = h.arena.allocator();
        try h.tmp.dir.createDirPath(io, name);
        var why: []const u8 = "";
        errdefer if (why.len > 0) std.debug.print("{s}\n", .{why});
        const namespace = if (library) |from| (try lang.library.manifest(a, io, std.Io.Dir.cwd(), from, &why)).name else id;
        const is_namespace = !std.mem.eql(u8, id, try std.ascii.allocLowerString(a, id));
        const given = if (is_namespace) "" else try std.fmt.allocPrint(a, "id: \"{s}\", ", .{id});
        try h.write(name, "plugin.skry", try std.fmt.allocPrint(a, "namespace {s};\nconst plugin: Wraith.Plugin = {{ {s}version: \"1.2\", {s} }};\n", .{ namespace, given, fields }));
        if (library) |from| try copyFolder(a, from, ".skry", h.tmp.dir, name);
        try h.withDeps(name);
        return std.fs.path.join(a, &.{ ".zig-cache", "tmp", &h.tmp.sub_path, name });
    }

    pub fn write(h: *Harness, folder_name: []const u8, name: []const u8, text: []const u8) !void {
        try h.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(h.arena.allocator(), &.{ folder_name, name }), .data = text });
    }

    /// Makes a folder with a copy of the fake plugin `code`. It sees what its `depends` declare.
    pub fn fake(h: *Harness, name: []const u8, id: []const u8, code: []const u8, depends: []const u8) ![]const u8 {
        return h.fakeWith(name, id, code, depends, "");
    }

    /// Like `fake`, with `more` fields, like `supersedes: { "example.base" }`.
    pub fn fakeWith(h: *Harness, name: []const u8, id: []const u8, code: []const u8, depends: []const u8, more: []const u8) ![]const u8 {
        const a = h.arena.allocator();
        const dll = std.fs.path.basename(code);
        const made = try h.folder(name, id, try std.fmt.allocPrint(a,
            \\title: "Example", native: {{ x64: "{s}", x86: "{s}" }}, depends: {{ {s} }}{s}{s}
        , .{ dll, dll, depends, if (more.len > 0) ", " else "", more }), if (depends.len == 0) "tests/plugins/skry" else null);
        // Two plugins loading one file would share its globals
        try std.Io.Dir.cwd().copyFile(code, h.tmp.dir, try std.fs.path.join(a, &.{ name, dll }), io, .{});
        return made;
    }

    /// A built-in plugin as it ships, with its `.skry` and `code`.
    pub fn shipped(h: *Harness, id: []const u8, code: []const u8) ![]const u8 {
        const a = h.arena.allocator();
        const cwd = std.Io.Dir.cwd();
        try h.tmp.dir.createDirPath(io, id);
        const from = try std.fmt.allocPrint(a, "plugins/{s}", .{id});
        try copyFolder(a, from, ".skry", h.tmp.dir, id);
        const arch = if (@import("builtin").cpu.arch == .x86) "x86" else "x64";
        try cwd.copyFile(code, h.tmp.dir, try std.fmt.allocPrint(a, "{s}/wraith-{s}_{s}.dll", .{ id, id, arch }), io, .{});
        // Names where it allocates
        const pdb = try std.fmt.allocPrint(a, "{s}.pdb", .{code[0 .. code.len - ".dll".len]});
        cwd.copyFile(pdb, h.tmp.dir, try std.fmt.allocPrint(a, "{s}/{s}", .{ id, std.fs.path.basename(pdb) }), io, .{}) catch {};
        if (std.mem.eql(u8, id, "managed")) try cwd.copyFile("plugins/managed/wraith-clr.runtimeconfig.json", h.tmp.dir, "managed/wraith-clr.runtimeconfig.json", io, .{});
        try h.withDeps(id);
        return std.fs.path.join(a, &.{ ".zig-cache", "tmp", &h.tmp.sub_path, id });
    }

    /// The test plugins' library, with `oracle` as its `oracle.skry`.
    pub fn example(h: *Harness, oracle: []const u8, libraries: []const lang.CheckLibrary) !lang.Unit {
        const a = h.arena.allocator();
        const inputs = [_]lang.CheckInput{
            .{ .path = "example.skry", .source = try std.Io.Dir.cwd().readFileAlloc(io, "tests/plugins/skry/example.skry", a, .unlimited) },
            .{ .path = "oracle.skry", .source = oracle },
        };
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        return lang.check(a, &inputs, .{ .name = "Example", .libraries = libraries }, &diagnostics);
    }

    /// Gives folder `name` the `deps` its code was built with.
    fn withDeps(h: *Harness, name: []const u8) !void {
        const a = h.arena.allocator();
        try copyFolder(a, std.fs.path.dirname(fakes.wraith_skb).?, ".skb", h.tmp.dir, try std.fs.path.join(a, &.{ name, "deps" }));
    }

    fn copyFolder(a: std.mem.Allocator, from: []const u8, ending: []const u8, dir: std.Io.Dir, to: []const u8) !void {
        const source = try std.Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
        defer source.close(io);
        var files = source.iterate();
        while (try files.next(io)) |f| if (f.kind == .file and std.mem.endsWith(u8, f.name, ending)) try source.copyFile(f.name, dir, try std.fmt.allocPrint(a, "{s}/{s}", .{ to, f.name }), io, .{ .make_path = true });
    }

    pub fn times(h: *Harness, message: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (h.log.at(i)) |e| : (i += 1) n += @intFromBool(std.mem.eql(u8, e.message, message));
        return n;
    }

    pub fn heard(h: *Harness, text: []const u8) !void {
        for (0..500) |_| {
            h.plugins.step();
            var i: usize = 0;
            while (h.log.at(i)) |e| : (i += 1) if (std.mem.indexOf(u8, e.message, text) != null) return;
            os.thread.sleepMs(10);
        }
        std.debug.print("not heard: {s}\n", .{text});
        return error.TestUnexpectedResult;
    }
};

test "plugins start after what they depend on and stop before it, and those that can't say why" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    // Read in reverse, to test the ordering
    const folders = [_][]const u8{
        try h.fake("a", "example.a", fakes.zig, "{ id: \"example.b\" }"),
        try h.fake("b", "example.b", fakes.cpp, "{ id: \"example.c\", min: \"1.0\" }"),
        try h.fake("c", "example.c", fakes.c, ""),
        try h.fake("lonely", "example.lonely", fakes.c, "{ id: \"example.missing\" }"),
        try h.fake("newer", "example.newer", fakes.c, "{ id: \"example.c\", min: \"2.0\" }"),
        try h.fake("again", "example.c", fakes.c, ""),
        try h.folder("bad", "example.bad", "", null),
        try h.folder("data", "example.data", "title: \"Data\"", null),
    };
    for (folders) |f| try plugins.read(io, f, .{});
    try testing.expectEqual(7, plugins.list.items.len);

    try plugins.start();
    plugins.idle();
    try testing.expect(plugins.settled);
    const states = .{ .{ "example.a", .running }, .{ "example.b", .running }, .{ "example.c", .running }, .{ "example.data", .running }, .{ "example.lonely", .skipped }, .{ "example.newer", .skipped } };
    inline for (states) |s| try testing.expectEqual(@as(Plugins.State, s[1]), plugins.named(s[0]).?.state);

    plugins.stop();
    plugins.idle();
    try testing.expect(plugins.settled);
    for (plugins.list.items) |e| try testing.expect(e.state == .stopped or e.state == .skipped);

    // What the plugins logged, in order, and why the others didn't run
    var said: std.ArrayList(u8) = .empty;
    var all = h.log.entries.iterator();
    while (all.next()) |e| try said.print(h.arena.allocator(), "{s}: {s}\n", .{ e.scope, e.message });
    const expect = [_][]const u8{
        "example.c: started\nexample.c: worked\nexample.b: started\nexample.b: worked\nexample.a: started\nexample.a: worked\n",
        "example.a: stopped\nexample.b: stopped\nexample.c: stopped\n",
        "bad: plugin.skry: missing title",
        "example.c is already at",
        "example.lonely needs example.missing, which isn't installed",
        "example.newer needs example.c 2.0 or later, not 1.2",
    };
    var plugin_lines: std.ArrayList(u8) = .empty;
    var infos = h.log.entries.iterator();
    while (infos.next()) |e| if (e.level == .info and !std.mem.eql(u8, e.scope, "wraith.plugins")) try plugin_lines.print(h.arena.allocator(), "{s}: {s}\n", .{ e.scope, e.message });
    try testing.expectEqualStrings(expect[0] ++ expect[1], plugin_lines.items);
    for (expect[2..]) |line| if (std.mem.indexOf(u8, said.items, line) == null) {
        std.debug.print("not in the log: {s}\n{s}", .{ line, said.items });
        return error.TestExpectedEqual;
    }
}

test "the shell, as it ships: its `.skry` and its code beside it" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const plugins = &h.plugins;
        if (!on_fibers) _ = h.fibers.disable();
        try plugins.read(io, try h.shipped("shell", fakes.shell), .{ .source = .builtin });
        try h.host_plugin.start(plugins.host);
        defer h.host_plugin.stop();
        try h.display.overlay.start(h.host_plugin.plugin.?);
        defer h.display.overlay.stop();
        try plugins.start();
        plugins.idle();
        try testing.expectEqual(.running, plugins.named("wraith.shell").?.state);
        plugins.stop();
        plugins.idle();
        try testing.expectEqual(.stopped, plugins.named("wraith.shell").?.state);
        try testing.expectEqual(0, h.log.entries.len);
    }
}

test "Studio, as it ships, starts with no game's camera to fly, and leaves nothing as it stops" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const plugins = &h.plugins;
        if (!on_fibers) _ = h.fibers.disable();
        try plugins.read(io, try h.shipped("studio", fakes.studio), .{ .source = .builtin });
        try h.host_plugin.start(plugins.host);
        defer h.host_plugin.stop();
        try h.display.overlay.start(h.host_plugin.plugin.?);
        defer h.display.overlay.stop();
        try plugins.start();
        plugins.idle();
        try testing.expectEqual(.running, plugins.named("wraith.studio").?.state);
        plugins.stop();
        plugins.idle();
        try testing.expectEqual(.stopped, plugins.named("wraith.studio").?.state);
        try testing.expectEqual(0, h.log.entries.len);
    }
}

test "the plugin for games' sounds, as it ships, starts and stops without a game's files" {
    for ([_]bool{ true, false }) |on_fibers| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const plugins = &h.plugins;
        if (!on_fibers) _ = h.fibers.disable();
        try plugins.read(io, try h.shipped("sounds", fakes.sounds), .{ .source = .builtin });
        try plugins.start();
        plugins.idle();
        try testing.expectEqual(.running, plugins.named("wraith.sounds").?.state);
        plugins.stop();
        plugins.idle();
        try testing.expectEqual(.stopped, plugins.named("wraith.sounds").?.state);
        try testing.expectEqual(0, h.log.entries.len);
    }
}

test "a plugin turned off stops with those needing it, and starts again once on" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    try plugins.read(io, try h.fake("base", "example.base", fakes.c, ""), .{});
    try plugins.read(io, try h.fake("top", "example.top", fakes.zig, "{ id: \"example.base\" }"), .{});
    try plugins.read(io, try h.fake("other", "example.other", fakes.cpp, ""), .{ .off = true });
    try plugins.start();
    plugins.idle();
    try testing.expectEqual(.running, plugins.named("example.top").?.state);
    try testing.expectEqual(.off, plugins.named("example.other").?.state);

    // Through `control`, like a plugin or the daemon
    const control: @import("wraith").Wraith.Plugins = .from(&plugins.control);
    try rt.await(io, control.set("example.base", false));
    plugins.idle();
    try testing.expect(plugins.settled);
    try testing.expectEqual(.off, plugins.named("example.base").?.state);
    try testing.expectEqual(.off, plugins.named("example.top").?.state);

    try testing.expect(plugins.set("example.base", true));
    try testing.expect(plugins.set("example.other", true));
    plugins.idle();
    for (plugins.list.items) |e| try testing.expectEqual(.running, e.state);
    try testing.expect(!plugins.set("example.missing", true));

    // The daemon's list, valid until this task asks again
    defer skry_rt.letGo();
    const infos = (try rt.await(io, control.list()));
    try testing.expectEqualStrings("example.base", infos[0].id.slice());
    try testing.expectEqual(1, infos[0].neededBy.len);
    try testing.expectEqualStrings("example.top", infos[0].neededBy.slice()[0].slice());
    try testing.expectError(error.NotFound, rt.await(io, control.set("example.missing", true)));

    plugins.stop();
    plugins.idle();
    try testing.expect(plugins.settled);
}

test "with fibers disabled, plugins on them start again off them, and none after goes on them" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    try plugins.read(io, try h.fake("base", "example.base", fakes.c, ""), .{});
    try plugins.read(io, try h.fake("top", "example.top", fakes.zig, "{ id: \"example.base\" }"), .{});
    try plugins.read(io, try h.fake("other", "example.other", fakes.cpp, ""), .{ .off = true });
    try plugins.start();
    plugins.idle();
    const top = plugins.named("example.top").?;
    try testing.expect(top.on_fibers and top.plugin.?.lifetime.tasks.usesFibers());

    const tasks: @import("wraith").Wraith.Tasks = .from(&top.plugin.?.lifetime.tasks);
    tasks.disableFibers();
    tasks.disableFibers();
    try testing.expect(plugins.set("example.other", true));
    plugins.idle();
    for (plugins.list.items) |e| {
        try testing.expectEqual(.running, e.state);
        try testing.expect(!e.on_fibers and !e.plugin.?.lifetime.tasks.usesFibers());
    }
    try testing.expectEqual(1, h.times("fibers are off, so every plugin runs on threads"));
    try testing.expectEqual(2, h.times("stopped"));
}

test "a library runs only while a plugin that's on needs it, and is only listed then" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    try plugins.read(io, try h.folder("base", "example.base", "title: \"Base\", library: true", null), .{});
    try plugins.read(io, try h.folder("mid", "example.mid", "title: \"Mid\", library: true, depends: { { id: \"example.base\" } }", null), .{});
    try plugins.read(io, try h.folder("top", "example.top", "title: \"Top\", depends: { { id: \"example.mid\" } }", null), .{ .off = true });
    try plugins.start();
    plugins.idle();
    const a = h.arena.allocator();
    for ([_][]const u8{ "example.base", "example.mid", "example.top" }) |id| try testing.expectEqual(.off, plugins.named(id).?.state);
    const alone = try plugins.infos(a);
    try testing.expectEqual(1, alone.len);
    try testing.expectEqualStrings("example.top", alone[0].id.slice());

    try testing.expect(plugins.set("example.top", true));
    plugins.idle();
    try testing.expect(plugins.settled);
    for (plugins.list.items) |e| try testing.expectEqual(.running, e.state);
    try testing.expectEqual(3, (try plugins.infos(a)).len);

    try testing.expect(plugins.set("example.top", false));
    plugins.idle();
    try testing.expect(plugins.settled);
    try testing.expectEqual(.off, plugins.named("example.base").?.state);
    try testing.expectEqual(1, (try plugins.infos(a)).len);
    plugins.stop();
    plugins.idle();
}

test "a plugin that supersedes another stops it and starts in its place, and two naming each other both run" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    try plugins.read(io, try h.fake("base", "example.base", fakes.c, ""), .{});
    try plugins.read(io, try h.fakeWith("fix", "example.fix", fakes.zig, "", "supersedes: { \"example.base\" }"), .{ .off = true });
    try plugins.read(io, try h.fakeWith("left", "example.left", fakes.cpp, "", "supersedes: { \"example.right\" }"), .{});
    try plugins.read(io, try h.fakeWith("right", "example.right", fakes.c, "", "supersedes: { \"example.left\" }"), .{});
    try plugins.start();
    plugins.idle();
    try testing.expectEqual(.running, plugins.named("example.base").?.state);
    try testing.expectEqual(.running, plugins.named("example.left").?.state);
    try testing.expectEqual(.running, plugins.named("example.right").?.state);

    try testing.expect(plugins.set("example.fix", true));
    plugins.idle();
    try testing.expectEqual(.off, plugins.named("example.base").?.state);
    try testing.expectEqual(.running, plugins.named("example.fix").?.state);
    {
        const control: @import("wraith").Wraith.Plugins = .from(&plugins.control);
        defer skry_rt.letGo();
        for ((try rt.await(io, control.list()))) |info| if (std.mem.eql(u8, info.id.slice(), "example.base")) try testing.expectEqualStrings("example.fix supersedes it", info.problem.optional().?);
    }

    // Without the fix, the plugin it replaced runs again
    try testing.expect(plugins.set("example.fix", false));
    plugins.idle();
    try testing.expectEqual(.running, plugins.named("example.base").?.state);

    plugins.stop();
    plugins.idle();
    try testing.expect(plugins.settled);
}

test "the daemon's new list starts what's new, stops what's gone, and moves one to its new folder after what needs it" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    try plugins.read(io, try h.fake("base", "example.base", fakes.c, ""), .{});
    const top = try h.fake("top", "example.top", fakes.zig, "{ id: \"example.base\" }");
    try plugins.read(io, top, .{});
    try plugins.read(io, try h.fake("other", "example.other", fakes.cpp, ""), .{});
    try plugins.start();
    plugins.idle();
    for (plugins.list.items) |e| try testing.expectEqual(.running, e.state);

    const moved = try h.fake("base-2", "example.base", fakes.c, "");
    const new = try h.fake("new", "example.new", fakes.cpp, "");
    const pair = try rt.make(h.runtime, Skry.Done);
    try plugins.change(io, &.{ .{ .folder = moved, .read = .{ .from = "C:\\example\\base" } }, .{ .folder = top, .read = .{} }, .{ .folder = new, .read = .{} } }, pair.resolver);
    plugins.idle();
    try rt.await(io, pair.promise);
    try testing.expectEqual(null, plugins.named("example.other"));
    const base = plugins.named("example.base").?;
    try testing.expectEqualStrings(moved, base.folder);
    try testing.expectEqualStrings("C:\\example\\base", base.from);
    try testing.expectEqual(3, plugins.list.items.len - 1);
    for (plugins.list.items) |e| if (e != plugins.project) try testing.expectEqual(.running, e.state);
    try testing.expectEqual(1, h.times("example.other was taken out"));

    // Restarts with what depends on it
    const again = try rt.make(h.runtime, Skry.Done);
    try plugins.change(io, &.{ .{ .folder = moved, .read = .{ .from = "C:\\example\\base", .restart = true, .replaces = .installed } }, .{ .folder = top, .read = .{} }, .{ .folder = new, .read = .{} } }, again.resolver);
    plugins.idle();
    try rt.await(io, again.promise);
    var moves: usize = 0;
    var i: usize = 0;
    while (h.log.at(i)) |e| : (i += 1) moves += @intFromBool(std.mem.startsWith(u8, e.message, "example.base ") and std.mem.endsWith(u8, e.message, " is from C:\\example\\base now"));
    try testing.expectEqual(2, moves);
    try testing.expectEqual(.installed, plugins.named("example.base").?.replaces.?);
    for (plugins.list.items) |e| if (e != plugins.project) try testing.expectEqual(.running, e.state);

    // The site disables it, which stops it and what depends on it, then enables it
    for ([_]?[]const u8{ "Broken by a patch", null }) |why| {
        const told = try rt.make(h.runtime, Skry.Done);
        try plugins.change(io, &.{ .{ .folder = moved, .read = .{ .from = "C:\\example\\base", .replaces = .installed, .disabled = why } }, .{ .folder = top, .read = .{} }, .{ .folder = new, .read = .{} } }, told.resolver);
        plugins.idle();
        try rt.await(io, told.promise);
        const running: W.PluginState = if (why == null) .running else .off;
        try testing.expectEqual(running, plugins.named("example.base").?.state);
        try testing.expectEqual(running, plugins.named("example.top").?.state);
        try testing.expectEqual(.running, plugins.named("example.new").?.state);
        if (why != null) {
            const control: W.Plugins = .from(&plugins.control);
            defer skry_rt.letGo();
            for ((try rt.await(io, control.list()))) |info| if (std.mem.eql(u8, info.id.slice(), "example.base")) try testing.expectEqualStrings("Turned off where it's from: Broken by a patch", info.problem.optional().?);
        }
    }

    plugins.stop();
    plugins.idle();
    try testing.expect(plugins.settled);
}

test "a list the daemon sends before its first is read, or partway, takes its place" {
    for (0..3) |read_first| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const plugins = &h.plugins;
        const base = try h.fake("base", "example.base", fakes.c, "");
        const top = try h.fake("top", "example.top", fakes.zig, "{ id: \"example.base\" }");
        const gone = try h.fake("gone", "example.gone", fakes.cpp, "");
        const first = [_][]const u8{ gone, base, top };

        for (first[0..read_first]) |f| try plugins.read(io, f, .{});
        const pair = try rt.make(h.runtime, Skry.Done);
        try plugins.change(io, &.{ .{ .folder = base, .read = .{} }, .{ .folder = top, .read = .{} } }, pair.resolver);
        for (first[read_first..]) |f| try plugins.read(io, f, .{});
        try plugins.start();
        plugins.idle();
        try rt.await(io, pair.promise);
        try testing.expectEqual(2, plugins.list.items.len - 1);
        for (plugins.list.items) |e| try testing.expectEqual(.running, e.state);
        try testing.expectEqual(null, plugins.named("example.gone"));
        try testing.expectEqual(2, h.times("started"));
        plugins.stop();
        plugins.idle();
    }
}

test "a package is read, with why one can't be" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const control: @import("wraith").Wraith.Plugins = .from(&h.plugins.control);
    const path = try std.fs.path.join(a, &.{ try h.tmp.dir.realPathFileAlloc(io, ".", a), "tools.wrp" });
    var why: []const u8 = "";
    try h.tmp.dir.writeFile(io, .{ .sub_path = "tools.wrp", .data = try @import("shared_plugins").Package.pack(a, &h.api, &.{
        .{ .path = "plugin.skry", .data = "namespace Example.Tools;\nconst plugin: Wraith.Plugin = { title: \"Tools\", version: \"1.2\", wrs: { \"main.lua\" } };" },
        .{ .path = "main.lua", .data = "print('hi')" },
    }, &.{}, &why) });
    defer skry_rt.letGo();
    const p = try rt.await(io, control.readPackage(path));
    try testing.expectEqualStrings("example.tools", p.id.slice());
    try testing.expectEqualStrings("main.lua", p.plugin.wrs.slice()[0].slice());
    try testing.expectEqualStrings("print('hi')", p.files.slice()[1].data.slice());
    try testing.expectEqual(null, p.installed.optional());
    try testing.expectError(error.NotFound, rt.await(io, control.readPackage("tools.wrp")));
    const again = try std.fs.path.join(a, &.{ try h.tmp.dir.realPathFileAlloc(io, ".", a), "again.wrp" });
    try rt.await(io, control.writePackage(again, p.files.slice()));
    try testing.expectEqualStrings("1.2", (try rt.await(io, control.readPackage(again))).version.slice());
    try testing.expectError(error.NotAPlugin, rt.await(io, control.writePackage(again, &.{})));
    // No daemon to install one, or to get the catalog
    try testing.expectError(error.Failed, rt.await(io, control.installPackage(path)));
    try testing.expectError(error.Failed, rt.await(io, control.available()));
    try testing.expectEqualStrings("Wraith's daemon can't be reached", rt.explanation(h.runtime, error.Failed));
    try testing.expectError(error.Failed, rt.await(io, control.reload(null)));
}

test "a plugin's licences are listed, its own first" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const with = try h.fake("with", "example.with", fakes.c, "");
    const without = try h.fake("without", "example.without", fakes.c, "");
    try h.write("with", "LICENSE", "mine");
    try h.tmp.dir.createDirPath(io, "with/licenses");
    try h.write("with", "licenses/1-Lib.md", "theirs");
    for ([_][]const u8{ with, without }) |f| try h.plugins.read(io, f, .{});
    try h.plugins.start();
    h.plugins.idle();
    for (try h.plugins.infos(a)) |one| try testing.expectEqual(std.mem.eql(u8, one.id.slice(), "example.with"), one.hasLicenses);
    const control: W.Plugins = .from(&h.plugins.control);
    defer skry_rt.letGo();
    const all = try rt.await(io, control.licenses("example.with"));
    try testing.expectEqual(2, all.len);
    try testing.expectEqualStrings("Example", all[0].name.slice());
    try testing.expectEqualStrings("Lib", all[1].name.slice());
    try testing.expectEqualStrings("theirs", all[1].text.slice());
    try testing.expectEqual(0, (try rt.await(io, control.licenses("example.without"))).len);
    try testing.expectError(error.NotFound, rt.await(io, control.licenses("example.none")));
}

test "one that never starts holds up no other, and gives up as it's turned off or they stop" {
    var h: Harness = undefined;
    try h.init(1);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    try plugins.read(io, try h.fake("stuck", "example.stuck", fakes.zig, ""), .{});
    try plugins.read(io, try h.fake("other", "example.other", fakes.c, ""), .{});
    try plugins.start();
    const other = plugins.named("example.other").?;
    const stuck = plugins.named("example.stuck").?;
    while (!plugins.running(other)) {
        plugins.wake.wait();
        plugins.step();
    }
    for (0..500) |_| {
        if (h.times("started") == 2) break;
        os.thread.sleepMs(10);
    }
    try testing.expectEqual(.starting, stuck.state);

    try testing.expect(plugins.set("example.stuck", false));
    plugins.idle();
    try testing.expectEqual(.off, stuck.state);
    try testing.expectEqual(null, stuck.problem);

    // Only the earlier start was told to give up, not this one
    try testing.expect(plugins.set("example.stuck", true));
    plugins.step();
    for (0..500) |_| {
        if (h.times("started") >= 3) break;
        os.thread.sleepMs(10);
    }
    os.thread.sleepMs(50);
    plugins.step();
    try testing.expectEqual(3, h.times("started"));
    plugins.stop();
    plugins.idle();
    for (plugins.list.items) |e| try testing.expectEqual(.stopped, e.state);
}

test "a plugin for other games is off, and starts as this is picked as one" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    const folder = try h.fake("kuro", "example.kuro", fakes.c, "");
    const said = try h.tmp.dir.readFileAlloc(io, "kuro/plugin.skry", h.arena.allocator(), .unlimited);
    try h.write("kuro", "plugin.skry", try std.fmt.allocPrint(h.arena.allocator(), "{s}targets Trails {{ [Wraith.Exes(\"kai.exe\")] Kai, [Wraith.Exes(\"kuro.exe\")] Kuro }}\n", .{said}));
    h.player.targets.here.exe = "notepad.exe";
    try plugins.read(io, folder, .{});
    try plugins.start();
    plugins.idle();
    const e = plugins.named("example.kuro").?;
    try testing.expectEqual(.off, e.state);

    const control: @import("wraith").Wraith.Plugins = .from(&plugins.control);
    {
        defer skry_rt.letGo();
        const infos = (try rt.await(io, control.list()));
        try testing.expect(!infos[0].off and !infos[0].fits);
        try testing.expectEqualStrings("it's for other games: Kai, Kuro", infos[0].problem.slice());
    }

    try h.player.targets.pick("Trails", "Kuro");
    plugins.idle();
    try testing.expectEqual(.running, e.state);
    {
        defer skry_rt.letGo();
        try testing.expect((try rt.await(io, control.list()))[0].fits);
    }
    try testing.expectEqual(1, h.times("started"));

    // Restarts for another game, and stops with none
    try h.player.targets.pick("Trails", "Kai");
    plugins.idle();
    try testing.expectEqual(.running, e.state);
    try testing.expectEqual(2, h.times("started"));
    try h.player.targets.pick("Trails", null);
    plugins.idle();
    try testing.expectEqual(.off, e.state);
    plugins.stop();
    plugins.idle();
}

test "a plugin needs what its tag for this game says, and others once it's another" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    const top = try h.folder("top", "example.top", "title: \"Top\", depends: { { id: \"example.always\" } }", null);
    const said = try h.tmp.dir.readFileAlloc(io, "top/plugin.skry", h.arena.allocator(), .unlimited);
    try h.write("top", "plugin.skry", try std.fmt.allocPrint(h.arena.allocator(), "{s}targets Trails {{ [Wraith.Depends(\"example.one\")] Kai, [Wraith.Depends(\"example.two@1.0\")] Kuro, [Wraith.Depends(\"example.gone\")] Sora, Ys }}\n", .{said}));
    try h.player.targets.pick("Trails", "Kai");
    for ([_][]const u8{ top, try h.folder("always", "example.always", "title: \"Always\"", null), try h.folder("one", "example.one", "title: \"One\"", null), try h.folder("two", "example.two", "title: \"Two\"", null) }) |f| try plugins.read(io, f, .{});
    try plugins.start();
    plugins.idle();
    const e = plugins.named("example.top").?;
    try testing.expectEqual(.running, e.state);
    try testing.expectEqual(2, e.needs.len);
    try testing.expectEqualStrings("example.one", plugins.list.items[e.needs[1]].id());

    // Off without what it needs here. What another game needs doesn't matter
    try testing.expect(plugins.set("example.two", false));
    plugins.idle();
    try testing.expectEqual(.running, e.state);
    try testing.expect(plugins.set("example.one", false));
    plugins.idle();
    try testing.expectEqual(.off, e.state);
    try testing.expect(plugins.set("example.two", true));
    plugins.idle();
    try testing.expectEqual(.off, e.state);

    try h.player.targets.pick("Trails", "Kuro");
    plugins.idle();
    try testing.expectEqual(.running, e.state);
    try testing.expectEqualStrings("example.two", plugins.list.items[e.needs[1]].id());

    try h.player.targets.pick("Trails", "Sora");
    plugins.idle();
    try testing.expectEqual(.skipped, e.state);
    try testing.expectEqualStrings("example.top needs example.gone, which isn't installed", e.problem.?);

    try h.player.targets.pick("Trails", "Ys");
    plugins.idle();
    try testing.expectEqual(.running, e.state);
    try testing.expectEqual(1, e.needs.len);
    plugins.stop();
    plugins.idle();
}

test "a dependency's games count only once a plugin's Skry names it" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    const top = try h.folder("top", "example.top", "title: \"Top\"", null);
    const said = try h.tmp.dir.readFileAlloc(io, "top/plugin.skry", h.arena.allocator(), .unlimited);
    try h.write("top", "plugin.skry", try std.fmt.allocPrint(h.arena.allocator(), "{s}targets Tops {{ [Wraith.Depends(\"example.engine\")] Here, There }}\n", .{said}));
    try h.write("top", "mine.skry", "namespace example.top;\nstruct Mine { at: u32 }");
    const engine = try h.folder("engine", "example.engine", "title: \"Engine\"", null);
    try h.write("engine", "more.skry", "namespace example.engine;\ntargets Engines { [Wraith.Exes(\"far.exe\")] Far, [Wraith.Exes(\"near.exe\")] Near }\nstruct Part { at: u32 }");
    try h.player.targets.pick("Tops", "Here");
    for ([_][]const u8{ top, engine }) |f| try plugins.read(io, f, .{});
    try plugins.start();
    plugins.idle();

    const a = h.arena.allocator();
    const e = plugins.named("example.top").?;
    var why: []const u8 = "";
    errdefer std.debug.print("{s}\n", .{why});
    (try plugins.checkedFor(a, e, &why)).?.unref();

    try h.write("top", "mine.skry", "namespace example.top;\nstruct Mine { part: example.engine.Part }");
    try testing.expectError(error.Failed, plugins.checkedFor(a, e, &why));
    try testing.expect(std.mem.find(u8, why, "Engines") != null);
    plugins.stop();
    plugins.idle();
}

/// Another version of `W.Window`, with the same name.
const Window = extern struct {
    self: ?*anyopaque = null,
    table: ?*const anyopaque = null,

    pub const skry_type: Skry.TypeId = .{ .name = W.Window.skry_type.name, .hash = 1 };
};

test "what a plugin provides is had by those needing it, through others too, till it's dropped or the plugin stops" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    // A DLL each, as one loaded twice shares its globals
    for ([_][]const u8{
        try h.fake("top", "example.top", fakes.zig, "{ id: \"example.mid\" }"),
        try h.fake("mid", "example.mid", fakes.c, "{ id: \"example.base\" }"),
        try h.fake("base", "example.base", fakes.cpp, ""),
    }) |f| try plugins.read(io, f, .{});
    try plugins.start();
    plugins.idle();

    const Handed = struct {
        fn of(p: *Plugins, id: []const u8) W.Plugins {
            return W.Api.from(&p.named(id).?.plugin.?.lifetime.handed).plugins();
        }
    };
    const base = Handed.of(plugins, "example.base");
    const mid = Handed.of(plugins, "example.mid");
    const top = Handed.of(plugins, "example.top");
    // Any object works for these
    var one: Skry.Any = undefined;
    const given: Skry.Owned = .{ .self = &one, .table = @ptrCast(&one) };
    try testing.expectEqual(null, top.get(Skry.Owned).table);
    // Its dependency can't see it
    const up = mid.provide(Skry.Owned, given);
    try testing.expectEqual(null, base.get(Skry.Owned).table);
    up.drop();
    // Everyone gets the same guarded object
    const held = base.provide(Skry.Owned, given);
    const had = top.get(Skry.Owned);
    try testing.expect(had.table != null and had.self != given.self);
    try testing.expectEqual(had, mid.get(Skry.Owned));
    try testing.expectEqual(null, top.get(W.Window).table);

    // The newest counts, and dropping it brings back the last
    var two: Skry.Any = undefined;
    const newer: Skry.Owned = .{ .self = &two, .table = @ptrCast(&two) };
    const again = base.provide(Skry.Owned, newer);
    try testing.expect(top.get(Skry.Owned).self != had.self);
    again.drop();
    try testing.expectEqual(had, top.get(Skry.Owned));
    held.drop();
    try testing.expectEqual(null, top.get(Skry.Owned).table);
    try testing.expectEqual(null, base.provide(Skry.Owned, .none).table);

    // Never dropped, and of a version the other plugin can't use
    try testing.expect(base.provide(Window, .{ .self = &one, .table = &one }).table != null);
    {
        std.testing.log_level = .err;
        defer std.testing.log_level = .warn;
        try testing.expectEqual(null, top.get(W.Window).table);
    }
    plugins.stop();
    plugins.idle();
}

test "what's provided with another version of its library crosses a bridge, unless what gets it is the newer" {
    // An older version, without `Square.side`
    const square = "trait Square: Shape { fn side() f32; }";
    for ([_]bool{ true, false }) |getter_older| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        const a = h.arena.allocator();
        const plugins = &h.plugins;
        const base = try h.fake("base", "example.base", fakes.cpp, "");
        const top = try h.fake("top", "example.top", fakes.zig, "{ id: \"example.base\" }");
        const oracle = try std.Io.Dir.cwd().readFileAlloc(io, "tests/plugins/skry/oracle.skry", a, .unlimited);
        const older = try std.mem.replaceOwned(u8, a, oracle, square, "trait Square: Shape {}");
        // The provider's is from its files, and the getter's from its `deps`
        if (!getter_older) try h.write("base", "oracle.skry", older);
        const units = [2]lang.Unit{ try h.example(older, try h.api.libraries(a)), try h.example(oracle, try h.api.libraries(a)) };
        var text: std.Io.Writer.Allocating = .init(a);
        try lang.skb.write(a, units[if (getter_older) 0 else 1], &text.writer);
        try h.write("top", "deps/Example.skb", text.written());
        try plugins.read(io, base, .{});
        try plugins.read(io, top, .{});
        try plugins.start();
        plugins.idle();

        const hashes = [2]u64{ units[0].decl(units[0].find("Example.Oracle.Square").?).hash, units[1].decl(units[1].find("Example.Oracle.Square").?).hash };
        try testing.expect(hashes[0] != hashes[1]);
        const of = struct {
            fn of(hash: u64) Skry.TypeId {
                return .{ .name = .from("Example.Oracle.Square"), .hash = hash };
            }
        }.of;
        const given = W.Api.from(&plugins.named("example.base").?.plugin.?.lifetime.handed).plugins();
        const getter = W.Api.from(&plugins.named("example.top").?.plugin.?.lifetime.handed).plugins();
        var one: Skry.Any = undefined;
        _ = given.table.?.provide(given.self, of(hashes[if (getter_older) 1 else 0]), .{ .self = &one, .table = @ptrCast(&one) });
        const wanted = of(hashes[if (getter_older) 0 else 1]);
        if (getter_older) {
            const had = getter.table.?.get(getter.self, wanted);
            try testing.expect(had.table != null);
            try testing.expectEqual(had, getter.table.?.get(getter.self, wanted));
        } else {
            std.testing.log_level = .err;
            defer std.testing.log_level = .warn;
            try testing.expectEqual(null, getter.table.?.get(getter.self, wanted).table);
        }
        plugins.stop();
        plugins.idle();
    }
}

/// What a test plugin's `[Locates]` attribute is found by, made at run time.
const Finding = struct {
    a: std.mem.Allocator,
    api: W.Api,
    caller: W.Caller = .none,
    decl: []const u8 = "",
    param: []const u8 = "",
    name: []const u8 = "",

    drops: u32 = 0,

    /// False if it can't tell yet.
    ready: bool = true,

    /// What generated code gives Wraith for `setLocator`.
    var context: ?*anyopaque = null;

    var located: ?*const fn (?*anyopaque, [*:0]const u8, *const anyopaque, *usize) callconv(.c) usize = null;

    const Where = extern struct { name: skry.String };

    fn setLocator(c: ?*anyopaque, l: @TypeOf(located.?)) callconv(.c) void {
        context = c;
        located = l;
    }

    const Library = struct {
        pub fn find(_: Library, comptime T: type, name: [*:0]const u8) ?T {
            return if (std.mem.eql(u8, std.mem.span(name), "Example_Find_set_locator")) @ptrCast(&setLocator) else null;
        }
    };

    pub fn locate(f: *Finding, found: W.Located, where: *const anyopaque) skry.Opt(W.Found) {
        if (!f.ready) return .none;
        return .from(f.make(found, where) catch W.Found.of(.nowhere));
    }

    fn make(f: *Finding, found: W.Located, where: *const anyopaque) !W.Found {
        f.decl = try f.a.dupe(u8, found.decl.slice());
        f.param = try f.a.dupe(u8, found.params.slice()[0].type.slice());
        f.name = @as(*const Where, @ptrCast(@alignCast(where))).name.slice();
        const code = f.api.code();
        const params = [_]skry.String{.from("i32")};
        f.caller = try code.caller(.{ .params = .from(&params), .result = .from("i32"), .plugin = found.plugin });
        return .of(.{ .call = .{ .run = .owned(f, handle, dropped) } });
    }

    fn dropped(f: *Finding) void {
        f.drops += 1;
        f.caller.drop();
        f.caller = .none;
    }

    fn handle(f: *Finding, args: []const *anyopaque, result: *anyopaque) void {
        const given: []const *const anyopaque = @ptrCast(args);
        f.caller.call(@intFromPtr(&addOne), given, result);
    }

    fn addOne(n: i32) callconv(.c) i32 {
        return n + 1;
    }
};

fn takesMany(a: u8, b: f32, c: i64, d: f64, e: usize) callconv(if (@import("builtin").cpu.arch == .x86) .{ .x86_stdcall = .{} } else .c) f64 {
    return @as(f64, @floatFromInt(a)) + b * 10 + @as(f64, @floatFromInt(c)) * 100 + d * 1000 + @as(f64, @floatFromInt(e)) * 10000;
}

fn method(this: *const u32, n: i32) callconv(if (@import("builtin").cpu.arch == .x86) .{ .x86_thiscall = .{} } else .c) i32 {
    return @as(i32, @intCast(this.*)) - n;
}

test "any plugin calls native code by a signature it has at run time, in its convention" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    defer Tasks.letGo();
    errdefer h.show();
    try h.plugins.read(io, try h.fake("base", "example.base", fakes.c, ""), .{});
    try h.plugins.start();
    h.plugins.idle();
    const base = h.plugins.named("example.base").?.plugin.?;
    const code = W.Api.from(&base.lifetime.handed).code();

    const many = try code.caller(.{ .params = .from(&[_]skry.String{ .from("u8"), .from("f32"), .from("i64"), .from("f64"), .from("usize") }), .result = .from("f64"), .convention = .system });
    defer many.drop();
    var gave: f64 = 0;
    many.call(@intFromPtr(&takesMany), &.{ &@as(u8, 1), &@as(f32, 2), &@as(i64, 3), &@as(f64, 4), &@as(usize, 5) }, &gave);
    try testing.expectEqual(54321, gave);

    const on = try code.caller(.{ .params = .from(&[_]skry.String{ .from("usize"), .from("i32") }), .result = .from("i32"), .convention = .thiscall });
    defer on.drop();
    var left: i32 = 0;
    const object: u32 = 50;
    on.call(@intFromPtr(&method), &.{ &@intFromPtr(&object), &@as(i32, 8) }, &left);
    try testing.expectEqual(42, left);

    try testing.expectError(error.NotFound, code.caller(.{ .params = .from(&[_]skry.String{.from("Nothing")}) }));
}

test "a plugin finds its own Locates attribute for those using it, with native code made at run time" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    defer Tasks.letGo();
    errdefer h.show();
    const plugins = &h.plugins;
    try plugins.read(io, try h.fake("base", "example.base", fakes.c, ""), .{});
    try h.write("base", "find.skry", "namespace Example;\n[Locates, On(fn)] attribute Find { name: string }\n");
    try plugins.read(io, try h.fake("top", "example.top", fakes.zig, "{ id: \"example.base\" }"), .{});
    try h.write("top", "top.skry", "namespace example.top;\n[Example.Find(\"one\")] fn found(n: i32) i32;\n");
    try plugins.start();
    plugins.idle();
    const base = plugins.named("example.base").?.plugin.?;
    const top = plugins.named("example.top").?.plugin.?;
    top.lifetime.locating.see(Finding.Library{});

    var finding: Finding = .{ .a = h.arena.allocator(), .api = .from(&base.lifetime.handed) };
    const api: W.Api = .from(&top.lifetime.handed);
    const by: W.DeclFinder = .from(&finding);
    var slot: usize = 0;
    const where: Finding.Where = .{ .name = .from("one") };
    // Not found, and tried again once there's a locator
    try testing.expectEqual(0, Finding.located.?(Finding.context, "example.top.found", &where, &slot));
    try testing.expectEqual(1, slot);
    // Only the declaring plugin can use it
    try testing.expectEqual(null, api.plugins().locate("Example.Find", by).table);
    try testing.expectEqual(1, slot);
    const held = W.Api.from(&base.lifetime.handed).plugins().locate("Example.Find", by);
    try testing.expect(held.table != null);
    try testing.expectEqual(0, slot);

    // Asked each time until it's ready
    finding.ready = false;
    try testing.expectEqual(0, Finding.located.?(Finding.context, "example.top.found", &where, &slot));
    try testing.expectEqual(0, slot);
    finding.ready = true;

    const at = Finding.located.?(Finding.context, "example.top.found", &where, &slot);
    try testing.expect(at != 0);
    try testing.expectEqual(at, slot);
    try testing.expectEqualStrings("example.top.found", finding.decl);
    try testing.expectEqualStrings("i32", finding.param);
    try testing.expectEqualStrings("one", finding.name);
    try testing.expectEqual(42, @as(*const fn (i32) callconv(.c) i32, @ptrFromInt(at))(41));

    held.drop();
    try testing.expectEqual(0, slot);
    try testing.expectEqual(1, finding.drops);

    // Dropped when the code it was for unloads
    const again = W.Api.from(&base.lifetime.handed).plugins().locate("Example.Find", by);
    const other = Finding.located.?(Finding.context, "example.top.found", &where, &slot);
    try testing.expect(other != 0);
    // The same address for everyone
    try testing.expectEqual(other, top.lifetime.locating.addressNamed(top.lifetime.managed.checked.?, "example.top.found"));
    top.lifetime.locating.forget();
    try testing.expectEqual(0, slot);
    try testing.expectEqual(2, finding.drops);
    again.drop();
    plugins.stop();
    plugins.idle();
}

test "a plugin's own address list names places while it's on" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    try plugins.read(io, try h.folder("named", "example.named", "title: \"Named\"", null), .{});
    try h.write("named", "addresses.wraith", "{ \"entries\": [ { \"name\": \"Player\", \"location\": \"0x1230\" } ] }");
    try plugins.start();
    plugins.idle();
    const a = h.arena.allocator();
    const me: Game.Names.Owner = .{ .id = "example.other" };
    var why: Game.Names.Problem = .init(a);
    try testing.expectEqual(0x1230, try h.names.eval(&me, "Player", &.{}, &why));
    try testing.expect(plugins.set("example.named", false));
    plugins.idle();
    try testing.expectError(error.UnknownName, h.names.eval(&me, "Player", &.{}, &why));
}

test "a plugin's shaders have the libraries it sees, as Slang and by their files, and its own" {
    const readLibrary = @import("graphics/Shaders.zig").readLibrary;
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    defer skry_rt.letGo();
    errdefer h.show();
    const a = h.arena.allocator();
    const plugins = &h.plugins;
    try plugins.read(io, try h.folder("noise", "Acme.Noise", "title: \"Noise\"", null), .{});
    try h.write("noise", "noise.skry", "namespace Acme.Noise;\nstruct Vec { x: f32, y: f32 }\n[ConstantBuffer] struct Noise { at: Vec, size: f32, more: f32 }");
    try h.write("noise", "blur.slang", "// blur");
    try plugins.read(io, try h.folder("top", "Example.Top", "title: \"Top\", depends: { { id: \"acme.noise\" } }", null), .{});
    try h.write("top", "top.skry", "namespace Example.Top;\n[StructuredBuffer] struct Mine { of: Acme.Noise.Noise }");
    try h.write("top", "wrong.slang", "// wrong");
    try plugins.read(io, try h.folder("apart", "Example.Apart", "title: \"Apart\"", null), .{});
    try plugins.start();
    plugins.idle();
    try h.player.project.write("mine.skry", "[Shader] const most: u32 = 4;");
    try h.player.project.write("fx/glow.slang", "// glow");

    const has = struct {
        fn has(x: *Harness, id: []const u8, path: []const u8, text: []const u8) !void {
            const given = readLibrary(&x.plugins, x.runtime, io, x.arena.allocator(), id, path) catch |err| {
                std.debug.print("{s}: {s}\n", .{ path, rt.explanation(x.runtime, err) });
                return err;
            };
            errdefer std.debug.print("{s}\n", .{given});
            try testing.expect(std.mem.indexOf(u8, given, text) != null);
        }
    }.has;
    try has(&h, "example.top", "Acme/Noise.slang", "struct Noise");
    try has(&h, "example.top", "Acme/Noise/blur.slang", "// blur");
    try has(&h, "example.top", "Example/Top.slang", "import Acme.Noise;\n\nnamespace Example.Top");
    try has(&h, "example.top", "Example/Top/wrong.slang", "// wrong");
    try has(&h, "project", "Acme/Noise.slang", "struct Noise");
    try has(&h, "project", "project.slang", "most = 4u;");
    try has(&h, "project", "project/fx/glow.slang", "// glow");
    for ([_][2][]const u8{ .{ "example.top", "Acme/Noise/gone.slang" }, .{ "example.top", "Acme/Noise.slang-module" }, .{ "example.top", "Acme/Noise/../top/wrong.slang" }, .{ "example.top", "Wraith/gone.slang" }, .{ "example.apart", "Acme/Noise.slang" }, .{ "project", "project/gone.slang" } }) |gone|
        try testing.expectError(error.NotFound, readLibrary(plugins, h.runtime, io, a, gone[0], gone[1]));

    // Explains what can't be shared, only when asked for
    try h.write("noise", "noise.skry", "namespace Acme.Noise;\n[ConstantBuffer] struct Noise { at: u64 }");
    try testing.expectError(error.Failed, readLibrary(plugins, h.runtime, io, a, "example.top", "Acme/Noise.slang"));
    try testing.expectEqualStrings("Acme.Noise.Noise.at: a shader's number has to be 32 bits", rt.explanation(h.runtime, error.Failed));
    try has(&h, "example.apart", "Example/Apart.slang", "// Generated");

    try h.write("noise", "noise.skry", "namespace Acme.Noise;\nstruct Noise { at: Nope }");
    try testing.expectError(error.Failed, readLibrary(plugins, h.runtime, io, a, "example.top", "Example/Top.slang"));
    try testing.expect(std.mem.indexOf(u8, rt.explanation(h.runtime, error.Failed), "Nope") != null);
    plugins.stop();
    plugins.idle();
}
