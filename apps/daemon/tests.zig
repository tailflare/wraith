//! The daemon over its pipe: a client as the CLI is, and one as a game's runtime is.

const std = @import("std");
const os = @import("lib_os");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const core = @import("shared_core");
const link = @import("shared_link");
const commands = @import("shared_commands");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const Daemon = @import("Daemon.zig");
const Settings = @import("Settings.zig");
const installing = @import("shared_install");
const plugins = @import("shared_plugins");
const boot = @import("boot.zig");
const test_boot = @import("test_boot");
const devices = @import("lib_devices");

const W = wraith.Wraith;
const L = link.Link;
const C = commands.Commands;
const skry = wraith.skry;
const Skry = wraith.Skry;
const testing = std.testing;

fn testName(buf: []u8, comptime what: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "daemon-test-{d}-" ++ what, .{std.os.windows.GetCurrentProcessId()}) catch unreachable;
}

/// A daemon with its own pipe, home and bin, on its own thread.
const Running = struct {
    tmp: testing.TmpDir,
    home: [:0]u8,
    daemon: *Daemon,
    thread: ?std.Thread = null,
    buf: [64]u8 = undefined,
    log_level: std.log.Level,

    /// A catalog that isn't there, unless a test gives one.
    no_catalog: []u8 = &.{},

    fn start(r: *Running, comptime what: []const u8, options: struct { idle_ms: u32 = 30_000, tick_ms: u32 = 1000, run: bool = true, bin: ?[]const u8 = null, install: ?installing.Install = null, source: installing.releases.Source = .{}, catalog: ?@import("shared_catalog").Source = null }) !void {
        // It warns of what the tests have go wrong
        r.log_level = testing.log_level;
        testing.log_level = .err;
        errdefer testing.log_level = r.log_level;
        r.tmp = testing.tmpDir(.{});
        errdefer r.tmp.cleanup();
        r.home = try r.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(r.home);
        r.no_catalog = try std.fs.path.join(testing.allocator, &.{ r.home, "no-catalog" });
        errdefer testing.allocator.free(r.no_catalog);
        r.daemon = try .create(testing.allocator, .{ .name = testName(&r.buf, what), .roots = .in(r.home), .bin = options.bin orelse r.home, .idle_ms = options.idle_ms, .tick_ms = options.tick_ms, .install = options.install, .source = options.source, .catalog = options.catalog orelse .{ .url = r.no_catalog }, .stores = false });
        r.thread = if (options.run) try std.Thread.spawn(.{}, Daemon.run, .{r.daemon}) else null;
    }

    fn finish(r: *Running) void {
        r.daemon.stop();
        if (r.thread) |t| t.join();
        r.daemon.destroy();
        testing.log_level = r.log_level;
        testing.allocator.free(r.no_catalog);
        testing.allocator.free(r.home);
        r.tmp.cleanup();
    }

    fn name(r: *const Running) []const u8 {
        return r.daemon.options.name;
    }

    fn write(r: *Running, folder: []const u8, file_name: []const u8, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(testing.allocator, fmt, args);
        defer testing.allocator.free(text);
        const file = try std.fs.path.join(testing.allocator, &.{ folder, file_name });
        defer testing.allocator.free(file);
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = text });
    }

    /// A folder in its home holding a plugin `id`.
    fn plugin(r: *Running, folder: []const u8, id: []const u8) ![]u8 {
        try r.tmp.dir.createDirPath(testing.io, folder);
        try r.write(folder, "plugin.skry", "namespace {s};\nconst plugin: Wraith.Plugin = {{ title: \"T\", version: \"1.0.0\" }};", .{id});
        return std.fs.path.join(testing.allocator, &.{ r.home, folder });
    }
};

/// A connection to a daemon, with its own runtime.
const Client = struct {
    threaded: std.Io.Threaded,
    runtime: rt.Runtime,
    unit: core.Unit,
    line: *core.Line,

    fn connect(c: *Client, pipe: []const u8, unit: core.Unit) !void {
        c.threaded = .init(testing.allocator, .{});
        c.unit = unit;
        c.runtime = .from(try skry_rt.Runtime.create(testing.allocator));
        const conn = try os.pipe.connect(testing.allocator, pipe, 1000);
        c.line = try core.Line.create(testing.allocator, c.threaded.io(), c.runtime, conn, &c.unit);
    }

    fn close(c: *Client) void {
        c.line.destroy();
        c.runtime.drop();
        c.unit.deinit();
        c.threaded.deinit();
        skry_rt.letGo();
    }

    fn io(c: *Client) std.Io {
        return c.threaded.io();
    }

    fn client(c: *Client, comptime T: type, name: []const u8) !T {
        const pair = try c.line.peer.client(c.unit.decl(name));
        return .{ .self = @ptrFromInt(@as(usize, @intCast(pair.self))), .table = @ptrFromInt(@as(usize, @intCast(pair.table))) };
    }

    fn serve(c: *Client, name: []const u8, x: anytype) !void {
        try c.line.peer.serve(c.unit.decl(name), .{ .self = @intFromPtr(x.self), .table = @intFromPtr(x.table) });
    }
};

/// A game's plugins, as its runtime serves them.
const FakePlugins = struct {
    runtime: rt.Runtime,
    set_id: [32]u8 = undefined,
    set_len: atomic.Value(usize) = .init(0),

    pub fn list(f: *FakePlugins) Skry.Promise(skry.Slice(W.PluginInfo)) {
        const infos = struct {
            var all = [_]W.PluginInfo{.{ .id = .from("example.one"), .title = .from("One"), .version = .from("1.0.0"), .folder = .from("C:\\example\\one"), .source = .dev, .state = .running }};
        };
        return rt.settled(f.runtime, Skry.Promise(skry.Slice(W.PluginInfo)), .from(&infos.all)) catch .none;
    }

    pub fn set(f: *FakePlugins, id: skry.String, on: bool) Skry.Promise(W.PluginError) {
        _ = on;
        if (!std.mem.eql(u8, id.slice(), "example.one")) return rt.settled(f.runtime, Skry.Promise(W.PluginError), .NotFound) catch .none;
        @memcpy(f.set_id[0..id.len], id.slice());
        f.set_len.store(id.len, .release);
        return rt.settled(f.runtime, Skry.Promise(W.PluginError), @fromBackingInt(@intCast(0))) catch .none;
    }

    pub fn reload(f: *FakePlugins, _: skry.String) Skry.Promise(W.PluginError) {
        return rt.settled(f.runtime, Skry.Promise(W.PluginError), @fromBackingInt(@intCast(0))) catch .none;
    }
};

/// Waits until `x` is `want`.
fn waitFor(x: *const os.atomic.Value(u32), want: u32) !void {
    for (0..500) |_| {
        if (x.load(.acquire) == want) return;
        os.thread.sleepMs(10);
    }
    return error.NotHeard;
}

test "one daemon per pipe" {
    var r: Running = undefined;
    try r.start("one", .{ .run = false });
    defer r.finish();
    try testing.expectError(error.Taken, Daemon.create(testing.allocator, .{ .name = r.name(), .roots = .in(r.home), .bin = r.home }));
}

test "it stays while a client's connected, and exits once idle" {
    var r: Running = undefined;
    try r.start("idle", .{ .idle_ms = 40, .tick_ms = 10, .run = false });
    defer r.finish();
    var done: atomic.Value(bool) = .init(false);
    r.thread = try std.Thread.spawn(.{}, struct {
        fn go(daemon: *Daemon, d: *atomic.Value(bool)) void {
            daemon.run();
            d.store(true, .release);
        }
    }.go, .{ r.daemon, &done });

    var client = try os.pipe.connect(testing.allocator, r.name(), 1000);
    var connected = true;
    defer if (connected) client.deinit();
    os.thread.sleepMs(150);
    try testing.expect(!done.load(.acquire));
    client.deinit();
    connected = false;
    for (0..200) |_| {
        if (done.load(.acquire)) break;
        os.thread.sleepMs(10);
    }
    try testing.expect(done.load(.acquire));
}

test "stopping wakes it" {
    var r: Running = undefined;
    try r.start("stop", .{});
    r.finish();
}

test "a stop tells launchers to quit, and answers once they've gone" {
    var r: Running = undefined;
    try r.start("stopping", .{});
    defer r.finish();
    var launcher: Client = undefined;
    try launcher.connect(r.name(), try commands.unit(testing.allocator));
    var open = true;
    defer if (open) launcher.close();
    const told = (try launcher.client(C.Daemon, "Wraith.Commands.Daemon")).stopping();
    try launcher.line.start();

    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();
    os.thread.sleepMs(50);
    try testing.expect(!told.settled());

    const stopped = daemon.stop();
    try testing.expectEqual(.stopped, try rt.await(launcher.io(), told));
    os.thread.sleepMs(100);
    try testing.expect(!stopped.settled());
    launcher.close();
    open = false;
    try rt.await(cli.io(), stopped);
}

test "an update's installed, told to who watches, and the daemon ends for the next one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const site: installing.FakeSite = .init(a, io, top);
    const source = try site.source();
    const install: installing.Install = .{ .dir = try std.fs.path.join(a, &.{ top, "install" }) };
    var why: installing.Why = .{ .a = a };
    try site.publish("1.0.0");
    try install.add(a, io, source, try installing.releases.release(a, io, source, "1.0.0", &why), .{}, &why);
    try install.use(a, io, "1.0.0", &why);

    var r: Running = undefined;
    try r.start("update", .{ .install = install, .source = source });
    defer r.finish();
    var launcher: Client = undefined;
    try launcher.connect(r.name(), try commands.unit(testing.allocator));
    defer launcher.close();
    const daemon = try launcher.client(C.Daemon, "Wraith.Commands.Daemon");
    try launcher.line.start();
    // Nothing newer, told of as it's looked
    const seen = (try rt.await(launcher.io(), daemon.changes(0))).change;
    try (try rt.await(launcher.io(), daemon.checkUpdates())).check();
    try testing.expect((try rt.await(launcher.io(), daemon.changes(seen))).updates);
    const first = try rt.await(launcher.io(), daemon.updates());
    try testing.expectEqualStrings("1.0.0", first.version.slice());
    try testing.expect(first.canUpdate and first.newest.optional() == null);
    try testing.expectError(error.Failed, (try rt.await(launcher.io(), daemon.updateWraith())).check());
    try testing.expectEqualStrings("Wraith 1.0.0 is the newest", rt.explanation(launcher.runtime, error.Failed));

    try site.publish("1.1.0");
    try (try rt.await(launcher.io(), daemon.checkUpdates())).check();
    const offered = try rt.await(launcher.io(), daemon.updates());
    try testing.expectEqualStrings("1.1.0", offered.newest.slice());
    try testing.expectEqual(.idle, offered.step);
    const ending = daemon.stopping();
    try (try rt.await(launcher.io(), daemon.updateWraith())).check();
    try testing.expectEqual(.updating, try rt.await(launcher.io(), ending));
    try testing.expectEqualStrings("1.1.0", (try install.version(a, io)).?);
    r.thread.?.join();
    r.thread = null;
}

test "a newer one's installed by itself as the daemon starts, with no game in Wraith" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const site: installing.FakeSite = .init(a, io, top);
    const source = try site.source();
    const install: installing.Install = .{ .dir = try std.fs.path.join(a, &.{ top, "install" }) };
    var why: installing.Why = .{ .a = a };
    try site.publish("1.0.0");
    try install.add(a, io, source, try installing.releases.release(a, io, source, "1.0.0", &why), .{}, &why);
    try install.use(a, io, "1.0.0", &why);
    try site.publish("1.1.0");

    var r: Running = undefined;
    try r.start("by-itself", .{ .install = install, .source = source });
    defer r.finish();
    r.thread.?.join();
    r.thread = null;
    try testing.expectEqualStrings("1.1.0", (try install.version(a, io)).?);
}

test "dev folders" {
    var r: Running = undefined;
    try r.start("dev", .{});
    defer r.finish();
    const folder = try r.plugin("mine", "example.mine");
    defer testing.allocator.free(folder);

    var c: Client = undefined;
    try c.connect(r.name(), try commands.unit(testing.allocator));
    defer c.close();
    const daemon = try c.client(C.Daemon, "Wraith.Commands.Daemon");
    try c.line.start();

    try testing.expectError(error.NotFound, (try rt.await(c.io(), daemon.devAdd(.from("not\\full")))).get());
    try testing.expectEqualStrings("not\\full isn't the full path of a folder", rt.explanation(c.runtime, error.NotFound));
    const added = try (try rt.await(c.io(), daemon.devAdd(.from(folder)))).get();
    try testing.expectEqual(1, added.len);
    try testing.expectEqualStrings("example.mine", added.slice()[0].plugins.slice()[0].id.slice());
    try testing.expectEqual(1, (try rt.await(c.io(), daemon.machine())).dev.len);
    try testing.expectEqual(0, (try (try rt.await(c.io(), daemon.devRemove(.from(folder)))).get()).len);
}

test "plugins installed from the catalog, listed, updated and uninstalled" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const pair = installing.keys.generate(io);
    var why: []const u8 = "";
    const api = try core.Unit.init(a);
    const files = [_]@import("lib_files").File{
        .{ .path = "plugin.skry", .data = "namespace Tools;\nconst plugin: Wraith.Plugin = { title: \"Tools\", version: \"1.0\" };" },
    };
    const bytes = try plugins.Package.pack(a, &api, &files, &.{}, &why);
    try tmp.dir.writeFile(io, .{ .sub_path = "tools-1.0.wrp", .data = bytes });
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sha, .{});
    const index = try std.fmt.allocPrint(a, "{{\"plugins\":[{{\"id\":\"tools\",\"essential\":false,\"releases\":[{{\"manifest\":{s},\"file\":{f},\"size\":{d},\"sha256\":\"{s}\",\"date\":\"2026-12-18T00:00:00Z\"}}]}}],\"disabled\":[],\"pulled\":[]}}", .{ try plugins.Package.describe(a, &api, &files, null, &why), std.json.fmt(try std.fs.path.join(a, &.{ top, "tools-1.0.wrp" }), .{}), bytes.len, &std.fmt.bytesToHex(sha, .lower) });
    for ([_][2][]const u8{ .{ "plugins.json", index }, .{ "games.json", "{}" } }) |f| {
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.sig", .{f[0]}), .data = &try installing.keys.sign(f[1], &pair.secret) });
    }

    // One that comes with Wraith
    try tmp.dir.createDirPath(io, "bin/plugins/shell");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/plugins/shell/plugin.skry", .data = "namespace Wraith.Shell;\nconst plugin: Wraith.Plugin = { title: \"Shell\", version: \"1.0.0\" };" });

    var r: Running = undefined;
    // Not its home, where plugins are installed
    try r.start("catalog", .{ .catalog = .{ .url = top, .key = &pair.public }, .bin = try std.fs.path.join(a, &.{ top, "bin" }) });
    defer r.finish();
    var c: Client = undefined;
    try c.connect(r.name(), try commands.unit(testing.allocator));
    defer c.close();
    const daemon = try c.client(C.Daemon, "Wraith.Commands.Daemon");
    try c.line.start();

    // One put there by hand
    const mine = try r.plugin("plugins\\mine", "example.mine");
    defer testing.allocator.free(mine);

    const listed = try (try rt.await(c.io(), daemon.available(.from(null)))).get();
    try testing.expectEqual(3, listed.len);
    try testing.expectEqual(null, listed.slice()[0].installed.optional());
    try testing.expect(std.mem.endsWith(u8, listed.slice()[0].page.optional().?, "/plugins/tools"));
    try testing.expectEqual(0, listed.slice()[0].manifest.files.len);
    try testing.expectEqualStrings("example.mine", listed.slice()[1].id.slice());
    try testing.expectEqualStrings("example.mine", listed.slice()[1].manifest.id.slice());
    try testing.expect(listed.slice()[1].byHand and !listed.slice()[1].builtin);
    try testing.expectEqualStrings("wraith.shell", listed.slice()[2].id.slice());
    try testing.expect(listed.slice()[2].builtin and !listed.slice()[2].byHand);
    const added = try (try rt.await(c.io(), daemon.installPlugin(.from("tools"), .from(null)))).get();
    try testing.expectEqual(1, added.len);
    try testing.expectEqualStrings("1.0", added.slice()[0].version.optional().?);
    try testing.expectEqualStrings("1.0", (try (try rt.await(c.io(), daemon.available(.from(null)))).get()).slice()[0].installed.optional().?);
    try testing.expectEqual(0, (try (try rt.await(c.io(), daemon.updatePlugins(.from(null)))).get()).len);
    try testing.expectError(error.Failed, (try rt.await(c.io(), daemon.installPlugin(.from("missing"), .from(null)))).get());
    try testing.expectEqualStrings("missing isn't in the catalog", rt.explanation(c.runtime, error.Failed));
    try testing.expectEqual(1, (try (try rt.await(c.io(), daemon.uninstallPlugin(.from("tools")))).get()).len);
    try testing.expectError(error.Failed, (try rt.await(c.io(), daemon.uninstallPlugin(.from("tools")))).get());
}

/// A game's runtime, as it hears of the theme.
const FakeRuntime = struct {
    runtime: rt.Runtime,
    theme: os.atomic.Value(W.Theme) = .init(.neon),
    entries: [1]W.LogEntry = .{.{ .level = .warn, .at = 5, .scope = .from("example.one"), .message = .from("hello") }},

    /// How many plugins it was given last, once it's given new ones.
    plugins: os.atomic.Value(u32) = .init(0),

    /// How many of the last were dev builds in place of other copies.
    replaced: os.atomic.Value(u32) = .init(0),

    /// How many it's been told to start again, in every list.
    restarted: os.atomic.Value(u32) = .init(0),

    pub fn setTheme(f: *FakeRuntime, theme: W.Theme) Skry.Done {
        f.theme.store(theme, .release);
        return rt.settled(f.runtime, Skry.Done, {}) catch .none;
    }

    pub fn readLog(f: *FakeRuntime, from: u64) Skry.Promise(W.LogPage) {
        return rt.settled(f.runtime, Skry.Promise(W.LogPage), .{ .entries = .from(f.entries[@intCast(@min(from, 1))..]), .next = 1 }) catch .none;
    }

    pub fn readShader(_: *FakeRuntime, _: skry.String, _: skry.String) Skry.Promise(skry.Result(W.FilesError, skry.ConstSlice(u8))) {
        return .none;
    }

    pub fn setPlugins(f: *FakeRuntime, found: skry.Slice(L.Found)) Skry.Done {
        var replaced: u32 = 0;
        for (found.slice()) |x| {
            replaced += @intFromBool(x.replaces.get() != null);
            if (x.restart) _ = f.restarted.fetchAdd(1, .acq_rel);
        }
        f.replaced.store(replaced, .release);
        f.plugins.store(@intCast(found.len), .release);
        return rt.settled(f.runtime, Skry.Done, {}) catch .none;
    }
};

/// What a game uses, as its runtime would say.
const FakeUsage = struct {
    runtime: rt.Runtime,
    reset: os.atomic.Value(bool) = .init(false),
    heaps: [1]W.HeapUsage = .{.{ .owner = .from("example.one"), .name = .empty, .liveBytes = 64, .peakBytes = 64, .liveAllocs = 1, .allocs = 1 }},

    pub fn figures(f: *FakeUsage) Skry.Promise(W.UsageFigures) {
        return rt.settled(f.runtime, Skry.Promise(W.UsageFigures), .{ .heaps = .from(&f.heaps), .timings = .empty, .process = .{ .workingSet = 0, .peakWorkingSet = 0, .privateBytes = 0 } }) catch .none;
    }

    pub fn resetTimings(f: *FakeUsage) Skry.Done {
        f.reset.store(true, .release);
        return rt.settled(f.runtime, Skry.Done, {}) catch .none;
    }

    pub fn timeCalls(f: *FakeUsage, _: bool) Skry.Done {
        return rt.settled(f.runtime, Skry.Done, {}) catch .none;
    }

    pub fn trace(f: *FakeUsage, _: skry.ConstSlice(W.HeapName)) Skry.Done {
        return rt.settled(f.runtime, Skry.Done, {}) catch .none;
    }

    pub fn traces(f: *FakeUsage) Skry.Promise(skry.Slice(W.HeapTrace)) {
        return rt.settled(f.runtime, Skry.Promise(skry.Slice(W.HeapTrace)), .empty) catch .none;
    }

    pub fn describe(f: *FakeUsage, _: skry.ConstSlice(usize)) Skry.Promise(skry.Slice(skry.String)) {
        return rt.settled(f.runtime, Skry.Promise(skry.Slice(skry.String)), .empty) catch .none;
    }
};

test "a game's runtime joins, and its plugins are controlled through the daemon" {
    var r: Running = undefined;
    try r.start("join", .{});
    defer r.finish();
    const mine = try r.plugin("dev\\mine", "example.mine");
    defer testing.allocator.free(mine);
    const builtin = try r.plugin("plugins\\shell", "wraith.shell");
    defer testing.allocator.free(builtin);
    try r.daemon.settings.addDev(mine);
    try r.daemon.settings.setOff("example-game", "example.mine", true);

    // The game's runtime
    var game: Client = undefined;
    try game.connect(r.name(), try link.unit(testing.allocator));
    defer game.close();
    var fake: FakePlugins = .{ .runtime = game.runtime };
    try game.serve("Wraith.PluginControl", W.PluginControl.from(&fake));
    var used: FakeUsage = .{ .runtime = game.runtime };
    var fake_runtime: FakeRuntime = .{ .runtime = game.runtime };
    try game.serve("Wraith.Link.Runtime", L.Runtime.from(&fake_runtime));
    try game.serve("Wraith.Usage", W.Usage.from(&used));
    const joined = try game.client(L.Daemon, "Wraith.Link.Daemon");
    try game.line.start();
    const session: L.Session = .{ .pid = 1234, .exe = .from("C:\\example\\game.exe"), .arch = .x64, .version = .from("0.0.0"), .install = .{ .id = .from("example-game") } };
    const told = try rt.await(game.io(), joined.join(session));
    try testing.expect(!told.console);
    try testing.expectEqual(.neon, told.theme);
    const found = told.plugins;
    try testing.expectEqual(2, found.len);
    try testing.expectEqual(.dev, found.slice()[0].source);
    try testing.expect(found.slice()[0].off);
    try testing.expectEqual(.builtin, found.slice()[1].source);
    try testing.expect(!found.slice()[1].off);

    // What it looks like while its proxy starts it with the console
    try r.daemon.proxied_consoles.append(testing.allocator, "c:\\Example\\game.exe");
    try testing.expect((try rt.await(game.io(), joined.join(session))).console);

    // Turned on in the game and saved
    try rt.await(game.io(), joined.setPlugin(.from("example.mine"), true));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(0, (try r.daemon.settings.offIn(arena.allocator(), "example-game")).len);

    // The CLI
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();
    const sessions = try rt.await(cli.io(), daemon.sessions());
    try testing.expectEqual(1, sessions.len);
    try testing.expectEqual(1234, sessions.slice()[0].pid);
    try testing.expectEqualStrings("example-game", sessions.slice()[0].install.id.slice());

    const listed = try (try rt.await(cli.io(), daemon.plugins(1234))).get();
    try testing.expectEqual(1, listed.len);
    try testing.expectEqualStrings("example.one", listed.slice()[0].id.slice());
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.plugins(99))).get());

    try testing.expectEqual(.neon, (try rt.await(cli.io(), daemon.machine())).theme);
    const seen = (try rt.await(cli.io(), daemon.changes(0))).change;
    try (try rt.await(cli.io(), daemon.setTheme(.ember))).check();
    try testing.expect((try rt.await(cli.io(), daemon.changes(seen))).machine);
    try testing.expectEqual(.ember, (try rt.await(cli.io(), daemon.machine())).theme);
    for (0..500) |_| {
        if (fake_runtime.theme.load(.acquire) == .ember) break;
        os.thread.sleepMs(10);
    } else return error.NotHeard;

    // Given its plugins again, as they changed, with one more
    const other = try r.plugin("plugins\\tools", "wraith.tools");
    defer testing.allocator.free(other);
    r.daemon.reload();
    try waitFor(&fake_runtime.plugins, 3);

    // A dev build of a built-in loads in its place, unless the player picks the built-in
    const shell = try r.plugin("dev2\\shell", "wraith.shell");
    defer testing.allocator.free(shell);
    try r.daemon.settings.addDev(shell);
    r.daemon.reload();
    try waitFor(&fake_runtime.replaced, 1);
    try testing.expectEqual(3, fake_runtime.plugins.load(.acquire));
    const picked = try (try rt.await(cli.io(), daemon.useInstalled(.from("wraith.shell"), true))).get();
    try testing.expect(picked.slice()[1].plugins.slice()[0].usesInstalled);
    try waitFor(&fake_runtime.replaced, 0);

    // Two dev builds of one id are an error, so neither loads
    const twin = try r.plugin("dev3\\mine", "example.mine");
    defer testing.allocator.free(twin);
    try r.daemon.settings.addDev(twin);
    r.daemon.reload();
    try waitFor(&fake_runtime.plugins, 2);
    const twins = (try rt.await(cli.io(), daemon.machine())).dev;
    try testing.expect(twins.slice()[0].plugins.slice()[0].problem.optional() != null);
    try r.daemon.settings.removeDev(twin);

    // Reloaded by hand, from the game or the CLI
    const before = fake_runtime.restarted.load(.acquire);
    try (try rt.await(game.io(), joined.reloadPlugins(.from("wraith.tools")))).check();
    try waitFor(&fake_runtime.restarted, before + 1);
    try (try rt.await(cli.io(), daemon.reloadPlugins(1234, .from(null)))).check();
    try waitFor(&fake_runtime.restarted, before + 4);
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.reloadPlugins(1234, .from("example.nope")))).check());
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.reloadPlugins(99, .from(null)))).check());

    const page = try (try rt.await(cli.io(), daemon.readLog(.from(1234), 0))).get();
    try testing.expectEqual(1, page.next);
    try testing.expectEqual(.warn, page.entries.slice()[0].level);
    try testing.expectEqualStrings("hello", page.entries.slice()[0].message.slice());
    try testing.expectEqual(0, (try (try rt.await(cli.io(), daemon.readLog(.from(1234), 1))).get()).entries.len);
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.readLog(.from(99), 0))).get());
    r.daemon.logged.write(.info, "wraith.daemon", "started");
    const its = try (try rt.await(cli.io(), daemon.readLog(.from(null), 0))).get();
    try testing.expectEqualStrings("started", its.entries.slice()[0].message.slice());

    const figures = try (try rt.await(cli.io(), daemon.usage(1234))).get();
    try testing.expectEqualStrings("example.one", figures.heaps.slice()[0].owner.slice());
    try testing.expectEqual(64, figures.heaps.slice()[0].liveBytes);
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.usage(99))).get());
    try (try rt.await(cli.io(), daemon.resetTimings(1234))).check();
    try testing.expect(used.reset.load(.acquire));
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.resetTimings(99))).check());
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.dump(99, .from("C:\\example.dmp")))).check());

    try (try rt.await(cli.io(), daemon.setPlugin(.from("example-game"), .from("example.one"), false))).check();
    try testing.expectEqualStrings("example.one", fake.set_id[0..fake.set_len.load(.acquire)]);
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.setPlugin(.from("example-game"), .from("example.two"), false))).check());
    // Not running, so only saved
    try (try rt.await(cli.io(), daemon.setPlugin(.from("example-other"), .from("example.one"), false))).check();
    try testing.expectEqual(1, (try r.daemon.settings.offIn(arena.allocator(), "example-other")).len);
}

test "a dev plugin reloads as it's rebuilt, unless it's set not to" {
    var r: Running = undefined;
    try r.start("rebuilt", .{});
    defer r.finish();
    const mine = try r.plugin("dev\\mine", "example.mine");
    defer testing.allocator.free(mine);

    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();
    _ = try (try rt.await(cli.io(), daemon.devAdd(.from(mine)))).get();

    var game: Client = undefined;
    try game.connect(r.name(), try link.unit(testing.allocator));
    defer game.close();
    var fake: FakePlugins = .{ .runtime = game.runtime };
    try game.serve("Wraith.PluginControl", W.PluginControl.from(&fake));
    var used: FakeUsage = .{ .runtime = game.runtime };
    var fake_runtime: FakeRuntime = .{ .runtime = game.runtime };
    try game.serve("Wraith.Link.Runtime", L.Runtime.from(&fake_runtime));
    try game.serve("Wraith.Usage", W.Usage.from(&used));
    const joined = try game.client(L.Daemon, "Wraith.Link.Daemon");
    try game.line.start();
    _ = try rt.await(game.io(), joined.join(.{ .pid = 1234, .exe = .from("C:\\example\\game.exe"), .arch = .x64, .version = .from("0.0.0"), .install = .{ .id = .from("example-game") } }));

    // Built again, perhaps before the watch had seen it first, so again till it's heard
    for (0..10) |i| {
        try r.write("dev\\mine", "plugin.skry", "namespace example.mine;\nconst plugin: Wraith.Plugin = {{ title: \"T{d}\", version: \"1.0.0\" }};", .{i});
        for (0..100) |_| {
            if (fake_runtime.restarted.load(.acquire) > 0) break;
            os.thread.sleepMs(20);
        } else continue;
        break;
    } else return error.NotHeard;

    _ = try (try rt.await(cli.io(), daemon.setDevPluginReloads(.from("example.mine"), false))).get();
    const before = fake_runtime.restarted.load(.acquire);
    try r.write("dev\\mine", "plugin.skry", "namespace example.mine;\nconst plugin: Wraith.Plugin = {{ title: \"Still\", version: \"1.0.0\" }};", .{});
    os.thread.sleepMs(1500);
    try testing.expectEqual(before, fake_runtime.restarted.load(.acquire));
}

/// The fake game at `arch`, if it's built.
fn gameAt(comptime arch: []const u8) ?[]const u8 {
    return if (@hasDecl(test_boot, "game_" ++ arch)) @field(test_boot, "game_" ++ arch) else null;
}

/// The fake plugin at `arch`, if it's built.
fn fakeAt(comptime arch: []const u8) ?[]const u8 {
    return if (@hasDecl(test_boot, "fake_" ++ arch)) @field(test_boot, "fake_" ++ arch) else null;
}

/// Waits until `n` games have Wraith attached.
fn waitSessions(c: *Client, daemon: C.Daemon, n: usize) !void {
    for (0..500) |_| {
        if ((try rt.await(c.io(), daemon.sessions())).len == n) return;
        os.thread.sleepMs(20);
    }
    return error.TimedOut;
}

test "into a game and out again, at each bitness built" {
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("x64"), gameAt("x86") };
    const bin = std.fs.path.dirname((games[0] orelse games[1]).?).?;
    try r.start("boot", .{ .bin = bin });
    defer r.finish();
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();

    for (games, [_][]const u8{ "x64", "x86" }) |at, arch| {
        // Not built at this bitness
        const exe = at orelse continue;
        const game = try os.process.spawn(testing.allocator, exe, &.{}, .{});
        defer game.close();
        defer game.kill();
        var buf: [16]u8 = undefined;
        const pid = try std.fmt.bufPrint(&buf, "{d}", .{game.pid});

        const in = try (try rt.await(cli.io(), daemon.inject(.from(pid), false))).get();
        try testing.expectEqual(game.pid, in.pid);
        try testing.expectEqualStrings(arch, @tagName(in.arch));
        try testing.expect(!in.reloaded);
        try waitSessions(&cli, daemon, 1);
        try testing.expectEqual(0, (try (try rt.await(cli.io(), daemon.plugins(game.pid))).get()).len);
        const figures = try (try rt.await(cli.io(), daemon.usage(game.pid))).get();
        try testing.expect(figures.heaps.len > 5 and figures.process.privateBytes > 0);
        // Being in a game that draws with nothing loads nothing that draws
        var modules: os.process.Modules = try .init(game.pid);
        defer modules.deinit();
        while (modules.next()) |name| for ([_][]const u8{ "d3d", "dxgi", "opengl32", "vulkan" }) |drawing| if (std.ascii.startsWithIgnoreCase(name, drawing)) {
            std.debug.print("{s} loaded\n", .{name});
            return error.TestUnexpectedResult;
        };

        // In already, so it reloads
        try testing.expect((try (try rt.await(cli.io(), daemon.inject(.from(pid), false))).get()).reloaded);
        try waitSessions(&cli, daemon, 1);

        try (try rt.await(cli.io(), daemon.unload(game.pid))).check();
        try waitSessions(&cli, daemon, 0);
        try testing.expectError(error.NotOurs, (try rt.await(cli.io(), daemon.unload(game.pid))).check());
        try testing.expectError(error.NotOurs, (try rt.await(cli.io(), daemon.reloadWraith(game.pid))).check());
    }
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.inject(.from("no-such-game.example"), false))).get());

    // A stop takes Wraith out of games
    const game = try os.process.spawn(testing.allocator, (games[0] orelse games[1]).?, &.{}, .{});
    defer game.close();
    defer game.kill();
    var buf: [16]u8 = undefined;
    _ = try (try rt.await(cli.io(), daemon.inject(.from(try std.fmt.bufPrint(&buf, "{d}", .{game.pid})), false))).get();
    try waitSessions(&cli, daemon, 1);
    try rt.await(cli.io(), daemon.stop());
    try testing.expectError(error.NotOurs, boot.unload(testing.allocator, game.pid));
}

test "a plugin draws on a game's frames, which go on once Wraith's out" {
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("x64"), gameAt("x86") };
    const bin = std.fs.path.dirname((games[0] orelse games[1]).?).?;
    try r.start("draws", .{ .bin = bin });
    defer r.finish();
    const folder = try r.plugin("fake", "example.fake");
    defer testing.allocator.free(folder);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var native: [2][]const u8 = .{ "", "" };
    for ([_]?[]const u8{ fakeAt("x64"), fakeAt("x86") }, &native) |at, *path| if (at) |p| {
        path.* = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, p, a);
    };
    try r.write("fake", "plugin.skry",
        \\namespace Example;
        \\const plugin: Wraith.Plugin = {{ title: "Example", version: "1.0.0", id: "example.fake", native: {{ x64: {f}, x86: {f} }} }};
    , .{ std.json.fmt(native[0], .{}), std.json.fmt(native[1], .{}) });
    for ([_][]const u8{ "example.skry", "oracle.skry" }) |file| try std.Io.Dir.cwd().copyFile(try std.fs.path.join(a, &.{ "tests/plugins/skry", file }), r.tmp.dir, try std.fs.path.join(a, &.{ "fake", file }), testing.io, .{});
    const deps = try std.Io.Dir.cwd().openDir(testing.io, std.fs.path.dirname(test_boot.wraith_skb).?, .{ .iterate = true });
    defer deps.close(testing.io);
    var skbs = deps.iterate();
    while (try skbs.next(testing.io)) |f| if (f.kind == .file) try deps.copyFile(f.name, r.tmp.dir, try std.fs.path.join(a, &.{ "fake", "deps", f.name }), testing.io, .{ .make_path = true });
    try r.daemon.settings.addDev(folder);
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();

    for (games) |at| {
        const game = try os.process.spawn(testing.allocator, at orelse continue, &.{"--draws"}, .{});
        defer game.close();
        defer game.kill();
        // It's already drawing, so this also tests finding frames late
        os.thread.sleepMs(500);
        _ = try (try rt.await(cli.io(), daemon.inject(.from(try std.fmt.allocPrint(a, "{d}", .{game.pid})), false))).get();
        try waitSession(&cli, daemon, game.pid);
        const drawn = for (0..500) |_| {
            const figures = try (try rt.await(cli.io(), daemon.usage(game.pid))).get();
            const calls = for (figures.timings.slice()) |t| {
                if (t.kind == .phase and std.mem.eql(u8, t.owner.slice(), "example.fake") and std.mem.eql(u8, t.name.slice(), "after DrawUi")) break t.calls;
            } else 0;
            if (calls > 20) break true;
            os.thread.sleepMs(20);
        } else false;
        try testing.expect(drawn);
        try (try rt.await(cli.io(), daemon.unload(game.pid))).check();
        try testing.expect(!os.process.exitsWithin(game.pid, 300));
    }
}

/// Whether `pid` is among the games running Wraith, polling a while.
fn waitSession(c: *Client, daemon: C.Daemon, pid: u32) !void {
    for (0..500) |_| {
        for ((try rt.await(c.io(), daemon.sessions())).slice()) |s| if (s.pid == pid) return;
        os.thread.sleepMs(20);
    }
    return error.TimedOut;
}

test "a game that crashes is reported, and ended once the player closes the helper's window" {
    const sys = os.sys;
    const M = sys.Win32.UI.WindowsAndMessaging;
    const Threading = sys.Win32.System.Threading;
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("x64"), gameAt("x86") };
    const bin = std.fs.path.dirname((games[0] orelse games[1]).?).?;
    try r.start("crash", .{ .bin = bin });
    defer r.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();

    for (games) |at| {
        const game = try os.process.spawn(testing.allocator, at orelse continue, &.{}, .{});
        defer game.close();
        defer game.kill();
        _ = try (try rt.await(cli.io(), daemon.inject(.from(try std.fmt.allocPrint(a, "{d}", .{game.pid})), false))).get();
        try waitSession(&cli, daemon, game.pid);
        // For it to hear where its reports go
        os.thread.sleepMs(500);

        // A thread running outside any module
        const thread = sys.opt(Threading.CreateRemoteThread(game.handle, null, 0, @ptrFromInt(0x10), null, 0, null)) orelse return error.NoThread;
        defer _ = sys.Win32.Foundation.CloseHandle(thread);
        const window = for (0..1000) |_| {
            const w = M.FindWindowW(null, std.unicode.utf8ToUtf16LeStringLiteral("The game crashed"));
            if (!sys.isNull(w) and sys.ok(M.IsWindowVisible(w))) break w;
            os.thread.sleepMs(20);
        } else return error.NotAsked;
        try testing.expect(!os.process.exitsWithin(game.pid, 0));
        const stem = std.fs.path.stem(at.?);
        const text = try r.tmp.dir.readFileAlloc(testing.io, try std.fmt.allocPrint(a, "crashes/{s}/{s}-{d}-crash.txt", .{ stem, stem, game.pid }), a, .unlimited);
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expect(std.mem.find(u8, text, "What: access violation executing 0x10 in 0x10\r\n") != null);
        try testing.expect(std.mem.find(u8, text, "with 0 plugins") != null and std.mem.find(u8, text, "Minidump: ") != null);

        // Waiting for a game that's already running
        const dump = try std.fs.path.join(a, &.{ try r.tmp.dir.realPathFileAlloc(testing.io, ".", a), try std.fmt.allocPrint(a, "{s}.dmp", .{stem}) });
        try (try rt.await(cli.io(), daemon.dump(game.pid, .from(dump)))).check();
        try testing.expectEqualStrings("MDMP", (try r.tmp.dir.readFileAlloc(testing.io, std.fs.path.basename(dump), a, .unlimited))[0..4]);

        _ = M.PostMessageW(window, M.WM_CLOSE, @fromBackingInt(0), @fromBackingInt(0));
        try testing.expect(os.process.exitsWithin(game.pid, 10_000));
        var code: u32 = 0;
        try testing.expect(sys.ok(Threading.GetExitCodeProcess(game.handle, &code)));
        try testing.expectEqual(0xC0000005, code);
    }
}

test "a reload goes on from where it was: a game told it's fullscreen still is" {
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("dxgi_x64"), gameAt("dxgi_x86") };
    const bin = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.fs.path.dirname((games[0] orelse games[1]).?).?, testing.allocator);
    defer testing.allocator.free(bin);
    try r.start("reload", .{ .bin = bin });
    defer r.finish();
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();

    for (games) |at| {
        const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, at orelse continue, testing.allocator);
        defer testing.allocator.free(exe);
        var args = [_]skry.String{.from("--fullscreen")};
        const in = try (try rt.await(cli.io(), daemon.launch(.from(exe), .from(&args), false))).get();
        defer _ = os.process.kill(in.pid);
        try waitSession(&cli, daemon, in.pid);
        try testing.expect(titled("fullscreen", in.pid));
        for (0..2) |_| {
            try (try rt.await(cli.io(), daemon.reloadWraith(in.pid))).check();
            // A few frames on, so it isn't from before
            os.thread.sleepMs(200);
            try testing.expect(titled("fullscreen", in.pid));
        }
        // Nothing says otherwise, so it's the real one
        try (try rt.await(cli.io(), daemon.unload(in.pid))).check();
        try testing.expect(titled("windowed", in.pid));
        try testing.expectError(error.NotOurs, (try rt.await(cli.io(), daemon.reloadWraith(in.pid))).check());
    }
}

/// Whether the fake game `pid` titles its window so, polling a while.
fn titled(says: []const u8, pid: u32) bool {
    var buf: [64]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, "{s} {d}", .{ says, pid }) catch unreachable;
    var wide: [64:0]u16 = @splat(0);
    _ = std.unicode.utf8ToUtf16Le(&wide, title) catch unreachable;
    for (0..250) |_| {
        if (os.sys.opt(os.sys.Win32.UI.WindowsAndMessaging.FindWindowW(null, &wide)) != null) return true;
        os.thread.sleepMs(20);
    }
    return false;
}

test "games started with Wraith in, or waited for" {
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("x64"), gameAt("x86") };
    // Whole, as games start in their own folders
    const bin = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.fs.path.dirname((games[0] orelse games[1]).?).?, testing.allocator);
    defer testing.allocator.free(bin);
    try r.start("start", .{ .bin = bin });
    defer r.finish();
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();

    for (games, [_][]const u8{ "x64", "x86" }) |at, arch| {
        const exe = at orelse continue;
        const full = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, exe, testing.allocator);
        defer testing.allocator.free(full);
        var first = [_]skry.String{.from("--wraith-first")};
        const in = try (try rt.await(cli.io(), daemon.launch(.from(full), .from(&first), false))).get();
        defer _ = os.process.kill(in.pid);
        // It ends at once if its own code ran first
        try testing.expect(!os.process.exitsWithin(in.pid, 500));
        try testing.expectEqualStrings(arch, @tagName(in.arch));
        try waitSession(&cli, daemon, in.pid);
        try (try rt.await(cli.io(), daemon.unload(in.pid))).check();
    }
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.launch(.from("game.exe"), .from(&.{}), false))).get());

    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, (games[0] orelse games[1]).?, testing.allocator);
    defer testing.allocator.free(exe);
    const folder = std.fs.path.dirname(exe).?;
    // By name, `.exe` left off
    const name = std.fs.path.stem(exe);
    const waiting = daemon.watch(.from(name), false);
    os.thread.sleepMs(200);
    const game = try os.process.spawn(testing.allocator, exe, &.{}, .{});
    defer game.close();
    defer game.kill();
    const in = try (try rt.awaitFor(cli.io(), waiting, seconds(10))).get();
    try testing.expectEqual(game.pid, in.pid);
    try waitSession(&cli, daemon, game.pid);

    // From a folder, followed as it starts over
    const followed = daemon.watch(.from(folder), false);
    os.thread.sleepMs(200);
    const first = try os.process.spawn(testing.allocator, exe, &.{ "--exits", "1500" }, .{});
    defer first.close();
    try testing.expectEqual(first.pid, (try (try rt.awaitFor(cli.io(), followed, seconds(10))).get()).pid);
    _ = os.process.exitsWithin(first.pid, 5000);
    const again = try os.process.spawn(testing.allocator, exe, &.{}, .{});
    defer again.close();
    defer again.kill();
    try waitSession(&cli, daemon, again.pid);

    // Given up on, which cancels it
    try testing.expectError(error.Timeout, rt.awaitFor(cli.io(), daemon.watch(.from("no-such-game.example"), false), seconds(0.2)));
}

test "a proxy beside a game loads Wraith however it's started" {
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("x64"), gameAt("x86") };
    const bin = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.fs.path.dirname((games[0] orelse games[1]).?).?, testing.allocator);
    defer testing.allocator.free(bin);
    try r.start("proxy", .{ .bin = bin });
    defer r.finish();
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();

    for (games, [_][]const u8{ "x64", "x86" }) |at, arch| {
        const built = at orelse continue;
        try r.tmp.dir.createDirPath(testing.io, arch);
        const exe = try std.fs.path.join(testing.allocator, &.{ r.home, arch, "game.exe" });
        defer testing.allocator.free(exe);
        try std.Io.Dir.cwd().copyFile(built, std.Io.Dir.cwd(), exe, testing.io, .{});

        try testing.expectEqual(null, (try (try rt.await(cli.io(), daemon.proxy(.from(exe)))).get()).get());
        const put = try (try rt.await(cli.io(), daemon.addProxy(.from(exe), .from(null), false))).get();
        try testing.expectEqual(.version, put.dll);
        try testing.expectEqualStrings(arch, @tagName(put.arch));

        // Started by anyone: it ends at once if its own code ran before Wraith was in
        const game = try os.process.spawn(testing.allocator, exe, &.{"--wraith-first"}, .{});
        // One left running holds the test's output open, and the build waits on it
        errdefer _ = os.process.kill(game.pid);
        try testing.expect(!os.process.exitsWithin(game.pid, 500));
        try waitSession(&cli, daemon, game.pid);
        // Its DLL's in use
        try testing.expectError(error.Denied, (try rt.await(cli.io(), daemon.removeProxy(.from(exe)))).check());
        // Out, though the proxy loaded it
        try (try rt.await(cli.io(), daemon.unload(game.pid))).check();
        try testing.expectError(error.NotOurs, boot.unload(testing.allocator, game.pid));
        game.kill();
        _ = os.process.exitsWithin(game.pid, 5000);
        game.close();

        // Started by us, the proxy still does it, with the game's arguments
        var first = [_]skry.String{.from("--wraith-first")};
        const in = try (try rt.awaitFor(cli.io(), daemon.launch(.from(exe), .from(&first), false), seconds(30))).get();
        errdefer _ = os.process.kill(in.pid);
        try testing.expect(!os.process.exitsWithin(in.pid, 500));
        try testing.expectEqualStrings(arch, @tagName(in.arch));
        _ = os.process.kill(in.pid);
        _ = os.process.exitsWithin(in.pid, 5000);

        const added = try (try rt.await(cli.io(), daemon.addGame(.from(exe)))).get();
        const id = try testing.allocator.dupe(u8, added.id.slice());
        defer testing.allocator.free(id);
        // It waits for a game that ends to start again, so one that crashes is given up on here
        const played = try (try rt.awaitFor(cli.io(), daemon.play(.from(id), .empty, false, false), seconds(30))).get();
        errdefer _ = os.process.kill(played.pid);
        try waitSession(&cli, daemon, played.pid);
        _ = os.process.kill(played.pid);
        _ = os.process.exitsWithin(played.pid, 5000);

        // Watching for it too, so whichever is first, it only attaches once
        const waiting = daemon.watch(.from(exe), false);
        os.thread.sleepMs(200);
        const watched = try os.process.spawn(testing.allocator, exe, &.{}, .{});
        errdefer _ = os.process.kill(watched.pid);
        try testing.expectEqual(watched.pid, (try (try rt.awaitFor(cli.io(), waiting, seconds(10))).get()).pid);
        try waitSession(&cli, daemon, watched.pid);
        os.thread.sleepMs(200);
        try (try rt.await(cli.io(), daemon.unload(watched.pid))).check();
        try testing.expectError(error.NotOurs, boot.unload(testing.allocator, watched.pid));
        watched.kill();
        _ = os.process.exitsWithin(watched.pid, 5000);
        watched.close();

        try (try rt.await(cli.io(), daemon.removeProxy(.from(exe)))).check();
        try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.removeProxy(.from(exe)))).check());
    }

    // Not into one with anti-cheat, unless asked
    try r.tmp.dir.createDirPath(testing.io, "guarded/EasyAntiCheat");
    const guarded = try std.fs.path.join(testing.allocator, &.{ r.home, "guarded", "game.exe" });
    defer testing.allocator.free(guarded);
    try std.Io.Dir.cwd().copyFile((games[0] orelse games[1]).?, std.Io.Dir.cwd(), guarded, testing.io, .{});
    try testing.expectError(error.AntiCheat, (try rt.await(cli.io(), daemon.addProxy(.from(guarded), .from(null), false))).get());
    try testing.expectEqual(.winmm, (try (try rt.await(cli.io(), daemon.addProxy(.from(guarded), .from(.winmm), true))).get()).dll);
}

fn seconds(s: f64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(@intFromFloat(s * 1000)), .clock = .awake } };
}

test "installed games played, unless they've anti-cheat" {
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("x64"), gameAt("x86") };
    const built = (games[0] orelse games[1]).?;
    const bin = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.fs.path.dirname(built).?, testing.allocator);
    defer testing.allocator.free(bin);
    try r.start("play", .{ .bin = bin });
    defer r.finish();
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();

    const cwd = std.Io.Dir.cwd();
    try r.tmp.dir.createDirPath(testing.io, "plain");
    try r.tmp.dir.createDirPath(testing.io, "guarded/EasyAntiCheat");
    try cwd.copyFile(built, r.tmp.dir, "plain/game.exe", testing.io, .{});
    try cwd.copyFile(built, r.tmp.dir, "guarded/game.exe", testing.io, .{});
    const plain = try std.fs.path.join(testing.allocator, &.{ r.home, "plain", "game.exe" });
    defer testing.allocator.free(plain);
    const guarded = try std.fs.path.join(testing.allocator, &.{ r.home, "guarded", "game.exe" });
    defer testing.allocator.free(guarded);

    try testing.expectEqual(0, (try rt.await(cli.io(), daemon.games())).len);
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.addGame(.from("game.exe")))).get());
    const one = try (try rt.await(cli.io(), daemon.addGame(.from(plain)))).get();
    try testing.expect(one.added);
    var id_buf: [64]u8 = undefined;
    const id = id_buf[0..one.id.len];
    @memcpy(id, one.id.slice());
    // Listed already
    try testing.expectEqualStrings(id, (try (try rt.await(cli.io(), daemon.addGame(.from(plain)))).get()).id.slice());
    const other = try (try rt.await(cli.io(), daemon.addGame(.from(guarded)))).get();
    var other_buf: [64]u8 = undefined;
    const other_id = other_buf[0..other.id.len];
    @memcpy(other_id, other.id.slice());

    // What their files say is there without playing them
    const listed = try rt.await(cli.io(), daemon.games());
    try testing.expectEqual(2, listed.len);
    for (listed.slice()) |g| {
        try testing.expectEqual(null, g.lastPlayed.get());
        try testing.expectEqual(if (games[0] != null) W.Arch.x64 else .x86, g.arch.get().?);
        try testing.expectEqual(@intFromBool(std.mem.eql(u8, g.id.slice(), other_id)), g.anticheat.len);
    }

    const exes = try (try rt.await(cli.io(), daemon.exes(.from(id)))).get();
    try testing.expectEqual(1, exes.len);
    try testing.expectEqualStrings("game.exe", std.fs.path.basename(exes.slice()[0].path.slice()));
    try testing.expect(exes.slice()[0].store);
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.exes(.from("example-none")))).get());

    // Only Steam games have pictures so far
    try testing.expectEqual(null, (try (try rt.await(cli.io(), daemon.picture(.from(id), .tall))).get()).get());
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.picture(.from("example-none"), .wide))).get());
    const machine = try rt.await(cli.io(), daemon.machine());
    try testing.expect(std.fs.path.isAbsolute(machine.cli.dir.slice()));
    try testing.expectStringEndsWith(machine.startup.command.slice(), "wraith-launcher.exe\" --tray");

    const in = try (try rt.await(cli.io(), daemon.play(.from(id), .empty, false, false))).get();
    defer _ = os.process.kill(in.pid);
    try waitSession(&cli, daemon, in.pid);
    const running = try rt.await(cli.io(), daemon.processes(true));
    for (running.slice()) |p| {
        if (p.pid != in.pid) continue;
        try testing.expectEqualStrings("game.exe", p.name.slice());
        try testing.expectEqual(in.arch, p.arch.get().?);
        break;
    } else return error.TestNotListed;
    // The box has none, so this only checks it answers
    try testing.expectEqual(0, (try rt.await(cli.io(), daemon.anticheat())).len);
    for ((try rt.await(cli.io(), daemon.games())).slice()) |g| {
        try testing.expectEqual(std.mem.eql(u8, g.id.slice(), id), g.lastPlayed.get() != null);
    }
    // Out, then into it as it runs, then reloaded
    try testing.expectEqual(0, (try rt.await(cli.io(), daemon.attachable())).len);
    try (try rt.await(cli.io(), daemon.unload(in.pid))).check();
    for (0..200) |_| {
        if ((try rt.await(cli.io(), daemon.attachable())).len > 0) break;
        os.thread.sleepMs(20);
    }
    const without = try rt.await(cli.io(), daemon.attachable());
    try testing.expectEqual(1, without.len);
    try testing.expectEqualStrings(id, without.slice()[0].id.slice());
    try testing.expectEqual(in.pid, without.slice()[0].pid);
    const back = try (try rt.await(cli.io(), daemon.attach(.from(id), .empty, false, false))).get();
    try testing.expectEqual(in.pid, back.pid);
    try testing.expect(!back.reloaded);
    try testing.expect((try (try rt.await(cli.io(), daemon.attach(.from(id), .empty, false, false))).get()).reloaded);
    try testing.expectError(error.AntiCheat, (try rt.await(cli.io(), daemon.attach(.from(other_id), .empty, false, false))).get());
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.attach(.from(other_id), .empty, false, true))).get());
    try testing.expectError(error.AntiCheat, (try rt.await(cli.io(), daemon.play(.from(other_id), .empty, false, false))).get());
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.play(.from("example-none"), .empty, false, false))).get());

    try (try rt.await(cli.io(), daemon.removeGame(.from(other_id)))).check();
    try testing.expectError(error.NotFound, (try rt.await(cli.io(), daemon.removeGame(.from(other_id)))).check());
    try testing.expectEqual(1, (try rt.await(cli.io(), daemon.games())).len);
}

/// A game's runtime asking for shaders in a daemon's home.
const Asking = struct {
    r: Running,
    c: Client,
    daemon: L.Daemon,

    /// What the game has, by path in the home.
    files: [5]struct { []const u8, []const u8 },

    /// Why the last failed, if it did.
    why: []const u8,
    buf: [2000]u8,

    fn start(x: *Asking, comptime what: []const u8, bin: ?[]const u8) !void {
        x.why = "";
        x.files = @splat(.{ "", "" });
        try x.r.start(what, .{ .bin = bin });
        errdefer x.r.finish();
        try x.c.connect(x.r.name(), try link.unit(testing.allocator));
        errdefer x.c.close();
        x.daemon = try x.c.client(L.Daemon, "Wraith.Link.Daemon");
        try x.c.serve("Wraith.Link.Runtime", L.Runtime.from(x));
        try x.c.line.start();
    }

    const Data = skry.Result(W.FilesError, skry.ConstSlice(u8));

    pub fn readShader(x: *Asking, path: skry.String, plugin: skry.String) Skry.Promise(Data) {
        const whole = path.slice();
        const within = if (os.path.within(x.r.home, whole)) whole[x.r.home.len + 1 ..] else whole;
        if (!std.mem.eql(u8, plugin.slice(), "example.asking")) return .none;
        for (x.files) |f| if (std.mem.eql(u8, f[0], within)) return rt.settled(x.c.runtime, Skry.Promise(Data), .from(@as(skry.ConstSlice(u8), .from(f[1])))) catch .none;
        return rt.settled(x.c.runtime, Skry.Promise(Data), .from(rt.explain(x.c.runtime, error.NotFound, "can't find {s}", .{within}))) catch .none;
    }

    pub fn setTheme(x: *Asking, _: W.Theme) Skry.Done {
        return rt.settled(x.c.runtime, Skry.Done, {}) catch .none;
    }

    pub fn setPlugins(x: *Asking, _: skry.Slice(L.Found)) Skry.Done {
        return rt.settled(x.c.runtime, Skry.Done, {}) catch .none;
    }

    pub fn readLog(_: *Asking, _: u64) Skry.Promise(W.LogPage) {
        return .none;
    }

    fn finish(x: *Asking) void {
        x.c.close();
        x.r.finish();
    }

    /// Valid until the next one.
    fn compile(x: *Asking, file: []const u8, entry: []const u8, target: W.ShaderTarget, code: ?[]const u8) !W.ShaderCompiled {
        const path = try std.fs.path.join(testing.allocator, &.{ x.r.home, file });
        defer testing.allocator.free(path);
        const given = try rt.await(x.c.io(), x.daemon.compileShader(.{
            .file = .from(path),
            .code = .from(code),
            .entry = .from(entry),
            .stage = .from(null),
            .defines = .from(&[_]W.ShaderDefine{.{ .name = .from("RED"), .value = .from("0.25") }}),
            .target = .from(target),
            .profile = .empty,
        }, .from("example.asking")));
        return given.get() catch |err| {
            x.why = std.fmt.bufPrint(&x.buf, "{s}", .{rt.explanation(x.c.runtime, err)}) catch unreachable;
            return err;
        };
    }

    /// How many are saved.
    fn saved(x: *Asking) !usize {
        var dir = x.r.tmp.dir.openDir(testing.io, "cache/wraith/shaders", .{ .iterate = true }) catch return 0;
        defer dir.close(testing.io);
        var it = dir.iterate();
        var n: usize = 0;
        while (try it.next(testing.io)) |_| n += 1;
        return n;
    }
};

test "shaders compile for each graphics API, say what's wrong, and are saved till a file of theirs changes" {
    const game = if (@hasDecl(test_boot, "game_x64")) test_boot.game_x64 else return error.SkipZigTest;
    var x: Asking = undefined;
    try x.start("shaders", std.fs.path.dirname(game).?);
    defer x.finish();
    errdefer std.debug.print("{s}\n", .{x.why});
    x.files = .{
        .{ "fx\\tint.slang", "float4 tint(float2 p) { return float4(p, RED, 1); }" },    .{ "shared\\dim.slang", "float4 dim(float4 c) { return c * 0.5; }" },
        .{
            "fx\\main.slang",
            \\#include "tint.slang"
            \\#include "../shared/dim.slang"
            \\[shader("pixel")] float4 psMain(float2 p : TEXCOORD) : SV_Target { return dim(tint(p)); }
            \\float4 plain(float2 p : TEXCOORD) : SV_Target { return tint(p); }
            \\
        },
        .{
            "fx\\imports.slang",
            \\import kinds;
            \\[shader("pixel")] float4 psMain(float2 p : TEXCOORD) : SV_Target { return both(p); }
            \\
        },
        .{ "fx\\kinds.slang", "public float4 both(float2 p) { return float4(p, p); }" },
    };

    for ([_]W.ShaderTarget{ .dxbc, .dxil, .spirv, .glsl }, [_][]const u8{ "DXBC", "DXBC", "\x03\x02\x23\x07", "#ver" }) |target, starts| {
        const made = try x.compile("fx\\main.slang", "psMain", target, null);
        for (made.messages.slice()) |m| std.debug.print("{s}({d}): {s}\n", .{ m.file.slice(), m.line, m.text.slice() });
        try testing.expect(std.mem.startsWith(u8, made.bytecode.optional().?, starts));
    }
    try testing.expectEqual(4, try x.saved());

    // Cached shaders don't start a helper
    const utils = x.r.daemon.helpers.utils;
    x.r.daemon.helpers.utils = "C:\\nowhere";
    defer x.r.daemon.helpers.utils = utils;
    try testing.expectError(error.Failed, x.compile("fx\\main.slang", "psMain", .glsl, null));
    x.r.daemon.helpers.utils = utils;

    // What it includes has changed
    const before = try testing.allocator.dupe(u8, (try x.compile("fx\\main.slang", "psMain", .glsl, null)).bytecode.optional().?);
    defer testing.allocator.free(before);
    x.files[0][1] = "float4 tint(float2 p) { return float4(p, RED, 0.5); }";
    const after = (try x.compile("fx\\main.slang", "psMain", .glsl, null)).bytecode.optional().?;
    try testing.expect(!std.mem.eql(u8, before, after));
    try testing.expectEqual(4, try x.saved());

    {
        const wrong = try x.compile("fx\\main.slang", "psMain", .dxil, "#include \"tint.slang\"\n[shader(\"pixel\")] float4 psMain() : SV_Target {\n    return nope; }");
        try testing.expectEqual(null, wrong.bytecode.optional());
        errdefer for (wrong.messages.slice()) |m| std.debug.print("{s}({d},{d}): {s}\n", .{ m.file.slice(), m.line, m.column, m.text.slice() });
        try testing.expectEqual(1, wrong.messages.len);
        const m = wrong.messages.slice()[0];
        try testing.expectEqualStrings("main.slang", std.fs.path.basename(m.file.slice()));
        try testing.expect(std.fs.path.isAbsolute(m.file.slice()));
        try testing.expectEqual(3, m.line);
        try testing.expect(std.mem.indexOf(u8, m.text.slice(), "'nope'") != null);
    }

    // Imported, and saved by that too
    for ([_][]const u8{ "float4(p, p)", "float4(p, 0, 0)" }, 0..) |gives, n| {
        var buf: [100]u8 = undefined;
        x.files[4][1] = try std.fmt.bufPrint(&buf, "public float4 both(float2 p) {{ return {s}; }}", .{gives});
        const made = try x.compile("fx\\imports.slang", "psMain", .glsl, null);
        for (made.messages.slice()) |said| std.debug.print("{s}({d}): {s}\n", .{ said.file.slice(), said.line, said.text.slice() });
        try testing.expectEqual(n == 1, std.mem.indexOf(u8, made.bytecode.optional().?, "0.0") != null);
        try testing.expectEqual(5, try x.saved());
    }

    // Using a library's types, and a file of its that includes another
    x.files = .{
        .{ "Acme/Noise.slang", "import Acme.Base;\nnamespace Acme.Noise { struct Noise { Acme.Base.Vec at; float size; float more; }; }" },
        .{ "Acme/Base.slang", "namespace Acme.Base { typealias Vec = float2; }" },
        .{ "Acme/Noise/blur.slang", "import Acme.Noise;\nimport twice;\npublic float4 blur(Acme.Noise.Noise n) { return twice(n.size); }" },
        .{ "Acme/Noise/twice.slang", "public float4 twice(float x) { return x * 2; }" },
        .{
            "fx\\libraries.slang",
            \\import Acme.Noise;
            \\import Acme.Noise.blur;
            \\ConstantBuffer<Acme.Noise.Noise> noise;
            \\[shader("pixel")] float4 psMain() : SV_Target { return blur(noise); }
            \\
        },
    };
    const shared_types = try x.compile("fx\\libraries.slang", "psMain", .dxil, null);
    for (shared_types.messages.slice()) |said| std.debug.print("{s}({d}): {s}\n", .{ said.file.slice(), said.line, said.text.slice() });
    try testing.expect(shared_types.bytecode.optional() != null);
    try testing.expectEqual(6, try x.saved());
    x.files[3][1] = "\npublic float4 twice(float x) { return nope; }";
    const broken = try x.compile("fx\\libraries.slang", "psMain", .dxil, null);
    try testing.expectEqual(null, broken.bytecode.optional());
    try testing.expectEqualStrings("Acme/Noise/twice.slang", broken.messages.slice()[0].file.slice());
    try testing.expectEqual(2, broken.messages.slice()[0].line);

    const unsaid = try x.compile("fx\\plain.slang", "plain", .dxil, "float4 plain() : SV_Target { return 0; }");
    try testing.expectEqualStrings("no function plain with a stage, like [shader(\"pixel\")]", unsaid.messages.slice()[0].text.slice());
    try testing.expectError(error.NotFound, x.compile("fx\\gone.slang", "psMain", .dxil, null));
    try testing.expectEqualStrings("can't find fx\\gone.slang", x.why);
}

test "a shader for D3D9 draws, with its constants where it says they are" {
    const D = os.sys.Win32.Graphics.Direct3D9;
    const game = if (@hasDecl(test_boot, "game_x64")) test_boot.game_x64 else return error.SkipZigTest;
    const a = testing.allocator;
    var x: Asking = undefined;
    try x.start("shaders-d3d9", std.fs.path.dirname(game).?);
    defer x.finish();
    errdefer std.debug.print("{s}\n", .{x.why});
    x.files[0] = .{
        "fx\\quad.slang",
        \\import kinds;
        \\cbuffer Place { float2 by; float size; };
        \\uniform float4 color;
        \\[shader("vertex")] float4 vsMain(float2 at : POSITION) : SV_Position { return float4(at * size + by, 0, 1); }
        \\[shader("pixel")] float4 psMain() : SV_Target { return half(color); }
        \\[shader("pixel")] float4 psBits() : SV_Target {
        \\    return (int(color.x) & 4) != 0 ? 1 : 0; }
        \\
    };
    x.files[1] = .{ "fx\\kinds.slang", "public float4 half(float4 c) { return float4(c.rgb * 0.5, 1); }" };

    const game_device: devices.d3d9.Device = try .create(.{});
    defer game_device.destroy();
    const d = game_device.device;
    try game_device.paint(.{ 0, 0, 0, 1 });
    var vs: *D.IDirect3DVertexShader9 = undefined;
    var ps: *D.IDirect3DPixelShader9 = undefined;
    const ok = os.com.ok;

    const vertex = try x.compile("fx\\quad.slang", "vsMain", .d3d9, null);
    for (vertex.messages.slice()) |m| std.debug.print("{s}({d}): {s}\n", .{ m.file.slice(), m.line, m.text.slice() });
    const vertex_code = try a.alignedAlloc(u8, .of(u32), vertex.bytecode.len);
    defer a.free(vertex_code);
    @memcpy(vertex_code, vertex.bytecode.optional().?);
    try testing.expect(ok(d.CreateVertexShader(@ptrCast(vertex_code), &vs)));
    defer os.com.release(vs);
    // The left half
    for ([_][]const u8{ "Place.by", "Place.size" }, [_][4]f32{ .{ -1, 0, 0, 0 }, .{ 1, 0, 0, 0 } }) |name, value|
        _ = d.SetVertexShaderConstantF(try registerOf(vertex, name), @constCast(&value[0]), 1);

    const pixel = try x.compile("fx\\quad.slang", "psMain", .d3d9, null);
    for (pixel.messages.slice()) |m| std.debug.print("{s}({d}): {s}\n", .{ m.file.slice(), m.line, m.text.slice() });
    const pixel_code = try a.alignedAlloc(u8, .of(u32), pixel.bytecode.len);
    defer a.free(pixel_code);
    @memcpy(pixel_code, pixel.bytecode.optional().?);
    try testing.expect(ok(d.CreatePixelShader(@ptrCast(pixel_code), &ps)));
    defer os.com.release(ps);
    const color = [4]f32{ 1, 0.5, 0, 1 };
    _ = d.SetPixelShaderConstantF(try registerOf(pixel, "color"), @constCast(&color[0]), 1);

    _ = d.SetVertexShader(vs);
    _ = d.SetPixelShader(ps);
    _ = d.SetFVF(D.D3DFVF_XYZ);
    _ = d.SetRenderState(.D3DRS_CULLMODE, @intCast(@backingInt(D.D3DCULL.D3DCULL_NONE)));
    _ = d.SetRenderState(.D3DRS_ZENABLE, 0);
    const corners = [_][3]f32{ .{ -1, -1, 0 }, .{ -1, 1, 0 }, .{ 1, -1, 0 }, .{ 1, 1, 0 } };
    try testing.expect(ok(d.BeginScene()));
    try testing.expect(ok(d.DrawPrimitiveUP(.D3DPT_TRIANGLESTRIP, 2, @ptrCast(@constCast(&corners)), @sizeOf([3]f32))));
    _ = d.EndScene();
    const seen = try game_device.read(a);
    defer a.free(seen);
    const middle = 64 * 32 * 4;
    try testing.expectApproxEqAbs(@as(f32, 128), @as(f32, @floatFromInt(seen[middle + 8 * 4])), 1);
    try testing.expectApproxEqAbs(@as(f32, 64), @as(f32, @floatFromInt(seen[middle + 8 * 4 + 1])), 1);
    try testing.expectEqual(0, seen[middle + 56 * 4]);

    // The compiler's own message, with the right file
    const wrong = try x.compile("fx\\quad.slang", "psBits", .d3d9, null);
    try testing.expectEqual(null, wrong.bytecode.optional());
    const m = wrong.messages.slice()[0];
    errdefer std.debug.print("{s}({d}): {s}\n", .{ m.file.slice(), m.line, m.text.slice() });
    try testing.expect(os.path.within(x.r.home, m.file.slice()));
    try testing.expectEqualStrings("quad.slang", std.fs.path.basename(m.file.slice()));
    try testing.expectEqual(7, m.line);
}

fn registerOf(compiled: W.ShaderCompiled, name: []const u8) !u32 {
    for (compiled.registers.slice()) |r| if (std.mem.eql(u8, r.name.slice(), name)) return r.index;
    std.debug.print("no {s}\n", .{name});
    return error.NoRegister;
}

test "a compiler that dies only fails what it was compiling" {
    var x: Asking = undefined;
    try x.start("shaders-die", null);
    defer x.finish();
    try x.r.tmp.dir.createDirPath(testing.io, "utils");
    const windows = (try os.process.envAlloc(testing.allocator, "SystemRoot")).?;
    defer testing.allocator.free(windows);
    const ends = try std.fs.path.join(testing.allocator, &.{ windows, "System32", "whoami.exe" });
    defer testing.allocator.free(ends);
    try std.Io.Dir.cwd().copyFile(ends, x.r.tmp.dir, "utils/wraith-helper_x64.exe", testing.io, .{});
    for (0..2) |_| try testing.expectError(error.Failed, x.compile("a.slang", "psMain", .dxil, "code"));
    errdefer std.debug.print("{s}\n", .{x.why});
    try testing.expect(std.mem.startsWith(u8, x.why, "the compiler crashed on psMain in "));
}
