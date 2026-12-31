//! A plugin, script-only or not: its library, its `PluginMain` and what it's given.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const Bridges = @import("Bridges.zig");
const Api = @import("shared_units");
const Game = @import("game/Game.zig");
const Display = @import("Display.zig");
const About = @import("About.zig");
const Environment = @import("Environment.zig");
const Assets = @import("assets/Assets.zig");
const GameFiles = @import("files/GameFiles.zig");
const entry = @import("entry.zig");
const Lifetime = @import("Lifetime.zig");
const Log = @import("shared_log");
const Link = @import("shared_link").Link;
const Tasks = @import("Tasks.zig");
const Things = @import("Things.zig");
const Declared = @import("settings/Declared.zig");
const Types = @import("types/Types.zig");
const SkryTypes = @import("types/SkryTypes.zig");
const Plugins = @import("Plugins.zig");
const Tree = @import("player/Tree.zig");
const AddressList = @import("player/AddressList.zig");
const PluginSettings = @import("settings/PluginSettings.zig");
const History = @import("history/History.zig");
const Making = @import("scene/Making.zig");
const Scene = @import("scene/Scene.zig");
const Store = @import("settings/Store.zig");
const PluginSkry = @import("PluginSkry.zig");
const Provided = @import("Provided.zig");
const HostPlugin = @import("HostPlugin.zig");
const ScriptSource = @import("ScriptSource.zig");

const Plugin = @This();

host: Host,
id: []const u8,
title: []const u8,

/// Where it's installed, if it is.
folder: ?[]const u8,

code: union(enum) {
    /// Not loaded yet, or only scripts.
    none,

    library: os.Library,
    dotnet: struct {
        assembly: W.DotnetAssembly,

        /// Whose code loaded it.
        runner: *Plugin,
    },
    script: struct {
        script: W.Script,
        source: *ScriptSource,

        /// Whose code runs it.
        runner: *Plugin,
    },
} = .none,

/// Whether its library unloads. Otherwise it stays loaded, stopped.
unloads: bool,

/// Everything its library made.
lifetime: Lifetime,

/// Its `PluginMain`, guarded.
plugin: W.PluginMain = .none,

/// Between it and Wraith, if it was built with an older API of the same level.
older: ?*entry.Older = null,

/// What it provides to plugins that depend on it.
provided: Provided.List,

/// Every dependency with code, direct or not. They keep running until this has unloaded.
depends: []const *Plugin = &.{},

/// What each of `depends` holds.
needs: []const *const Things = &.{},

/// skry_rt's, as it and its scripts are handed it, so their promises count as its own.
runtime: rt.Runtime,

/// What its code sees.
checked: ?*PluginSkry.Checked = null,

/// Its own, if its library can be read.
declared: ?*Types.Source = null,

/// What it runs scripts with, by language, under the lock.
runners: std.ArrayList(Runner) = .empty,

/// What it loads .NET plugins with, if it does, under the lock too.
dotnet_loader: W.DotnetLoader = .none,

runners_lock: os.sync.Mutex = .{},

/// Why it couldn't start, if it said.
why: []const u8 = "",

/// Something of one of its files is still running, so it has to stay.
is_stuck: bool = false,

pub const Error = os.Library.Error || skry_rt.Guards.Error || error{
    NotAPlugin,

    /// It was built with another API, which this Wraith can't run. `Options.problem` says why.
    OtherApi,

    /// The plugin for its language has no `ScriptRunner` or `DotnetLoader`.
    NoRunner,

    /// .NET couldn't load it. `Options.problem` says why.
    NotLoaded,

    /// A Skry library it sees can't be read. `Options.problem` says why.
    BadSkry,
};

const Runner = struct { language: []const u8, runner: W.ScriptRunner };

/// What every plugin in a game has.
pub const Host = struct {
    a: std.mem.Allocator,
    fibers: *Fibers,
    api: *const Api,

    /// Between units that differ.
    bridges: *Bridges,

    log: *Log,

    /// Names in its game.
    names: *Game.Names,

    /// The player's data for its game.
    player: *Game.Player,

    types: *Types,
    display: *Display,
    settings: *Store,
    scene: *Scene,
    history: *History,

    /// The plugins in its game, as seen by it.
    plugins: W.Plugins = .none,

    /// The same. Null in a test of one plugin.
    scripts: ?*Plugins = null,

    /// The usage API, as seen by it.
    usage: W.Usage = .none,

    /// Where it's running. Null in a test, which is nowhere.
    about: ?*About = null,

    /// What reports say of that. Null in a test.
    environment: ?*Environment = null,

    /// What files the game uses. Null in a test, which hooks nothing.
    game_files: ?*GameFiles = null,

    /// What its plugins say it asks for. Null in a test with none.
    assets: ?*Assets = null,

    /// Its daemon, once it's joined. Null in a test with none.
    daemon: ?*const Link.Daemon = null,

    /// Whose settings every plugin sees. Null in a test.
    host_plugin: ?*const HostPlugin = null,
};

pub const Options = struct {
    /// Its name in the log and in usage.
    id: []const u8,

    title: []const u8 = "",
    code: union(enum) { none, native: Native, dotnet: Dotnet, script: Script },

    /// Where it's installed, if it is.
    folder: ?[]const u8 = null,

    /// The `.skb` of each library its code was built with, as `entry.deps` in its folder.
    deps: ?[]const u8 = null,

    /// What its code sees, if it's more than Wraith's.
    checked: ?*PluginSkry.Checked = null,

    /// The dependencies with code, which keep running until this has unloaded.
    depends: []const *Plugin = &.{},

    /// Set to why it's `OtherApi`, `BadSkry` or `NotLoaded`, in this allocator.
    problem: ?struct { std.mem.Allocator, *[]const u8 } = null,

    pub const Native = struct {
        path: []const u8,

        /// From its `NativeCode`.
        unloads: bool = true,

        fibers: bool = true,
    };

    pub const Dotnet = struct {
        path: []const u8,
        if_none: W.IfNoDotnet = .start,

        /// Keeps running until this has unloaded.
        runner: *Plugin,
    };

    pub const Script = struct {
        /// In its folder.
        path: []const u8,

        language: []const u8,

        /// Keeps running until this has unloaded.
        runner: *Plugin,
    };
};

pub fn load(h: Host, o: Options) Error!*Plugin {
    const started = usage.timing.now();
    const a = h.a;
    const p = try a.create(Plugin);
    errdefer a.destroy(p);
    const id = try a.dupe(u8, o.id);
    errdefer a.free(id);
    const title = try a.dupe(u8, o.title);
    errdefer a.free(title);
    const folder = if (o.folder) |f| try a.dupe(u8, f) else null;
    errdefer if (folder) |f| a.free(f);
    const unloads, const on_fibers = switch (o.code) {
        .none => .{ true, true },
        .native => |n| .{ n.unloads, n.fibers },
        // The collector looks for objects only on threads' own stacks
        .dotnet => .{ true, false },
        .script => |x| .{ true, x.runner.lifetime.tasks.on_fibers },
    };
    const runtime: rt.Runtime = .from(try skry_rt.Runtime.create((try usage.heap.find(id, "promises")).allocator()));
    errdefer runtime.drop();
    p.* = .{
        .host = h,
        .id = id,
        .title = title,
        .folder = folder,
        .unloads = unloads,
        .runtime = runtime,
        .lifetime = undefined,
        .provided = .{ .a = a },
        .depends = try a.dupe(*Plugin, o.depends),
    };
    errdefer a.free(p.depends);
    const needs = try a.alloc(*const Things, p.depends.len);
    errdefer a.free(needs);
    for (needs, p.depends) |*to, d| to.* = &d.lifetime.things;
    p.needs = needs;
    errdefer p.provided.deinit();
    try p.lifetime.init(p, .{ .id = id, .on_fibers = on_fibers, .checked = o.checked, .of = id, .folder = folder });
    errdefer p.lifetime.deinit();
    if (o.checked) |x| {
        x.ref();
        p.checked = x;
    }
    errdefer if (p.checked) |x| x.unref();
    try p.nameAddresses();
    try p.seeSettings(o);
    try p.declareTypes(o);
    errdefer if (p.declared) |s| h.types.remove(s);
    switch (o.code) {
        .none => {},
        .native, .dotnet => {
            // Its library runs code while loading, so it gets a thread where it can block
            var opening: Opening = .{ .plugin = p, .options = &o };
            // .NET may wait as long as it takes for the game's, until it's cancelled
            if (o.code == .dotnet) h.fibers.runOnThread(&opening, Opening.run) else h.fibers.runBlocking(&opening, Opening.run);
            try opening.result;
        },
        .script => |x| try p.openScript(x, o),
    }
    p.timed("load", started);
    return p;
}

/// Adds the names from its own address list, like a project's.
fn nameAddresses(p: *Plugin) error{OutOfMemory}!void {
    const folder = p.folder orelse return;
    var arena: std.heap.ArenaAllocator = .init(p.host.a);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ folder, AddressList.path });
    const text = std.Io.Dir.cwd().readFileAlloc(p.host.fibers.io(), path, a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return,
        else => return p.host.log.print(.err, p.id, "can't read {s}: {t}", .{ path, err }),
    };
    const tree = Tree.parse(a, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else p.host.log.print(.err, p.id, "{s} isn't an address list", .{path});
    for (tree.rows.items) |r| if (Tree.nameOf(r)) |name| try p.host.names.put(&p.lifetime.game.owner, name, r.entry.location.slice());
}

/// Adds its settings, its dependencies' and Wraith's.
fn seeSettings(p: *Plugin, o: Options) Error!void {
    const a = p.host.a;
    var why: []const u8 = "";
    const problem_a, const said = o.problem orelse .{ a, &why };
    defer if (o.problem == null) a.free(why);
    const declared = if (p.checked == null) null else Declared.create(a, if (p.id.len > 0) p.id else "wraith", if (o.title.len > 0) o.title else p.id, p.checked.?, if (p.id.len > 0) null else "Wraith", problem_a, said) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadSkry;
    const wraiths = if (p.host.host_plugin) |h| h.plugin else null;
    const depends = a.alloc(*const PluginSettings, o.depends.len + @intFromBool(wraiths != null)) catch |err| {
        if (declared) |d| d.destroy();
        return err;
    };
    defer a.free(depends);
    for (depends[0..o.depends.len], o.depends) |*to, d| to.* = &d.lifetime.settings;
    if (wraiths) |w| depends[o.depends.len] = &w.lifetime.settings;
    try p.lifetime.settings.see(declared, depends);
}

/// Adds its types for everyone, if it has any.
fn declareTypes(p: *Plugin, o: Options) Error!void {
    const checked = p.checked orelse return;
    if (!checked.sources.hasOwn()) return;
    const h = p.host;
    var from: SkryTypes = try .ofPlugin(h.types.a, h.fibers, h.names, &p.lifetime.game.owner, checked, false);
    p.declared = h.types.add(p.id, if (o.title.len > 0) o.title else p.id, .plugin, .{ .skry = from }) catch |err| {
        from.deinit();
        // Another plugin offers one under its id
        return if (err == error.OutOfMemory) error.OutOfMemory else {};
    };
}

/// Runs its code with `x.runner`, which gives its `PluginMain`.
fn openScript(p: *Plugin, x: Options.Script, o: Options) Error!void {
    const h = p.host;
    const with = x.runner.runnerOf(x.language) orelse return error.NoRunner;
    const source: *ScriptSource = try .create(h.a, h.fibers.io(), p.runtime, &p.lifetime.locating, .{
        .main = x.path,
        .folder = p.folder,
        .checked = o.checked.?,
        .player = h.player,
        .plugin = p.id,
        .files = &h.scripts.?.files,
    });
    errdefer source.destroy();
    var opening: OpeningScript = .{ .plugin = p, .runner = with, .source = source };
    p.lifetime.tasks.runHere(&opening, OpeningScript.run);
    const script = opening.script orelse return error.NotAPlugin;
    errdefer p.lifetime.tasks.runHere(script, W.Script.drop);
    if (opening.main.table == null) return error.NotAPlugin;
    p.plugin = try p.lifetime.guards.wrap(W.PluginMain, "Wraith.PluginMain", opening.main);
    p.code = .{ .script = .{ .script = script, .source = source, .runner = x.runner } };
}

const OpeningScript = struct {
    plugin: *Plugin,
    runner: W.ScriptRunner,
    source: *ScriptSource,
    script: ?W.Script = null,
    main: W.PluginMain = .none,

    fn run(o: *OpeningScript) void {
        defer Tasks.letGo();
        const api: W.Api = .from(&o.plugin.lifetime.handed);
        const script = o.runner.load(.from(o.source), api);
        if (script.table == null) return;
        o.script = script;
        o.main = script.plugin(api);
    }
};

/// What it runs `language` with.
pub fn runnerOf(p: *Plugin, language: []const u8) ?W.ScriptRunner {
    p.runners_lock.lock();
    defer p.runners_lock.unlock();
    for (p.runners.items) |x| if (std.mem.eql(u8, x.language, language)) return x.runner;
    return null;
}

/// What it loads .NET plugins with. None if it doesn't.
fn dotnetLoader(p: *Plugin) W.DotnetLoader {
    p.runners_lock.lock();
    defer p.runners_lock.unlock();
    return p.dotnet_loader;
}

const Opening = struct {
    plugin: *Plugin,
    options: *const Options,
    result: Error!void = {},

    fn run(o: *Opening) void {
        o.result = o.open();
    }

    fn open(o: *Opening) Error!void {
        switch (o.options.code) {
            .native => |n| {
                const library = try os.Library.open(o.plugin.host.a, n.path);
                errdefer library.close();
                o.plugin.lifetime.game.setImage(library.base());
                errdefer o.plugin.lifetime.game.setImage(null);
                try o.enter(library);
                o.plugin.code = .{ .library = library };
            },
            .dotnet => |n| {
                const assembly: Assembly = .{ .assembly = try o.loadDotnet(n) };
                errdefer assembly.assembly.drop();
                try o.enter(assembly);
                o.plugin.code = .{ .dotnet = .{ .assembly = assembly.assembly, .runner = n.runner } };
            },
            .none, .script => unreachable,
        }
    }

    fn loadDotnet(o: *Opening, n: Options.Dotnet) Error!W.DotnetAssembly {
        const loader = n.runner.dotnetLoader();
        if (loader.table == null) return error.NoRunner;
        return loader.load(n.path, n.if_none) catch |err| {
            // Why is in the loader's heap
            defer Tasks.letGo();
            const why = rt.explanation(n.runner.runtime, err);
            try o.say(why);
            return error.NotLoaded;
        };
    }

    /// Why it can't be loaded, to who asked, or logged.
    fn say(o: *Opening, why: []const u8) error{OutOfMemory}!void {
        if (o.options.problem) |x| x[1].* = try x[0].dupe(u8, why) else o.plugin.host.log.write(.err, o.plugin.id, why);
    }

    /// `library`'s `Plugin`, from its export, with what its code looks up found by Wraith.
    fn enter(o: *Opening, library: anytype) Error!void {
        const p = o.plugin;
        errdefer p.lifetime.forgetLibrary();
        var why: []const u8 = "";
        defer p.host.a.free(why);
        const main = entry.find(p.host.a, p.host.fibers.io(), p.host.api, library, o.options.deps, &why) catch |err| {
            if (err == error.OtherApi) try o.say(why);
            return err;
        };
        p.older = main.older;
        errdefer if (p.older) |x| {
            x.destroy();
            p.older = null;
        };
        p.lifetime.locating.see(library);
        p.plugin = try p.lifetime.guards.wrap(W.PluginMain, "Wraith.PluginMain", main.plugin);
    }
};

/// A .NET plugin's assembly, like `os.Library` for a native one.
const Assembly = struct {
    assembly: W.DotnetAssembly,

    pub fn find(x: Assembly, comptime T: type, name: [*:0]const u8) ?T {
        const at = x.assembly.find(std.mem.span(name));
        return if (at == 0) null else @ptrFromInt(at);
    }
};

/// Ends its lifetime, then unloads its code. Anything a stuck call uses stays.
pub fn unload(p: *Plugin) void {
    const started = usage.timing.now();
    const h = p.host;
    h.fibers.runBlocking(&p.lifetime, Lifetime.close);
    if (!p.lifetime.wait() or p.is_stuck) {
        // What it runs on stays with it
        switch (p.code) {
            .dotnet => |x| x.runner.unloads = false,
            .script => |x| x.runner.unloads = false,
            else => {},
        }
        return p.host.log.write(.err, p.id, "a call is still in one of its hooks, so it stays loaded");
    }
    if (p.declared) |s| h.types.remove(s);
    // Its stand-ins are in its lifetime
    if (p.code == .script) {
        p.lifetime.tasks.runHere(p.code.script.script, W.Script.drop);
        Tasks.letGo();
        p.code.script.source.destroy();
    }
    for (p.runners.items) |x| h.a.free(x.language);
    p.runners.deinit(h.a);
    p.lifetime.deinit();
    p.provided.deinit();
    h.a.free(p.needs);
    h.a.free(p.depends);
    p.runtime.drop();
    if (p.checked) |x| x.unref();
    if (p.unloads) {
        switch (p.code) {
            .library => |l| h.fibers.runBlocking(l, os.Library.close),
            .dotnet => |x| x.assembly.drop(),
            else => {},
        }
        // Its code could still use it until now
        if (p.older) |x| x.destroy();
        // The rest of Wraith's is under no id too, and still there
        if (p.id.len > 0) sayLeft(h.log, p.id);
    }
    p.timed("unload", started);
    h.a.free(p.why);
    h.a.free(p.id);
    h.a.free(p.title);
    if (p.folder) |f| h.a.free(f);
    h.a.destroy(p);
}

/// Logs what the code under `id` never freed, after it's gone.
pub fn sayLeft(log: *Log, id: []const u8) void {
    var at = usage.heap.first();
    while (at) |r| : (at = r.next) {
        const left = r.live_bytes.load(.monotonic);
        if (left == 0 or !std.mem.eql(u8, r.owner, id)) continue;
        const heap = if (r.name.len == 0) "main" else r.name;
        log.print(.warn, id, "it leaked {d} bytes in {s}", .{ left, heap });
    }
}

fn timed(p: *Plugin, name: []const u8, started: u64) void {
    if (p.code == .none) return;
    const r = usage.timing.find(p.id, .plugin, name) catch return;
    r.end(started);
}

/// Starts it and waits. False if it failed, with the reason in `why`, or if this task was cancelled.
pub fn start(p: *Plugin) bool {
    if (p.code == .none) return true;
    const started = usage.timing.now();
    defer p.timed("start", started);
    var s: Starting = .{ .plugin = p };
    p.lifetime.tasks.runHere(&s, Starting.run);
    return s.ok;
}

const Starting = struct {
    plugin: *Plugin,
    ok: bool = false,

    fn run(s: *Starting) void {
        const p = s.plugin;
        defer Tasks.letGo();
        rt.await(p.host.fibers.io(), p.plugin.start(.from(&p.lifetime.handed))) catch |err| {
            if (rt.isFailure(err)) return;
            p.why = p.host.a.dupe(u8, rt.explanation(p.runtime, err)) catch "";
            return;
        };
        s.ok = true;
    }
};

/// Undoes all that was done to the scene if any of that was to its, while its code can still give the game its values back.
pub fn clearScene(p: *Plugin) error{OutOfMemory}!void {
    if (!try Making.clearOf(p.host.scene, p.host.history, &p.lifetime.things)) return;
    p.host.log.write(.debug, p.id, "what was done to the scene is undone, as it stops");
    // Not for a game that has no frames now, like one that's paused in the background
    _ = p.lifetime.tasks.timeout(.init(&p.lifetime, untilRound), 1000);
}

/// Waits till a whole round of the game's has been.
fn untilRound(l: *Lifetime) void {
    const update = l.things.display.graphics.phases.phaseOf(W.Update);
    for (0..2) |_| l.tasks.withinPhase(update, .after, .init(l, passed)) catch return;
}

fn passed(_: *Lifetime) void {}

/// Stops it and waits until it has, before it unloads.
pub fn stop(p: *Plugin) void {
    if (p.code == .none) return;
    const started = usage.timing.now();
    defer p.timed("stop", started);
    p.lifetime.tasks.runHere(p, stopped);
}

fn stopped(p: *Plugin) void {
    defer Tasks.letGo();
    rt.await(p.host.fibers.io(), p.plugin.stop()) catch {};
}

pub fn setRunner(p: *Plugin, l: *Lifetime, language: []const u8, runner: W.ScriptRunner) !void {
    const guarded = try l.guards.wrap(W.ScriptRunner, "Wraith.ScriptRunner", runner);
    const copy = try p.host.a.dupe(u8, language);
    errdefer p.host.a.free(copy);
    p.runners_lock.lock();
    defer p.runners_lock.unlock();
    for (p.runners.items) |*x| if (std.mem.eql(u8, x.language, language)) {
        x.runner = guarded;
        return p.host.a.free(copy);
    };
    try p.runners.append(p.host.a, .{ .language = copy, .runner = guarded });
}

const tests = struct {
    const drawing = @import("graphics/tests.zig");

    /// What a plugin's loaded with in a test.
    const Harness = struct {
        fibers: Fibers = undefined,
        api: Api = undefined,
        log: Log = .init(std.testing.allocator),
        bridges: Bridges = .{ .a = std.testing.allocator },
        names: Game.Names = undefined,
        player: Game.Player = undefined,
        types: Types = undefined,
        display: Display = undefined,
        settings: Store = undefined,
        scene: Scene = undefined,
        history: History = undefined,

        fn init(h: *Harness) !void {
            h.* = .{};
            h.api = try .init(std.testing.allocator);
            errdefer h.api.deinit();
            try h.names.init(std.testing.allocator);
            errdefer h.names.deinit();
            try h.fibers.init(std.testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
            try h.types.init(std.testing.allocator, &h.fibers, &h.names, &h.api);
            h.player.init(std.testing.allocator, &h.fibers, &h.log, &h.names);
            h.display.init(.of(std.testing.allocator), &h.fibers);
            h.settings = .{ .a = std.testing.allocator, .chosen = &h.player.chosen, .log = &h.log, .input = &h.display.input };
            h.history = .{ .a = std.testing.allocator, .log = &h.log };
            try h.scene.init(std.testing.allocator, &h.log, &h.bridges, &h.api.unit, h.api.variant);
            try h.display.graphics.declare(&h.api.unit, h.api.variant, &h.bridges);
        }

        fn deinit(h: *Harness) void {
            h.settings.deinit();
            h.history.deinit();
            h.scene.deinit();
            _ = h.display.deinit(null);
            h.types.deinit();
            h.player.deinit();
            h.fibers.deinit();
            h.names.deinit();
            h.log.deinit();
            h.bridges.deinit();
            h.api.deinit();
        }

        fn host(h: *Harness) Host {
            return .{ .a = std.testing.allocator, .fibers = &h.fibers, .api = &h.api, .log = &h.log, .bridges = &h.bridges, .names = &h.names, .player = &h.player, .types = &h.types, .display = &h.display, .settings = &h.settings, .scene = &h.scene, .history = &h.history };
        }

        fn said(h: *Harness, i: usize) []const u8 {
            return if (h.log.at(i)) |e| e.message else "nothing";
        }
    };

    test "the same plugin in each language starts, works on a task, finds what's at a location, draws, logs and stops, through its guards" {
        const fakes = @import("test_plugins");
        const lost = "can't find Example.nowhere: can't find nowhere.dll";
        for ([_]struct { []const u8, []const u8 }{ .{ "zig", fakes.zig }, .{ "c", fakes.c }, .{ "cpp", fakes.cpp }, .{ "rust", fakes.rust }, .{ "cs", fakes.cs } }) |each| {
            const language, const path = each;
            // Built only where its tools are
            if (path.len == 0) {
                std.debug.print("no {s} plugin here\n", .{language});
                continue;
            }
            errdefer std.debug.print("in {s}\n", .{language});
            var h: Harness = undefined;
            try h.init();
            defer h.deinit();
            errdefer {
                var entries = h.log.entries.iterator();
                while (entries.next()) |e| std.debug.print("{s}: {s}\n", .{ e.scope, e.message });
            }
            const id = try std.fmt.allocPrint(std.testing.allocator, "language.{s}", .{language});
            defer std.testing.allocator.free(id);
            // NativeAOT's neither unload nor run on fibers
            const native = !std.mem.eql(u8, language, "cs");
            var why: []const u8 = "";
            var all: PluginSkry = .{ .id = id, .api = &h.api, .bridges = &h.bridges, .targets = null };
            defer all.deinit();
            const folders: []const PluginSkry.Folder = &.{.{ .id = "", .name = "Example", .path = "tests/plugins/skry" }};
            const sources = try all.read(h.fibers.io(), folders, null, std.testing.allocator, &why);
            defer sources.unref();
            const checked = try sources.check(null);
            defer checked.unref();
            var t: Life = .{ .host = h.host(), .options = .{ .id = id, .code = .{ .native = .{ .path = path, .unloads = native, .fibers = native } }, .folder = folders[0].path, .deps = std.fs.path.dirname(fakes.wraith_skb).?, .checked = checked } };
            // As a game runs them, and from a thread
            var group: Fibers.Group = .{};
            try group.start(&h.fibers, &t, Life.run);
            group.wait(&h.fibers);
            try t.result;
            t.run();
            try t.result;
            const life = [_][]const u8{ "started", lost, "worked" } ++ drawing.drawn_lines ++ [_][]const u8{"stopped"};
            const lines = life ++ life;
            for (lines, 0..) |line, i| try std.testing.expectEqualStrings(line, h.said(i));
            try std.testing.expectEqual(lines.len, h.log.entries.len);
            try std.testing.expectEqual(0, h.names.all.count());
            try std.testing.expectEqualStrings(id, h.log.at(0).?.scope);
            // Each made its work's memory and timed it
            const heap = try usage.heap.find(id, "work");
            try std.testing.expectEqual(2, heap.allocs.load(.monotonic));
            try std.testing.expectEqual(0, heap.live_bytes.load(.monotonic));
            try std.testing.expectEqual(2, (try usage.timing.find(id, .scope, "work")).get().calls);
            try std.testing.expect((try usage.timing.find(id, .task, "")).get().calls >= 2);
            for ([_][]const u8{ "load", "start", "stop", "unload" }) |name| try std.testing.expectEqual(2, (try usage.timing.find(id, .plugin, name)).get().calls);
        }
    }

    /// One plugin's, from load to unload.
    const Life = struct {
        host: Host,
        options: Options,
        result: anyerror!void = {},

        fn run(l: *Life) void {
            l.result = l.live();
        }

        fn live(l: *Life) !void {
            const p = try load(l.host, l.options);
            defer p.unload();
            try std.testing.expect(p.older == null);
            try std.testing.expect(p.start());
            // Its promise came back guarded too
            const guards = p.lifetime.guards.guards.items.len;
            try std.testing.expect(guards >= 2);
            drawing.drawFrames(&l.host.display.graphics);
            try drawing.drawTillHopped(&l.host.display.graphics, l.host.log, l.options.id);
            p.stop();
            try std.testing.expectEqual(guards + 1, p.lifetime.guards.guards.items.len);
        }
    };

    test "a closed plugin's calls are refused" {
        const fakes = @import("test_plugins");
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        const p = try load(h.host(), .{ .id = "example.fake", .code = .{ .native = .{ .path = fakes.zig } }, .deps = std.fs.path.dirname(fakes.wraith_skb).? });
        defer p.unload();
        skry_rt.close(&p.lifetime.owner);
        try std.testing.expect(!p.start());
        try std.testing.expectEqual(0, h.log.entries.len);
    }

    test "a plugin that can't unload stays loaded, stopped" {
        const fakes = @import("test_plugins");
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        const p = try load(h.host(), .{ .id = "example.fake", .code = .{ .native = .{ .path = fakes.c, .unloads = false } }, .deps = std.fs.path.dirname(fakes.wraith_skb).? });
        p.unload();
        const left = (try os.Library.loaded(std.testing.allocator, fakes.c)).?;
        left.close();
        try std.testing.expectEqual(null, try os.Library.loaded(std.testing.allocator, fakes.c));
    }
};

test {
    _ = tests;
}
