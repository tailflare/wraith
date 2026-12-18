//! Serves this user's daemon pipe until it's been idle for a while. One per user. The CLI and launcher use `Wraith.Commands.Daemon`, and games use `Wraith.Link.Daemon`.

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
const Catalog = @import("Catalog.zig");
const installing = @import("shared_install");
const desktop = installing.desktop;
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

/// What the launcher shows as Wraith's log, once `main` has `std.log` write there.
logged: Log,

/// Boots, unloads and calls into games under way.
group: std.Io.Group = .init,

/// Held while plugins are installed, updated or taken out, one change at a time.
changing_plugins: std.Io.Mutex = .init,

/// Set as it closes, ending waits for games to start.
stopping: os.atomic.Value(bool) = .init(false),

/// Games being got into, or waited for, which an update holds off for.
booting: os.atomic.Value(u32) = .init(0),

/// Exes starting by proxy that were asked for with the console.
proxied_consoles: std.ArrayList([]const u8) = .empty,

/// Guards `conns`, each one's session, `consoles` and `proxied_consoles`.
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

pub const Moving = struct { pid: u32, console: bool };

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
    catalog: @import("shared_catalog").Source = .{},

    /// It exits after this long with no clients.
    idle_ms: u32 = 30_000,

    /// How often it checks for being idle.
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

    /// `updates`'s, settled as they change, under the daemon's lock.
    watcher: ?Watcher = null,

    /// Its stopper's settled, so the stop waits for it to go.
    told: bool = false,

    served: Served,

    const Watcher = struct { from: u64, resolver: rt.Resolver };

    fn sessionOf(c: *const Conn) ?*const L.Session {
        const s = c.session orelse return null;
        return @ptrCast(@alignCast(s.value.ptr));
    }

    pub fn join(c: *Conn, session: L.Session) Skry.Promise(L.Joined) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(L.Joined)) catch return .none;
        const copy = d.unit.copyOf("Wraith.Link.Session", &session, d.gpa) catch return failed(pair);
        var console = false;
        {
            d.lock.lock();
            defer d.lock.unlock();
            if (c.session) |*s| s.deinit();
            c.session = copy;
            for (d.proxied_consoles.items) |exe| console = console or os.path.same(exe, session.exe.slice());
        }
        log.info("{s} is running Wraith, {d}", .{ nameOf(&session), session.pid });
        d.playedNow(session.install.id.slice());
        const found = d.pick(rt.holding(&pair.resolver), session.install.id.slice()) catch return failed(pair);
        const theme = d.settings.theme() catch return failed(pair);
        rt.resolve(pair.resolver, L.Joined{ .plugins = .from(found), .console = console, .theme = theme, .roaming = .from(d.options.roots.roaming), .local = .from(d.options.roots.local) });
        return pair.promise;
    }

    pub fn setPlugin(c: *Conn, id: skry.String, on: bool) Skry.Done {
        const d = c.daemon;
        d.lock.lock();
        const game = if (c.sessionOf()) |s| d.gpa.dupe(u8, s.install.id.slice()) catch null else null;
        d.lock.unlock();
        defer if (game) |g| d.gpa.free(g);
        d.settings.setOff(game orelse return rt.failed(d.runtime, Skry.Done, .internal) catch .none, id.slice(), !on) catch return rt.failed(d.runtime, Skry.Done, .internal) catch .none;
        return rt.settled(d.runtime, Skry.Done, {}) catch .none;
    }

    const Compiled = skry.Result(W.ShaderError, W.ShaderCompiled);

    pub fn compileShader(c: *Conn, source: W.ShaderSource, plugin: skry.String) Skry.Promise(Compiled) {
        const d = c.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Compiled)) catch return .none;
        const copy = d.unit.copyOf("Wraith.ShaderSource", &source, rt.holding(&pair.resolver)) catch return failed(pair);
        const asked: *const W.ShaderSource = @ptrCast(@alignCast(copy.value.ptr));
        const of = rt.holding(&pair.resolver).dupe(u8, plugin.slice()) catch return failed(pair);
        d.group.concurrent(d.io(), compileLater, .{ d, c.id, asked, of, pair.resolver }) catch return failed(pair);
        return pair.promise;
    }

    fn compileLater(d: *Daemon, conn: u64, source: *const W.ShaderSource, plugin: []const u8, resolver: rt.Resolver) void {
        defer skry_rt.letGo();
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
            if (c.id == g.conn) break c.runtime.readShader(.from(path), .from(g.plugin));
        } else null;
        d.lock.unlock();
        const given = rt.awaitFor(d.io(), asked orelse return rt.explain(d.runtime, error.Failed, "the game has closed", .{}), .{ .duration = .{ .raw = .fromMilliseconds(answer_ms), .clock = .awake } }) catch |err|
            return rt.explain(d.runtime, error.Failed, "couldn't get {s} from the game: {t}", .{ path, err });
        return a.dupe(u8, (try given.get()).slice()) catch error.Failed;
    }
};

/// `Taken` if this user's daemon is running already.
pub fn create(gpa: std.mem.Allocator, options: Options) !*Daemon {
    const d = try gpa.create(Daemon);
    errdefer gpa.destroy(d);
    d.* = .{ .gpa = gpa, .options = options, .server = undefined, .threaded = .init(gpa, .{}), .runtime = undefined, .unit = undefined, .settings = undefined, .helpers = undefined, .shaders = undefined, .updates = undefined, .logged = .init(gpa) };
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
    d.updates = try .init(d);
    errdefer d.updates.deinit();
    d.server = try .init(gpa, options.name, .{ .first = true });
    return d;
}

/// Closes every client, waits for running work and frees the pipe's name.
pub fn destroy(d: *Daemon) void {
    d.stopping.store(true, .release);
    d.updates.close();
    d.helpers.close();
    // Running work still uses them
    d.lock.lock();
    var conns = d.conns;
    d.conns = .empty;
    d.lock.unlock();
    for (conns.items) |c| d.free(c);
    conns.deinit(d.gpa);
    d.group.await(d.io()) catch {};
    d.helpers.deinit();
    d.updates.deinit();
    d.moving.deinit(d.gpa);
    d.consoles.deinit(d.gpa);
    d.proxied_consoles.deinit(d.gpa);
    if (d.found) |*f| f.arena.deinit();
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

/// Till it's idle or stopped.
pub fn run(d: *Daemon) void {
    var idle: u32 = 0;
    while (true) {
        const conn = d.server.accept(d.options.tick_ms) catch |err| switch (err) {
            error.TimedOut => {
                idle = if (d.reap() == 0) idle + d.options.tick_ms else 0;
                d.updates.tick();
                if (idle >= d.options.idle_ms) return;
                continue;
            },
            error.Stopped => return,
            error.Unexpected => continue,
        };
        idle = 0;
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

/// `err` with why, for whoever asked, and in the log.
pub fn refuse(d: *Daemon, err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    log.warn(fmt, args);
    return rt.explain(d.runtime, err, fmt, args);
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
    if (c.watcher) |w| w.resolver.fail(.gone);
    if (c.session) |*s| s.deinit();
    d.gpa.destroy(c);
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

/// The plugin folders for `game`: dev folders, then built-ins, then installed. The first with an id wins.
fn pick(d: *Daemon, a: std.mem.Allocator, game: []const u8) error{OutOfMemory}![]L.Found {
    var out: std.ArrayList(L.Found) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    var found: std.ArrayList(plugins.Found) = .empty;
    const off = try d.settings.offIn(a, game);
    for (try d.settings.devFolders(a)) |folder| try plugins.scan(a, d.io(), folder, true, &found);
    const dev = found.items.len;
    try plugins.scan(a, d.io(), try std.fs.path.join(a, &.{ d.options.bin, "plugins" }), false, &found);
    const builtin_end = found.items.len;
    try plugins.scan(a, d.io(), try d.options.roots.plugins(a), false, &found);
    for (found.items, 0..) |f, i| {
        const id: ?[]const u8 = if (f.read == .ok) f.read.ok.id else null;
        if (id) |x| {
            if (i >= dev and contains(ids.items, x)) continue;
            try ids.append(a, x);
        }
        try out.append(a, .{
            .folder = .from(f.folder),
            .source = if (i < dev) .dev else if (i < builtin_end) .builtin else .installed,
            .off = if (id) |x| Settings.indexOf(off, x) != null else false,
        });
    }
    return out.items;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// Every dev folder, with its plugins and any problems.
fn devFolders(d: *Daemon, a: std.mem.Allocator) error{OutOfMemory}![]C.DevFolder {
    const folders = try d.settings.devFolders(a);
    const out = try a.alloc(C.DevFolder, folders.len);
    for (folders, out) |folder, *o| {
        var found: std.ArrayList(plugins.Found) = .empty;
        try plugins.scan(a, d.io(), folder, true, &found);
        var ids: std.ArrayList(skry.String) = .empty;
        var problems: std.ArrayList(skry.String) = .empty;
        for (found.items) |f| switch (f.read) {
            .ok => |x| try ids.append(a, .from(x.id)),
            .bad => |p| try problems.append(a, .from(try std.fmt.allocPrint(a, "{s}: {f}", .{ f.folder, p }))),
        };
        o.* = .{ .folder = .from(folder), .plugins = .from(ids.items), .problems = .from(problems.items) };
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

/// Runs `call` with `args` and its promise's resolver as a task in the group, or right here if it can't.
fn later(d: *Daemon, comptime P: type, comptime call: anytype, args: anytype) P {
    return d.laterIn(&d.group, P, call, args);
}

fn laterIn(d: *Daemon, group: *std.Io.Group, comptime P: type, comptime call: anytype, args: anytype) P {
    const pair = rt.make(d.runtime, P) catch return .none;
    const all = args ++ .{pair.resolver};
    group.concurrent(d.io(), call, all) catch @call(.auto, call, all);
    return pair.promise;
}

/// Tells who's watching that the updates have changed.
pub fn tellUpdates(d: *Daemon) void {
    d.lock.lock();
    defer d.lock.unlock();
    for (d.conns.items) |c| if (c.watcher) |w| {
        if (w.from == d.updates.changeNow()) continue;
        c.watcher = null;
        d.updates.answer(w.resolver);
    };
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
            if (c.sessionOf()) |s| d.moving.append(d.gpa, .{ .pid = s.pid, .console = d.consoles.get(s.pid) orelse false }) catch {};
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
    return .{ .gpa = d.gpa, .bin = d.options.bin, .pipe = d.options.name };
}

/// Into the game `target` names.
fn bootInto(d: *Daemon, target: []const u8, console: bool) boot.Error!C.Injected {
    return d.booted(try d.loader().load(try boot.pidOf(target), .running, console), console);
}

/// Remembers whether it has the console, for reloading it the same.
fn booted(d: *Daemon, injected: C.Injected, console: bool) C.Injected {
    d.lock.lock();
    defer d.lock.unlock();
    d.consoles.put(d.gpa, injected.pid, console) catch {};
    return injected;
}

/// Whether a wait for a game should end: its caller's gone, or the daemon's closing.
const Stop = struct {
    daemon: *Daemon,
    resolver: ?rt.Resolver = null,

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
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    errdefer arena.deinit();
    const games = d.unit.copiesOf("Wraith.Install", W.Install, list, arena.allocator()) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
    d.found_lock.lock();
    defer d.found_lock.unlock();
    if (d.found) |*f| f.arena.deinit();
    d.found = .{ .arena = arena, .games = games };
    return list;
}

/// Call when installs change.
fn forget(d: *Daemon) void {
    d.found_lock.lock();
    defer d.found_lock.unlock();
    if (d.found) |*f| f.arena.deinit();
    d.found = null;
}

/// Installed games that are running, with or without Wraith. Called often, so it only looks for installs when needed.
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

/// `install`'s picture from Steam's library cache, if it's a Steam game and Steam has one.
fn pictureOf(d: *Daemon, a: std.mem.Allocator, install: W.Install, shape: C.Shape) error{OutOfMemory}!?C.Picture {
    const appid = steamAppId(install) orelse return null;
    const where = try d.places(a);
    const root = where.steam orelse return null;
    const path = (stores.steamArt(a, d.io(), root, appid, if (shape == .tall) .tall else .wide) catch return null) orelse return null;
    const data = (try stores.files.read(a, d.io(), path)) orelse return null;
    return .{ .type = .from("image/jpeg"), .data = .from(data) };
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

/// What `play` injected into, and what it watched for.
const Played = struct {
    in: C.Injected,
    watched: ?Watch.Target = null,
};

/// The install `p` names. Fails if it has anti-cheat, unless ignored.
fn playable(d: *Daemon, a: std.mem.Allocator, p: *Play) boot.Error!W.Install {
    // Its folder's anti-cheat too, not only what its store says
    const install = stores.withFolder(a, d.io(), try d.installOf(a, p.id)) catch return error.Failed;
    const name = install.name.optional() orelse p.id;
    if (install.anticheat.len != 0 and !p.ignore_anticheat) {
        return d.refuse(error.AntiCheat, "{s} has anti-cheat ({s})", .{ name, install.anticheat.slice()[0].label.slice() });
    }
    return install;
}

/// Null if its caller gave up first.
fn playIn(d: *Daemon, p: *Play, resolver: rt.Resolver) boot.Error!?Played {
    const a = p.arena.allocator();
    const install = try d.playable(a, p);
    const plan = stores.withPick(install.launch, p.exe);
    Catalog.keep(d, install, plan.gameExe.optional());
    if (plan.gameExe.optional()) |exe| if (d.proxyBeside(a, exe)) |_| {
        const in = try d.startProxied(a, exe, plan.start, &.{}, p.console, .{ .daemon = d, .resolver = resolver }) orelse return null;
        return .{ .in = in };
    };
    if (stores.startsGame(plan)) return .{ .in = try d.loader().launch(stores.exeOf(plan.start).?, &.{}, p.console) };
    const target: Watch.Target = if (plan.gameExe.optional()) |exe| .{ .path = exe } else .{ .folder = install.dir.slice() };
    const in = try d.loader().watch(target, plan.start, p.console, Stop{ .daemon = d, .resolver = resolver }) orelse return null;
    return .{ .in = in, .watched = target };
}

/// Attaches to `p`'s running game, using the player's exe or the best match.
fn attachTo(d: *Daemon, p: *Play) boot.Error!C.Injected {
    const a = p.arena.allocator();
    const install = try d.playable(a, p);
    if (p.exe) |exe| if (boot.pidOfExe(a, exe) catch return error.Failed) |pid| return d.loader().load(pid, .running, p.console);
    for (d.runningGames(a) catch return error.Failed) |g| if (std.mem.eql(u8, g.id.slice(), install.id.slice())) return d.loader().load(g.pid, .running, p.console);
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
    return folder.put(d.options.bin, d.whereWraithIs(), d.pipeToName(a), there.dll) catch |err| {
        log.info("can't update the proxy beside {s}: {t}", .{ exe, err });
        return there;
    };
}

/// The pipe name to give a proxy, or null if it's this user's daemon's, which the runtime knows.
fn pipeToName(d: *Daemon, a: std.mem.Allocator) ?[]const u8 {
    const usual = core.daemon.pipeName(a) catch return d.options.name;
    return if (std.mem.eql(u8, usual, d.options.name)) null else d.options.name;
}

/// Starts a game with a proxy and waits for its runtime to connect. Null if stopped first.
fn startProxied(d: *Daemon, a: std.mem.Allocator, exe: []const u8, start: W.Start, args: []const []const u8, console: bool, stop_if: Stop) boot.Error!?C.Injected {
    if (console) {
        d.lock.lock();
        defer d.lock.unlock();
        d.proxied_consoles.append(d.gpa, exe) catch return error.Failed;
    }
    defer if (console) {
        d.lock.lock();
        defer d.lock.unlock();
        for (d.proxied_consoles.items, 0..) |x, i| if (x.ptr == exe.ptr) {
            _ = d.proxied_consoles.swapRemove(i);
            break;
        };
    };
    // Watching first, so it can't start unseen
    var w = Watch.init(a, .{ .path = exe }) catch return error.Failed;
    defer w.deinit();
    try d.loader().startPlain(start, args);
    while (!stop_if.stopped()) : (os.thread.sleepMs(50)) {
        const pid = (w.poll() catch return error.Failed) orelse continue;
        var waited: u32 = 0;
        while (waited < proxied_ms and !stop_if.stopped()) : (waited += 50) {
            if (d.archOf(pid)) |arch| return .{ .pid = pid, .arch = arch, .reloaded = false };
            if (os.process.exitsWithin(pid, 50)) break;
        } else {
            if (stop_if.stopped()) return null;
            return d.refuse(error.TimedOut, "the proxy beside {s} didn't load Wraith. See {s} there", .{ exe, L.proxyLog });
        }
        // Gone already, as when its store starts it over
        w.ignore(pid) catch return error.Failed;
    }
    return null;
}

/// By a helper of its bitness.
fn dumpOf(d: *Daemon, pid: u32, path: []const u8) boot.Error!void {
    const arch = inject.archOfPid(pid) catch |err| return d.refuse(if (err == error.NotFound) error.NotFound else error.Failed, "can't dump {d}: {t}", .{ pid, err });
    const helper = d.helpers.start(if (arch == .x86) .x86 else .x64, .none) catch |err| return if (err == error.OutOfMemory) rt.explain(d.runtime, error.Failed, "out of memory", .{}) else error.Failed;
    defer helper.end();
    const made = rt.await(d.io(), helper.calls.dump(pid, .from(path))) catch |err| return d.refuse(error.Failed, "can't dump {d}: {t}", .{ pid, err });
    made.check() catch |err| {
        const why = d.gpa.dupe(u8, rt.explanation(d.runtime, err)) catch return error.Failed;
        defer d.gpa.free(why);
        return d.refuse(error.Failed, "can't dump {d}: {s}", .{ pid, why });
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
    return folder.put(d.options.bin, d.whereWraithIs(), d.pipeToName(a), dll) catch |err| d.proxyFailed(err, exe);
}

fn proxyFailed(d: *Daemon, err: boot.Error, exe: []const u8) boot.Error {
    return switch (err) {
        error.Denied => d.refuse(err, "can't change the folder of {s}. Close the game or run as administrator", .{exe}),
        error.NotOurs => d.refuse(err, "another program's DLL is beside {s}", .{exe}),
        error.NotFound => d.refuse(err, "{s} doesn't exist", .{exe}),
        else => d.refuse(err, "can't change the proxy beside {s}: {t}", .{ exe, err }),
    };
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
    const list = d.devFolders(rt.holding(&pair.resolver)) catch return failed(pair);
    rt.resolve(pair.resolver, R.from(skry.Slice(C.DevFolder).from(list)));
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

    pub fn updates(s: *Served, change: u64) Skry.Promise(C.Updates) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(C.Updates)) catch return .none;
        d.lock.lock();
        defer d.lock.unlock();
        if (s.conn.watcher) |old| old.resolver.fail(.gone);
        s.conn.watcher = null;
        if (change == d.updates.changeNow()) s.conn.watcher = .{ .from = change, .resolver = pair.resolver } else d.updates.answer(pair.resolver);
        return pair.promise;
    }

    pub fn checkUpdates(s: *Served) Ended {
        return s.daemon.laterIn(&s.daemon.updates.group, Ended, Updates.checkLater, .{&s.daemon.updates});
    }

    pub fn update(s: *Served) Ended {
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

    pub fn anticheat(s: *Served) Skry.Promise(skry.Slice(W.Detected)) {
        return s.daemon.later(Skry.Promise(skry.Slice(W.Detected)), anticheatLater, .{s.daemon});
    }

    fn anticheatLater(d: *Daemon, resolver: rt.Resolver) void {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const list = detect.anticheat.system(arena.allocator()) catch return resolver.fail(.internal);
        rt.resolve(resolver, skry.Slice(W.Detected).from(d.unit.copiesOf("Wraith.Detected", W.Detected, list, rt.holding(&resolver)) catch return resolver.fail(.internal)));
    }

    pub fn inject(s: *Served, target: skry.String, console: bool) Booted {
        const d = s.daemon;
        const copy = d.gpa.dupe(u8, target.slice()) catch return rt.failed(d.runtime, Booted, .internal) catch .none;
        return d.later(Booted, injectLater, .{ d, copy, console });
    }

    fn injectLater(d: *Daemon, target: []u8, console: bool, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer d.gpa.free(target);
        const injected = d.bootInto(target, console) catch |err| {
            const why = d.refuse(err, "can't attach to {s}: {t}", .{ target, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(injected));
    }

    pub fn launch(s: *Served, exe: skry.String, args: skry.Slice(skry.String), console: bool) Booted {
        const d = s.daemon;
        const copy = Launch.create(d.gpa, exe.slice(), args.slice()) catch return rt.failed(d.runtime, Booted, .internal) catch .none;
        return d.later(Booted, launchLater, .{ d, copy, console });
    }

    fn launchLater(d: *Daemon, l: *Launch, console: bool, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer l.destroy();
        const a = l.arena.allocator();
        if (d.proxyBeside(a, l.exe) != null) {
            const start: W.Start = .of(.{ .exe = .from(l.exe) });
            const got = d.startProxied(a, l.exe, start, l.args, console, .{ .daemon = d, .resolver = resolver }) catch |err| return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(err));
            const in = got orelse return resolver.fail(.cancelled);
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(in, console)));
        }
        const injected = d.loader().launch(l.exe, l.args, console) catch |err| {
            const why = if (err == error.NotFound) d.refuse(err, "{s} doesn't exist", .{l.exe}) else d.refuse(err, "can't start {s} with Wraith attached: {t}", .{ l.exe, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(injected, console)));
        // Its store may start it over, as Steam does one it didn't start
        d.loader().follow(.{ .path = l.exe }, injected.pid, console, Stop{ .daemon = d });
    }

    pub fn attach(s: *Served, id: skry.String, exe: skry.String, console: bool, ignore_anticheat: bool) Booted {
        const d = s.daemon;
        const copy = Play.create(d.gpa, id.slice(), exe.optional(), console, ignore_anticheat) catch return rt.failed(d.runtime, Booted, .internal) catch .none;
        return d.later(Booted, attachLater, .{ d, copy });
    }

    fn attachLater(d: *Daemon, p: *Play, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer p.destroy();
        const injected = d.attachTo(p) catch |err| {
            const why = if (rt.explanation(d.runtime, err).len > 0) err else d.refuse(err, "can't attach to {s}: {t}", .{ p.id, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(injected, p.console)));
    }

    pub fn watch(s: *Served, target: skry.String, console: bool) Booted {
        const d = s.daemon;
        const copy = d.gpa.dupe(u8, target.slice()) catch return rt.failed(d.runtime, Booted, .internal) catch .none;
        return d.later(Booted, watchLater, .{ d, copy, console });
    }

    fn watchLater(d: *Daemon, text: []u8, console: bool, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer d.gpa.free(text);
        const target: Watch.Target = .of(d.io(), text);
        const got = d.loader().watch(target, stores.start_none, console, Stop{ .daemon = d, .resolver = resolver }) catch |err| {
            const why = d.refuse(err, "can't attach to {s}: {t}", .{ text, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        const injected = got orelse return resolver.fail(.cancelled);
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(injected, console)));
        d.loader().follow(target, injected.pid, console, Stop{ .daemon = d });
    }

    pub fn unload(s: *Served, pid: u32) Ended {
        return s.daemon.later(Ended, unloadLater, .{ s.daemon, pid });
    }

    fn unloadLater(d: *Daemon, pid: u32, resolver: rt.Resolver) void {
        rt.resolve(resolver, C.BootError.from(if (boot.unload(d.gpa, pid)) |_| {} else |err| d.refuse(err, "can't detach from {d}: {t}", .{ pid, err })));
    }

    pub fn reload(s: *Served, pid: u32) Ended {
        return s.daemon.later(Ended, reloadLater, .{ s.daemon, pid });
    }

    fn reloadLater(d: *Daemon, pid: u32, resolver: rt.Resolver) void {
        d.lock.lock();
        const console = d.consoles.get(pid) orelse false;
        d.lock.unlock();
        rt.resolve(resolver, C.BootError.from(if (d.loader().reload(pid, console)) |_| {} else |err| d.refuse(err, "can't reload {d}: {t}", .{ pid, err })));
    }

    pub fn plugins(s: *Served, pid: u32) Listed {
        const d = s.daemon;
        d.lock.lock();
        const list = if (d.connOf(pid)) |c| c.plugins.list() else null;
        d.lock.unlock();
        const asked = list orelse return rt.settled(d.runtime, Listed, .from(error.NotFound)) catch .none;
        return d.later(Listed, pluginsLater, .{ d, asked });
    }

    fn pluginsLater(d: *Daemon, asked: Skry.Promise(skry.Slice(W.PluginInfo)), resolver: rt.Resolver) void {
        defer skry_rt.letGo();
        const list = rt.await(d.io(), asked) catch return resolver.fail(.gone);
        const copies = d.unit.copiesOf("Wraith.PluginInfo", W.PluginInfo, list.slice(), rt.holding(&resolver)) catch return resolver.fail(.internal);
        rt.resolve(resolver, skry.Result(C.BootError, skry.Slice(W.PluginInfo)).from(skry.Slice(W.PluginInfo).from(copies)));
    }

    pub fn setPlugin(s: *Served, pid: u32, id: skry.String, on: bool) Ended {
        const d = s.daemon;
        d.lock.lock();
        const set = if (d.connOf(pid)) |c| c.plugins.set(id, on) else null;
        d.lock.unlock();
        const asked = set orelse return rt.settled(d.runtime, Ended, .NotFound) catch .none;
        return d.later(Ended, setLater, .{ d, asked });
    }

    fn setLater(d: *Daemon, asked: Skry.Promise(W.PluginError), resolver: rt.Resolver) void {
        defer skry_rt.letGo();
        const result = rt.await(d.io(), asked) catch return resolver.fail(.gone);
        rt.resolve(resolver, C.BootError.from(if (result.check()) |_| {} else |_| error.NotFound));
    }

    pub fn dump(s: *Served, pid: u32, path: skry.String) Ended {
        const d = s.daemon;
        const copy = d.gpa.dupe(u8, path.slice()) catch return rt.failed(d.runtime, Ended, .internal) catch .none;
        return d.later(Ended, dumpLater, .{ d, pid, copy });
    }

    fn dumpLater(d: *Daemon, pid: u32, path: []u8, resolver: rt.Resolver) void {
        defer skry_rt.letGo();
        defer d.gpa.free(path);
        rt.resolve(resolver, C.BootError.from(if (d.dumpOf(pid, path)) |_| {} else |err| err));
    }

    const Page = skry.Result(C.BootError, W.LogPage);

    pub fn readLog(s: *Served, pid: skry.Opt(u32), from: u64) Skry.Promise(Page) {
        const d = s.daemon;
        const of = pid.get() orelse {
            const pair = rt.make(d.runtime, Skry.Promise(Page)) catch return .none;
            if (d.logged.since(rt.holding(&pair.resolver), from)) |page| rt.resolve(pair.resolver, Page.from(page)) else |_| pair.resolver.fail(.internal);
            return pair.promise;
        };
        d.lock.lock();
        const page = if (d.connOf(of)) |c| c.runtime.readLog(from) else null;
        d.lock.unlock();
        const asked = page orelse return rt.settled(d.runtime, Skry.Promise(Page), .from(error.NotFound)) catch .none;
        return d.later(Skry.Promise(Page), readLogLater, .{ d, asked });
    }

    fn readLogLater(d: *Daemon, asked: Skry.Promise(W.LogPage), resolver: rt.Resolver) void {
        defer skry_rt.letGo();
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
        const asked = figures orelse return rt.settled(d.runtime, Figures, .from(error.NotFound)) catch .none;
        return d.later(Figures, usageLater, .{ d, asked });
    }

    fn usageLater(d: *Daemon, asked: Skry.Promise(W.UsageFigures), resolver: rt.Resolver) void {
        defer skry_rt.letGo();
        const figures = rt.await(d.io(), asked) catch return resolver.fail(.gone);
        const copy = d.unit.copyOf("Wraith.UsageFigures", &figures, rt.holding(&resolver)) catch return resolver.fail(.internal);
        rt.resolve(resolver, skry.Result(C.BootError, W.UsageFigures).from(@as(*const W.UsageFigures, @ptrCast(@alignCast(copy.value.ptr))).*));
    }

    pub fn resetTimings(s: *Served, pid: u32) Ended {
        const d = s.daemon;
        d.lock.lock();
        const reset = if (d.connOf(pid)) |c| c.usage.resetTimings() else null;
        d.lock.unlock();
        const asked = reset orelse return rt.settled(d.runtime, Ended, .NotFound) catch .none;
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
        rt.resolve(resolver, skry.Slice(W.Install).from(d.unit.copiesOf("Wraith.Install", W.Install, list, rt.holding(&resolver)) catch return resolver.fail(.internal)));
    }

    /// Adds when it was last played and what its files say. Skips that if out of memory.
    fn inspect(d: *Daemon, a: std.mem.Allocator, i: *W.Install) void {
        if (d.settings.lastPlayed(i.id.slice()) catch null) |ours| i.lastPlayed = .from(@max(ours, i.lastPlayed.get() orelse 0));
        i.* = stores.withFolder(a, d.io(), i.*) catch return;
    }

    pub fn addGame(s: *Served, exe: skry.String) Skry.Promise(skry.Result(C.BootError, W.Install)) {
        const d = s.daemon;
        const R = skry.Result(C.BootError, W.Install);
        const pair = rt.make(d.runtime, Skry.Promise(R)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const path = exe.slice();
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

    pub fn removeGame(s: *Served, id: skry.String) Ended {
        const d = s.daemon;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const where = d.places(a) catch return rt.failed(d.runtime, Ended, .internal) catch .none;
        const removed = stores.remove(a, d.io(), id.slice(), where) catch false;
        d.forget();
        if (removed) return rt.settled(d.runtime, Ended, C.BootError.from(@as(C.BootError.Error!void, {}))) catch .none;
        return rt.settled(d.runtime, Ended, .from(d.refuse(error.NotFound, "{s} wasn't added by hand", .{id.slice()}))) catch .none;
    }

    pub fn exes(s: *Served, id: skry.String) Skry.Promise(skry.Result(C.BootError, skry.Slice(W.Exe))) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(skry.Result(C.BootError, skry.Slice(W.Exe)))) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, id.slice()) catch return failed(pair);
        d.group.concurrent(d.io(), exesLater, .{ d, copy, pair.resolver }) catch exesLater(d, copy, pair.resolver);
        return pair.promise;
    }

    fn exesLater(d: *Daemon, id: []const u8, resolver: rt.Resolver) void {
        const R = skry.Result(C.BootError, skry.Slice(W.Exe));
        const a = rt.holding(&resolver);
        const install = d.installOf(a, id) catch |err| return rt.resolve(resolver, R.from(err));
        const list = detect.exes.list(a, d.io(), install.dir.slice(), stores.exeOf(install.launch.start)) catch return resolver.fail(.internal);
        rt.resolve(resolver, R.from(skry.Slice(W.Exe).from(list)));
    }

    pub fn play(s: *Served, id: skry.String, exe: skry.String, console: bool, ignore_anticheat: bool) Booted {
        const d = s.daemon;
        const copy = Play.create(d.gpa, id.slice(), exe.optional(), console, ignore_anticheat) catch return rt.failed(d.runtime, Booted, .internal) catch .none;
        return d.later(Booted, playLater, .{ d, copy });
    }

    fn playLater(d: *Daemon, p: *Play, resolver: rt.Resolver) void {
        _ = d.booting.fetchAdd(1, .acq_rel);
        defer _ = d.booting.fetchSub(1, .acq_rel);
        defer p.destroy();
        const got = d.playIn(p, resolver) catch |err| {
            const why = if (rt.explanation(d.runtime, err).len > 0) err else d.refuse(err, "can't play {s}: {t}", .{ p.id, err });
            return rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(why));
        };
        const played = got orelse return resolver.fail(.cancelled);
        rt.resolve(resolver, skry.Result(C.BootError, C.Injected).from(d.booted(played.in, p.console)));
        if (played.watched) |target| d.loader().follow(target, played.in.pid, p.console, Stop{ .daemon = d });
    }

    pub fn proxy(s: *Served, exe: skry.String) Skry.Promise(skry.Result(C.BootError, skry.Opt(C.Proxy))) {
        const d = s.daemon;
        const R = skry.Result(C.BootError, skry.Opt(C.Proxy));
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const folder = d.proxyFolder(arena.allocator(), exe.slice()) catch |err| return rt.settled(d.runtime, Skry.Promise(R), R.from(err)) catch .none;
        const found = folder.find() catch |err| return rt.settled(d.runtime, Skry.Promise(R), R.from(d.proxyFailed(err, exe.slice()))) catch .none;
        return rt.settled(d.runtime, Skry.Promise(R), R.from(skry.Opt(C.Proxy).from(found))) catch .none;
    }

    pub fn addProxy(s: *Served, exe: skry.String, dll: skry.Opt(L.ProxyDll), ignore_anticheat: bool) Skry.Promise(skry.Result(C.BootError, C.Proxy)) {
        const d = s.daemon;
        const R = skry.Result(C.BootError, C.Proxy);
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const put = d.putProxy(arena.allocator(), exe.slice(), dll.get(), ignore_anticheat);
        return rt.settled(d.runtime, Skry.Promise(R), if (put) |p| R.from(p) else |err| R.from(err)) catch .none;
    }

    pub fn removeProxy(s: *Served, exe: skry.String) Ended {
        const d = s.daemon;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const gone = if (d.proxyFolder(arena.allocator(), exe.slice())) |folder| folder.remove() else |err| err;
        const removed = gone catch |err| return rt.settled(d.runtime, Ended, C.BootError.from(d.proxyFailed(err, exe.slice()))) catch .none;
        if (!removed) return rt.settled(d.runtime, Ended, C.BootError.from(d.refuse(error.NotFound, "no Wraith proxy beside {s}", .{exe.slice()}))) catch .none;
        return rt.settled(d.runtime, Ended, C.BootError.from(@as(C.BootError.Error!void, {}))) catch .none;
    }

    pub fn picture(s: *Served, id: skry.String, shape: C.Shape) Skry.Promise(skry.Result(C.BootError, skry.Opt(C.Picture))) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(skry.Result(C.BootError, skry.Opt(C.Picture)))) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, id.slice()) catch return failed(pair);
        d.group.concurrent(d.io(), pictureLater, .{ d, copy, shape, pair.resolver }) catch pictureLater(d, copy, shape, pair.resolver);
        return pair.promise;
    }

    fn pictureLater(d: *Daemon, id: []const u8, shape: C.Shape, resolver: rt.Resolver) void {
        const R = skry.Result(C.BootError, skry.Opt(C.Picture));
        const a = rt.holding(&resolver);
        const install = d.installOf(a, id) catch |err| return rt.resolve(resolver, R.from(err));
        const found = d.pictureOf(a, install, shape) catch return resolver.fail(.internal);
        rt.resolve(resolver, R.from(skry.Opt(C.Picture).from(found)));
    }

    pub fn cli(s: *Served) Skry.Promise(C.Cli) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(C.Cli)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const bin = d.cliDir(a) catch return failed(pair);
        rt.resolve(pair.resolver, C.Cli{ .dir = .from(bin), .onPath = desktop.onPath(a, bin) });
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
        return pair.promise;
    }

    pub fn startup(s: *Served) Skry.Promise(C.Startup) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(C.Startup)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const command = desktop.startupCommand(a, d.launcherExe(a) catch return failed(pair)) catch return failed(pair);
        rt.resolve(pair.resolver, C.Startup{ .command = .from(command), .on = desktop.startsWith(a, command) });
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
        return pair.promise;
    }

    pub fn theme(s: *Served) Skry.Promise(W.Theme) {
        const d = s.daemon;
        return rt.settled(d.runtime, Skry.Promise(W.Theme), d.settings.theme() catch return .none) catch .none;
    }

    pub fn setTheme(s: *Served, to: W.Theme) Ended {
        const d = s.daemon;
        d.settings.setTheme(to) catch |err| return rt.settled(d.runtime, Ended, C.BootError.from(d.refuse(error.Failed, "can't save the theme: {t}", .{err}))) catch .none;
        {
            d.lock.lock();
            defer d.lock.unlock();
            for (d.conns.items) |c| if (c.session != null) c.runtime.setTheme(to).drop();
        }
        return rt.settled(d.runtime, Ended, C.BootError.from(@as(C.BootError.Error!void, {}))) catch .none;
    }

    pub fn devList(s: *Served) Skry.Promise(skry.Slice(C.DevFolder)) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(skry.Slice(C.DevFolder))) catch return .none;
        const list = d.devFolders(rt.holding(&pair.resolver)) catch return failed(pair);
        rt.resolve(pair.resolver, skry.Slice(C.DevFolder).from(list));
        return pair.promise;
    }

    pub fn devAdd(s: *Served, folder: skry.String) Dev {
        return s.daemon.devChange(folder.slice(), true);
    }

    pub fn devRemove(s: *Served, folder: skry.String) Dev {
        return s.daemon.devChange(folder.slice(), false);
    }

    pub fn available(s: *Served, game: skry.String) Skry.Promise(Catalog.Available) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Available)) catch return .none;
        const copy = if (game.optional()) |g| rt.holding(&pair.resolver).dupe(u8, g) catch return failed(pair) else null;
        d.group.concurrent(d.io(), Catalog.availableLater, .{ d, copy, pair.resolver }) catch Catalog.availableLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn installPlugin(s: *Served, id: skry.String, version: skry.String) Skry.Promise(Catalog.Changed) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Changed)) catch return .none;
        const a = rt.holding(&pair.resolver);
        const id_copy = a.dupe(u8, id.slice()) catch return failed(pair);
        const version_copy = if (version.optional()) |v| a.dupe(u8, v) catch return failed(pair) else null;
        d.group.concurrent(d.io(), Catalog.installLater, .{ d, id_copy, version_copy, pair.resolver }) catch Catalog.installLater(d, id_copy, version_copy, pair.resolver);
        return pair.promise;
    }

    pub fn uninstallPlugin(s: *Served, id: skry.String) Ended {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Ended) catch return .none;
        const copy = rt.holding(&pair.resolver).dupe(u8, id.slice()) catch return failed(pair);
        d.group.concurrent(d.io(), Catalog.uninstallLater, .{ d, copy, pair.resolver }) catch Catalog.uninstallLater(d, copy, pair.resolver);
        return pair.promise;
    }

    pub fn updatePlugins(s: *Served, id: skry.String) Skry.Promise(Catalog.Changed) {
        const d = s.daemon;
        const pair = rt.make(d.runtime, Skry.Promise(Catalog.Changed)) catch return .none;
        const copy = if (id.optional()) |x| rt.holding(&pair.resolver).dupe(u8, x) catch return failed(pair) else null;
        d.group.concurrent(d.io(), Catalog.updateLater, .{ d, copy, pair.resolver }) catch Catalog.updateLater(d, copy, pair.resolver);
        return pair.promise;
    }
};

test {
    _ = @import("tests.zig");
    _ = Settings;
    _ = Shaders;
    _ = running;
    _ = attachable;
    _ = proxies;
    _ = boot;
    _ = Watch;
    _ = Catalog;
}
