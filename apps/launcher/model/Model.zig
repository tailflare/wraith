//! The launcher's state and actions, without UI. Only for `step`'s thread, except `go` and `follow`.

const std = @import("std");
const os = @import("lib_os");
const core = @import("shared_core");
const Picker = @import("lib_picker").Picker;
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Unit = @import("shared_units");
const Link = @import("shared_link").Link;
const C = @import("shared_commands").Commands;
const Calls = @import("Calls.zig");
const Covers = @import("Covers.zig");
const Game = @import("Game.zig");
const Library = @import("Library.zig");
const Linking = @import("Linking.zig");
const Logs = @import("Logs.zig");
const Machine = @import("Machine.zig");
const Play = @import("Play.zig");
const License = @import("shared_about").License;
const Plugins = @import("Plugins.zig");
const Repositories = @import("Repositories.zig");
const Prefs = @import("Prefs.zig");
const Processes = @import("Processes.zig");
const Running = @import("Running.zig");
const Updates = @import("Updates.zig");
const Account = @import("Account.zig");
const Cached = @import("cached.zig").Cached;

const W = wraith.Wraith;
const Done = wraith.Skry.Done;

const Model = @This();

/// Set when there's work. Never freed, as late work may set it.
pub var bell: os.sync.Signal = .{};

a: std.mem.Allocator,
io: std.Io,
unit: *const Unit,
front: Front,
calls: Calls,

daemon: ?C.Daemon = null,

daemon_pid: ?u32 = null,

/// For a newer version, so the launcher restarts too.
restarting: bool = false,

/// The last `changes` number, and if a request is pending.
seen: u64 = 0,
watching: bool = false,
games: Cached(W.Install, "Wraith.Install") = .{},
sessions: Cached(Link.Session, "Wraith.Link.Session") = .{},
asking_sessions: bool = false,

/// Changed since the request, so ask again after it.
sessions_again: bool = false,

/// The games running without Wraith, as last heard.
attachable: Cached(C.Attachable, "Wraith.Commands.Attachable") = .{},

asking_attachable: bool = false,

/// Anywhere on the PC.
anticheat: Cached(W.AntiCheat, "Wraith.AntiCheat") = .{},

asking_anticheat: bool = false,
running_again: bool = false,

fetching: u32 = 0,

screen: Screen = .library,

/// For `.game`.
game_id: std.ArrayList(u8) = .empty,

covers: Covers,
prefs: Prefs,
library: Library,
game: Game,
linking: Linking,
plugins: Plugins,
repositories: Repositories,
play: Play,
running: Running,
processes: Processes,
machine: Machine,
logs: Logs,
updates: Updates,
account: Account,

/// Shown over any page.
picker: ?*Picker = null,
picker_title: []const u8 = "",
picked: Picked = undefined,

/// The picker has something new to show.
picker_news: os.atomic.Value(bool) = .init(false),

// Set by `go`, from any thread
lock: os.sync.Mutex = .{},
wanted: ?Screen = null,
wanted_id: std.ArrayList(u8) = .empty,
wanted_link: std.ArrayList(u8) = .empty,

pub const Screen = enum { library, running, plugins, develop, settings, about, account, game };

const Picked = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque, path: []const u8) void };

/// Shows the model. Called on its thread.
pub const Front = struct {
    ctx: *anyopaque,

    changed: *const fn (ctx: *anyopaque) void,

    /// Another screen, from its top.
    moved: *const fn (ctx: *anyopaque) void,

    say: *const fn (ctx: *anyopaque, why: []const u8) void,

    /// Attached, and the player wants it hidden.
    hide: *const fn (ctx: *anyopaque) void,

    quit: *const fn (ctx: *anyopaque) void,

    /// In their own window.
    licenses: *const fn (ctx: *anyopaque) void,

    /// The licences are freed once it returns.
    pluginLicenses: *const fn (ctx: *anyopaque, title: []const u8, all: []const License) void,
};

/// In place, as its parts point at it. `prefs_path` must outlive it.
pub fn init(m: *Model, a: std.mem.Allocator, io: std.Io, runtime: rt.Runtime, unit: *const Unit, prefs_path: []const u8, front: Front) void {
    m.* = .{
        .a = a,
        .io = io,
        .unit = unit,
        .front = front,
        .calls = .{ .a = a, .io = io, .runtime = runtime, .bell = &bell, .trouble = .{ .ctx = m, .func = trouble } },
        .covers = .{ .a = a, .bell = &bell },
        .prefs = .init(a, io, prefs_path),
        .library = .{ .m = m },
        .game = .{ .m = m },
        .linking = .{ .m = m },
        .plugins = .{ .m = m },
        .repositories = .{ .m = m },
        .play = .{ .m = m },
        .running = .{ .m = m },
        .processes = .{ .m = m },
        .machine = .{ .m = m },
        .logs = .{ .m = m },
        .updates = .{ .m = m },
        .account = .{ .m = m },
    };
}

pub fn deinit(m: *Model) void {
    m.calls.deinit();
    m.dropPicker();
    m.games.clear();
    m.sessions.clear();
    m.attachable.clear();
    m.anticheat.clear();
    m.covers.deinit();
    m.prefs.deinit();
    m.library.deinit();
    m.game.deinit();
    m.linking.deinit();
    m.plugins.deinit();
    m.repositories.deinit();
    m.play.deinit();
    m.running.deinit();
    m.processes.deinit();
    m.machine.deinit();
    m.logs.deinit();
    m.updates.deinit();
    m.account.deinit();
    m.game_id.deinit(m.a);
    m.wanted_id.deinit(m.a);
    m.wanted_link.deinit(m.a);
}

// The daemon

pub fn joined(m: *Model, daemon: C.Daemon) void {
    m.daemon = daemon;
    m.seen = 0;
    m.watching = false;
    m.asking_sessions = false;
    m.sessions_again = false;
    m.asking_attachable = false;
    m.asking_anticheat = false;
    m.running_again = false;
    m.calls.askQuietly(daemon.stopping(), m, stopping);
    m.plugins.joined();
    m.game.joined();
    m.logs.joined();
    m.account.joined();
    // The first answer has everything
    m.watch();
    m.changed();
}

fn watch(m: *Model) void {
    const d = m.daemon orelse return;
    if (m.watching) return;
    m.watching = true;
    m.calls.askQuietly(d.changes(m.seen), m, heardChanges);
}

fn heardChanges(m: *Model, answer: ?C.Changes) void {
    m.watching = false;
    // Wait for it to reconnect
    const c = answer orelse return;
    m.seen = c.change;
    if (c.sessions) {
        m.askSessions();
        m.game.askPlugins();
    }
    if (c.running) m.askRunning();
    if (c.games) m.askGames();
    if (c.plugins) {
        m.plugins.ask();
        m.repositories.load();
        m.game.askListed();
    }
    if (c.pluginWork) m.plugins.askWork();
    if (c.starting) m.play.askStep();
    if (c.updates) m.updates.ask();
    if (c.account) m.account.ask();
    if (c.machine) m.machine.load();
    m.watch();
}

/// Call before closing, as pending calls end too.
pub fn left(m: *Model) void {
    m.daemon = null;
    m.calls.drop();
    m.changed();
}

fn stopping(m: *Model, answer: ?C.Ending) void {
    const why = answer orelse return;
    m.restarting = why == .updating;
    m.front.quit(m.front.ctx);
}

/// A game can be started or attached to now.
pub fn canEnter(m: *const Model) bool {
    return m.daemon != null and m.play.starting == null and m.running.busy == 0;
}

/// Handles pending work. True if there's more, else wait for `bell`.
pub fn step(m: *Model) bool {
    m.moveOn();
    m.hearPicked();
    if (m.daemon != null) {
        m.game.step();
        m.logs.step();
        m.updates.step();
        m.account.step();
        m.fetch();
    }
    const more = m.calls.step();
    m.prefs.save();
    return more;
}

/// All running games, and anti-cheat.
pub fn refreshRunning(m: *Model) void {
    m.askSessions();
    m.askRunning();
}

/// Games without Wraith, and anti-cheat.
pub fn askRunning(m: *Model) void {
    const d = m.daemon orelse return;
    if (m.asking_anticheat or m.asking_attachable) {
        m.running_again = true;
        return;
    }
    m.asking_anticheat = true;
    m.calls.askQuietly(d.anticheat(), m, hearAnticheat);
    m.asking_attachable = true;
    m.calls.askQuietly(d.attachable(), m, hearAttachable);
}

/// Asks again if needed, after both answers.
fn heardRunning(m: *Model) void {
    if (!m.running_again or m.asking_anticheat or m.asking_attachable) return;
    m.running_again = false;
    m.askRunning();
}

pub fn askSessions(m: *Model) void {
    const d = m.daemon orelse return;
    if (m.asking_sessions) {
        m.sessions_again = true;
        return;
    }
    m.asking_sessions = true;
    m.calls.askQuietly(d.sessions(), m, hearSessions);
}

fn hearSessions(m: *Model, answer: ?Calls.Answer(@TypeOf(C.Daemon.sessions(undefined)))) void {
    m.asking_sessions = false;
    if (m.sessions_again) {
        m.sessions_again = false;
        return m.askSessions();
    }
    const list = (answer orelse return);
    const same = m.sessions.heard and list.len == m.sessions.items.len and for (list, m.sessions.items) |x, y| {
        if (x.pid != y.pid) break false;
    } else true;
    if (same) return;
    m.sessions.set(m.a, m.unit, list);
    if (m.play.entered) |e| if (m.sessionOf(e.id) != null) m.play.settled();
    m.changed();
    // Last played times changed too
    m.askGames();
}

fn hearAttachable(m: *Model, answer: ?Calls.Answer(@TypeOf(C.Daemon.attachable(undefined)))) void {
    m.asking_attachable = false;
    defer m.heardRunning();
    const list = (answer orelse return);
    const same = m.attachable.heard and list.len == m.attachable.items.len and for (list, m.attachable.items) |x, y| {
        if (x.pid != y.pid or !std.mem.eql(u8, x.id.slice(), y.id.slice())) break false;
    } else true;
    if (same) return;
    const was_there = if (m.play.entered) |e| m.isAttachable(e.pid) else false;
    m.attachable.set(m.a, m.unit, list);
    // It exited without a session
    if (was_there and !m.isAttachable(m.play.entered.?.pid)) m.play.settled();
    m.changed();
}

fn hearAnticheat(m: *Model, answer: ?Calls.Answer(@TypeOf(C.Daemon.anticheat(undefined)))) void {
    m.asking_anticheat = false;
    defer m.heardRunning();
    const list = (answer orelse return);
    const same = m.anticheat.heard and list.len == m.anticheat.items.len and for (list, m.anticheat.items) |x, y| {
        if (!std.mem.eql(u8, x.file.slice(), y.file.slice())) break false;
    } else true;
    if (same) return;
    m.anticheat.set(m.a, m.unit, list);
    m.changed();
}

pub fn askGames(m: *Model) void {
    const d = m.daemon orelse return;
    _ = m.calls.ask(d.games(), m, hearGames);
}

/// Done once answered.
pub fn refresh(m: *Model) Done {
    const d = m.daemon orelse return .none;
    const call = m.calls.ask(d.games(), m, hearGames) orelse return .none;
    return call.promise();
}

fn hearGames(m: *Model, answer: ?Calls.Answer(@TypeOf(C.Daemon.games(undefined)))) void {
    const list = answer orelse return;
    for (list) |*g| if (m.gameOf(g.id.slice())) |was| if (!std.mem.eql(u8, g.game.slice(), was.game.slice())) m.covers.forget(g.id.slice());
    m.games.set(m.a, m.unit, list);
    m.changed();
}

/// A few at a time.
fn fetch(m: *Model) void {
    const d = m.daemon orelse return;
    while (m.fetching < 4) {
        const cover = m.covers.next() orelse return;
        m.fetching += 1;
        m.calls.askQuietly(d.picture(cover.id, cover.shape), Fetch{ .m = m, .cover = cover }, Fetch.heard);
    }
}

const Fetch = struct {
    m: *Model,
    cover: *Covers.Cover,

    fn heard(f: Fetch, answer: ?Calls.Answer(@TypeOf(C.Daemon.picture(undefined, undefined, undefined)))) void {
        f.m.fetching -= 1;
        if (f.m.daemon == null) return f.m.covers.unasked(f.cover);
        const picture = if (answer) |x| x else null;
        f.m.covers.give(f.cover, if (picture) |p| p.data.slice() else null);
    }
};

// For the views

pub fn changed(m: *Model) void {
    m.front.changed(m.front.ctx);
}

pub fn say(m: *Model, why: []const u8) void {
    m.front.say(m.front.ctx, why);
}

pub fn checkUpdates(m: *Model) void {
    m.updates.wantCheck();
}

pub fn showLicenses(m: *Model) void {
    m.front.licenses(m.front.ctx);
}

fn trouble(ctx: *anyopaque, why: []const u8) void {
    const m: *Model = @ptrCast(@alignCast(ctx));
    m.say(why);
}

/// `id` is for the game screen. Any thread.
pub fn go(m: *Model, to: Screen, id: []const u8) void {
    m.lock.lock();
    defer m.lock.unlock();
    m.wanted = to;
    m.write(&m.wanted_id, id);
    bell.set();
}

/// Opens a `wraith://` link's screen or a `.wrp`, or signs in. Any thread.
pub fn follow(m: *Model, link: []const u8) void {
    m.lock.lock();
    defer m.lock.unlock();
    m.wanted = if (Account.codeOf(link) != null) m.wanted orelse m.screen else .plugins;
    m.write(&m.wanted_link, link);
    bell.set();
}

pub fn open(m: *Model, id: []const u8) void {
    m.go(.game, id);
}

fn moveOn(m: *Model) void {
    var known = true;
    {
        m.lock.lock();
        defer m.lock.unlock();
        m.screen = m.wanted orelse return;
        m.wanted = null;
        m.write(&m.game_id, m.wanted_id.items);
        if (m.wanted_link.items.len > 0) known = m.account.follow(m.wanted_link.items) or m.plugins.follow(m.wanted_link.items);
        m.wanted_link.clearRetainingCapacity();
    }
    if (!known) m.say("That link isn't one Wraith knows.");
    switch (m.screen) {
        .plugins => {
            m.plugins.ask();
            m.plugins.readFile();
        },
        .game => m.game.askListed(),
        else => {},
    }
    m.front.moved(m.front.ctx);
    m.changed();
}

pub fn gameOf(m: *const Model, id: []const u8) ?*const W.Install {
    for (m.games.items) |*g| if (std.mem.eql(u8, g.id.slice(), id)) return g;
    return null;
}

pub fn sessionOf(m: *const Model, id: []const u8) ?*const Link.Session {
    for (m.sessions.items) |*s| if (std.mem.eql(u8, s.install.id.slice(), id)) return s;
    return null;
}

fn isAttachable(m: *const Model, pid: u32) bool {
    return for (m.attachable.items) |x| {
        if (x.pid == pid) break true;
    } else false;
}

pub fn attachableOf(m: *const Model, id: []const u8) ?*const C.Attachable {
    if (m.sessionOf(id) != null or m.play.enteredOf(id) != null) return null;
    for (m.attachable.items) |*x| if (std.mem.eql(u8, x.id.slice(), id)) return x;
    return null;
}

pub fn without(m: *const Model, a: std.mem.Allocator) error{OutOfMemory}![]const *const C.Attachable {
    var out: std.ArrayList(*const C.Attachable) = .empty;
    for (m.attachable.items) |*x| if (m.gameOf(x.id.slice()) != null and m.attachableOf(x.id.slice()) == x) try out.append(a, x);
    return out.items;
}

/// `text` may be part of `to`.
pub fn write(m: *Model, to: *std.ArrayList(u8), text: []const u8) void {
    const copy = m.a.dupe(u8, text) catch return;
    defer m.a.free(copy);
    to.clearRetainingCapacity();
    to.appendSlice(m.a, copy) catch {};
}

// Player actions

pub const programs: []const Picker.Kind = &.{.{ .name = "Programs", .extensions = &.{"exe"} }};

/// Does nothing if a picker is open.
pub fn pick(m: *Model, title: []const u8, options: Picker.Options, ctx: anytype, comptime then: fn (@TypeOf(ctx), []const u8) void) void {
    if (m.picker != null) return;
    m.startPicker(title, options) catch |err| return m.say(if (err == error.OutOfMemory) "Out of memory." else "Windows won't start another thread.");
    m.picked = .{ .ctx = ctx, .func = struct {
        fn heard(to: *anyopaque, path: []const u8) void {
            then(@ptrCast(@alignCast(to)), path);
        }
    }.heard };
    m.changed();
}

fn startPicker(m: *Model, title: []const u8, options: Picker.Options) !void {
    var arena: std.heap.ArenaAllocator = .init(m.a);
    defer arena.deinit();
    var o = options;
    o.memory = if (core.Roots.ofUser(arena.allocator())) |roots| try roots.pickedFolders(arena.allocator()) else |_| null;
    const copy = try m.a.dupe(u8, title);
    errdefer m.a.free(copy);
    m.picker = try .create(m.a, o, .{ .ctx = m, .func = heardPicker });
    m.picker_title = copy;
}

fn dropPicker(m: *Model) void {
    const p = m.picker orelse return;
    m.picker = null;
    p.destroy();
    m.a.free(m.picker_title);
}

/// On the picker's reader thread.
fn heardPicker(ctx: *anyopaque) void {
    const m: *Model = @ptrCast(@alignCast(ctx));
    m.picker_news.store(true, .release);
    bell.set();
}

fn hearPicked(m: *Model) void {
    if (m.picker_news.swap(false, .acq_rel)) m.changed();
    const answer = (m.picker orelse return).answer orelse return;
    if (answer.path) |path| m.picked.func(m.picked.ctx, path);
    m.dropPicker();
    m.changed();
}

/// The player picks the exe.
pub fn addGame(m: *Model) void {
    m.pick("ADD A GAME", .{ .kinds = programs, .tag = "programs" }, m, pickedGame);
}

fn pickedGame(m: *Model, exe: []const u8) void {
    const d = m.daemon orelse return;
    _ = m.calls.ask(d.addGame(exe), m, heardAdded);
}

fn heardAdded(m: *Model, answer: ?W.Install) void {
    const g = answer orelse return;
    m.askGames();
    m.open(g.id.slice());
}

pub fn removeGame(m: *Model, id: []const u8) void {
    const d = m.daemon orelse return;
    _ = m.calls.ask(d.removeGame(id), m, heardRemoved);
}

fn heardRemoved(m: *Model, answer: ?void) void {
    if (answer == null) return;
    m.askGames();
    m.go(.library, "");
}
