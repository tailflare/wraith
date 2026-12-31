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

    fn start(r: *Running, comptime what: []const u8, options: struct { lease_ms: u32 = 30_000, tick_ms: u32 = 1000, run: bool = true, bin: ?[]const u8 = null, install: ?installing.Install = null, source: installing.releases.Source = .{}, catalog: ?@import("shared_catalog").Source = null }) !void {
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
        r.daemon = try .create(testing.allocator, .{ .name = testName(&r.buf, what), .roots = .in(r.home), .bin = options.bin orelse r.home, .lease_ms = options.lease_ms, .tick_ms = options.tick_ms, .install = options.install, .source = options.source, .catalog = options.catalog orelse .{ .url = r.no_catalog }, .stores = false });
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

    /// Why a test failed, which a fast build doesn't say by itself.
    fn say(c: *Client, err: anyerror) void {
        std.debug.print("error.{t}: {s}\n", .{ err, rt.explanation(c.runtime, err) });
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
        return .ready(f.runtime, &infos.all);
    }

    pub fn set(f: *FakePlugins, id: []const u8, on: bool) Skry.Promise(W.PluginError) {
        _ = on;
        if (!std.mem.eql(u8, id, "example.one")) return .ready(f.runtime, error.NotFound);
        @memcpy(f.set_id[0..id.len], id);
        f.set_len.store(id.len, .release);
        return .ready(f.runtime, {});
    }

    pub fn reload(f: *FakePlugins, _: ?[]const u8) Skry.Promise(W.PluginError) {
        return .ready(f.runtime, {});
    }
};

/// Waits until `x` is `want`.
fn waitFor(x: *const os.atomic.Value(u32), want: u32) !void {
    for (0..6000) |_| {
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

test "it stays while a client's connected, and exits once its lease runs out" {
    var r: Running = undefined;
    try r.start("lease", .{ .lease_ms = 40, .tick_ms = 10, .run = false });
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
    for (0..6000) |_| {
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
    try site.makeCurrent("1.0.0");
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
    try rt.await(launcher.io(), daemon.checkUpdates());
    try testing.expect((try rt.await(launcher.io(), daemon.changes(seen))).updates);
    const first = try rt.await(launcher.io(), daemon.updates());
    try testing.expectEqualStrings("1.0.0", first.version.slice());
    try testing.expect(first.canUpdate and first.newest.optional() == null);
    try testing.expectError(error.Failed, rt.await(launcher.io(), daemon.updateWraith()));
    try testing.expectEqualStrings("Wraith 1.0.0 is the newest", rt.explanation(launcher.runtime, error.Failed));

    // A staged one's only for early access
    try site.publish("1.1.0");
    try rt.await(launcher.io(), daemon.checkUpdates());
    try testing.expectEqual(null, (try rt.await(launcher.io(), daemon.updates())).newest.optional());
    try testing.expect(!(try rt.await(launcher.io(), daemon.machine())).earlyAccess);
    try rt.await(launcher.io(), daemon.setEarlyAccess(true));
    try testing.expect((try rt.await(launcher.io(), daemon.machine())).earlyAccess);
    try rt.await(launcher.io(), daemon.checkUpdates());
    const offered = try rt.await(launcher.io(), daemon.updates());
    try testing.expectEqualStrings("1.1.0", offered.newest.slice());
    try testing.expectEqual(.idle, offered.step);
    const ending = daemon.stopping();
    try rt.await(launcher.io(), daemon.updateWraith());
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
    try site.makeCurrent("1.0.0");
    try install.add(a, io, source, try installing.releases.release(a, io, source, "1.0.0", &why), .{}, &why);
    try install.use(a, io, "1.0.0", &why);
    try site.publish("1.1.0");
    try site.makeCurrent("1.1.0");
    try site.publish("1.2.0");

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

    try testing.expectError(error.NotFound, rt.await(c.io(), daemon.devAdd("not\\full")));
    try testing.expectEqualStrings("not\\full isn't the full path of a folder", rt.explanation(c.runtime, error.NotFound));
    const added = try rt.await(c.io(), daemon.devAdd(folder));
    try testing.expectEqual(1, added.len);
    try testing.expectEqualStrings("example.mine", added[0].plugins.slice()[0].id.slice());
    try testing.expect(added[0].on);
    try testing.expectEqual(1, (try rt.await(c.io(), daemon.machine())).dev.len);
    try testing.expectError(error.NotFound, rt.await(c.io(), daemon.setDevFolder("C:\\example", false)));
    const off = try rt.await(c.io(), daemon.setDevFolder(folder, false));
    try testing.expect(!off[0].on);
    try testing.expectEqual(1, off[0].plugins.len);
    try testing.expectEqual(0, (try rt.await(c.io(), daemon.devRemove(folder))).len);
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
        .{ .path = "plugin.skry", .data = "namespace Example.Tools;\nconst plugin: Wraith.Plugin = { title: \"Tools\", version: \"1.0\" };" },
    };
    const bytes = try plugins.Package.pack(a, &api, &files, &.{}, &why);
    try tmp.dir.writeFile(io, .{ .sub_path = "tools-1.0.wrp", .data = bytes });
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sha, .{});
    const index = try std.fmt.allocPrint(a, "{{\"plugins\":[{{\"id\":\"example.tools\",\"essential\":false,\"tags\":[\"featured\"],\"releases\":[{{\"manifest\":{s},\"file\":{f},\"size\":{d},\"sha256\":\"{s}\",\"date\":\"2026-12-18T00:00:00Z\"}}]}}],\"disabled\":[],\"pulled\":[]}}", .{ try plugins.Package.describe(a, &api, &files, null, &why), std.json.fmt(try std.fs.path.join(a, &.{ top, "tools-1.0.wrp" }), .{}), bytes.len, &std.fmt.bytesToHex(sha, .lower) });
    for ([_][2][]const u8{ .{ plugins.Index.file_name, index }, .{ "games.json", "{}" }, .{ "engines.json", "{\"engines\":{\"fdk\":{\"name\":\"Falcom FDK\"}}}" }, .{ "tags.json", "{\"tags\":{\"featured\":{\"title\":\"Featured\",\"tone\":\"main\"}}}" } }) |f| {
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

    // Before the catalog's saved there are none
    try testing.expectEqual(0, (try rt.await(c.io(), daemon.names())).engines.len);
    const listed = try rt.await(c.io(), daemon.available(null));
    try testing.expectEqual(3, listed.len);
    try testing.expectEqual(1, listed[0].tags.len);
    try testing.expectEqualStrings("Featured", listed[0].tags.slice()[0].title.slice());
    try testing.expectEqual(null, listed[0].installed.optional());
    try testing.expect(std.mem.endsWith(u8, listed[0].page.optional().?, "/plugins/example.tools"));
    try testing.expectEqual(0, listed[0].manifest.files.len);
    try testing.expectEqualStrings("example.mine", listed[1].id.slice());
    try testing.expectEqualStrings("example.mine", listed[1].manifest.id.slice());
    try testing.expect(listed[1].byHand and !listed[1].builtin);
    try testing.expectEqualStrings("wraith.shell", listed[2].id.slice());
    try testing.expect(listed[2].builtin and !listed[2].byHand);
    try testing.expectEqualStrings("Falcom FDK", (try rt.await(c.io(), daemon.names())).engines.slice()[0].name.slice());
    const added = try rt.await(c.io(), daemon.installPlugin("example.tools", null, null));
    try testing.expectEqual(1, added.len);
    try testing.expectEqualStrings("1.0", added[0].version.optional().?);
    try testing.expectEqualStrings("1.0", (try rt.await(c.io(), daemon.available(null)))[0].installed.optional().?);
    try testing.expectEqual(0, (try rt.await(c.io(), daemon.updatePlugins(null))).len);
    try testing.expectError(error.Failed, rt.await(c.io(), daemon.installPlugin("missing", null, null)));
    try testing.expectEqualStrings("missing isn't in the catalog", rt.explanation(c.runtime, error.Failed));
    try testing.expectEqual(1, (try rt.await(c.io(), daemon.uninstallPlugin("example.tools"))).len);
    try testing.expectError(error.Failed, rt.await(c.io(), daemon.uninstallPlugin("example.tools")));

    // A file of one, with what it needs
    const needing = [_]@import("lib_files").File{
        .{ .path = "plugin.skry", .data = "namespace Example.Shared;\nconst plugin: Wraith.Plugin = { title: \"Shared\", version: \"1.0\", depends: { { id: \"example.tools\" } } };" },
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "shared.wrp", .data = try plugins.Package.pack(a, &api, &needing, &.{}, &why) });
    const both = try rt.await(c.io(), daemon.installPackage(try std.fs.path.join(a, &.{ top, "shared.wrp" })));
    try testing.expectEqual(2, both.len);
    try testing.expectEqualStrings("example.tools", both[0].id.slice());
    try testing.expectEqualStrings("example.shared", both[1].id.slice());
    try testing.expectError(error.Failed, rt.await(c.io(), daemon.installPackage("shared.wrp")));

    const file = try rt.await(c.io(), daemon.readPackage(try std.fs.path.join(a, &.{ top, "shared.wrp" })));
    try testing.expectEqualStrings("Shared", file.manifest.plugin.title.slice());
    try testing.expectEqualStrings("1.0", file.installed.optional().?);
    try testing.expectEqual(null, file.repository.optional());
    try testing.expectError(error.Failed, rt.await(c.io(), daemon.readPackage("shared.wrp")));
    try testing.expectError(error.Failed, rt.await(c.io(), daemon.updatePlugins("example.shared")));
    try testing.expectEqualStrings("example.shared was installed from a file, so it isn't updated", rt.explanation(c.runtime, error.Failed));
    for (try rt.await(c.io(), daemon.available(null))) |l| if (std.mem.eql(u8, l.id.slice(), "example.shared")) try testing.expect(!l.byHand and l.repository.optional() == null);
    try testing.expectEqual(2, (try rt.await(c.io(), daemon.uninstallPlugin("example.tools"))).len);

    // The catalog's own file is as if it was installed from it
    const same = try std.fs.path.join(a, &.{ top, "tools-1.0.wrp" });
    try testing.expectEqualStrings("wraith.io", (try rt.await(c.io(), daemon.readPackage(same))).repository.optional().?);
    try testing.expectEqual(1, (try rt.await(c.io(), daemon.installPackage(same))).len);
    try testing.expectEqualStrings("wraith.io", (try rt.await(c.io(), daemon.available(null)))[0].repository.optional().?);
}

test "a game added by hand is one of the site's once it's linked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const pair = installing.keys.generate(io);
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("a picture", &sha, .{});
    const at = try std.fmt.allocPrint(a, "pictures/{s}.jpg", .{&std.fmt.bytesToHex(sha, .lower)});
    try tmp.dir.createDirPath(io, "pictures");
    try tmp.dir.writeFile(io, .{ .sub_path = at, .data = "a picture" });
    const site = try std.fmt.allocPrint(a, "{{\"games\":{{\"other\":{{\"name\":\"Other\"}},\"kai\":{{\"name\":\"Kai\",\"engine\":\"fdk\",\"wide\":\"{s}\"}}}},\"ids\":{{\"kai\":\"kai\",\"steam.1\":\"kai\",\"other\":\"other\"}}}}", .{at});
    for ([_][2][]const u8{ .{ plugins.Index.file_name, "{\"plugins\":[],\"disabled\":[],\"pulled\":[]}" }, .{ "games.json", site } }) |f| {
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.sig", .{f[0]}), .data = &try installing.keys.sign(f[1], &pair.secret) });
    }
    try tmp.dir.createDirPath(io, "My Kai");
    try tmp.dir.writeFile(io, .{ .sub_path = "My Kai/start.exe", .data = "MZ" });

    var r: Running = undefined;
    try r.start("linked", .{ .bin = try std.fs.path.join(a, &.{ top, "bin" }), .catalog = .{ .url = top, .key = &pair.public } });
    defer r.finish();
    var c: Client = undefined;
    try c.connect(r.name(), try commands.unit(testing.allocator));
    defer c.close();
    const daemon = try c.client(C.Daemon, "Wraith.Commands.Daemon");
    try c.line.start();

    const id = try a.dupe(u8, (try rt.await(c.io(), daemon.addGame(try std.fs.path.join(a, &.{ top, "My Kai", "start.exe" })))).id.slice());
    try testing.expect(try rt.await(c.io(), daemon.picture(id, .wide)) == null);
    const listed = try rt.await(c.io(), daemon.siteGames());
    try testing.expectEqual(2, listed.len);
    try testing.expectEqualStrings("kai", listed[0].id.slice());
    try testing.expectEqualStrings("Kai", listed[0].name.slice());
    try testing.expectError(error.NotFound, rt.await(c.io(), daemon.linkGame(id, "nothing")));
    try testing.expectError(error.NotFound, rt.await(c.io(), daemon.linkGame("local.other-1", "kai")));

    // By any of its ids
    try rt.await(c.io(), daemon.linkGame(id, "steam.1"));
    {
        const g = (try rt.await(c.io(), daemon.games()))[0];
        try testing.expectEqualStrings("kai", g.game.optional().?);
        try testing.expectEqualStrings("Kai", g.name.optional().?);
        try testing.expectEqualStrings("fdk", g.engine.get().?.id.slice());
    }
    try testing.expectEqualStrings("a picture", (try rt.await(c.io(), daemon.picture(id, .wide))).?.data.slice());
    {
        var game: Client = undefined;
        try game.connect(r.name(), try link.unit(testing.allocator));
        defer game.close();
        const joining = try game.client(L.Daemon, "Wraith.Link.Daemon");
        try game.line.start();
        const joined = try rt.await(game.io(), joining.join(.{ .pid = 1234, .exe = .from("C:\\example\\start.exe"), .arch = .x64, .version = .from("0.0.0"), .install = .{ .id = .from(id) } }));
        try testing.expectEqualStrings("kai", joined.game.optional().?);
        try testing.expectEqualStrings("fdk", joined.engine.get().?.id.slice());
    }

    try rt.await(c.io(), daemon.linkGame(id, null));
    const g = (try rt.await(c.io(), daemon.games()))[0];
    try testing.expectEqual(null, g.game.optional());
    try testing.expectEqualStrings("My Kai", g.name.optional().?);
}

test "a repository is added, installed from, and removed, and the site's stays" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    var why: []const u8 = "";
    const api = try core.Unit.init(a);
    const files = [_]@import("lib_files").File{
        .{ .path = "plugin.skry", .data = "namespace Example.Tools;\nconst plugin: Wraith.Plugin = { title: \"Tools\", version: \"1.0\" };" },
    };
    const bytes = try plugins.Package.pack(a, &api, &files, &.{}, &why);
    try tmp.dir.createDirPath(io, "mine");
    try tmp.dir.writeFile(io, .{ .sub_path = "mine/tools-1.0.wrp", .data = bytes });
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sha, .{});
    const index = try std.fmt.allocPrint(a, "{{\"plugins\":[{{\"id\":\"example.tools\",\"essential\":true,\"tags\":[\"featured\"],\"releases\":[{{\"manifest\":{s},\"file\":\"tools-1.0.wrp\",\"size\":{d},\"sha256\":\"{s}\",\"date\":\"2026-12-18T00:00:00Z\"}}]}}],\"disabled\":[],\"pulled\":[]}}", .{ try plugins.Package.describe(a, &api, &files, null, &why), bytes.len, &std.fmt.bytesToHex(sha, .lower) });
    try tmp.dir.writeFile(io, .{ .sub_path = "mine/" ++ plugins.Index.file_name, .data = index });
    const at = try std.fs.path.join(a, &.{ top, "mine" });

    // The site can't be had, which stops nothing
    var r: Running = undefined;
    try r.start("repositories", .{ .bin = try std.fs.path.join(a, &.{ top, "bin" }), .catalog = .{ .url = try std.fs.path.join(a, &.{ top, "nowhere" }), .key = "" } });
    defer r.finish();
    var c: Client = undefined;
    try c.connect(r.name(), try commands.unit(testing.allocator));
    defer c.close();
    const daemon = try c.client(C.Daemon, "Wraith.Commands.Daemon");
    try c.line.start();

    try testing.expectError(error.Failed, rt.await(c.io(), daemon.addRepository(top)));
    const added = try rt.await(c.io(), daemon.addRepository(at));
    try testing.expect(!added.isSigned and !added.builtin and added.plugins == 1);
    try testing.expectError(error.Failed, rt.await(c.io(), daemon.addRepository(at)));
    const all = try rt.await(c.io(), daemon.repositories());
    try testing.expectEqual(2, all.len);
    try testing.expect(all[0].builtin and all[0].isSigned and all[0].problem.optional() != null);
    try testing.expect(all[1].problem.optional() == null);

    const listed = try rt.await(c.io(), daemon.available(null));
    try testing.expectEqual(1, listed.len);
    try testing.expectEqualStrings(at, listed[0].repository.optional().?);
    // Only the site's count
    try testing.expect(!listed[0].essential and listed[0].tags.len == 0 and listed[0].page.optional() == null);
    try testing.expectEqual(1, (try rt.await(c.io(), daemon.installPlugin("example.tools", null, at))).len);

    // A game started without third-party plugins has the site's, and one without plugins neither
    var game: Client = undefined;
    try game.connect(r.name(), try link.unit(testing.allocator));
    defer game.close();
    const joined = try game.client(L.Daemon, "Wraith.Link.Daemon");
    try game.line.start();
    var session: L.Session = .{ .pid = 1234, .exe = .from("C:\\example\\game.exe"), .arch = .x64, .version = .from("0.0.0"), .install = .{ .id = .from("example-game") } };
    for ([_][3]usize{ .{ 1, 0, 0 }, .{ 1, 1, 0 } }, 0..) |counts, i| {
        for (std.enums.values(L.PluginsFrom), counts) |from, count| {
            session.pluginsFrom = from;
            try testing.expectEqual(count, (try rt.await(game.io(), joined.join(session))).plugins.len);
        }
        // As if it was the site's
        if (i == 0) try r.write("plugins\\example.tools", ".catalog.json", "{{\"version\":\"1.0\",\"sha256\":\"{s}\",\"repository\":\"{s}\"}}", .{ &std.fmt.bytesToHex(sha, .lower), "wraith.io" });
    }
    const record = std.json.fmt(at, .{});
    try r.write("plugins\\example.tools", ".catalog.json", "{{\"version\":\"1.0\",\"sha256\":\"{s}\",\"repository\":{f}}}", .{ &std.fmt.bytesToHex(sha, .lower), record });

    try testing.expectError(error.Failed, rt.await(c.io(), daemon.removeRepository("wraith.io")));
    try rt.await(c.io(), daemon.removeRepository(at));
    try testing.expectError(error.NotFound, rt.await(c.io(), daemon.removeRepository(at)));
    const left = try rt.await(c.io(), daemon.available(null));
    try testing.expectEqual(1, left.len);
    try testing.expect(!left[0].byHand and left[0].repository.optional() != null and left[0].repositories.len == 0);
    try testing.expectError(error.Failed, rt.await(c.io(), daemon.updatePlugins("example.tools")));
}

/// A game's runtime, as it hears how it should look.
const FakeRuntime = struct {
    runtime: rt.Runtime,
    theme: os.atomic.Value(W.Theme) = .init(.neon),
    reduces_motion: os.atomic.Value(bool) = .init(false),
    entries: [1]W.LogEntry = .{.{ .level = .warn, .at = 5, .scope = .from("example.one"), .message = .from("hello") }},

    /// How many plugins it was given last, once it's given new ones.
    plugins: os.atomic.Value(u32) = .init(0),

    /// How many of the last were dev builds in place of other copies.
    replaced: os.atomic.Value(u32) = .init(0),

    /// How many it's been told to start again, in every list.
    restarted: os.atomic.Value(u32) = .init(0),

    pub fn setLook(f: *FakeRuntime, look: L.Look) Skry.Done {
        f.reduces_motion.store(look.reduceMotion, .release);
        f.theme.store(look.theme, .release);
        return .ready(f.runtime);
    }

    pub fn readLog(f: *FakeRuntime, from: u64) Skry.Promise(W.LogPage) {
        return .ready(f.runtime, .{ .entries = .from(f.entries[@intCast(@min(from, 1))..]), .next = 1 });
    }

    pub fn readShader(_: *FakeRuntime, _: []const u8, _: []const u8) Skry.Promise(skry.Result(W.FilesError, skry.ConstSlice(u8))) {
        return .none;
    }

    pub fn setPlugins(f: *FakeRuntime, found: []L.Found) Skry.Done {
        var replaced: u32 = 0;
        for (found) |x| {
            replaced += @intFromBool(x.replaces.get() != null);
            if (x.restart) _ = f.restarted.fetchAdd(1, .acq_rel);
        }
        f.replaced.store(replaced, .release);
        f.plugins.store(@intCast(found.len), .release);
        return .ready(f.runtime);
    }
};

/// What a game uses, as its runtime would say.
const FakeUsage = struct {
    runtime: rt.Runtime,
    reset: os.atomic.Value(bool) = .init(false),
    heaps: [1]W.HeapUsage = .{.{ .owner = .from("example.one"), .name = .empty, .liveBytes = 64, .peakBytes = 64, .liveAllocs = 1, .allocs = 1 }},

    pub fn figures(f: *FakeUsage) Skry.Promise(W.UsageFigures) {
        return .ready(f.runtime, .{ .heaps = .from(&f.heaps), .timings = .empty, .process = .{ .workingSet = 0, .peakWorkingSet = 0, .privateBytes = 0 } });
    }

    pub fn resetTimings(f: *FakeUsage) Skry.Done {
        f.reset.store(true, .release);
        return .ready(f.runtime);
    }

    pub fn timeCalls(f: *FakeUsage, _: bool) Skry.Done {
        return .ready(f.runtime);
    }

    pub fn trace(f: *FakeUsage, _: []const W.HeapName) Skry.Done {
        return .ready(f.runtime);
    }

    pub fn traces(f: *FakeUsage) Skry.Promise(skry.Slice(W.HeapTrace)) {
        return .ready(f.runtime, &.{});
    }

    pub fn describe(f: *FakeUsage, _: []const usize) Skry.Promise(skry.Slice(skry.String)) {
        return .ready(f.runtime, &.{});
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
    try testing.expectEqual(.neon, told.look.theme);
    const found = told.plugins;
    try testing.expectEqual(2, found.len);
    try testing.expectEqual(.dev, found.slice()[0].source);
    try testing.expect(found.slice()[0].off);
    try testing.expectEqual(.builtin, found.slice()[1].source);
    try testing.expect(!found.slice()[1].off);

    // What it looks like while its proxy starts it with the console
    try r.daemon.proxied.append(testing.allocator, .{ .exe = "c:\\Example\\game.exe", .with = .{ .console = true, .plugins = .builtin } });
    const proxied = try rt.await(game.io(), joined.join(session));
    try testing.expect(proxied.console and proxied.plugins.len == 1);
    try testing.expectEqual(.builtin, proxied.plugins.slice()[0].source);
    _ = r.daemon.proxied.pop();
    try testing.expectEqual(2, (try rt.await(game.io(), joined.join(session))).plugins.len);

    // Turned on in the game and saved
    try rt.await(game.io(), joined.setPlugin("example.mine", true));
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
    try testing.expectEqual(1234, sessions[0].pid);
    try testing.expectEqualStrings("example-game", sessions[0].install.id.slice());

    const listed = try rt.await(cli.io(), daemon.plugins(1234));
    try testing.expectEqual(1, listed.len);
    try testing.expectEqualStrings("example.one", listed[0].id.slice());
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.plugins(99)));

    try testing.expectEqual(.neon, (try rt.await(cli.io(), daemon.machine())).theme);
    const seen = (try rt.await(cli.io(), daemon.changes(0))).change;
    try rt.await(cli.io(), daemon.setTheme(.ember));
    try testing.expect((try rt.await(cli.io(), daemon.changes(seen))).machine);
    try testing.expectEqual(.ember, (try rt.await(cli.io(), daemon.machine())).theme);
    for (0..6000) |_| {
        if (fake_runtime.theme.load(.acquire) == .ember) break;
        os.thread.sleepMs(10);
    } else return error.NotHeard;
    for ([_]bool{ true, false }) |on| {
        try rt.await(cli.io(), daemon.setReduceMotion(on));
        try testing.expectEqual(on, (try rt.await(cli.io(), daemon.machine())).reduceMotion);
        for (0..6000) |_| {
            if (fake_runtime.reduces_motion.load(.acquire) == on) break;
            os.thread.sleepMs(10);
        } else return error.NotHeard;
    }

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
    const picked = try rt.await(cli.io(), daemon.useInstalled("wraith.shell", true));
    try testing.expect(picked[1].plugins.slice()[0].usesInstalled);
    try waitFor(&fake_runtime.replaced, 0);
    _ = try rt.await(cli.io(), daemon.useInstalled("wraith.shell", false));
    try waitFor(&fake_runtime.replaced, 1);

    // Nor does anything in a dev folder that's off
    _ = try rt.await(cli.io(), daemon.setDevFolder(shell, false));
    try waitFor(&fake_runtime.replaced, 0);
    try testing.expectEqual(3, fake_runtime.plugins.load(.acquire));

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
    try rt.await(game.io(), joined.reloadPlugins("wraith.tools"));
    try waitFor(&fake_runtime.restarted, before + 1);
    try rt.await(cli.io(), daemon.reloadPlugins(1234, null));
    try waitFor(&fake_runtime.restarted, before + 4);
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.reloadPlugins(1234, "example.nope")));
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.reloadPlugins(99, null)));

    const page = try rt.await(cli.io(), daemon.readLog(1234, 0));
    try testing.expectEqual(1, page.next);
    try testing.expectEqual(.warn, page.entries.slice()[0].level);
    try testing.expectEqualStrings("hello", page.entries.slice()[0].message.slice());
    try testing.expectEqual(0, (try rt.await(cli.io(), daemon.readLog(1234, 1))).entries.len);
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.readLog(99, 0)));
    r.daemon.logged.write(.info, "wraith.daemon", "started");
    const its = try rt.await(cli.io(), daemon.readLog(null, 0));
    try testing.expectEqualStrings("started", its.entries.slice()[0].message.slice());

    const figures = try rt.await(cli.io(), daemon.usage(1234));
    try testing.expectEqualStrings("example.one", figures.heaps.slice()[0].owner.slice());
    try testing.expectEqual(64, figures.heaps.slice()[0].liveBytes);
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.usage(99)));
    try rt.await(cli.io(), daemon.resetTimings(1234));
    try testing.expect(used.reset.load(.acquire));
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.resetTimings(99)));
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.dump(99, "C:\\example.dmp")));

    try rt.await(cli.io(), daemon.setPlugin("example-game", "example.one", false));
    try testing.expectEqualStrings("example.one", fake.set_id[0..fake.set_len.load(.acquire)]);
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.setPlugin("example-game", "example.two", false)));
    // Not running, so only saved
    try rt.await(cli.io(), daemon.setPlugin("example-other", "example.one", false));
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
    _ = try rt.await(cli.io(), daemon.devAdd(mine));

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

    _ = try rt.await(cli.io(), daemon.setDevPluginReloads("example.mine", false));
    const before = fake_runtime.restarted.load(.acquire);
    try r.write("dev\\mine", "plugin.skry", "namespace example.mine;\nconst plugin: Wraith.Plugin = {{ title: \"Still\", version: \"1.0.0\" }};", .{});
    os.thread.sleepMs(1500);
    try testing.expectEqual(before, fake_runtime.restarted.load(.acquire));
}

/// The fake game at `arch`, if it's built.
/// Copies of `games` in `folder`, as a daemon follows a game that starts over, and would join another test's.
fn gamesOf(r: *Running, a: std.mem.Allocator, folder: []const u8, games: [2]?[]const u8) ![2]?[]const u8 {
    var copies: [2]?[]const u8 = .{ null, null };
    for (games, &copies) |at, *copy| if (at) |from| {
        copy.* = try std.fs.path.join(a, &.{ r.home, folder, std.fs.path.basename(from) });
        try std.Io.Dir.cwd().copyFile(from, std.Io.Dir.cwd(), copy.*.?, testing.io, .{ .make_path = true });
    };
    return copies;
}

fn gameAt(comptime arch: []const u8) ?[]const u8 {
    return if (@hasDecl(test_boot, "game_" ++ arch)) @field(test_boot, "game_" ++ arch) else null;
}

/// The fake plugin at `arch`, if it's built.
fn fakeAt(comptime arch: []const u8) ?[]const u8 {
    return if (@hasDecl(test_boot, "fake_" ++ arch)) @field(test_boot, "fake_" ++ arch) else null;
}

/// Waits until `n` games have Wraith attached.
fn waitSessions(c: *Client, daemon: C.Daemon, n: usize) !void {
    for (0..3000) |_| {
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

        const in = try rt.await(cli.io(), daemon.inject(pid, false, null));
        try testing.expectEqual(game.pid, in.pid);
        try testing.expectEqualStrings(arch, @tagName(in.arch));
        try testing.expect(!in.reloaded);
        try waitSessions(&cli, daemon, 1);
        try testing.expectEqual(0, (try rt.await(cli.io(), daemon.plugins(game.pid))).len);
        const figures = try rt.await(cli.io(), daemon.usage(game.pid));
        try testing.expect(figures.heaps.len > 5 and figures.process.privateBytes > 0);
        // Being in a game that draws with nothing loads nothing that draws
        var modules: os.process.Modules = try .init(game.pid);
        defer modules.deinit();
        while (modules.next()) |name| for ([_][]const u8{ "d3d", "dxgi", "opengl32", "vulkan" }) |drawing| if (std.ascii.startsWithIgnoreCase(name, drawing)) {
            std.debug.print("{s} loaded\n", .{name});
            return error.TestUnexpectedResult;
        };

        // In already, so it reloads
        try testing.expect((try rt.await(cli.io(), daemon.inject(pid, false, null))).reloaded);
        try waitSessions(&cli, daemon, 1);

        try rt.await(cli.io(), daemon.unload(game.pid));
        try waitSessions(&cli, daemon, 0);
        try testing.expectError(error.NotOurs, rt.await(cli.io(), daemon.unload(game.pid)));
        try testing.expectError(error.NotOurs, rt.await(cli.io(), daemon.reloadWraith(game.pid)));
    }
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.inject("no-such-game.example", false, null)));

    // A stop takes Wraith out of games
    const game = try os.process.spawn(testing.allocator, (games[0] orelse games[1]).?, &.{}, .{});
    defer game.close();
    defer game.kill();
    var buf: [16]u8 = undefined;
    _ = try rt.await(cli.io(), daemon.inject(try std.fmt.bufPrint(&buf, "{d}", .{game.pid}), false, null));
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
        _ = try rt.await(cli.io(), daemon.inject(try std.fmt.allocPrint(a, "{d}", .{game.pid}), false, null));
        try waitSession(&cli, daemon, game.pid);
        const drawn = for (0..3000) |_| {
            const figures = try rt.await(cli.io(), daemon.usage(game.pid));
            const calls = for (figures.timings.slice()) |t| {
                if (t.kind == .phase and std.mem.eql(u8, t.owner.slice(), "example.fake") and std.mem.eql(u8, t.name.slice(), "after DrawUi")) break t.calls;
            } else 0;
            if (calls > 20) break true;
            os.thread.sleepMs(20);
        } else false;
        try testing.expect(drawn);
        try rt.await(cli.io(), daemon.unload(game.pid));
        try testing.expect(!os.process.exitsWithin(game.pid, 300));
    }
}

/// Whether `pid` is among the games running Wraith, polling a while.
fn waitSession(c: *Client, daemon: C.Daemon, pid: u32) !void {
    for (0..3000) |_| {
        for ((try rt.await(c.io(), daemon.sessions()))) |s| if (s.pid == pid) return;
        os.thread.sleepMs(20);
    }
    std.debug.print("game {d} didn't join, and {s}\n", .{ pid, if (os.process.exitsWithin(pid, 0)) "is gone" else if (try hasWraith(pid)) "has Wraith loaded" else "runs without Wraith" });
    return error.TimedOut;
}

fn hasWraith(pid: u32) !bool {
    var modules: os.process.Modules = try .init(pid);
    defer modules.deinit();
    while (modules.next()) |name| if (std.ascii.startsWithIgnoreCase(name, "wraith_")) return true;
    return false;
}

test "a game that can't reach its daemon says so in a console and its log" {
    const sys = os.sys;
    const Console = sys.Win32.System.Console;
    const FileSystem = sys.Win32.Storage.FileSystem;
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("x64"), gameAt("x86") };
    try r.start("nobody", .{ .bin = std.fs.path.dirname((games[0] orelse games[1]).?).? });
    defer r.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loader: boot.Loader = .{ .gpa = testing.allocator, .bin = r.daemon.options.bin, .pipe = "daemon-test-of-nobody", .copies = &r.daemon.copies };
    for (games) |at| {
        const game = try os.process.spawn(testing.allocator, at orelse continue, &.{}, .{ .detached = true });
        defer game.close();
        defer game.kill();
        _ = try loader.load(game.pid, .running, .{});

        // A process has only one console, so ours goes for now
        _ = Console.FreeConsole();
        defer {
            _ = Console.FreeConsole();
            _ = Console.AttachConsole(Console.ATTACH_PARENT_PROCESS);
        }
        const said = for (0..3000) |_| {
            if (sys.ok(Console.AttachConsole(game.pid))) {
                defer _ = Console.FreeConsole();
                const access: sys.Win32.Foundation.GENERIC_ACCESS_RIGHTS = .{ .GENERIC_READ = true, .GENERIC_WRITE = true };
                const out = FileSystem.CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$"), @bitCast(access), .{ .FILE_SHARE_READ = true, .FILE_SHARE_WRITE = true }, null, .OPEN_EXISTING, .{}, sys.none(sys.Win32.Foundation.HANDLE));
                defer _ = sys.Win32.Foundation.CloseHandle(out);
                var shown: [16 << 10]u16 = undefined;
                var n: u32 = 0;
                if (sys.ok(Console.ReadConsoleOutputCharacterW(out, @ptrCast(&shown), shown.len, .{ .X = 0, .Y = 0 }, &n)) and std.mem.find(u16, shown[0..n], std.unicode.utf8ToUtf16LeStringLiteral("can't reach the daemon: NotFound")) != null) break true;
            }
            os.thread.sleepMs(20);
        } else false;
        try testing.expect(said);

        const stem = std.fs.path.stem(at.?);
        const log = try std.fs.path.join(a, &.{ try (try core.Roots.ofUser(a)).logs(a, stem), try std.fmt.allocPrint(a, "{s}-{d}.log", .{ stem, game.pid }) });
        try boot.unload(testing.allocator, game.pid);
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, log, a, .unlimited);
        try std.Io.Dir.cwd().deleteFile(testing.io, log);
        try testing.expect(std.mem.find(u8, text, "can't reach the daemon: NotFound") != null);
    }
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
        _ = try rt.await(cli.io(), daemon.inject(try std.fmt.allocPrint(a, "{d}", .{game.pid}), false, null));
        try waitSession(&cli, daemon, game.pid);
        // For it to hear where its reports go
        os.thread.sleepMs(500);

        // A thread running outside any module
        const thread = sys.opt(Threading.CreateRemoteThread(game.handle, null, 0, @ptrFromInt(0x10), null, 0, null)) orelse return error.NoThread;
        defer _ = sys.Win32.Foundation.CloseHandle(thread);
        const window = for (0..3000) |_| {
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
        try rt.await(cli.io(), daemon.dump(game.pid, dump));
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
        const in = try rt.await(cli.io(), daemon.launch(exe, &args, false, .anywhere));
        defer _ = os.process.kill(in.pid);
        try waitSession(&cli, daemon, in.pid);
        try expectTitled("fullscreen", in.pid);
        for (0..2) |_| {
            try rt.await(cli.io(), daemon.reloadWraith(in.pid));
            // A few frames on, so it isn't from before
            os.thread.sleepMs(200);
            try expectTitled("fullscreen", in.pid);
        }
        // Nothing says otherwise, so it's the real one
        try rt.await(cli.io(), daemon.unload(in.pid));
        try expectTitled("windowed", in.pid);
        try testing.expectError(error.NotOurs, rt.await(cli.io(), daemon.reloadWraith(in.pid)));
    }
}

/// Waits a while for the fake game `pid` to title its window so.
fn expectTitled(says: []const u8, pid: u32) !void {
    const began = os.time.unix();
    while (os.time.unix() - began < 20_000) {
        if (isTitled(says, pid)) return;
        os.thread.sleepMs(20);
    }
    const now = for ([_][]const u8{ "fullscreen", "windowed" }) |x| {
        if (isTitled(x, pid)) break x;
    } else if (os.process.exitsWithin(pid, 0)) "gone" else "without a window";
    std.debug.print("game {d} should be {s}, but is {s}\n", .{ pid, says, now });
    return error.WrongTitle;
}

fn isTitled(says: []const u8, pid: u32) bool {
    var buf: [64]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, "{s} {d}", .{ says, pid }) catch unreachable;
    var wide: [64:0]u16 = @splat(0);
    _ = std.unicode.utf8ToUtf16Le(&wide, title) catch unreachable;
    return os.sys.opt(os.sys.Win32.UI.WindowsAndMessaging.FindWindowW(null, &wide)) != null;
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

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (try gamesOf(&r, a, "launched", games), [_][]const u8{ "x64", "x86" }) |at, arch| {
        const full = at orelse continue;
        var first = [_]skry.String{.from("--wraith-first")};
        const in = try rt.await(cli.io(), daemon.launch(full, &first, false, .anywhere));
        defer _ = os.process.kill(in.pid);
        // It ends at once if its own code ran first
        try testing.expect(!os.process.exitsWithin(in.pid, 500));
        try testing.expectEqualStrings(arch, @tagName(in.arch));
        try waitSession(&cli, daemon, in.pid);
        try rt.await(cli.io(), daemon.unload(in.pid));
    }
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.launch("game.exe", &.{}, false, .anywhere)));

    // Of names no other test's have, as one's watched for by name
    const folder = try std.fs.path.join(a, &.{ r.home, "waited" });
    var copies: [2]?[]const u8 = .{ null, null };
    for (games, &copies) |at, *copy| if (at) |from| {
        copy.* = try std.fs.path.join(a, &.{ folder, try std.fmt.allocPrint(a, "waited_{s}", .{std.fs.path.basename(from)}) });
        try std.Io.Dir.cwd().copyFile(from, std.Io.Dir.cwd(), copy.*.?, testing.io, .{ .make_path = true });
    };
    const exe = (copies[0] orelse copies[1]).?;
    // By name, `.exe` left off
    const name = std.fs.path.stem(exe);
    const waiting = daemon.watch(name, false, .anywhere);
    os.thread.sleepMs(200);
    const game = try os.process.spawn(testing.allocator, exe, &.{}, .{});
    defer game.close();
    defer game.kill();
    const in = try rt.awaitFor(cli.io(), waiting, seconds(60));
    try testing.expectEqual(game.pid, in.pid);
    try waitSession(&cli, daemon, game.pid);

    // Before its own code, as one we start. Paused until it's surely been seen
    for (copies) |at| {
        const full = at orelse continue;
        const seen = daemon.watch(full, false, .anywhere);
        const also = daemon.watch(full, false, .anywhere);
        os.thread.sleepMs(200);
        const early = try os.process.spawn(testing.allocator, full, &.{"--wraith-first"}, .{ .paused = true });
        defer early.close();
        defer early.kill();
        os.thread.sleepMs(200);
        early.go();
        for ([_]@TypeOf(seen){ seen, also }) |x| try testing.expectEqual(early.pid, (try rt.awaitFor(cli.io(), x, seconds(60))).pid);
        try testing.expect(!os.process.exitsWithin(early.pid, 500));
    }

    // From a folder, followed as it starts over
    const followed = daemon.watch(folder, false, .anywhere);
    os.thread.sleepMs(200);
    const first = try os.process.spawn(testing.allocator, exe, &.{}, .{});
    defer first.close();
    defer first.kill();
    try testing.expectEqual(first.pid, (try rt.awaitFor(cli.io(), followed, seconds(60))).pid);
    first.kill();
    const again = try os.process.spawn(testing.allocator, exe, &.{}, .{});
    defer again.close();
    defer again.kill();
    try waitSession(&cli, daemon, again.pid);

    // Given up on, which cancels it
    try testing.expectError(error.Timeout, rt.awaitFor(cli.io(), daemon.watch("no-such-game.example", false, .anywhere), seconds(0.2)));
}

test "a packed game's plugins start once it makes a window, and it can be left before" {
    var r: Running = undefined;
    const games = [_]?[]const u8{ gameAt("x64"), gameAt("x86") };
    const bin = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.fs.path.dirname((games[0] orelse games[1]).?).?, testing.allocator);
    defer testing.allocator.free(bin);
    try r.start("packed", .{ .bin = bin });
    defer r.finish();
    const folder = try r.plugin("packs", "example.packs");
    defer testing.allocator.free(folder);
    try r.write("packs", "plugin.skry",
        \\namespace Example.Packs;
        \\const plugin: Wraith.Plugin = {{ title: "Packs", version: "1.0.0" }};
        \\targets Games {{ [Wraith.Packed, Wraith.Exes({{ "game_x64.exe", "game_x86.exe" }})] Packs }}
    , .{});
    try r.daemon.settings.addDev(folder);
    var cli: Client = undefined;
    try cli.connect(r.name(), try commands.unit(testing.allocator));
    defer cli.close();
    const daemon = try cli.client(C.Daemon, "Wraith.Commands.Daemon");
    try cli.line.start();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (try gamesOf(&r, arena.allocator(), "launched", games)) |at| {
        const full = at orelse continue;
        var opens = [_]skry.String{.from("--opens")};
        for ([_]bool{ false, true }) |leaves| {
            const in = try rt.await(cli.io(), daemon.launch(full, &opens, false, .anywhere));
            defer _ = os.process.kill(in.pid);
            try waitSession(&cli, daemon, in.pid);
            os.thread.sleepMs(300);
            try testing.expectEqual(.found, try stateOf(&cli, daemon, in.pid, "example.packs"));
            if (leaves) {
                try rt.await(cli.io(), daemon.unload(in.pid));
                try testing.expect(!os.process.exitsWithin(in.pid, 200));
                continue;
            }
            const open = try opening(in.pid);
            defer _ = os.sys.Win32.Foundation.CloseHandle(open);
            _ = os.sys.Win32.System.Threading.SetEvent(open);
            for (0..3000) |_| {
                if (try stateOf(&cli, daemon, in.pid, "example.packs") == .running) break;
                os.thread.sleepMs(20);
            } else return error.NotStarted;
            try rt.await(cli.io(), daemon.unload(in.pid));
            try testing.expect(!os.process.exitsWithin(in.pid, 200));
        }
    }
}

fn stateOf(c: *Client, daemon: C.Daemon, pid: u32, id: []const u8) !W.PluginState {
    for (try rt.await(c.io(), daemon.plugins(pid))) |p| if (std.mem.eql(u8, p.id.slice(), id)) return p.state;
    return error.NotListed;
}

/// What a game started with `--opens` waits for.
fn opening(pid: u32) !os.sys.Win32.Foundation.HANDLE {
    var buf: [64]u8 = undefined;
    var name: [64:0]u16 = @splat(0);
    _ = try std.unicode.utf8ToUtf16Le(&name, try std.fmt.bufPrint(&buf, "Local\\Wraith.Opens.{d}", .{pid}));
    return os.sys.opt(os.sys.Win32.System.Threading.CreateEventW(null, os.sys.of(true), os.sys.of(false), &name)) orelse error.NoEvent;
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

        try testing.expectEqual(null, rt.await(cli.io(), daemon.proxy(exe)));
        const put = try rt.await(cli.io(), daemon.addProxy(exe, null, false));
        try testing.expectEqual(.version, put.dll);
        try testing.expectEqualStrings(arch, @tagName(put.arch));

        // Started by anyone: it ends at once if its own code ran before Wraith was in
        const game = try os.process.spawn(testing.allocator, exe, &.{"--wraith-first"}, .{});
        // One left running holds the test's output open, and the build waits on it
        errdefer _ = os.process.kill(game.pid);
        try testing.expect(!os.process.exitsWithin(game.pid, 500));
        try waitSession(&cli, daemon, game.pid);
        // Its DLL's in use
        try testing.expectError(error.Denied, rt.await(cli.io(), daemon.removeProxy(exe)));
        // Out, though the proxy loaded it
        try rt.await(cli.io(), daemon.unload(game.pid));
        try testing.expectError(error.NotOurs, boot.unload(testing.allocator, game.pid));
        game.kill();
        _ = os.process.exitsWithin(game.pid, 5000);
        game.close();

        // Started by us, the proxy still does it, with the game's arguments
        var first = [_]skry.String{.from("--wraith-first")};
        const in = try rt.awaitFor(cli.io(), daemon.launch(exe, &first, false, .anywhere), seconds(60));
        errdefer _ = os.process.kill(in.pid);
        try testing.expect(!os.process.exitsWithin(in.pid, 500));
        try testing.expectEqualStrings(arch, @tagName(in.arch));
        _ = os.process.kill(in.pid);
        _ = os.process.exitsWithin(in.pid, 5000);

        const added = try rt.await(cli.io(), daemon.addGame(exe));
        const id = try testing.allocator.dupe(u8, added.id.slice());
        defer testing.allocator.free(id);
        // It waits for a game that ends to start again, so one that crashes is given up on here
        const played = try rt.awaitFor(cli.io(), daemon.play(id, null, false, false, false, .anywhere), seconds(60));
        errdefer _ = os.process.kill(played.pid);
        try waitSession(&cli, daemon, played.pid);
        _ = os.process.kill(played.pid);
        _ = os.process.exitsWithin(played.pid, 5000);

        // Without Wraith once, though the proxy's there
        try rt.await(cli.io(), daemon.playWithout(id, null, false, &.{}));
        const alone = for (0..3000) |_| {
            if (try boot.pidOfExe(testing.allocator, exe)) |pid| break pid;
            os.thread.sleepMs(20);
        } else return error.NotStarted;
        errdefer _ = os.process.kill(alone);
        try testing.expect(!os.process.exitsWithin(alone, 1000));
        try testing.expectError(error.NotOurs, boot.unload(testing.allocator, alone));
        _ = os.process.kill(alone);
        _ = os.process.exitsWithin(alone, 5000);

        // Watching for it too, so whichever is first, it only attaches once
        const waiting = daemon.watch(exe, false, .anywhere);
        os.thread.sleepMs(200);
        const watched = try os.process.spawn(testing.allocator, exe, &.{}, .{});
        errdefer _ = os.process.kill(watched.pid);
        try testing.expectEqual(watched.pid, (try rt.awaitFor(cli.io(), waiting, seconds(60))).pid);
        try waitSession(&cli, daemon, watched.pid);
        os.thread.sleepMs(200);
        try rt.await(cli.io(), daemon.unload(watched.pid));
        try testing.expectError(error.NotOurs, boot.unload(testing.allocator, watched.pid));
        watched.kill();
        _ = os.process.exitsWithin(watched.pid, 5000);
        watched.close();

        try rt.await(cli.io(), daemon.removeProxy(exe));
        try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.removeProxy(exe)));

        // One that's only there while it's waited for or runs, however it's started
        try testing.expect(!try rt.await(cli.io(), daemon.startsWithProxy(id)));
        // As a plugin that's on says, unless the player picks
        const starts = try r.plugin("starts", "example.starts");
        defer testing.allocator.free(starts);
        try r.daemon.settings.addDev(starts);
        try r.write("starts", "plugin.skry", "namespace Example.Starts;\nuse Wraith;\nconst plugin: Wraith.Plugin = {{ title: \"Starts\", version: \"1.0\" }};\ntargets Game {{ [StartWithProxy, Exes(\"game.exe\")] One }}", .{});
        try testing.expect(try rt.await(cli.io(), daemon.startsWithProxy(id)));
        try r.daemon.settings.setOff(id, "example.starts", true);
        try testing.expect(!try rt.await(cli.io(), daemon.startsWithProxy(id)));
        try r.daemon.settings.setOff(id, "example.starts", false);
        try rt.await(cli.io(), daemon.setStartsWithProxy(id, false));
        try testing.expect(!try rt.await(cli.io(), daemon.startsWithProxy(id)));
        try r.daemon.settings.removeDev(starts);
        try rt.await(cli.io(), daemon.setStartsWithProxy(id, true));
        try testing.expect(try rt.await(cli.io(), daemon.startsWithProxy(id)));
        r.daemon.temporary.after_ms = 0;
        const beside = try std.fs.path.join(testing.allocator, &.{ r.home, arch, "version.dll" });
        defer testing.allocator.free(beside);
        const lent = daemon.watch(exe, false, .anywhere);
        try waitThere(beside, true);
        try testing.expectEqual(null, rt.await(cli.io(), daemon.proxy(exe)));
        const once = try os.process.spawn(testing.allocator, exe, &.{"--wraith-first"}, .{});
        errdefer _ = os.process.kill(once.pid);
        try testing.expectEqual(once.pid, (try rt.awaitFor(cli.io(), lent, seconds(60))).pid);
        try testing.expect(!os.process.exitsWithin(once.pid, 1500));
        try waitThere(beside, true);
        once.kill();
        once.close();
        try waitThere(beside, false);
        const said = try std.fs.path.join(testing.allocator, &.{ r.home, arch, "wraith_path.txt" });
        defer testing.allocator.free(said);
        try waitThere(said, false);
    }

    // As in Program Files, till the helper lets us. It asks for no administrator, as the folder's ours
    try r.tmp.dir.createDirPath(testing.io, "locked");
    const locked = try std.fs.path.join(testing.allocator, &.{ r.home, "locked", "game.exe" });
    defer testing.allocator.free(locked);
    try std.Io.Dir.cwd().copyFile((games[0] orelse games[1]).?, std.Io.Dir.cwd(), locked, testing.io, .{});
    try testing.expect(!try rt.await(cli.io(), daemon.proxyBlocked(locked)));
    try os.access.tests.lock(std.fs.path.dirname(locked).?);
    defer os.access.tests.unlock(std.fs.path.dirname(locked).?);
    try testing.expect(try rt.await(cli.io(), daemon.proxyBlocked(locked)));
    try testing.expectError(error.Denied, rt.await(cli.io(), daemon.addProxy(locked, null, false)));
    const helper = try std.fs.path.join(testing.allocator, &.{ bin, "utils", if (games[0] != null) "wraith-helper_x64.exe" else "wraith-helper_x86.exe" });
    defer testing.allocator.free(helper);
    const sid = try os.user.sidAlloc(testing.allocator);
    defer testing.allocator.free(sid);
    try testing.expectEqual(0, try ranWith(helper, &.{ "--allow", sid, locked }));
    try testing.expect(!try rt.await(cli.io(), daemon.proxyBlocked(locked)));
    try testing.expect(try rt.await(cli.io(), daemon.allowProxy(locked)));
    _ = try rt.await(cli.io(), daemon.addProxy(locked, null, false));
    try rt.await(cli.io(), daemon.removeProxy(locked));

    // Not into one with anti-cheat, unless asked
    try r.tmp.dir.createDirPath(testing.io, "guarded/EasyAntiCheat");
    const guarded = try std.fs.path.join(testing.allocator, &.{ r.home, "guarded", "game.exe" });
    defer testing.allocator.free(guarded);
    try std.Io.Dir.cwd().copyFile((games[0] orelse games[1]).?, std.Io.Dir.cwd(), guarded, testing.io, .{});
    try testing.expectError(error.AntiCheat, rt.await(cli.io(), daemon.addProxy(guarded, null, false)));
    try testing.expectEqual(.winmm, (try rt.await(cli.io(), daemon.addProxy(guarded, .winmm, true))).dll);
}

/// What `exe` ends with.
fn ranWith(exe: []const u8, args: []const []const u8) !u32 {
    const process = try os.process.spawn(testing.allocator, exe, args, .{ .detached = true });
    defer process.close();
    if (!os.process.exitsWithin(process.pid, 10_000)) return error.TimedOut;
    return process.exitCode().?;
}

/// Till the file at `path` is there, or isn't.
fn waitThere(path: []const u8, there: bool) !void {
    for (0..1500) |_| {
        const is = if (std.Io.Dir.cwd().access(testing.io, path, .{})) |_| true else |_| false;
        if (is == there) return;
        os.thread.sleepMs(20);
    }
    return error.TimedOut;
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
    playInstalled(&r, &cli, daemon, built, games[0] != null) catch |err| {
        cli.say(err);
        return err;
    };
}

/// A library's in a game's list only with what needs it, and in the whole list either way.
fn listsLibrary(r: *Running, cli: *Client, daemon: C.Daemon, game: []const u8) !void {
    defer r.tmp.dir.deleteTree(testing.io, "plugins") catch {};
    try r.tmp.dir.createDirPath(testing.io, "plugins/tiles");
    try r.tmp.dir.createDirPath(testing.io, "plugins/maker");
    try r.write("plugins/tiles", "plugin.skry", "namespace Example.Tiles;\nconst plugin: Wraith.Plugin = {{ title: \"Tiles\", version: \"1.0\", library: true }};", .{});
    try testing.expectEqual(1, (try rt.await(cli.io(), daemon.available(null))).len);
    try testing.expectEqual(0, (try rt.await(cli.io(), daemon.available(game))).len);
    try r.write("plugins/maker", "plugin.skry", "namespace Example.Maker;\nconst plugin: Wraith.Plugin = {{ title: \"Maker\", version: \"1.0\", depends: {{ {{ id: \"example.tiles\" }} }} }};", .{});
    const listed = try rt.await(cli.io(), daemon.available(game));
    try testing.expectEqual(2, listed.len);
    try testing.expectEqualStrings("example.maker", listed[0].id.slice());
    try testing.expectEqualStrings("example.tiles", listed[1].id.slice());
}

/// In a game's list, the plugin another runs in place of names it. In the whole list none does.
fn listsSuperseded(r: *Running, cli: *Client, daemon: C.Daemon, game: []const u8) !void {
    defer r.tmp.dir.deleteTree(testing.io, "plugins") catch {};
    try r.tmp.dir.createDirPath(testing.io, "plugins/base");
    try r.tmp.dir.createDirPath(testing.io, "plugins/fix");
    try r.write("plugins/base", "plugin.skry", "namespace Example.Base;\nconst plugin: Wraith.Plugin = {{ title: \"Base\", version: \"1.0\" }};", .{});
    try r.write("plugins/fix", "plugin.skry", "namespace Example.Fix;\nconst plugin: Wraith.Plugin = {{ title: \"Fix\", version: \"1.0\", supersedes: {{ \"example.base\" }} }};", .{});
    for ([_]?[]const u8{ game, null }, [_]?[]const u8{ "Fix", null }) |of, by| {
        const listed = try rt.await(cli.io(), daemon.available(of));
        try testing.expectEqual(2, listed.len);
        for (listed) |l| {
            const said = if (std.mem.eql(u8, l.id.slice(), "example.base")) by else null;
            if (said) |title| try testing.expectEqualStrings(title, l.supersededBy.optional() orelse "") else try testing.expect(l.supersededBy.optional() == null);
        }
    }
}

fn playInstalled(r: *Running, cli: *Client, daemon: C.Daemon, built: []const u8, is_x64: bool) !void {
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
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.addGame("game.exe")));
    const one = try rt.await(cli.io(), daemon.addGame(plain));
    try testing.expect(one.added);
    var id_buf: [64]u8 = undefined;
    const id = id_buf[0..one.id.len];
    @memcpy(id, one.id.slice());
    // Listed already
    try testing.expectEqualStrings(id, (try rt.await(cli.io(), daemon.addGame(plain))).id.slice());
    try listsLibrary(r, cli, daemon, id);
    try listsSuperseded(r, cli, daemon, id);
    const other = try rt.await(cli.io(), daemon.addGame(guarded));
    var other_buf: [64]u8 = undefined;
    const other_id = other_buf[0..other.id.len];
    @memcpy(other_id, other.id.slice());

    // What their files say is there without playing them
    const listed = try rt.await(cli.io(), daemon.games());
    try testing.expectEqual(2, listed.len);
    for (listed) |g| {
        try testing.expectEqual(null, g.lastPlayed.get());
        try testing.expectEqual(if (is_x64) W.Arch.x64 else .x86, g.arch.get().?);
        try testing.expectEqual(@intFromBool(std.mem.eql(u8, g.id.slice(), other_id)), g.anticheat.len);
    }

    const exes = try rt.await(cli.io(), daemon.exes(id));
    try testing.expectEqual(1, exes.len);
    try testing.expectEqualStrings("game.exe", std.fs.path.basename(exes[0].path.slice()));
    try testing.expect(exes[0].store);
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.exes("example-none")));

    // Only Steam games have pictures so far
    try testing.expectEqual(null, rt.await(cli.io(), daemon.picture(id, .tall)));
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.picture("example-none", .wide)));
    const machine = try rt.await(cli.io(), daemon.machine());
    try testing.expect(std.fs.path.isAbsolute(machine.cli.dir.slice()));
    try testing.expectStringEndsWith(machine.startup.command.slice(), "wraith-launcher.exe\" --tray");

    const in = try rt.await(cli.io(), daemon.play(id, null, false, false, false, .anywhere));
    defer _ = os.process.kill(in.pid);
    try testing.expectEqual(0, (try rt.await(cli.io(), daemon.starting())).len);
    try waitSession(cli, daemon, in.pid);
    const running = try rt.await(cli.io(), daemon.processes(true));
    for (running) |p| {
        if (p.pid != in.pid) continue;
        try testing.expectEqualStrings("game.exe", p.name.slice());
        try testing.expectEqual(in.arch, p.arch.get().?);
        break;
    } else return error.TestNotListed;
    // The box has none, so this only checks it answers
    try testing.expectEqual(0, (try rt.await(cli.io(), daemon.anticheat())).len);
    for ((try rt.await(cli.io(), daemon.games()))) |g| {
        try testing.expectEqual(std.mem.eql(u8, g.id.slice(), id), g.lastPlayed.get() != null);
    }
    // Out, then into it as it runs, then reloaded
    try testing.expectEqual(0, (try rt.await(cli.io(), daemon.attachable())).len);
    try rt.await(cli.io(), daemon.unload(in.pid));
    for (0..3000) |_| {
        if ((try rt.await(cli.io(), daemon.attachable())).len > 0) break;
        os.thread.sleepMs(20);
    }
    const without = try rt.await(cli.io(), daemon.attachable());
    try testing.expectEqual(1, without.len);
    try testing.expectEqualStrings(id, without[0].id.slice());
    try testing.expectEqual(in.pid, without[0].pid);
    const back = try rt.await(cli.io(), daemon.attach(id, null, false, false));
    try testing.expectEqual(in.pid, back.pid);
    try testing.expect(!back.reloaded);
    try testing.expect((try rt.await(cli.io(), daemon.attach(id, null, false, false))).reloaded);
    try testing.expectError(error.AntiCheat, rt.await(cli.io(), daemon.attach(other_id, null, false, false)));
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.attach(other_id, null, false, true)));
    try testing.expectError(error.AntiCheat, rt.await(cli.io(), daemon.play(other_id, null, false, false, false, .anywhere)));
    try testing.expectEqualStrings("guarded has anti-cheat (Easy Anti-Cheat)", rt.explanation(cli.runtime, error.AntiCheat));
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.play("example-none", null, false, false, false, .anywhere)));
    try testing.expectEqualStrings("no game example-none is installed", rt.explanation(cli.runtime, error.NotFound));

    // Without plugins, which reloading keeps
    _ = os.process.kill(in.pid);
    _ = os.process.exitsWithin(in.pid, 5000);
    const bare = try rt.await(cli.io(), daemon.play(id, null, false, false, false, .builtin));
    defer _ = os.process.kill(bare.pid);
    try waitSession(cli, daemon, bare.pid);
    try testing.expect((try rt.await(cli.io(), daemon.attach(id, null, false, false))).reloaded);
    try waitSession(cli, daemon, bare.pid);
    for ((try rt.await(cli.io(), daemon.sessions()))) |x| if (x.pid == bare.pid) try testing.expectEqual(.builtin, x.pluginsFrom);

    // By an exe the store wouldn't start
    const missing = try std.fs.path.join(testing.allocator, &.{ r.home, "plain", "none.exe" });
    defer testing.allocator.free(missing);
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.play(id, missing, true, false, false, .builtin)));
    try testing.expect(std.mem.endsWith(u8, rt.explanation(cli.runtime, error.NotFound), "none.exe doesn't exist"));

    try rt.await(cli.io(), daemon.removeGame(other_id));
    try testing.expectError(error.NotFound, rt.await(cli.io(), daemon.removeGame(other_id)));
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

    pub fn readShader(x: *Asking, path: []const u8, plugin: []const u8) Skry.Promise(Data) {
        const whole = path;
        const within = if (os.path.within(x.r.home, whole)) whole[x.r.home.len + 1 ..] else whole;
        if (!std.mem.eql(u8, plugin, "example.asking")) return .none;
        for (x.files) |f| if (std.mem.eql(u8, f[0], within)) return .ready(x.c.runtime, f[1]);
        return .ready(x.c.runtime, rt.explain(x.c.runtime, error.NotFound, "can't find {s}", .{within}));
    }

    pub fn setLook(x: *Asking, _: L.Look) Skry.Done {
        return .ready(x.c.runtime);
    }

    pub fn setPlugins(x: *Asking, _: []L.Found) Skry.Done {
        return .ready(x.c.runtime);
    }

    pub fn readLog(_: *Asking, _: u64) Skry.Promise(W.LogPage) {
        return .none;
    }

    fn finish(x: *Asking) void {
        x.c.close();
        x.r.finish();
    }

    /// Valid until the next one.
    fn textOf(x: *Asking, bytecode: []const u8) ![]const u8 {
        return rt.await(x.c.io(), x.daemon.disassembleShader(bytecode)) catch |err| {
            x.why = std.fmt.bufPrint(&x.buf, "{s}", .{rt.explanation(x.c.runtime, err)}) catch unreachable;
            return err;
        };
    }

    /// Valid until the next one.
    fn compile(x: *Asking, file: []const u8, entry: []const u8, target: W.ShaderTarget, code: ?[]const u8) !W.ShaderCompiled {
        const path = try std.fs.path.join(testing.allocator, &.{ x.r.home, file });
        defer testing.allocator.free(path);
        return rt.await(x.c.io(), x.daemon.compileShader(.{
            .file = .from(path),
            .code = .from(code),
            .entry = .from(entry),
            .stage = .from(null),
            .defines = .from(&[_]W.ShaderDefine{.{ .name = .from("RED"), .value = .from("0.25") }}),
            .target = .from(target),
            .profile = .empty,
        }, "example.asking")) catch |err| {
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
        const says = switch (target) {
            .dxil => "define void @psMain()",
            .spirv => "OpEntryPoint Fragment",
            else => continue,
        };
        const code = try testing.allocator.dupe(u8, made.bytecode.optional().?);
        defer testing.allocator.free(code);
        try testing.expect(std.mem.find(u8, try x.textOf(code), says) != null);
        // Cut short in its header
        try testing.expectError(error.Failed, x.textOf(code[0..12]));
    }
    try testing.expectError(error.Unsupported, x.textOf("not one"));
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
    try testing.expect(std.mem.startsWith(u8, x.why, "the compiler crashed compiling psMain in "));
}
