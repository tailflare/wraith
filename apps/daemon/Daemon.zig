//! Serves this user's daemon pipe until its lease runs out, which whatever needs it extends. One per user. The CLI and launcher use `Wraith.Commands.Daemon`, and games use `Wraith.Link.Daemon`.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const core = @import("shared_core");
const link = @import("shared_link");
const commands = @import("shared_commands");
const plugins = @import("shared_plugins");
const dyn = @import("skry_dyn");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const boot = @import("boot.zig");
const inject = @import("inject.zig");
const Watch = @import("Watch.zig");
const TemporaryProxies = @import("TemporaryProxies.zig");
const running = @import("processes.zig");
const attachable = @import("attachable.zig");
const stores = @import("shared_games").stores;
const detect = @import("shared_games").detect;
const Log = @import("shared_log");
const Settings = @import("Settings.zig");
const Shaders = @import("Shaders.zig");
const Helpers = @import("Helpers.zig");
const Roots = core.Roots;
const Updates = @import("Updates.zig");
const OldFiles = @import("OldFiles.zig");
const Account = @import("Account.zig");
const Starts = @import("Starts.zig");
const Work = @import("Work.zig");
const Changes = @import("Changes.zig");
const catalog = @import("shared_catalog");
const Catalog = @import("Catalog.zig");
const DevWatch = @import("DevWatch.zig");
const Copies = @import("Copies.zig");
const installing = @import("shared_install");
const desktop = installing.desktop;
const window = @import("lib_window");
const proxies = @import("proxies.zig");

const W = wraith.Wraith;
const L = link.Link;
const C = commands.Commands;
const skry = wraith.skry;
const Skry = wraith.Skry;

const Daemon = @This();

const log = std.log.scoped(.daemon);

/// How long a game's given to join once it starts with a proxy, which holds it 15 s at most.
const proxied_ms = 20_000;

/// How long a stop waits for launchers to quit.
const quit_ms = 10_000;

gpa: std.mem.Allocator,
options: Options,
server: os.pipe.Server,
threaded: std.Io.Threaded,
runtime: rt.Runtime,

/// The commands conversation's, which has the link's.
unit: core.Unit,

settings: Settings,
helpers: Helpers,
shaders: Shaders,
updates: Updates,
old_files: OldFiles,
account: Account,

/// Which parts have changed, for `changes`.
changes: Changes,

/// What's being done to plugins.
work: Work,
starts: Starts,

/// What the launcher shows as Wraith's log, once `main` has `std.log` write there.
logged: Log,

/// Boots, unloads and calls into games under way.
group: std.Io.Group = .init,

/// Held while plugins are installed, updated or taken out, one change at a time.
changing_plugins: std.Io.Mutex = .init,

/// What games load plugins and the runtime from.
copies: Copies,

/// Reloads dev plugins as they're rebuilt.
dev_watch: DevWatch,

/// Set as it closes, ending waits for games to start.
stopping: os.atomic.Value(bool) = .init(false),

/// Games being got into, or waited for, which an update holds off for.
booting: os.atomic.Value(u32) = .init(0),

/// When running games and anti-cheat were last looked at, for `changes`, on the daemon's thread.
looked: u64 = 0,

/// A hash of what was seen then, and whether a look is under way.
seen: os.atomic.Value(u64) = .init(0),
looking: os.atomic.Value(bool) = .init(false),

/// A hash of the last catalog's games and engines.
catalog_seen: os.atomic.Value(u64) = .init(0),

/// When it exits, in `os.time.nanos`. Only ever put off, by `extend`.
lease: os.atomic.Value(u64) = .init(0),

temporary: TemporaryProxies,

/// Exes starting by proxy, and what with.
proxied: std.ArrayList(Proxied) = .empty,

/// Guards `conns`, each one's session, `consoles` and `proxied`.
lock: os.sync.Mutex = .{},
conns: std.ArrayList(*Conn) = .empty,

/// How many there have been.
connected: u64 = 0,

/// Whether each game it booted has the console, for reloading it the same.
consoles: std.hash_map.Auto(u32, bool) = .empty,

/// The games to get back into as the version that takes over. Read once `run` returns.
moving: std.ArrayList(Moving) = .empty,

/// Guards `found`.
found_lock: os.sync.Mutex = .{},

/// The installed games, from the last search. Null if one was added or removed since.
found: ?Found = null,

const Found = struct { arena: std.heap.ArenaAllocator, games: []const W.Install };

pub const Moving = struct { pid: u32, with: boot.With };

const Proxied = struct { exe: []const u8, with: boot.With };

pub const Options = struct {
    /// The pipe. Tests give their own.
    name: []const u8,

    /// Its folders.
    roots: Roots,

    /// The folder with the runtime DLLs and built-in plugins. A full path, as games start in their own folders.
    bin: []const u8,

    /// The install it's in, unless it's a dev build.
    install: ?installing.Install = null,

    /// Where it updates from.
    source: installing.releases.Source = .{},

    /// Where plugins come from.
    catalog: catalog.Source = .{},

    /// How long it stays after it was last needed.
    lease_ms: u32 = 30_000,

    /// How often it checks its lease.
    tick_ms: u32 = 1000,

    /// Include games from stores, not just added ones. Tests don't.
    stores: bool = true,
};

/// A connection, read on its own thread until it closes.
const Conn = struct {
    daemon: *Daemon,

    /// Unique.
    id: u64,

    line: *core.Line,

    /// The runtime's at the other end, if it's a game.
    plugins: W.PluginControl,
    usage: W.Usage,
    runtime: L.Runtime,

    /// Once its runtime's joined, a `Wraith.Link.Session`, under the daemon's lock.
    session: ?dyn.copy.Copy = null,

    /// `stopping`'s, settled as the daemon stops, under the daemon's lock.
    stopper: ?rt.Resolver = null,

    /// Its stopper's settled, so the stop waits for it to go.
    told: bool = false,

    /// The plugin folders its runtime was given, so their copies stay, under the daemon's lock. Ours.
    given: std.ArrayList([]const u8) = .empty,

    /// How many times it's been given new plugins, so an older answer leaves `given` be.
    regiven: u32 = 0,

    served: Served,

    fn sessionOf(c: *const Conn) ?*const L.Session {
        const s = c.session orelse return null;
        return @ptrCast(@alignCast(s.value.ptr));
    }

    pub fn join(c: *Conn, session: L.Session) Skry.Promise(L.Joined) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(L.Joined)) catch return .none;
        const copy = d.unit.copyOf("Wraith.Link.Session", &session, d.gpa) catch return failed(pair);
        var console = false;
        var plugins_from = session.pluginsFrom;
        {
            d.lock.lock();
            defer d.lock.unlock();
            if (c.session) |*s| s.deinit();
            c.session = copy;
            for (d.proxied.items) |p| if (os.path.same(p.exe, session.exe.slice())) {
                console = p.with.console;
                plugins_from = p.with.plugins;
            };
            // Its loader couldn't say
            @as(*L.Session, @ptrCast(@alignCast(c.session.?.value.ptr))).pluginsFrom = plugins_from;
        }
        log.info("{s} is running Wraith, {d}", .{ nameOf(&session), session.pid });
        d.playedNow(session.install.id.slice());
        const found = d.pick(rt.holding(&pair.resolver), session.install.id.slice(), plugins_from, .none) catch return failed(pair);
        {
            d.lock.lock();
            defer d.lock.unlock();
            d.takeBack(c);
            for (found) |f| d.give(c, f.folder.slice()) catch return failed(pair);
        }
        var stated = [1]W.Install{session.install};
        // The game can't say, as only the daemon reads the list
        const linked = d.linkOf(rt.holding(&pair.resolver), session.install.id.slice()) catch return failed(pair);
        if (linked) |game| stated[0].game = .from(game);
        Catalog.stateGames(d, rt.holding(&pair.resolver), &stated) catch return failed(pair);
        rt.resolve(pair.resolver, L.Joined{ .plugins = .from(found), .console = console, .look = d.lookNow() catch return failed(pair), .roaming = .from(d.options.roots.roaming), .local = .from(d.options.roots.local), .bin = .from(d.options.bin), .engine = stated[0].engine, .game = .from(linked) });
        d.changes.mark(.sessions);
        return pair.promise;
    }

    pub fn setPlugin(c: *Conn, id: []const u8, on: bool) Skry.Done {
        const d = c.daemon;
        d.lock.lock();
        const game = if (c.sessionOf()) |s| d.gpa.dupe(u8, s.install.id.slice()) catch null else null;
        d.lock.unlock();
        defer if (game) |g| d.gpa.free(g);
        d.settings.setOff(game orelse return .failed(d.runtime, error.internal), id, !on) catch return .failed(d.runtime, error.internal);
        return .ready(d.runtime);
    }

    pub fn reloadPlugins(c: *Conn, id: ?[]const u8) Skry.Promise(W.PluginError) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(W.PluginError)) catch return .none;
        const copy = if (id) |x| rt.holding(&pair.resolver).dupe(u8, x) catch return failed(pair) else null;
        begin(&d.group, d.io(), reloadFor, .{ d, c.id, copy, pair.resolver, false }) catch reloadFor(d, c.id, copy, pair.resolver, false);
        return pair.promise;
    }

    pub fn pluginChanges(c: *Conn, change: u64) Skry.Promise(W.PluginsChanged) {
        return c.daemon.changes.waitForGame(c.daemon.runtime, c.id, change);
    }

    pub fn pluginWork(c: *Conn) Skry.Promise(W.PluginWork) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(W.PluginWork)) catch return .none;
        d.work.answer(pair.resolver);
        return pair.promise;
    }

    pub fn pluginsChanged(c: *Conn) Skry.Done {
        c.daemon.changes.mark(.sessions);
        return .ready(c.daemon.runtime);
    }

    /// Its game's id, once it's joined.
    fn gameOf(c: *Conn, a: std.mem.Allocator) ?[]const u8 {
        const d = c.daemon;
        d.lock.lock();
        defer d.lock.unlock();
        const s = c.sessionOf() orelse return null;
        return a.dupe(u8, s.install.id.slice()) catch null;
    }

    pub fn available(c: *Conn) Skry.Promise(Catalog.GameAvailable) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.GameAvailable)) catch return .none;
        const game = c.gameOf(rt.holding(&pair.resolver)) orelse return failed(pair);
        begin(&d.group, d.io(), Catalog.availableForLater, .{ d, game, pair.resolver }) catch Catalog.availableForLater(d, game, pair.resolver);
        return pair.promise;
    }

    pub fn games(c: *Conn) Skry.Promise(Catalog.Games) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Games)) catch return .none;
        const game = c.gameOf(rt.holding(&pair.resolver)) orelse return failed(pair);
        begin(&d.group, d.io(), Catalog.gamesLater, .{ d, game, pair.resolver }) catch Catalog.gamesLater(d, game, pair.resolver);
        return pair.promise;
    }

    pub fn updateGameIds(c: *Conn, list: []const W.PluginGame) Skry.Promise(Catalog.Games) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Games)) catch return .none;
        const copy = d.unit.copiesOf("Wraith.PluginGame", W.PluginGame, list, rt.holding(&pair.resolver)) catch return failed(pair);
        begin(&d.group, d.io(), Catalog.updateIdsLater, .{ d, copy, pair.resolver }) catch Catalog.updateIdsLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn install(c: *Conn, id: []const u8) Skry.Promise(Catalog.GameChanged) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.GameChanged)) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, id) catch return failed(pair);
        begin(&d.group, d.io(), Catalog.installForLater, .{ d, copy, pair.resolver }) catch Catalog.installForLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn installPackage(c: *Conn, path: []const u8) Skry.Promise(Catalog.GameChanged) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.GameChanged)) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, path) catch return failed(pair);
        begin(&d.group, d.io(), Catalog.installPackageForLater, .{ d, copy, pair.resolver }) catch Catalog.installPackageForLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn installNeeded(c: *Conn, depends: []const W.Dependency) Skry.Promise(Catalog.GameChanged) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.GameChanged)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const copy = a.alloc(W.Dependency, depends.len) catch return failed(pair);
        for (depends, copy) |x, *to| to.* = .{
            .id = .from(a.dupe(u8, x.id.slice()) catch return failed(pair)),
            .min = .from(if (x.min.optional()) |m| a.dupe(u8, m) catch return failed(pair) else null),
        };
        begin(&d.group, d.io(), Catalog.installNeededForLater, .{ d, copy, pair.resolver }) catch Catalog.installNeededForLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn update(c: *Conn, id: ?[]const u8) Skry.Promise(Catalog.GameChanged) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.GameChanged)) catch return .none;
        const copy = if (id) |x| rt.holding(&pair.resolver).dupe(u8, x) catch return failed(pair) else null;
        begin(&d.group, d.io(), Catalog.updateForLater, .{ d, copy, pair.resolver }) catch Catalog.updateForLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn uninstall(c: *Conn, id: []const u8) Skry.Promise(Catalog.GameChanged) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.GameChanged)) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, id) catch return failed(pair);
        begin(&d.group, d.io(), Catalog.uninstallForLater, .{ d, copy, pair.resolver }) catch Catalog.uninstallForLater(d, copy, pair.resolver);
        return pair.promise;
    }

    const Compiled = skry.Result(W.ShaderError, W.ShaderCompiled);

    pub fn compileShader(c: *Conn, source: W.ShaderSource, plugin: []const u8) Skry.Promise(Compiled) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Compiled)) catch return .none;
        const copy = d.unit.copyOf("Wraith.ShaderSource", &source, rt.holding(&pair.resolver)) catch return failed(pair);
        const asked: *const W.ShaderSource = @ptrCast(@alignCast(copy.value.ptr));
        const of = rt.holding(&pair.resolver).dupe(u8, plugin) catch return failed(pair);
        begin(&d.group, d.io(), compileLater, .{ d, c.id, asked, of, pair.resolver }) catch return failed(pair);
        return pair.promise;
    }

    const Disassembled = skry.Result(W.ShaderError, skry.String);

    pub fn disassembleShader(c: *Conn, bytecode: []const u8) Skry.Promise(Disassembled) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Disassembled)) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, bytecode) catch return failed(pair);
        begin(&d.group, d.io(), disassembleLater, .{ d, copy, pair.resolver }) catch return failed(pair);
        return pair.promise;
    }

    fn disassembleLater(d: *Daemon, bytecode: []const u8, resolver: rt.Resolver) void {
        rt.resolve(resolver, Disassembled.from(d.shaders.disassemble(rt.holding(&resolver), bytecode)));
    }

    fn compileLater(d: *Daemon, conn: u64, source: *const W.ShaderSource, plugin: []const u8, resolver: rt.Resolver) void {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        var game: GameFiles = .{ .daemon = d, .conn = conn, .plugin = plugin };
        const compiled = d.shaders.compile(arena.allocator(), .{ .context = &game, .read = GameFiles.read }, source.*) catch |err| return rt.resolve(resolver, Compiled.from(err));
        const copy = d.unit.copyOf("Wraith.ShaderCompiled", &compiled, rt.holding(&resolver)) catch return resolver.fail(.internal);
        rt.resolve(resolver, Compiled.from(@as(*const W.ShaderCompiled, @ptrCast(@alignCast(copy.value.ptr))).*));
    }
};

/// Reads a plugin's shader files from its game's runtime, while it's connected.
const GameFiles = struct {
    daemon: *Daemon,
    conn: u64,
    plugin: []const u8,

    /// How long a game has to answer, as one can be stuck.
    const answer_ms = 10_000;

    fn read(context: *anyopaque, a: std.mem.Allocator, path: []const u8) W.FilesError.Error![]const u8 {
        const g: *GameFiles = @ptrCast(@alignCast(context));
        const d = g.daemon;
        d.lock.lock();
        const asked = for (d.conns.items) |c| {
            if (c.id == g.conn) break c.runtime.readShader(path, g.plugin);
        } else null;
        d.lock.unlock();
        const given = rt.awaitFor(d.io(), asked orelse return rt.explain(d.runtime, error.Failed, "the game has closed", .{}), .{ .duration = .{ .raw = .fromMilliseconds(answer_ms), .clock = .awake } }) catch |err|
            return if (rt.isFailure(err)) rt.explain(d.runtime, error.Failed, "couldn't get {s} from the game: {t}", .{ path, err }) else @errorCast(err);
        return a.dupe(u8, given) catch error.Failed;
    }
};

/// `Taken` if this user's daemon is running already.
pub fn create(gpa: std.mem.Allocator, options: Options) !*Daemon {
    const d = try gpa.create(Daemon);
    errdefer gpa.destroy(d);
    d.* = .{ .gpa = gpa, .options = options, .server = undefined, .threaded = .init(gpa, .{}), .runtime = undefined, .unit = undefined, .settings = undefined, .helpers = undefined, .shaders = undefined, .updates = undefined, .old_files = .{ .daemon = d }, .account = undefined, .temporary = undefined, .changes = .{ .gpa = gpa }, .work = undefined, .starts = undefined, .copies = undefined, .dev_watch = undefined, .logged = .init(gpa) };
    errdefer d.logged.deinit();
    errdefer d.threaded.deinit();
    d.unit = try commands.unit(gpa);
    errdefer d.unit.deinit();
    d.settings = .{ .gpa = gpa, .io = d.io(), .roots = options.roots };
    d.runtime = .from(try skry_rt.Runtime.create(gpa));
    errdefer d.runtime.drop();
    d.helpers = .{ .gpa = gpa, .io = d.io(), .runtime = d.runtime, .unit = &d.unit, .utils = try std.fs.path.join(gpa, &.{ options.bin, "utils" }) };
    errdefer d.helpers.deinit();
    d.shaders = .{
        .gpa = gpa,
        .io = d.io(),
        .runtime = d.runtime,
        .unit = &d.unit,
        .roots = options.roots,
        .helpers = &d.helpers,
        .free = .{ .permits = std.Thread.getCpuCount() catch 4 },
    };
    d.work = .{ .gpa = gpa, .changes = &d.changes };
    d.starts = .{ .gpa = gpa, .changes = &d.changes };
    d.updates = try .init(d);
    errdefer d.updates.deinit();
    d.account = try .init(d);
    errdefer d.account.deinit();
    d.server = try .init(gpa, options.name, .{ .first = true });
    errdefer d.server.deinit();
    // Once it's the only daemon, as it clears what others left
    const loaded = try options.roots.loaded(gpa);
    defer gpa.free(loaded);
    d.copies = try .init(gpa, d.io(), loaded);
    d.temporary = .init(gpa, d.io(), try options.roots.temporaryProxies(gpa));
    errdefer d.temporary.deinit();
    d.dev_watch = .init(d);
    begin(&d.group, d.io(), DevWatch.run, .{&d.dev_watch}) catch log.warn("dev plugins won't reload as they're rebuilt, as there's no thread for it", .{});
    return d;
}

/// Closes every client, waits for running work and frees the pipe's name.
pub fn destroy(d: *Daemon) void {
    d.stopping.store(true, .release);
    d.dev_watch.stop();
    d.updates.close();
    d.account.close();
    d.helpers.close();
    // Running work still uses them
    d.lock.lock();
    var conns = d.conns;
    d.conns = .empty;
    d.lock.unlock();
    for (conns.items) |c| d.free(c);
    conns.deinit(d.gpa);
    d.group.await(d.io()) catch {};
    d.dev_watch.deinit();
    d.helpers.deinit();
    d.updates.deinit();
    d.account.deinit();
    d.work.deinit();
    d.starts.deinit();
    d.changes.deinit();
    d.moving.deinit(d.gpa);
    d.consoles.deinit(d.gpa);
    d.proxied.deinit(d.gpa);
    d.temporary.deinit();
    if (d.found) |*f| f.arena.deinit();
    d.copies.deinit();
    d.server.deinit();
    d.runtime.drop();
    d.unit.deinit();
    d.threaded.deinit();
    d.logged.deinit();
    d.gpa.destroy(d);
}

pub fn io(d: *Daemon) std.Io {
    return d.threaded.io();
}

/// Stays for at least `ms` from now.
pub fn extend(d: *Daemon, ms: u32) void {
    _ = d.lease.fetchMax(os.time.nanos() + @as(u64, ms) * std.time.ns_per_ms, .acq_rel);
}

/// Stays while a game's waited for, and as long as usual after.
fn extendToStart(d: *Daemon) void {
    d.extend(Watch.give_up_ms + d.options.lease_ms);
}

/// Till its lease runs out or it's stopped.
pub fn run(d: *Daemon) void {
    d.extend(d.options.lease_ms);
    while (true) {
        const conn = d.server.accept(d.options.tick_ms) catch |err| switch (err) {
            error.TimedOut => {
                // Proxies are only let go of here
                if (d.reap() + d.temporary.tick() > 0) d.extend(d.options.lease_ms);
                d.updates.tick();
                d.old_files.tick();
                d.account.tick();
                d.lookAtRunning();
                if (os.time.nanos() >= d.lease.load(.acquire)) return;
                continue;
            },
            error.Stopped => return,
            error.Unexpected => continue,
        };
        d.extend(d.options.lease_ms);
        d.add(conn);
    }
}

/// Serves `conn`, or closes it if it can't.
fn add(d: *Daemon, conn: os.pipe.Connection) void {
    const line = core.Line.create(d.gpa, d.io(), d.runtime, conn, &d.unit) catch {
        var c = conn;
        return c.deinit();
    };
    d.serve(line) catch line.destroy();
}

/// The other end's `name`, a `T`.
fn clientOf(d: *Daemon, line: *core.Line, comptime T: type, name: []const u8) !T {
    const pair = try line.peer.client(d.unit.decl(name));
    return .{ .self = @ptrFromInt(@as(usize, @intCast(pair.self))), .table = @ptrFromInt(@as(usize, @intCast(pair.table))) };
}

fn serve(d: *Daemon, line: *core.Line) !void {
    const c = try d.gpa.create(Conn);
    errdefer d.gpa.destroy(c);
    c.* = .{ .daemon = d, .id = undefined, .line = line, .plugins = .none, .usage = .none, .runtime = .none, .served = .{ .daemon = d, .conn = c } };
    const served = C.Daemon.from(&c.served);
    try line.peer.serve(d.unit.decl("Wraith.Commands.Daemon"), .{ .self = @intFromPtr(served.self), .table = @intFromPtr(served.table) });
    const joins = L.Daemon.from(c);
    try line.peer.serve(d.unit.decl("Wraith.Link.Daemon"), .{ .self = @intFromPtr(joins.self), .table = @intFromPtr(joins.table) });
    c.plugins = try d.clientOf(line, W.PluginControl, "Wraith.PluginControl");
    c.usage = try d.clientOf(line, W.Usage, "Wraith.Usage");
    c.runtime = try d.clientOf(line, L.Runtime, "Wraith.Link.Runtime");

    d.lock.lock();
    defer d.lock.unlock();
    try d.conns.ensureUnusedCapacity(d.gpa, 1);
    d.connected += 1;
    c.id = d.connected;
    try line.start();
    d.conns.appendAssumeCapacity(c);
}

/// Removes clients that have disconnected, and returns how many are left.
fn reap(d: *Daemon) usize {
    var gone: std.ArrayList(*Conn) = .empty;
    defer gone.deinit(d.gpa);
    d.lock.lock();
    var i: usize = 0;
    while (i < d.conns.items.len) {
        const c = d.conns.items[i];
        if (!c.line.gone.load(.acquire)) {
            i += 1;
            continue;
        }
        gone.append(d.gpa, c) catch break;
        _ = d.conns.swapRemove(i);
    }
    const left = d.conns.items.len;
    d.lock.unlock();
    // Outside the lock, as their lines' threads may be waiting on it
    for (gone.items) |c| d.free(c);
    return left;
}

/// How the player wants it now.
fn lookNow(d: *Daemon) error{OutOfMemory}!L.Look {
    return .{ .theme = try d.settings.theme(), .reduceMotion = try d.settings.reduceMotion() orelse window.isMotionReduced() };
}

/// Tells every game and program.
fn tellLook(d: *Daemon) void {
    const now = d.lookNow() catch return log.err("out of memory, so games keep how they looked", .{});
    {
        d.lock.lock();
        defer d.lock.unlock();
        for (d.conns.items) |c| if (c.session != null) c.runtime.setLook(now).drop();
    }
    d.changes.mark(.machine);
}

/// `err` with why, for whoever asked, and in the log.
pub fn refuse(d: *Daemon, err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    log.warn(fmt, args);
    return rt.explain(d.runtime, err, fmt, args);
}

/// As `refuse`, unless a reason's been given already.
fn refuseOr(d: *Daemon, err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    const why = rt.explanation(d.runtime, err);
    if (why.len == 0) return d.refuse(err, fmt, args);
    // Reading it took it from this task
    return rt.explain(d.runtime, err, "{s}", .{why});
}

fn nameOf(s: *const L.Session) []const u8 {
    return s.install.name.optional() orelse std.fs.path.basename(s.exe.slice());
}

fn playedNow(d: *Daemon, game: []const u8) void {
    d.settings.played(game) catch |err| log.warn("can't save that {s} was played: {t}", .{ game, err });
}

fn free(d: *Daemon, c: *Conn) void {
    c.line.destroy();
    if (c.sessionOf()) |s| {
        log.info("{s} has left, {d}", .{ nameOf(s), s.pid });
        d.playedNow(s.install.id.slice());
    }
    // Its call has already given up, so this only frees it
    if (c.stopper) |r| rt.resolve(r, C.Ending.stopped);
    d.changes.forget(c.id);
    if (c.session) |*s| {
        s.deinit();
        d.changes.mark(.sessions);
    }
    d.takeBack(c);
    c.given.deinit(d.gpa);
    d.gpa.destroy(c);
    d.sweep();
}

/// Adds `folder` to what `c`'s runtime was given. Under the lock.
fn give(d: *Daemon, c: *Conn, folder: []const u8) error{OutOfMemory}!void {
    const copy = try d.gpa.dupe(u8, folder);
    errdefer d.gpa.free(copy);
    try c.given.append(d.gpa, copy);
}

fn takeBack(d: *Daemon, c: *Conn) void {
    for (c.given.items) |f| d.gpa.free(f);
    c.given.clearRetainingCapacity();
}

/// Takes out the copies no game was given.
fn sweep(d: *Daemon) void {
    d.lock.lock();
    defer d.lock.unlock();
    var used: std.ArrayList([]const u8) = .empty;
    defer used.deinit(d.gpa);
    for (d.conns.items) |c| used.appendSlice(d.gpa, c.given.items) catch return;
    d.copies.sweep(used.items);
}

/// Gives each game its plugins again, as they've changed. Once one has them, the copies it let go of are taken out.
pub fn reload(d: *Daemon) void {
    _ = d.reloadWith(.none, null);
}

/// As `reload`, starting `again` again, in the game `only` connects, or every game. Whether a game has any of them.
pub fn reloadWith(d: *Daemon, again: Restart, only: ?u64) bool {
    var named = false;
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var games: std.ArrayList(struct { conn: u64, game: []const u8, from: L.PluginsFrom }) = .empty;
    {
        d.lock.lock();
        defer d.lock.unlock();
        for (d.conns.items) |c| if (only == null or only == c.id) if (c.sessionOf()) |s| games.append(a, .{ .conn = c.id, .game = a.dupe(u8, s.install.id.slice()) catch return named, .from = s.pluginsFrom }) catch return named;
    }
    for (games.items) |g| {
        const found = d.pick(a, g.game, g.from, again) catch return named;
        for (found) |f| named = named or f.restart;
        const folders = d.gpa.alloc([]const u8, found.len) catch return named;
        var done: usize = 0;
        for (found, folders) |f, *o| {
            o.* = d.gpa.dupe(u8, f.folder.slice()) catch break;
            done += 1;
        }
        if (done < found.len) {
            freeAll(d.gpa, folders[0..done]);
            d.gpa.free(folders);
            return named;
        }
        d.lock.lock();
        const asked: ?struct { Skry.Done, u32 } = for (d.conns.items) |c| {
            if (c.id != g.conn) continue;
            // Both lists are held till it answers
            for (folders) |f| d.give(c, f) catch {};
            c.regiven += 1;
            break .{ c.runtime.setPlugins(found), c.regiven };
        } else null;
        d.lock.unlock();
        const x = asked orelse {
            freeAll(d.gpa, folders);
            d.gpa.free(folders);
            continue;
        };
        begin(&d.group, d.io(), reloaded, .{ d, g.conn, x[1], x[0], folders }) catch reloaded(d, g.conn, x[1], x[0], folders);
    }
    return named;
}

/// Reloads `conn`'s game, starting `id`, or every plugin, again. Fails as a `C.BootError` if `for_commands`, else a `W.PluginError`.
fn reloadFor(d: *Daemon, conn: u64, id: ?[]const u8, resolver: rt.Resolver, for_commands: bool) void {
    const one: [1][]const u8 = .{id orelse ""};
    const named = d.reloadWith(if (id != null) .{ .some = &one } else .all, conn);
    const result: error{NotFound}!void = if (named or id == null) {} else d.refuse(error.NotFound, "{s} isn't in that game", .{id.?});
    if (for_commands) rt.resolve(resolver, C.BootError.from(result)) else rt.resolve(resolver, W.PluginError.from(result));
}

fn reloaded(d: *Daemon, conn: u64, regiven: u32, asked: Skry.Done, folders: []const []const u8) void {
    defer {
        freeAll(d.gpa, folders);
        d.gpa.free(folders);
    }
    const answered = if (rt.await(d.io(), asked)) |_| true else |_| false;
    {
        d.lock.lock();
        defer d.lock.unlock();
        for (d.conns.items) |c| if (c.id == conn) {
            const s = c.sessionOf() orelse break;
            if (!answered) {
                log.warn("{s} couldn't be given its new plugins", .{nameOf(s)});
                break;
            }
            if (c.regiven != regiven) break;
            d.takeBack(c);
            for (folders) |f| d.give(c, f) catch {};
            break;
        };
    }
    d.sweep();
}

fn freeAll(gpa: std.mem.Allocator, list: []const []const u8) void {
    for (list) |x| gpa.free(x);
}

/// Launchers told to quit that are still connected.
fn launchersLeft(d: *Daemon) bool {
    d.lock.lock();
    defer d.lock.unlock();
    for (d.conns.items) |c| if (c.told and !c.line.gone.load(.acquire)) return true;
    return false;
}

/// Wakes `run`, which returns. Any thread.
pub fn stop(d: *Daemon) void {
    d.server.stop();
}

/// Which plugins a reload starts again even if they're where they were.
pub const Restart = union(enum) {
    none,
    all,
    some: []const []const u8,

    fn has(r: Restart, id: []const u8) bool {
        return switch (r) {
            .none => false,
            .all => true,
            .some => |ids| Catalog.contains(ids, id),
        };
    }
};

/// A plugin build in the dev folders.
const DevBuild = struct {
    found: plugins.Found,
    id: ?[]const u8,

    /// Its dev folder, in those looked in.
    in: usize,

    /// Another build of the same id, so neither loads.
    twin: ?usize = null,
};

/// Every build in `folders`, in their order.
pub fn devBuilds(d: *Daemon, a: std.mem.Allocator, folders: []const []const u8) error{OutOfMemory}![]DevBuild {
    var found: std.ArrayList(plugins.Found) = .empty;
    var in: std.ArrayList(usize) = .empty;
    for (folders, 0..) |folder, i| {
        try plugins.scan(a, &d.unit, d.io(), folder, true, &found);
        while (in.items.len < found.items.len) try in.append(a, i);
    }
    const out = try a.alloc(DevBuild, found.items.len);
    for (found.items, in.items, out) |f, i, *o| o.* = .{ .found = f, .id = if (f.read == .ok) f.read.ok.id else null, .in = i };
    for (out, 0..) |*b, i| if (b.id) |id| for (out, 0..) |other, j| {
        if (i != j and other.id != null and std.mem.eql(u8, other.id.?, id)) b.twin = j;
    };
    return out;
}

/// The built-ins, then what's installed.
const Others = struct {
    found: []const plugins.Found,
    builtins: usize,

    fn of(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}!Others {
        var found: std.ArrayList(plugins.Found) = .empty;
        try plugins.scan(a, &d.unit, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &found);
        const builtins = found.items.len;
        try plugins.scan(a, &d.unit, d.io(), try d.options.roots.plugins(a), false, &found);
        return .{ .found = found.items, .builtins = builtins };
    }

    /// Where the first with `id` is from, if any is.
    fn sourceOf(o: Others, id: []const u8) ?W.PluginSource {
        for (o.found, 0..) |f, i| if (f.read == .ok and std.mem.eql(u8, f.read.ok.id, id)) return if (i < o.builtins) .builtin else .installed;
        return null;
    }
};

/// The plugin folders for `game`, of those `from` allows. The first with an id wins: dev builds, built-ins, then installed.
/// Two dev builds of one id both lose, and so does one whose other copy the player picked.
fn pick(d: *Daemon, a: std.mem.Allocator, game: []const u8, from: L.PluginsFrom, again: Restart) error{OutOfMemory}![]L.Found {
    var out: std.ArrayList(L.Found) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    const off = try d.settings.offIn(a, game);
    const how = try d.settings.dev(a);
    const others: Others = try .of(d, a);
    const builds = if (from == .anywhere) try d.devBuilds(a, try d.settings.devFoldersOn(a)) else &.{};
    const saved = try Catalog.allSaved(d, a);
    for (builds, 0..) |b, i| {
        const id = b.id orelse {
            try out.append(a, .{ .folder = .from(b.found.folder), .from = .from(b.found.folder), .source = .dev, .repository = .from(null), .off = false, .restart = false, .replaces = .from(null), .disabled = .from(null) });
            continue;
        };
        if (b.twin) |j| {
            if (i < j) log.warn("{s} is in two dev folders, {s} and {s}, so neither loads", .{ id, b.found.folder, builds[j].found.folder });
            continue;
        }
        const replaces = others.sourceOf(id);
        if (replaces != null and Settings.indexOf(how.use_installed, id) != null) continue;
        try ids.append(a, id);
        try out.append(a, .{
            .folder = .from(d.copyOf(b.found, again.has(id) or how.reloadsOf(id))),
            .from = .from(b.found.folder),
            .source = .dev,
            .repository = .from(null),
            .off = Settings.indexOf(off, id) != null,
            .restart = again.has(id),
            .replaces = .from(replaces),
            .disabled = .from(null),
        });
    }
    for (others.found, 0..) |f, i| {
        if (i >= others.builtins) switch (from) {
            .anywhere => {},
            .site => if (!try Catalog.isFromSite(d, a, f.folder)) continue,
            else => continue,
        };
        const id: ?[]const u8 = if (f.read == .ok) f.read.ok.id else null;
        if (id) |x| {
            if (Catalog.contains(ids.items, x)) continue;
            try ids.append(a, x);
        }
        try out.append(a, .{
            .folder = .from(d.copyOf(f, true)),
            .from = .from(f.folder),
            .source = if (i < others.builtins) .builtin else .installed,
            .repository = .from(if (i < others.builtins) null else try Catalog.repositoryOf(d, a, f.folder)),
            .off = if (id) |x| Settings.indexOf(off, x) != null else false,
            .restart = if (id) |x| again.has(x) else false,
            .replaces = .from(null),
            .disabled = .from(if (i < others.builtins) null else try Catalog.disabledWhy(d, a, &saved, f.folder)),
        });
    }
    return out.items;
}

/// Where a game reads `f` from: a copy if it has code, which would be held. The last one made, unless `fresh`.
fn copyOf(d: *Daemon, f: plugins.Found, fresh: bool) []const u8 {
    const def = switch (f.read) {
        .ok => |x| x,
        .bad => return f.folder,
    };
    if (def.plugin.native.get() == null and def.plugin.dotnet.get() == null) return f.folder;
    if (!fresh) if (d.copies.last(f.folder)) |path| return path;
    return d.copies.of(f.folder, &.{}, def.id) catch |err| {
        log.warn("can't copy {s}, so it's loaded from where it is: {t}", .{ f.folder, err });
        return f.folder;
    };
}

/// Every dev folder, with its plugins and any problems.
fn devFolders(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}![]C.DevFolder {
    const folders = try d.settings.devFolders(a);
    const how = try d.settings.dev(a);
    const others: Others = try .of(d, a);
    const loaded = try d.settings.devFoldersOn(a);
    const loaded_builds = try d.devBuilds(a, loaded);
    const out = try a.alloc(C.DevFolder, folders.len);
    for (folders, out) |folder, *o| {
        const at = Settings.indexOf(loaded, folder);
        const on = at != null;
        const builds = if (on) loaded_builds else try d.devBuilds(a, &.{folder});
        var list: std.ArrayList(C.DevPlugin) = .empty;
        var problems: std.ArrayList(skry.String) = .empty;
        for (builds) |b| {
            if (b.in != (at orelse 0)) continue;
            const def = switch (b.found.read) {
                .ok => |x| x,
                .bad => |p| {
                    try problems.append(a, .from(try std.fmt.allocPrint(a, "{s}: {f}", .{ b.found.folder, p })));
                    continue;
                },
            };
            const replaces = if (on) others.sourceOf(def.id) else null;
            try list.append(a, .{
                .id = .from(def.id),
                .title = def.plugin.title,
                .folder = .from(b.found.folder),
                .reloads = how.reloadsOf(def.id),
                .replaces = .from(replaces),
                .usesInstalled = replaces != null and Settings.indexOf(how.use_installed, def.id) != null,
                .problem = .from(if (!on) null else if (b.twin) |j| try std.fmt.allocPrint(a, "Also in {s}, so neither loads", .{builds[j].found.folder}) else null),
            });
        }
        o.* = .{ .folder = .from(folder), .plugins = .from(list.items), .problems = .from(problems.items), .on = on };
    }
    return out;
}

/// The connection to the runtime in `pid`. Call with the lock held.
fn connOf(d: *Daemon, pid: u32) ?*Conn {
    for (d.conns.items) |c| if (c.sessionOf()) |s| if (s.pid == pid) return c;
    return null;
}

fn failed(pair: anytype) @TypeOf(pair.promise) {
    pair.resolver.fail(.internal);
    return pair.promise;
}

/// Starts `call` as a task in `group`, which frees what it was told as it ends.
pub fn begin(group: *std.Io.Group, on: std.Io, comptime call: anytype, args: anytype) std.Io.ConcurrentError!void {
    const Task = struct {
        fn run(all: @TypeOf(args)) @typeInfo(@TypeOf(call)).@"fn".return_type.? {
            defer skry_rt.letGo();
            return @call(.auto, call, all);
        }
    };
    return group.concurrent(on, Task.run, .{args});
}

/// Runs `call` with `args` and its promise's resolver as a task in the group, or right here if it can't.
fn later(d: *Daemon, comptime P: type, comptime call: anytype, args: anytype) P {
    return d.laterIn(&d.group, P, call, args);
}

fn laterIn(d: *Daemon, group: *std.Io.Group, comptime P: type, comptime call: anytype, args: anytype) P {
    const pair = rt.make(d.runtime, P) catch return .none;
    const all = args ++ .{pair.resolver};
    begin(group, d.io(), call, all) catch @call(.auto, call, all);
    return pair.promise;
}

/// Every launcher told why it's ending, and every game out of Wraith, and into `moving` if they're to be moved.
fn end(d: *Daemon, why: C.Ending) void {
    var told: std.ArrayList(rt.Resolver) = .empty;
    defer told.deinit(d.gpa);
    {
        d.lock.lock();
        defer d.lock.unlock();
        for (d.conns.items) |c| {
            if (c.stopper) |r| if (told.append(d.gpa, r)) {
                c.stopper = null;
                c.told = true;
            } else |_| {};
            if (c.sessionOf()) |s| d.moving.append(d.gpa, .{ .pid = s.pid, .with = d.withIn(s.pid) }) catch {};
        }
    }
    for (told.items) |r| rt.resolve(r, why);
    // Those moving to the new version stay to show it
    var waited: u32 = 0;
    while (why == .stopped and waited < quit_ms and d.launchersLeft()) : (waited += 20) os.thread.sleepMs(20);
    for (d.moving.items) |m| boot.unload(d.gpa, m.pid) catch |err| log.warn("can't detach from {d}: {t}", .{ m.pid, err });
    if (why == .stopped) d.moving.clearRetainingCapacity();
}

/// Whether a game runs Wraith, or is being got into.
pub fn inGames(d: *Daemon) bool {
    if (d.booting.load(.acquire) > 0) return true;
    d.lock.lock();
    defer d.lock.unlock();
    for (d.conns.items) |c| if (c.sessionOf() != null) return true;
    return false;
}

/// As the version just installed, which `main` starts.
pub fn restart(d: *Daemon) void {
    d.stopping.store(true, .release);
    d.end(.updating);
    d.stop();
}

/// Where a proxy finds Wraith: the install, so it's whichever version's in use.
fn whereWraithIs(d: *Daemon) []const u8 {
    return if (d.options.install) |i| i.dir else d.options.bin;
}

fn loader(d: *Daemon) boot.Loader {
    return .{ .gpa = d.gpa, .bin = d.options.bin, .pipe = d.options.name, .copies = &d.copies };
}

/// Into the game `target` names.
fn bootInto(d: *Daemon, target: []const u8, console: bool, plugins_from: ?L.PluginsFrom) boot.Error!C.Injected {
    const pid = try boot.pidOf(target);
    return d.booted(try d.loader().load(pid, .running, .{ .console = console, .plugins = plugins_from orelse d.pluginsFrom(pid) }), console);
}

/// What the game running as `pid` has, for reloading it the same. Under the lock.
fn withIn(d: *Daemon, pid: u32) boot.With {
    return .{ .console = d.consoles.get(pid) orelse false, .plugins = if (d.connOf(pid)) |c| c.sessionOf().?.pluginsFrom else .anywhere };
}

fn pluginsFrom(d: *Daemon, pid: u32) L.PluginsFrom {
    d.lock.lock();
    defer d.lock.unlock();
    return d.withIn(pid).plugins;
}

/// Remembers whether it has the console, for reloading it the same.
fn booted(d: *Daemon, injected: C.Injected, console: bool) C.Injected {
    d.lock.lock();
    defer d.lock.unlock();
    d.consoles.put(d.gpa, injected.pid, console) catch {};
    return injected;
}

/// A wait for a game. It ends if its caller's gone, or the daemon's closing.
const Stop = struct {
    daemon: *Daemon,
    resolver: ?rt.Resolver = null,

    /// Told as it's found.
    start: ?*Starts.Start = null,

    pub fn found(s: Stop, is_found: bool) void {
        if (s.start) |x| x.to(if (is_found) .attaching else .starting);
    }

    pub fn stopped(s: Stop) bool {
        if (s.daemon.stopping.load(.acquire)) return true;
        return if (s.resolver) |r| r.cancelled() else false;
    }
};

/// Where to find games: stores and added ones.
fn places(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}!stores.Places {
    const added = try d.options.roots.addedGames(a);
    return if (d.options.stores) stores.Places.ofMachine(a, added) else .{ .added = added };
}

/// Every game installed, looked for now.
fn look(d: *Daemon, a: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]W.Install {
    const list = try stores.discover(a, d.io(), try d.places(a));
    try d.remember(list);
    return list;
}

/// `list` as `found`.
fn remember(d: *Daemon, list: []const W.Install) error{ OutOfMemory, Unexpected }!void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    errdefer arena.deinit();
    const games = d.unit.copiesOf("Wraith.Install", W.Install, list, arena.allocator()) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
    d.found_lock.lock();
    defer d.found_lock.unlock();
    if (d.found) |*f| f.arena.deinit();
    d.found = .{ .arena = arena, .games = games };
}

/// The player's games, with their engines if the launcher's asked for them since they changed.
pub fn knownGames(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}![]const W.Install {
    {
        d.found_lock.lock();
        defer d.found_lock.unlock();
        if (d.found) |f| return d.unit.copiesOf("Wraith.Install", W.Install, f.games, a) catch error.OutOfMemory;
    }
    return d.look(a) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else &.{};
}

/// Which of the site's games install `id` is, in `a`, if the player said.
fn linkOf(d: *Daemon, a: std.mem.Allocator, id: []const u8) error{OutOfMemory}!?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    for (try d.knownGames(arena.allocator())) |i| if (i.added and std.mem.eql(u8, i.id.slice(), id)) {
        return if (i.game.optional()) |game| try a.dupe(u8, game) else null;
    };
    return null;
}

/// Says which of the site's games install `id` is, or that it's none.
fn linkTo(d: *Daemon, id: []const u8, game: ?[]const u8) boot.Error!void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const slug = if (game) |g| found: {
        var why: installing.Why = .{ .a = a };
        const c = d.catalogOf(a, &why) catch return error.Failed;
        const text = if (c) |x| x.games else return d.refuse(error.Failed, "can't get wraith.io's games: {s}", .{why.text});
        break :found (stores.catalog.slugOf(a, text, g) catch return error.Failed) orelse return d.refuse(error.NotFound, "wraith.io has no game {s}", .{g});
    } else null;
    const where = d.places(a) catch return error.Failed;
    const was_there = stores.setGame(a, d.io(), id, slug, where) catch return d.refuse(error.Failed, "can't save which game {s} is", .{id});
    if (!was_there) return d.refuse(error.NotFound, "{s} wasn't added by hand", .{id});
    d.forget();
    d.changes.mark(.plugins);
}

/// Call when installs change.
fn forget(d: *Daemon) void {
    {
        d.found_lock.lock();
        defer d.found_lock.unlock();
        if (d.found) |*f| f.arena.deinit();
        d.found = null;
    }
    d.changes.mark(.games);
}

/// Every 2 seconds while anyone's watching, looks for games and anti-cheat starting or ending, which nothing tells of.
fn lookAtRunning(d: *Daemon) void {
    if (!d.changes.watched() or os.time.nanos() -| d.looked < 2 * std.time.ns_per_s) return;
    if (d.looking.swap(true, .acq_rel)) return;
    d.looked = os.time.nanos();
    begin(&d.group, d.io(), lookedAtRunning, .{d}) catch lookedAtRunning(d);
}

fn lookedAtRunning(d: *Daemon) void {
    defer d.looking.store(false, .release);
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var hash: std.hash.Wyhash = .init(0);
    for (d.runningGames(a) catch return) |g| {
        hash.update(g.id.slice());
        hash.update(std.mem.asBytes(&g.pid));
    }
    for (detect.anticheat.system(a) catch return) |x| hash.update(x.id.slice());
    const now = hash.final();
    if (d.seen.swap(now, .acq_rel) != now) d.changes.mark(.running);
}

fn runningGames(d: *Daemon, a: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]C.Attachable {
    const images = try running.images(a);
    {
        d.found_lock.lock();
        defer d.found_lock.unlock();
        if (d.found) |f| return attachable.find(a, d.io(), f.games, images);
    }
    return attachable.find(a, d.io(), try d.look(a), images);
}

/// The installed game `id`. Doesn't log missing ones, as the launcher asks for any game's picture.
pub fn installOf(d: *Daemon, a: std.mem.Allocator, id: []const u8) boot.Error!W.Install {
    for (d.look(a) catch return error.Failed) |i| if (std.mem.eql(u8, i.id.slice(), id)) return i;
    return rt.explain(d.runtime, error.NotFound, "no game {s} is installed", .{id});
}

/// `install`'s picture from Steam's library cache or Epic, else the site's, saved the first time.
fn pictureOf(d: *Daemon, a: std.mem.Allocator, install: W.Install, shape: C.Shape) error{OutOfMemory}!?C.Picture {
    if (try d.steamPicture(a, install, shape)) |p| return p;
    if (try d.epicPicture(a, install, shape)) |p| return p;
    return d.catalogPicture(a, install, shape);
}

/// From Steam's library cache, if it's a Steam game and Steam has one.
fn steamPicture(d: *Daemon, a: std.mem.Allocator, install: W.Install, shape: C.Shape) error{OutOfMemory}!?C.Picture {
    const appid = steamAppId(install) orelse return null;
    const where = try d.places(a);
    const root = where.steam orelse return null;
    const path = (stores.steamArt(a, d.io(), root, appid, if (shape == .tall) .tall else .wide) catch return null) orelse return null;
    const data = (try stores.files.read(a, d.io(), path)) orelse return null;
    return .{ .type = .from("image/jpeg"), .data = .from(data) };
}

/// From Epic, where its launcher's saved catalog says, if it's an Epic game.
fn epicPicture(d: *Daemon, a: std.mem.Allocator, install: W.Install, shape: C.Shape) error{OutOfMemory}!?C.Picture {
    const id = install.id.slice();
    if (!std.mem.startsWith(u8, id, "epic.")) return null;
    const art = try stores.epicArt(a, d.io(), try d.places(a), id["epic.".len..], if (shape == .tall) .tall else .wide) orelse return null;
    const folder = d.options.roots.catalog(a) catch return null;
    var why: installing.Why = .{ .a = a };
    const data = catalog.storePicture(a, d.io(), folder, art.url, art.md5, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.info("no picture for {s}: {s}", .{ id, why.text });
            return null;
        },
    };
    const type_name = if (std.mem.startsWith(u8, data, "\x89PNG")) "image/png" else "image/jpeg";
    return .{ .type = .from(type_name), .data = .from(@constCast(data)) };
}

/// The catalog saved last, or the site's if none is. Null if it can't be had, with `why`.
fn catalogOf(d: *Daemon, a: std.mem.Allocator, why: *installing.Why) error{OutOfMemory}!?catalog.Catalog {
    const folder = d.options.roots.catalog(a) catch return null;
    return catalog.getSaved(a, &d.unit, d.io(), d.options.catalog, folder, why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => catalog.get(a, &d.unit, d.io(), d.options.catalog, folder, why) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else null,
    };
}

/// The site's, by its id or the game it is.
fn catalogPicture(d: *Daemon, a: std.mem.Allocator, install: W.Install, shape: C.Shape) error{OutOfMemory}!?C.Picture {
    var why: installing.Why = .{ .a = a };
    const c = try d.catalogOf(a, &why) orelse return null;
    const folder = d.options.roots.catalog(a) catch return null;
    const which: stores.catalog.Shape = if (shape == .tall) .tall else .wide;
    const path = for ([_]?[]const u8{ install.id.slice(), install.game.optional() }) |id| {
        if (try c.pictureOf(a, id orelse continue, which)) |path| break path;
    } else return null;
    const data = catalog.picture(a, d.io(), d.options.catalog, folder, path, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.info("no picture for {s}: {s}", .{ install.id.slice(), why.text });
            return null;
        },
    };
    return .{ .type = .from(stores.catalog.typeOf(path).?), .data = .from(@constCast(data)) };
}

/// A Steam install's app id, from its id or its store link.
fn steamAppId(install: W.Install) ?[]const u8 {
    const id = install.id.slice();
    if (std.mem.startsWith(u8, id, "steam.")) return id["steam.".len..];
    const prefix = "steam://rungameid/";
    const start = switch (install.launch.start.get() orelse return null) {
        .store => |s| s.slice(),
        else => return null,
    };
    return if (std.mem.startsWith(u8, start, prefix)) start[prefix.len..] else null;
}

/// The folder for PATH.
fn cliDir(d: *Daemon, a: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]const u8 {
    return if (d.options.install) |i| i.cliDir(a) else binOf(a);
}

/// What opens the launcher.
fn launcherExe(d: *Daemon, a: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]const u8 {
    return if (d.options.install) |i| i.entry(a) else std.fs.path.join(a, &.{ try binOf(a), "wraith-launcher.exe" });
}

/// The daemon's own folder, where `wraith.exe` and the launcher are beside it.
fn binOf(a: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]const u8 {
    const exe = os.Library.pathAlloc(null, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
    return std.fs.path.dirname(exe) orelse error.Unexpected;
}

/// What `play` injected into, and the watch that saw it start.
const Played = struct {
    in: C.Injected,
    watch: ?Watch = null,
};

/// Install `id` with what its folder says, like its engine and anti-cheat, and the engine plugins say it has.
pub fn inspectedOf(d: *Daemon, a: std.mem.Allocator, id: []const u8) boot.Error!W.Install {
    var stated = [1]W.Install{stores.withFolder(a, d.io(), try d.installOf(a, id)) catch return error.Failed};
    Catalog.stateGames(d, a, &stated) catch return error.Failed;
    return stated[0];
}

/// The install `p` names. Fails if it has anti-cheat, unless ignored.
fn playable(d: *Daemon, a: std.mem.Allocator, p: *Play) boot.Error!W.Install {
    const install = try d.inspectedOf(a, p.id);
    const name = install.name.optional() orelse p.id;
    if (install.anticheat.len != 0 and !p.ignore_anticheat) {
        return d.refuse(error.AntiCheat, "{s} has anti-cheat ({s})", .{ name, install.anticheat.slice()[0].label.slice() });
    }
    return install;
}

/// Null if its caller gave up first.
fn playIn(d: *Daemon, p: *Play, resolver: rt.Resolver, start: *Starts.Start) boot.Error!?Played {
    const a = p.arena.allocator();
    const install = try d.playable(a, p);
    const plan = try d.planOf(install, p.exe, p.by_exe);
    if (p.plugins != .builtin) Catalog.updateFor(d, install, plan.gameExe.optional());
    start.to(.starting);
    d.extendToStart();
    const with: boot.With = .{ .console = p.console, .plugins = p.plugins, .steam_app = steamAppId(install) };
    const stop_if: Stop = .{ .daemon = d, .resolver = resolver, .start = start };
    if (plan.gameExe.optional()) |exe| switch (try d.byProxy(a, install, exe, plan.start, &.{}, with, stop_if)) {
        .none => {},
        .stopped => return null,
        .in => |in| return .{ .in = in },
    };
    if (stores.startsGame(plan)) {
        start.to(.attaching);
        const exe = stores.exeOf(plan.start).?;
        return .{ .in = d.loader().launch(exe, &.{}, with) catch |err| return if (err == error.NotFound) d.refuse(err, "{s} doesn't exist", .{exe}) else err };
    }
    const target: Watch.Target = if (plan.gameExe.optional()) |exe| .{ .path = exe } else .{ .folder = install.dir.slice() };
    // Watching first, so it can't start unseen
    var w = Watch.init(d.gpa, target) catch return error.Failed;
    errdefer w.deinit();
    const seen = d.loader().watch(&w, plan.start, with, stop_if) catch |err| {
        if (w.gave_up) return d.refuse(err, "{s} didn't start within 5 minutes", .{install.name.optional() orelse p.id});
        return err;
    };
    const in = seen orelse {
        w.deinit();
        return null;
    };
    return .{ .in = in, .watch = w };
}

/// How `install` is started, with the player's `exe` if they picked one, by that itself with `by_exe`.
fn planOf(d: *Daemon, install: W.Install, exe: ?[]const u8, by_exe: bool) boot.Error!W.Launch {
    if (!by_exe) return stores.withPick(install.launch, exe);
    return stores.byExe(install.launch, exe) orelse d.refuse(error.NotFound, "which exe {s} is isn't known", .{install.id.slice()});
}

/// The installed game a watch for `target` is for, if one is.
fn installAt(d: *Daemon, a: std.mem.Allocator, target: Watch.Target) ?W.Install {
    if (target == .path) return stores.identifyGame(a, d.io(), target.path, d.places(a) catch return null) catch null;
    for (d.look(a) catch return null) |i| {
        const exe = i.launch.gameExe.optional() orelse continue;
        if (target.is(exe)) return i;
    }
    return null;
}

/// Starts `w`'s game as the player would.
fn startWithout(d: *Daemon, w: *Without) boot.Error!void {
    const a = w.arena.allocator();
    const install = try d.inspectedOf(a, w.id);
    const plan = try d.planOf(install, w.exe, w.by_exe);
    if (plan.gameExe.optional()) |x| if (d.proxyBeside(a, x) != null) try (try d.proxyFolder(a, x)).skipOnce();
    try d.loader().startPlain(plan.start, if (w.by_exe) w.args else &.{}, steamAppId(install));
    d.playedNow(install.id.slice());
}

/// Attaches to `p`'s running game, using the player's exe or the best match.
fn attachTo(d: *Daemon, p: *Play) boot.Error!C.Injected {
    const a = p.arena.allocator();
    const install = try d.playable(a, p);
    if (p.exe) |exe| if (boot.pidOfExe(a, exe) catch return error.Failed) |pid| return d.loader().load(pid, .running, .{ .console = p.console, .plugins = d.pluginsFrom(pid) });
    for (d.runningGames(a) catch return error.Failed) |g| if (std.mem.eql(u8, g.id.slice(), install.id.slice())) return d.loader().load(g.pid, .running, .{ .console = p.console, .plugins = d.pluginsFrom(g.pid) });
    return d.refuse(error.NotFound, "{s} isn't running", .{install.name.optional() orelse p.id});
}

fn proxyFolder(d: *Daemon, a: std.mem.Allocator, exe: []const u8) boot.Error!proxies.Folder {
    if (!std.fs.path.isAbsolute(exe)) return d.refuse(error.NotFound, "{s} isn't the full path of an exe", .{exe});
    return .{ .a = a, .io = d.io(), .exe = exe };
}

/// Our proxy beside `exe`, brought up to date if its game isn't using it.
fn proxyBeside(d: *Daemon, a: std.mem.Allocator, exe: []const u8) ?C.Proxy {
    const folder = d.proxyFolder(a, exe) catch return null;
    const there = (folder.find() catch return null) orelse return null;
    if (d.temporary.has(exe)) return there;
    return folder.put(d.options.bin, d.tellProxy(a, exe) catch return there, there.dll) catch |err| {
        log.info("can't update the proxy beside {s}: {t}", .{ exe, err });
        return there;
    };
}

/// What a proxy beside `exe` is told.
fn tellProxy(d: *Daemon, a: std.mem.Allocator, exe: []const u8) boot.Error!proxies.Tell {
    const name = std.fmt.allocPrint(a, "wraith-proxy-{s}.log", .{std.fs.path.stem(exe)}) catch return error.Failed;
    const logs = d.options.roots.logs(a, null) catch return error.Failed;
    return .{ .where = d.whereWraithIs(), .pipe = d.pipeToName(a), .log = std.fs.path.join(a, &.{ logs, name }) catch return error.Failed };
}

/// Puts a proxy beside `exe` till `letGo` and its game's end, if `install` starts with one. False if it doesn't, or can't.
fn takeProxy(d: *Daemon, a: std.mem.Allocator, install: W.Install, exe: []const u8) bool {
    const wanted = d.startsWithProxy(a, install, exe) catch return false;
    if (!wanted) return false;
    const folder = d.proxyFolder(a, exe) catch return false;
    d.temporary.take(folder, d.options.bin, d.tellProxy(a, exe) catch return false) catch |err| {
        log.warn("can't put a proxy beside {s}, so Wraith may get in late: {t}", .{ exe, err });
        return false;
    };
    return true;
}

/// The player's pick, else whether a plugin that's on says so.
fn startsWithProxy(d: *Daemon, a: std.mem.Allocator, install: W.Install, exe: ?[]const u8) error{OutOfMemory}!bool {
    const id = install.id.slice();
    if (try d.settings.startsWithProxy(id)) |on| return on;
    const off = try d.settings.offIn(a, id);
    const here = try Catalog.hereOf(a, &try Catalog.allSaved(d, a), install, exe);
    for (try d.devBuilds(a, try d.settings.devFoldersOn(a))) |b| if (saysProxy(b.found, off, here)) return true;
    for ((try Others.of(d, a)).found) |f| if (saysProxy(f, off, here)) return true;
    return false;
}

fn saysProxy(f: plugins.Found, off: []const []const u8, here: plugins.games.Here) bool {
    if (f.read != .ok or Settings.indexOf(off, f.read.ok.id) != null) return false;
    for (f.read.ok.games) |set| for (set.tags) |t| if (t.start_with_proxy and t.is(here)) return true;
    return false;
}

/// The pipe name to give a proxy, or null if it's this user's daemon's, which the runtime knows.
fn pipeToName(d: *Daemon, a: std.mem.Allocator) ?[]const u8 {
    const usual = core.daemon.pipeName(a) catch return d.options.name;
    return if (std.mem.eql(u8, usual, d.options.name)) null else d.options.name;
}

const ByProxy = union(enum) {
    /// It has no proxy.
    none,

    stopped,
    in: C.Injected,
};

/// Starts a game by the player's proxy, or a temporary one if `install` starts with one.
fn byProxy(d: *Daemon, a: std.mem.Allocator, install: ?W.Install, exe: []const u8, start: W.Start, args: []const []const u8, with: boot.With, stop_if: Stop) boot.Error!ByProxy {
    // Before the proxy's in, so it can't start unseen
    var w = Watch.init(a, .{ .path = exe }) catch return error.Failed;
    defer w.deinit();
    const taken = if (install) |i| d.takeProxy(a, i, exe) else false;
    defer if (taken) d.temporary.letGo(exe);
    if (!taken and d.proxyBeside(a, exe) == null) return .none;
    return if (try d.startProxied(a, &w, exe, start, args, with, stop_if)) |in| .{ .in = in } else .stopped;
}

/// Waits for its runtime to connect, as long as any start's waited for. Null if stopped first.
fn startProxied(d: *Daemon, a: std.mem.Allocator, w: *Watch, exe: []const u8, start: W.Start, args: []const []const u8, with: boot.With, stop_if: Stop) boot.Error!?C.Injected {
    {
        d.lock.lock();
        defer d.lock.unlock();
        d.proxied.append(d.gpa, .{ .exe = exe, .with = with }) catch return error.Failed;
    }
    defer {
        d.lock.lock();
        defer d.lock.unlock();
        for (d.proxied.items, 0..) |x, i| if (x.exe.ptr == exe.ptr) {
            _ = d.proxied.swapRemove(i);
            break;
        };
    }
    d.extendToStart();
    try d.loader().startPlain(start, args, with.steam_app);
    const began = os.time.nanos();
    while (!stop_if.stopped()) : (os.thread.sleepMs(50)) {
        if (os.time.nanos() - began >= Watch.give_up_ms * std.time.ns_per_ms) return d.refuse(error.TimedOut, "{s} didn't start within 5 minutes", .{exe});
        const pid = (w.poll() catch return error.Failed) orelse continue;
        stop_if.found(true);
        var waited: u32 = 0;
        while (waited < proxied_ms and !stop_if.stopped()) : (waited += 50) {
            if (d.archOf(pid)) |arch| return .{ .pid = pid, .arch = arch, .reloaded = false };
            if (os.process.exitsWithin(pid, 50)) break;
        } else {
            if (stop_if.stopped()) return null;
            return d.refuse(error.TimedOut, "the proxy beside {s} didn't load Wraith. See {s}", .{ exe, (try d.tellProxy(a, exe)).log });
        }
        // Gone already, as when its store starts it over
        stop_if.found(false);
        w.ignore(pid) catch return error.Failed;
    }
    return null;
}

/// By a helper of its bitness.
fn dumpOf(d: *Daemon, pid: u32, path: []const u8) boot.Error!void {
    const arch = inject.archOfPid(pid) catch |err| return d.refuse(if (err == error.NotFound) error.NotFound else error.Failed, "can't dump {d}: {t}", .{ pid, err });
    const helper = d.helpers.start(if (arch == .x86) .x86 else .x64, .none) catch |err| return if (err == error.OutOfMemory) rt.explain(d.runtime, error.Failed, "out of memory", .{}) else error.Failed;
    defer helper.end();
    rt.await(d.io(), helper.calls.dump(pid, path)) catch |err| {
        const why = d.gpa.dupe(u8, rt.explanation(d.runtime, err)) catch return error.Failed;
        defer d.gpa.free(why);
        return d.refuse(error.Failed, "can't dump {d}: {s}", .{ pid, if (why.len > 0) why else @errorName(err) });
    };
}

/// The arch of the runtime connected from `pid`.
fn archOf(d: *Daemon, pid: u32) ?W.Arch {
    d.lock.lock();
    defer d.lock.unlock();
    return (d.connOf(pid) orelse return null).sessionOf().?.arch;
}

/// `exe`'s folder changed by the player's call: a proxy put in, or taken out.
fn putProxy(d: *Daemon, a: std.mem.Allocator, exe: []const u8, dll: ?L.ProxyDll, ignore_anticheat: bool) boot.Error!C.Proxy {
    const folder = try d.proxyFolder(a, exe);
    if (!ignore_anticheat) {
        const where = d.places(a) catch return error.Failed;
        const install = stores.identifyGame(a, d.io(), exe, where) catch return error.Failed;
        if (install.anticheat.len != 0) return d.refuse(error.AntiCheat, "{s} has anti-cheat ({s})", .{ install.name.optional() orelse std.fs.path.basename(exe), install.anticheat.slice()[0].label.slice() });
    }
    d.temporary.forget(exe) catch |err| return d.proxyFailed(err, exe);
    return folder.put(d.options.bin, try d.tellProxy(a, exe), dll) catch |err| d.proxyFailed(err, exe);
}

fn proxyFailed(d: *Daemon, err: boot.Error, exe: []const u8) boot.Error {
    return switch (err) {
        error.Denied => if (d.onlyAdmins(exe))
            d.refuse(err, "only administrators can add files beside {s}. `wraith proxy allow` lets you", .{exe})
        else
            d.refuse(err, "can't change the proxy beside {s} while the game's running", .{exe}),
        error.NotOurs => d.refuse(err, "another program's DLL is beside {s}", .{exe}),
        error.NotFound => d.refuse(err, "{s} doesn't exist", .{exe}),
        else => d.refuse(err, "can't change the proxy beside {s}: {t}", .{ exe, err }),
    };
}

fn onlyAdmins(d: *Daemon, exe: []const u8) bool {
    const dir = std.fs.path.dirname(exe) orelse return false;
    return !(os.access.canAdd(d.gpa, dir) catch return false);
}

/// Has the player let us add files beside `exe`. False if they say no.
fn allow(d: *Daemon, a: std.mem.Allocator, exe: []const u8) boot.Error!bool {
    _ = try d.proxyFolder(a, exe);
    if (!d.onlyAdmins(exe)) return true;
    const helper = std.fs.path.join(a, &.{ d.options.bin, "utils", "wraith-helper_x64.exe" }) catch return error.Failed;
    const sid = os.user.sidAlloc(a) catch return error.Failed;
    const process = os.process.spawnElevated(a, helper, &.{ "--allow", sid, exe }) catch |err| return switch (err) {
        error.Declined => false,
        else => d.refuse(error.Failed, "can't start {s} as administrator: {t}", .{ helper, err }),
    };
    defer process.close();
    const code = while (true) : (os.thread.sleepMs(20)) break process.exitCode() orelse continue;
    if (code != 0 or d.onlyAdmins(exe)) return d.refuse(error.Failed, "Windows wouldn't let files be added beside {s}. wraith-helper ended with {d}", .{ exe, code });
    log.info("files can be added beside {s} now", .{exe});
    return true;
}

/// Saves `change`, then gives running games their plugins again, as which copy loads may have changed.
fn devSet(d: *Daemon, change: Settings.DevChange) Served.Dev {
    const R = skry.Result(C.BootError, skry.Slice(C.DevFolder));
    const pair = rt.make(d.runtime, Served.Dev) catch return .none;
    d.settings.setDev(change) catch |err| {
        rt.resolve(pair.resolver, R.from(d.refuse(error.Failed, "can't save the dev settings: {t}", .{err})));
        return pair.promise;
    };
    if (change == .folder) d.dev_watch.again();
    if (change == .use_installed or change == .folder) begin(&d.group, d.io(), reload, .{d}) catch d.reload();
    const list = d.devFolders(rt.holding(&pair.resolver)) catch return failed(pair);
    rt.resolve(pair.resolver, R.from(skry.Slice(C.DevFolder).from(list)));
    d.changes.mark(.machine);
    return pair.promise;
}

fn devChange(d: *Daemon, folder: []const u8, add_it: bool) Served.Dev {
    const R = skry.Result(C.BootError, skry.Slice(C.DevFolder));
    const pair = rt.make(d.runtime, Served.Dev) catch return .none;
    if (add_it and !isFolder(d.io(), folder)) {
        rt.resolve(pair.resolver, R.from(d.refuse(error.NotFound, "{s} isn't the full path of a folder", .{folder})));
        return pair.promise;
    }
    (if (add_it) d.settings.addDev(folder) else d.settings.removeDev(folder)) catch |err| {
        rt.resolve(pair.resolver, R.from(d.refuse(error.Failed, "can't save the dev folders: {t}", .{err})));
        return pair.promise;
    };
    d.dev_watch.again();
    begin(&d.group, d.io(), reload, .{d}) catch d.reload();
    const list = d.devFolders(rt.holding(&pair.resolver)) catch return failed(pair);
    rt.resolve(pair.resolver, R.from(skry.Slice(C.DevFolder).from(list)));
    d.changes.mark(.machine);
    return pair.promise;
}

fn isFile(at: std.Io, path: []const u8) bool {
    const file = std.Io.Dir.openFileAbsolute(at, path, .{}) catch return false;
    file.close(at);
    return true;
}

fn isFolder(at: std.Io, path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    var dir = std.Io.Dir.openDirAbsolute(at, path, .{}) catch return false;
    dir.close(at);
    return true;
}

/// A copy of `launch`'s arguments, as they only last until the call returns.
const Launch = struct {
    arena: std.heap.ArenaAllocator,
    exe: []const u8,
    args: []const []const u8,

    fn create(gpa: std.mem.Allocator, exe: []const u8, args: []const skry.String) error{OutOfMemory}!*Launch {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const l = try a.create(Launch);
        const copied = try a.alloc([]const u8, args.len);
        for (copied, args) |*to, from| to.* = try a.dupe(u8, from.slice());
        l.* = .{ .arena = undefined, .exe = try a.dupe(u8, exe), .args = copied };
        l.arena = arena;
        return l;
    }

    fn destroy(l: *Launch) void {
        var arena = l.arena;
        arena.deinit();
    }
};

/// A `play` call's text, copied.
const Play = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    exe: ?[]const u8,
    console: bool,
    ignore_anticheat: bool,

    /// Not through its store.
    by_exe: bool = false,

    /// For one that's started.
    plugins: L.PluginsFrom = .anywhere,

    fn create(gpa: std.mem.Allocator, id: []const u8, exe: ?[]const u8, console: bool, ignore_anticheat: bool) error{OutOfMemory}!*Play {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const p = try a.create(Play);
        p.* = .{ .arena = undefined, .id = try a.dupe(u8, id), .exe = if (exe) |e| try a.dupe(u8, e) else null, .console = console, .ignore_anticheat = ignore_anticheat };
        p.arena = arena;
        return p;
    }

    fn destroy(p: *Play) void {
        var arena = p.arena;
        arena.deinit();
    }
};

/// A `playWithout` call, with its own memory.
const Without = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    exe: ?[]const u8,
    by_exe: bool,
    args: []const []const u8,

    fn create(gpa: std.mem.Allocator, id: []const u8, exe: ?[]const u8, by_exe: bool, args: []const skry.String) error{OutOfMemory}!*Without {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const w = try a.create(Without);
        const list = try a.alloc([]const u8, args.len);
        for (args, list) |x, *to| to.* = try a.dupe(u8, x.slice());
        w.* = .{ .arena = undefined, .id = try a.dupe(u8, id), .exe = if (exe) |e| try a.dupe(u8, e) else null, .by_exe = by_exe, .args = list };
        w.arena = arena;
        return w;
    }

    fn destroy(w: *Without) void {
        var arena = w.arena;
        arena.deinit();
    }
};

/// `Wraith.Commands.Daemon`, one per connection.
const Served = struct {
    daemon: *Daemon,
    conn: *Conn,

    const Booted = Skry.Promise(skry.Result(C.BootError, C.Injected));
    const Ended = Skry.Promise(C.BootError);
    const Listed = Skry.Promise(skry.Result(C.BootError, skry.Slice(W.PluginInfo)));
    const Dev = Skry.Promise(skry.Result(C.BootError, skry.Slice(C.DevFolder)));

    pub fn stop(s: *Served) Skry.Done {
        return s.daemon.later(Skry.Done, stopLater, .{s.daemon});
    }

    fn stopLater(d: *Daemon, resolver: rt.Resolver) void {
        d.end(.stopped);
        rt.resolve(resolver, {});
        d.stop();
    }

    pub fn changes(s: *Served, change: u64) Skry.Promise(C.Changes) {
        return s.daemon.changes.wait(s.daemon.runtime, s.conn.id, change);
    }

    pub fn updates(s: *Served) Skry.Promise(C.Updates) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(C.Updates)) catch return .none;
        d.updates.answer(pair.resolver);
        return pair.promise;
    }

    pub fn checkUpdates(s: *Served) Ended {
        return s.daemon.laterIn(&s.daemon.updates.group, Ended, Updates.checkLater, .{&s.daemon.updates});
    }

    pub fn setEarlyAccess(s: *Served, on: bool) Ended {
        const d = s.daemon;
        return .ready(d.runtime, d.updates.setEarlyAccess(on));
    }

    pub fn updateWraith(s: *Served) Ended {
        return s.daemon.laterIn(&s.daemon.updates.group, Ended, Updates.updateLater, .{&s.daemon.updates});
    }

    pub fn stopping(s: *Served) Skry.Promise(C.Ending) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(C.Ending)) catch return .none;
        d.lock.lock();
        defer d.lock.unlock();
        if (s.conn.stopper) |old| old.fail(.gone);
        s.conn.stopper = pair.resolver;
        return pair.promise;
    }

    pub fn sessions(s: *Served) Skry.Promise(skry.Slice(L.Session)) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(skry.Slice(L.Session))) catch return .none;
        const a = rt.holding(&pair.resolver);
        var out: std.ArrayList(L.Session) = .empty;
        d.lock.lock();
        defer d.lock.unlock();
        for (d.conns.items) |c| if (c.sessionOf()) |session| {
            const copy = d.unit.copyOf("Wraith.Link.Session", session, a) catch return failed(pair);
            out.append(a, @as(*const L.Session, @ptrCast(@alignCast(copy.value.ptr))).*) catch return failed(pair);
        };
        rt.resolve(pair.resolver, skry.Slice(L.Session).from(out.items));
        return pair.promise;
    }

    pub fn attachable(s: *Served) Skry.Promise(skry.Slice(C.Attachable)) {
        return s.daemon.later(Skry.Promise(skry.Slice(C.Attachable)), attachableLater, .{s.daemon});
    }

    fn attachableLater(d: *Daemon, resolver: rt.Resolver) void {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const list = d.runningGames(arena.allocator()) catch return resolver.fail(.internal);
        var without: std.ArrayList(C.Attachable) = .empty;
        {
            d.lock.lock();
            defer d.lock.unlock();
            for (list) |g| {
                const has_it = for (d.conns.items) |c| {
                    const x = c.sessionOf() orelse continue;
                    if (x.pid == g.pid or std.mem.eql(u8, x.install.id.slice(), g.id.slice())) break true;
                } else false;
                if (!has_it) without.append(arena.allocator(), g) catch return resolver.fail(.internal);
            }
        }
        rt.resolve(resolver, skry.Slice(C.Attachable).from(d.unit.copiesOf("Wraith.Commands.Attachable", C.Attachable, without.items, rt.holding(&resolver)) catch return resolver.fail(.internal)));
    }

    pub fn processes(s: *Served, all: bool) Skry.Promise(skry.Slice(C.Process)) {
        return s.daemon.later(Skry.Promise(skry.Slice(C.Process)), processesLater, .{ s.daemon, all });
    }

    fn processesLater(d: *Daemon, all: bool, resolver: rt.Resolver) void {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const list = running.list(arena.allocator(), d.io(), all) catch return resolver.fail(.internal);
        rt.resolve(resolver, skry.Slice(C.Process).from(d.unit.copiesOf("Wraith.Commands.Process", C.Process, list, rt.holding(&resolver)) catch return resolver.fail(.internal)));
    }

    pub fn anticheat(s: *Served) Skry.Promise(skry.Slice(W.AntiCheat)) {
        return s.daemon.later(Skry.Promise(skry.Slice(W.AntiCheat)), anticheatLater, .{s.daemon});
    }

    fn anticheatLater(d: *Daemon, resolver: rt.Resolver) void {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const list = detect.anticheat.system(arena.allocator()) catch return resolver.fail(.internal);
        rt.resolve(resolver, skry.Slice(W.AntiCheat).from(d.unit.copiesOf("Wraith.AntiCheat", W.AntiCheat, list, rt.holding(&resolver)) catch return resolver.fail(.internal)));
    }

    pub fn inject(s: *Served, target: []const u8, console: bool, plugins_from: ?L.PluginsFrom) Booted {
        const d = s.daemon;
        const copy = d.gpa.dupe(u8, target) catch return .failed(d.runtime, error.internal);
        return d.later(Booted, injectLater, .{ d, copy, console, plugins_from });
    }

    fn injectLater(d: *Daemon, target: []u8, console: bool, plugins_from: ?L.PluginsFrom, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer d.gpa.free(target);
        const injected = d.bootInto(target, console, plugins_from) catch |err| {
            const why = d.refuse(err, "can't attach to {s}: {t}", .{ target, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(injected));
    }

    pub fn launch(s: *Served, exe: []const u8, args: []skry.String, console: bool, plugins_from: L.PluginsFrom) Booted {
        const d = s.daemon;
        const copy = Launch.create(d.gpa, exe, args) catch return .failed(d.runtime, error.internal);
        return d.later(Booted, launchLater, .{ d, copy, boot.With{ .console = console, .plugins = plugins_from } });
    }

    fn launchLater(d: *Daemon, l: *Launch, asked: boot.With, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer l.destroy();
        const a = l.arena.allocator();
        d.extendToStart();
        const start: W.Start = .of(.{ .exe = .from(l.exe) });
        const install = d.installAt(a, .{ .path = l.exe });
        var with = asked;
        with.steam_app = if (install) |i| steamAppId(i) else null;
        const by = d.byProxy(a, install, l.exe, start, l.args, with, .{ .daemon = d, .resolver = resolver }) catch |err| return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(err));
        switch (by) {
            .none => {},
            .stopped => return resolver.fail(.cancelled),
            .in => |in| return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(in, with.console))),
        }
        var w = Watch.init(d.gpa, .{ .path = l.exe }) catch return resolver.fail(.internal);
        defer w.deinit();
        const injected = d.loader().launch(l.exe, l.args, with) catch |err| {
            const why = if (err == error.NotFound) d.refuse(err, "{s} doesn't exist", .{l.exe}) else d.refuse(err, "can't start {s} with Wraith attached: {t}", .{ l.exe, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(injected, with.console)));
        // Its store may start it over, as Steam does one it didn't start
        d.loader().follow(&w, injected.pid, with, Stop{ .daemon = d });
    }

    pub fn attach(s: *Served, id: []const u8, exe: ?[]const u8, console: bool, ignore_anticheat: bool) Booted {
        const d = s.daemon;
        const copy = Play.create(d.gpa, id, exe, console, ignore_anticheat) catch return .failed(d.runtime, error.internal);
        return d.later(Booted, attachLater, .{ d, copy });
    }

    fn attachLater(d: *Daemon, p: *Play, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer p.destroy();
        const injected = d.attachTo(p) catch |err| {
            const why = d.refuseOr(err, "can't attach to {s}: {t}", .{ p.id, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(injected, p.console)));
    }

    pub fn watch(s: *Served, target: []const u8, console: bool, plugins_from: L.PluginsFrom) Booted {
        const d = s.daemon;
        const copy = d.gpa.dupe(u8, target) catch return .failed(d.runtime, error.internal);
        return d.later(Booted, watchLater, .{ d, copy, boot.With{ .console = console, .plugins = plugins_from } });
    }

    fn watchLater(d: *Daemon, text: []u8, with: boot.With, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer d.gpa.free(text);
        const target: Watch.Target = .of(d.io(), text);
        d.extendToStart();
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const install = d.installAt(a, target);
        const exe: ?[]const u8 = if (target == .path) text else if (install) |i| i.launch.gameExe.optional() else null;
        if (exe) |x| {
            const by = d.byProxy(a, install, x, stores.start_none, &.{}, with, .{ .daemon = d, .resolver = resolver }) catch |err| return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(err));
            switch (by) {
                .none => {},
                .stopped => return resolver.fail(.cancelled),
                .in => |in| return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(in, with.console))),
            }
        }
        var w = Watch.init(d.gpa, target) catch return resolver.fail(.internal);
        defer w.deinit();
        const got = d.loader().watch(&w, stores.start_none, with, Stop{ .daemon = d, .resolver = resolver }) catch |err| {
            const why = if (w.gave_up) d.refuse(err, "{s} didn't start within 5 minutes", .{text}) else d.refuse(err, "can't attach to {s}: {t}", .{ text, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        const injected = got orelse return resolver.fail(.cancelled);
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(injected, with.console)));
        d.loader().follow(&w, injected.pid, with, Stop{ .daemon = d });
    }

    pub fn unload(s: *Served, pid: u32) Ended {
        return s.daemon.later(Ended, unloadLater, .{ s.daemon, pid });
    }

    fn unloadLater(d: *Daemon, pid: u32, resolver: rt.Resolver) void {
        rt.resolve(resolver, C.BootError.from(if (boot.unload(d.gpa, pid)) |_| {} else |err| d.refuse(err, "can't detach from {d}: {t}", .{ pid, err })));
    }

    pub fn reloadWraith(s: *Served, pid: u32) Ended {
        return s.daemon.later(Ended, reloadLater, .{ s.daemon, pid });
    }

    fn reloadLater(d: *Daemon, pid: u32, resolver: rt.Resolver) void {
        d.lock.lock();
        const with = d.withIn(pid);
        d.lock.unlock();
        rt.resolve(resolver, C.BootError.from(if (d.loader().reload(pid, with)) |_| {} else |err| d.refuse(err, "can't reload {d}: {t}", .{ pid, err })));
    }

    pub fn plugins(s: *Served, pid: u32) Listed {
        const d = s.daemon;
        d.lock.lock();
        const list = if (d.connOf(pid)) |c| c.plugins.list() else null;
        d.lock.unlock();
        const asked = list orelse return .ready(d.runtime, error.NotFound);
        return d.later(Listed, pluginsLater, .{ d, asked });
    }

    fn pluginsLater(d: *Daemon, asked: Skry.Promise(skry.Slice(W.PluginInfo)), resolver: rt.Resolver) void {
        const list = rt.await(d.io(), asked) catch return resolver.fail(.gone);
        const copies = d.unit.copiesOf("Wraith.PluginInfo", W.PluginInfo, list, rt.holding(&resolver)) catch return resolver.fail(.internal);
        rt.resolve(resolver, skry.Result(C.BootError, skry.Slice(W.PluginInfo)).from(skry.Slice(W.PluginInfo).from(copies)));
    }

    pub fn setPlugin(s: *Served, game: []const u8, id: []const u8, on: bool) Ended {
        const d = s.daemon;
        var asked: std.ArrayList(Skry.Promise(W.PluginError)) = .empty;
        defer asked.deinit(d.gpa);
        {
            d.lock.lock();
            defer d.lock.unlock();
            for (d.conns.items) |c| if (c.sessionOf()) |x| if (std.mem.eql(u8, x.install.id.slice(), game)) {
                asked.append(d.gpa, c.plugins.set(id, on)) catch return .failed(d.runtime, error.internal);
            };
        }
        // Not running, so only saved
        if (asked.items.len == 0) {
            const ended = if (d.settings.setOff(game, id, !on)) |_| {} else |err| d.refuse(error.Failed, "can't turn {s} {s} in {s}: {t}", .{ id, if (on) "on" else "off", game, err });
            return .ready(d.runtime, ended);
        }
        const list = d.gpa.dupe(Skry.Promise(W.PluginError), asked.items) catch {
            for (asked.items) |x| x.drop();
            return .failed(d.runtime, error.internal);
        };
        return d.later(Ended, setLater, .{ d, list });
    }

    /// Each running copy's answer. It saves it too.
    fn setLater(d: *Daemon, asked: []Skry.Promise(W.PluginError), resolver: rt.Resolver) void {
        defer d.gpa.free(asked);
        var found = true;
        for (asked) |x| {
            rt.await(d.io(), x) catch |err| {
                if (rt.isFailure(err)) return resolver.fail(.gone);
                found = false;
            };
        }
        rt.resolve(resolver, C.BootError.from(if (found) {} else error.NotFound));
    }

    pub fn reloadPlugins(s: *Served, pid: u32, id: ?[]const u8) Ended {
        const d = s.daemon;
        d.lock.lock();
        const conn = if (d.connOf(pid)) |c| c.id else null;
        d.lock.unlock();
        const pair = rt.make(d.runtime, Ended) catch return .none;
        const of = conn orelse {
            rt.resolve(pair.resolver, C.BootError.from(d.refuse(error.NotFound, "Wraith isn't in {d}", .{pid})));
            return pair.promise;
        };
        const copy = if (id) |x| rt.holding(&pair.resolver).dupe(u8, x) catch return failed(pair) else null;
        begin(&d.group, d.io(), reloadFor, .{ d, of, copy, pair.resolver, true }) catch reloadFor(d, of, copy, pair.resolver, true);
        return pair.promise;
    }

    pub fn dump(s: *Served, pid: u32, path: []const u8) Ended {
        const d = s.daemon;
        const copy = d.gpa.dupe(u8, path) catch return .failed(d.runtime, error.internal);
        return d.later(Ended, dumpLater, .{ d, pid, copy });
    }

    fn dumpLater(d: *Daemon, pid: u32, path: []u8, resolver: rt.Resolver) void {
        defer d.gpa.free(path);
        rt.resolve(resolver, C.BootError.from(if (d.dumpOf(pid, path)) |_| {} else |err| err));
    }

    const Page = skry.Result(C.BootError, W.LogPage);

    pub fn readLog(s: *Served, pid: ?u32, from: u64) Skry.Promise(Page) {
        const d = s.daemon;
        const of = pid orelse {
            const pair = rt.make(d.runtime, Skry.Promise(Page)) catch return .none;
            if (d.logged.since(rt.holding(&pair.resolver), from)) |page| rt.resolve(pair.resolver, Page.from(page)) else |_| pair.resolver.fail(.internal);
            return pair.promise;
        };
        d.lock.lock();
        const page = if (d.connOf(of)) |c| c.runtime.readLog(from) else null;
        d.lock.unlock();
        const asked = page orelse return .ready(d.runtime, error.NotFound);
        return d.later(Skry.Promise(Page), readLogLater, .{ d, asked });
    }

    fn readLogLater(d: *Daemon, asked: Skry.Promise(W.LogPage), resolver: rt.Resolver) void {
        const page = rt.await(d.io(), asked) catch return resolver.fail(.gone);
        const copy = d.unit.copyOf("Wraith.LogPage", &page, rt.holding(&resolver)) catch return resolver.fail(.internal);
        rt.resolve(resolver, Page.from(@as(*const W.LogPage, @ptrCast(@alignCast(copy.value.ptr))).*));
    }

    const Figures = Skry.Promise(skry.Result(C.BootError, W.UsageFigures));

    pub fn usage(s: *Served, pid: u32) Figures {
        const d = s.daemon;
        d.lock.lock();
        const figures = if (d.connOf(pid)) |c| c.usage.figures() else null;
        d.lock.unlock();
        const asked = figures orelse return .ready(d.runtime, error.NotFound);
        return d.later(Figures, usageLater, .{ d, asked });
    }

    fn usageLater(d: *Daemon, asked: Skry.Promise(W.UsageFigures), resolver: rt.Resolver) void {
        const figures = rt.await(d.io(), asked) catch return resolver.fail(.gone);
        const copy = d.unit.copyOf("Wraith.UsageFigures", &figures, rt.holding(&resolver)) catch return resolver.fail(.internal);
        rt.resolve(resolver, skry.Result(C.BootError, W.UsageFigures).from(@as(*const W.UsageFigures, @ptrCast(@alignCast(copy.value.ptr))).*));
    }

    pub fn resetTimings(s: *Served, pid: u32) Ended {
        const d = s.daemon;
        d.lock.lock();
        const reset = if (d.connOf(pid)) |c| c.usage.resetTimings() else null;
        d.lock.unlock();
        const asked = reset orelse return .ready(d.runtime, error.NotFound);
        return d.later(Ended, resetLater, .{ d, asked });
    }

    fn resetLater(d: *Daemon, asked: Skry.Done, resolver: rt.Resolver) void {
        rt.await(d.io(), asked) catch return resolver.fail(.gone);
        rt.resolve(resolver, @as(C.BootError, @fromBackingInt(@intCast(0))));
    }

    pub fn games(s: *Served) Skry.Promise(skry.Slice(W.Install)) {
        return s.daemon.later(Skry.Promise(skry.Slice(W.Install)), gamesLater, .{s.daemon});
    }

    fn gamesLater(d: *Daemon, resolver: rt.Resolver) void {
        // Folders' listings are big, so only the games themselves are held with the answer
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const list = d.look(a) catch return resolver.fail(.internal);
        // All at once, as most of it is waiting for disks
        var reads: std.Io.Group = .init;
        for (list) |*i| reads.concurrent(d.io(), inspect, .{ d, a, i }) catch inspect(d, a, i);
        reads.await(d.io()) catch return resolver.fail(.cancelled);
        Catalog.stateGames(d, a, list) catch {};
        d.remember(list) catch {};
        rt.resolve(resolver, skry.Slice(W.Install).from(d.unit.copiesOf("Wraith.Install", W.Install, list, rt.holding(&resolver)) catch return resolver.fail(.internal)));
    }

    /// Adds when it was last played and what its files say. Skips that if out of memory.
    fn inspect(d: *Daemon, a: std.mem.Allocator, i: *W.Install) void {
        if (d.settings.lastPlayed(i.id.slice()) catch null) |ours| i.lastPlayed = .from(@max(ours, i.lastPlayed.get() orelse 0));
        i.* = stores.withFolder(a, d.io(), i.*) catch return;
    }

    pub fn addGame(s: *Served, exe: []const u8) Skry.Promise(skry.Result(C.BootError, W.Install)) {
        const d = s.daemon;
        const R = skry.Result(C.BootError, W.Install);
        const pair = rt.make(d.runtime, Skry.Promise(R)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const path = exe;
        if (!std.fs.path.isAbsolute(path) or !isFile(d.io(), path)) {
            rt.resolve(pair.resolver, R.from(d.refuse(error.NotFound, "{s} isn't the full path of an exe", .{path})));
            return pair.promise;
        }
        const where = d.places(a) catch return failed(pair);
        const added = stores.add(a, d.io(), path, where) catch |err| {
            const why = d.refuse(error.Failed, "can't add {s}: {t}", .{ path, err });
            rt.resolve(pair.resolver, R.from(why));
            return pair.promise;
        };
        d.forget();
        var install = added.install;
        inspect(d, a, &install);
        rt.resolve(pair.resolver, R.from(install));
        return pair.promise;
    }

    pub fn removeGame(s: *Served, id: []const u8) Ended {
        const d = s.daemon;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const where = d.places(a) catch return .failed(d.runtime, error.internal);
        const removed = stores.remove(a, d.io(), id, where) catch false;
        d.forget();
        if (removed) return .ready(d.runtime, {});
        return .ready(d.runtime, d.refuse(error.NotFound, "{s} wasn't added by hand", .{id}));
    }

    pub fn siteGames(s: *Served) Skry.Promise(skry.Result(C.BootError, skry.Slice(C.SiteGame))) {
        return s.daemon.later(Skry.Promise(skry.Result(C.BootError, skry.Slice(C.SiteGame))), siteGamesLater, .{s.daemon});
    }

    fn siteGamesLater(d: *Daemon, resolver: rt.Resolver) void {
        const R = skry.Result(C.BootError, skry.Slice(C.SiteGame));
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var why: installing.Why = .{ .a = a };
        // The newest, as a game may have just been added to it
        const folder = d.options.roots.catalog(a) catch return resolver.fail(.internal);
        const c = catalog.get(a, &d.unit, d.io(), d.options.catalog, folder, &why) catch return rt.resolve(resolver, R.from(d.refuse(error.Failed, "can't get wraith.io's games: {s}", .{why.text})));
        const all = stores.catalog.games(a, c.games) catch return resolver.fail(.internal);
        const out = a.alloc(C.SiteGame, all.len) catch return resolver.fail(.internal);
        for (out, all) |*o, g| o.* = .{ .id = .from(g.slug), .name = .from(g.name) };
        rt.resolve(resolver, R.from(skry.Slice(C.SiteGame).from(d.unit.copiesOf("Wraith.Commands.SiteGame", C.SiteGame, out, rt.holding(&resolver)) catch return resolver.fail(.internal))));
    }

    pub fn linkGame(s: *Served, id: []const u8, game: ?[]const u8) Ended {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Ended) catch return .none;
        const a = rt.holding(&pair.resolver);
        const copy = a.dupe(u8, id) catch return failed(pair);
        const to: ?[]const u8 = if (game) |g| a.dupe(u8, g) catch return failed(pair) else null;
        begin(&d.group, d.io(), linkLater, .{ d, copy, to, pair.resolver }) catch linkLater(d, copy, to, pair.resolver);
        return pair.promise;
    }

    fn linkLater(d: *Daemon, id: []const u8, game: ?[]const u8, resolver: rt.Resolver) void {
        rt.resolve(resolver, C.BootError.from(d.linkTo(id, game)));
    }

    pub fn exes(s: *Served, id: []const u8) Skry.Promise(skry.Result(C.BootError, skry.Slice(W.Exe))) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(skry.Result(C.BootError, skry.Slice(W.Exe)))) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, id) catch return failed(pair);
        begin(&d.group, d.io(), exesLater, .{ d, copy, pair.resolver }) catch exesLater(d, copy, pair.resolver);
        return pair.promise;
    }

    fn exesLater(d: *Daemon, id: []const u8, resolver: rt.Resolver) void {
        const R = skry.Result(C.BootError, skry.Slice(W.Exe));
        const a = rt.holding(&resolver);
        const install = d.installOf(a, id) catch |err| return rt.resolve(resolver, R.from(err));
        const list = detect.exes.list(a, d.io(), install.dir.slice(), stores.exeOf(install.launch.start)) catch return resolver.fail(.internal);
        rt.resolve(resolver, R.from(skry.Slice(W.Exe).from(list)));
    }

    pub fn play(s: *Served, id: []const u8, exe: ?[]const u8, by_exe: bool, console: bool, ignore_anticheat: bool, plugins_from: L.PluginsFrom) Booted {
        const d = s.daemon;
        const copy = Play.create(d.gpa, id, exe, console, ignore_anticheat) catch return .failed(d.runtime, error.internal);
        copy.plugins = plugins_from;
        copy.by_exe = by_exe;
        return d.later(Booted, playLater, .{ d, copy });
    }

    fn playLater(d: *Daemon, p: *Play, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer p.destroy();
        var start: Starts.Start = .{ .starts = &d.starts, .id = p.id };
        d.starts.begin(&start) catch return resolver.fail(.internal);
        defer start.end();
        const got = d.playIn(p, resolver, &start) catch |err| {
            const why = d.refuseOr(err, "can't play {s}: {t}", .{ p.id, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        var played = got orelse return resolver.fail(.cancelled);
        defer if (played.watch) |*w| w.deinit();
        start.end();
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(played.in, p.console)));
        if (played.watch) |*w| d.loader().follow(w, played.in.pid, .{ .console = p.console, .plugins = p.plugins }, Stop{ .daemon = d });
    }

    pub fn playWithout(s: *Served, id: []const u8, exe: ?[]const u8, by_exe: bool, args: []skry.String) Ended {
        const d = s.daemon;
        const copy = Without.create(d.gpa, id, exe, by_exe, args) catch return .failed(d.runtime, error.internal);
        return d.later(Ended, playWithoutLater, .{ d, copy });
    }

    fn playWithoutLater(d: *Daemon, w: *Without, resolver: rt.Resolver) void {
        defer w.destroy();
        rt.resolve(resolver, C.BootError.from(if (d.startWithout(w)) |_| {} else |err| d.refuseOr(err, "can't start {s}: {t}", .{ w.id, err })));
    }

    pub fn proxy(s: *Served, exe: []const u8) Skry.Promise(skry.Result(C.BootError, skry.Opt(C.Proxy))) {
        const d = s.daemon;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const folder = d.proxyFolder(arena.allocator(), exe) catch |err| return .ready(d.runtime, err);
        if (d.temporary.has(exe)) return .ready(d.runtime, null);
        const found = folder.find() catch |err| return .ready(d.runtime, d.proxyFailed(err, exe));
        return .ready(d.runtime, found);
    }

    pub fn addProxy(s: *Served, exe: []const u8, dll: ?L.ProxyDll, ignore_anticheat: bool) Skry.Promise(skry.Result(C.BootError, C.Proxy)) {
        const d = s.daemon;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const put = d.putProxy(arena.allocator(), exe, dll, ignore_anticheat);
        return .ready(d.runtime, put);
    }

    const Said = skry.Result(C.BootError, bool);

    pub fn startsWithProxy(s: *Served, id: []const u8) Skry.Promise(Said) {
        const d = s.daemon;
        const copy = d.gpa.dupe(u8, id) catch return .failed(d.runtime, error.internal);
        return d.later(Skry.Promise(Said), startsWithProxyLater, .{ d, copy });
    }

    fn startsWithProxyLater(d: *Daemon, id: []u8, resolver: rt.Resolver) void {
        defer d.gpa.free(id);
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const install = d.inspectedOf(a, id) catch |err| return rt.resolve(resolver, Said.from(err));
        const says = d.startsWithProxy(a, install, install.launch.gameExe.optional()) catch return resolver.fail(.internal);
        rt.resolve(resolver, Said.from(says));
    }

    pub fn setStartsWithProxy(s: *Served, id: []const u8, on: bool) Ended {
        const d = s.daemon;
        d.settings.setStartsWithProxy(id, on) catch |err| return .ready(d.runtime, d.refuse(error.Failed, "can't save how {s} starts: {t}", .{ id, err }));
        return .ready(d.runtime, {});
    }

    pub fn proxyBlocked(s: *Served, exe: []const u8) Skry.Promise(Said) {
        const d = s.daemon;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const folder = d.proxyFolder(arena.allocator(), exe) catch |err| return .ready(d.runtime, err);
        const found = folder.find() catch |err| return .ready(d.runtime, d.proxyFailed(err, exe));
        return .ready(d.runtime, found == null and d.onlyAdmins(exe));
    }

    pub fn allowProxy(s: *Served, exe: []const u8) Skry.Promise(Said) {
        const d = s.daemon;
        const copy = d.gpa.dupe(u8, exe) catch return .failed(d.runtime, error.internal);
        return d.later(Skry.Promise(Said), allowProxyLater, .{ d, copy });
    }

    fn allowProxyLater(d: *Daemon, exe: []u8, resolver: rt.Resolver) void {
        defer d.gpa.free(exe);
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const said = d.allow(arena.allocator(), exe) catch |err| return rt.resolve(resolver, Said.from(err));
        rt.resolve(resolver, Said.from(said));
    }

    pub fn removeProxy(s: *Served, exe: []const u8) Ended {
        const d = s.daemon;
        if (d.temporary.has(exe)) return .ready(d.runtime, d.refuse(error.NotFound, "the proxy beside {s} goes as the game closes", .{exe}));
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const gone = if (d.proxyFolder(arena.allocator(), exe)) |folder| folder.remove() else |err| err;
        const removed = gone catch |err| return .ready(d.runtime, d.proxyFailed(err, exe));
        if (!removed) return .ready(d.runtime, d.refuse(error.NotFound, "no Wraith proxy beside {s}", .{exe}));
        return .ready(d.runtime, {});
    }

    pub fn picture(s: *Served, id: []const u8, shape: C.Shape) Skry.Promise(skry.Result(C.BootError, skry.Opt(C.Picture))) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(skry.Result(C.BootError, skry.Opt(C.Picture)))) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, id) catch return failed(pair);
        begin(&d.group, d.io(), pictureLater, .{ d, copy, shape, pair.resolver }) catch pictureLater(d, copy, shape, pair.resolver);
        return pair.promise;
    }

    fn pictureLater(d: *Daemon, id: []const u8, shape: C.Shape, resolver: rt.Resolver) void {
        const R = skry.Result(C.BootError, skry.Opt(C.Picture));
        // The catalog's read on several threads, which can't share what the answer holds
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const install = d.installOf(a, id) catch |err| return rt.resolve(resolver, R.from(err));
        const found = d.pictureOf(a, install, shape) catch return resolver.fail(.internal);
        const p = found orelse return rt.resolve(resolver, R.from(@as(skry.Opt(C.Picture), .none)));
        const copy = d.unit.copyOf("Wraith.Commands.Picture", &p, rt.holding(&resolver)) catch return resolver.fail(.internal);
        rt.resolve(resolver, R.from(skry.Opt(C.Picture).from(@as(*const C.Picture, @ptrCast(@alignCast(copy.value.ptr))).*)));
    }

    pub fn machine(s: *Served) Skry.Promise(C.Machine) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(C.Machine)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const bin = d.cliDir(a) catch return failed(pair);
        const command = desktop.startupCommand(a, d.launcherExe(a) catch return failed(pair)) catch return failed(pair);
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const dev = d.settings.dev(arena.allocator()) catch return failed(pair);
        const looks = d.lookNow() catch return failed(pair);
        rt.resolve(pair.resolver, C.Machine{
            .theme = looks.theme,
            .reduceMotion = looks.reduceMotion,
            .cli = .{ .dir = .from(bin), .onPath = desktop.onPath(a, bin) },
            .startup = .{ .command = .from(command), .on = desktop.startsWith(a, command) },
            .dev = .from(d.devFolders(a) catch return failed(pair)),
            .earlyAccess = d.settings.earlyAccess() catch false,
            .devReloads = dev.reloads,
        });
        return pair.promise;
    }

    pub fn setCli(s: *Served, on: bool) Skry.Promise(skry.Result(C.BootError, C.Cli)) {
        const d = s.daemon;
        const R = skry.Result(C.BootError, C.Cli);
        const pair = rt.make(d.runtime, Skry.Promise(R)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const bin = d.cliDir(a) catch return failed(pair);
        desktop.setPath(a, bin, on) catch |err| {
            rt.resolve(pair.resolver, R.from(d.refuse(error.Failed, "can't change PATH: {t}", .{err})));
            return pair.promise;
        };
        rt.resolve(pair.resolver, R.from(C.Cli{ .dir = .from(bin), .onPath = on }));
        d.changes.mark(.machine);
        return pair.promise;
    }

    pub fn setStartup(s: *Served, on: bool) Skry.Promise(skry.Result(C.BootError, C.Startup)) {
        const d = s.daemon;
        const R = skry.Result(C.BootError, C.Startup);
        const pair = rt.make(d.runtime, Skry.Promise(R)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const command = desktop.startupCommand(a, d.launcherExe(a) catch return failed(pair)) catch return failed(pair);
        desktop.setStartup(a, command, on) catch {
            rt.resolve(pair.resolver, R.from(d.refuse(error.Failed, "can't change Windows' startup list", .{})));
            return pair.promise;
        };
        rt.resolve(pair.resolver, R.from(C.Startup{ .command = .from(command), .on = on }));
        d.changes.mark(.machine);
        return pair.promise;
    }

    pub fn setTheme(s: *Served, to: W.Theme) Ended {
        const d = s.daemon;
        d.settings.setTheme(to) catch |err| return .ready(d.runtime, d.refuse(error.Failed, "can't save the theme: {t}", .{err}));
        d.tellLook();
        return .ready(d.runtime, {});
    }

    pub fn setReduceMotion(s: *Served, on: bool) Ended {
        const d = s.daemon;
        d.settings.setReduceMotion(on) catch |err| return .ready(d.runtime, d.refuse(error.Failed, "can't save whether motion's reduced: {t}", .{err}));
        d.tellLook();
        return .ready(d.runtime, {});
    }

    pub fn devAdd(s: *Served, folder: []const u8) Dev {
        return s.daemon.devChange(folder, true);
    }

    pub fn devRemove(s: *Served, folder: []const u8) Dev {
        return s.daemon.devChange(folder, false);
    }

    pub fn setDevFolder(s: *Served, folder: []const u8, on: bool) Dev {
        const d = s.daemon;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const has = if (d.settings.devFolders(arena.allocator())) |all| Settings.indexOf(all, folder) != null else |_| false;
        if (has) return d.devSet(.{ .folder = .{ folder, on } });
        const pair = rt.make(d.runtime, Dev) catch return .none;
        rt.resolve(pair.resolver, skry.Result(C.BootError, skry.Slice(C.DevFolder)).from(d.refuse(error.NotFound, "{s} isn't a dev folder", .{folder})));
        return pair.promise;
    }

    pub fn setDevReloads(s: *Served, on: bool) Ended {
        const d = s.daemon;
        const ended = if (d.settings.setDev(.{ .reloads = on })) |_| {} else |err| d.refuse(error.Failed, "can't save the dev settings: {t}", .{err});
        d.changes.mark(.machine);
        return .ready(d.runtime, ended);
    }

    pub fn setDevPluginReloads(s: *Served, id: []const u8, on: bool) Dev {
        return s.daemon.devSet(.{ .plugin_reloads = .{ id, on } });
    }

    pub fn useInstalled(s: *Served, id: []const u8, on: bool) Dev {
        return s.daemon.devSet(.{ .use_installed = .{ id, on } });
    }

    pub fn available(s: *Served, game: ?[]const u8) Skry.Promise(Catalog.Available) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Available)) catch return .none;
        const copy = if (game) |g| rt.holding(&pair.resolver).dupe(u8, g) catch return failed(pair) else null;
        begin(&d.group, d.io(), Catalog.availableLater, .{ d, copy, pair.resolver }) catch Catalog.availableLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn names(s: *Served) Skry.Promise(C.Names) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(C.Names)) catch return .none;
        begin(&d.group, d.io(), Catalog.namesLater, .{ d, pair.resolver }) catch Catalog.namesLater(d, pair.resolver);
        return pair.promise;
    }

    pub fn repositories(s: *Served) Skry.Promise(Catalog.Repositories) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Repositories)) catch return .none;
        begin(&d.group, d.io(), Catalog.repositoriesLater, .{ d, pair.resolver }) catch Catalog.repositoriesLater(d, pair.resolver);
        return pair.promise;
    }

    pub fn addRepository(s: *Served, address: []const u8) Skry.Promise(Catalog.Added) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Added)) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, address) catch return failed(pair);
        begin(&d.group, d.io(), Catalog.addRepositoryLater, .{ d, copy, pair.resolver }) catch Catalog.addRepositoryLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn removeRepository(s: *Served, address: []const u8) Ended {
        return .ready(s.daemon.runtime, Catalog.removeRepository(s.daemon, address));
    }

    pub fn installPlugin(s: *Served, id: []const u8, version: ?[]const u8, repository: ?[]const u8) Skry.Promise(Catalog.Changed) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Changed)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const id_copy = a.dupe(u8, id) catch return failed(pair);
        const version_copy = if (version) |v| a.dupe(u8, v) catch return failed(pair) else null;
        const repository_copy = if (repository) |r| a.dupe(u8, r) catch return failed(pair) else null;
        begin(&d.group, d.io(), Catalog.installLater, .{ d, id_copy, version_copy, repository_copy, pair.resolver }) catch Catalog.installLater(d, id_copy, version_copy, repository_copy, pair.resolver);
        return pair.promise;
    }

    pub fn readPackage(s: *Served, path: []const u8) Skry.Promise(Catalog.Read) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Read)) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, path) catch return failed(pair);
        begin(&d.group, d.io(), Catalog.readPackageLater, .{ d, copy, pair.resolver }) catch Catalog.readPackageLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn installPackage(s: *Served, path: []const u8) Skry.Promise(Catalog.Changed) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Changed)) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, path) catch return failed(pair);
        begin(&d.group, d.io(), Catalog.installPackageLater, .{ d, copy, pair.resolver }) catch Catalog.installPackageLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn uninstallPlugin(s: *Served, id: []const u8) Skry.Promise(Catalog.Changed) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Changed)) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, id) catch return failed(pair);
        begin(&d.group, d.io(), Catalog.uninstallLater, .{ d, copy, pair.resolver }) catch Catalog.uninstallLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn updatePlugins(s: *Served, id: ?[]const u8) Skry.Promise(Catalog.Changed) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Changed)) catch return .none;
        const copy = if (id) |x| rt.holding(&pair.resolver).dupe(u8, x) catch return failed(pair) else null;
        begin(&d.group, d.io(), Catalog.updateLater, .{ d, copy, pair.resolver }) catch Catalog.updateLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn account(s: *Served) Skry.Promise(C.Account) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(C.Account)) catch return .none;
        d.account.answer(pair.resolver);
        return pair.promise;
    }

    pub fn pluginWork(s: *Served) Skry.Promise(W.PluginWork) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(W.PluginWork)) catch return .none;
        d.work.answer(pair.resolver);
        return pair.promise;
    }

    pub fn starting(s: *Served) Skry.Promise(skry.Slice(C.Starting)) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(skry.Slice(C.Starting))) catch return .none;
        d.starts.answer(pair.resolver);
        return pair.promise;
    }

    pub fn signIn(s: *Served) Ended {
        return s.daemon.laterIn(&s.daemon.account.group, Ended, Account.signInLater, .{&s.daemon.account});
    }

    pub fn connect(s: *Served, code: []const u8) Ended {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Ended) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, code) catch return failed(pair);
        begin(&d.account.group, d.io(), Account.connectLater, .{ &d.account, copy, pair.resolver }) catch Account.connectLater(&d.account, copy, pair.resolver);
        return pair.promise;
    }

    pub fn signOut(s: *Served) Ended {
        return s.daemon.laterIn(&s.daemon.account.group, Ended, Account.signOutLater, .{&s.daemon.account});
    }
};

test {
    _ = @import("tests.zig");
    _ = Settings;
    _ = OldFiles;
    _ = Shaders;
    _ = running;
    _ = attachable;
    _ = proxies;
    _ = TemporaryProxies;
    _ = boot;
    _ = Watch;
    _ = Catalog;
}
