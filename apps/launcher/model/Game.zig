//! The game page's state: its plugins, and any proxy beside it.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;
const C = @import("shared_commands").Commands;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const words = @import("words.zig");
const Cached = @import("cached.zig").Cached;

const Game = @This();

m: *Model,

/// The process the plugins are from, or 0.
pid: u32 = 0,
plugins: Cached(W.PluginInfo, "Wraith.PluginInfo") = .{},
asking: bool = false,
polled: u64 = 0,

/// The plugins to pick from for it, and which game they're for.
listed: Cached(W.PluginListing, "Wraith.PluginListing") = .{},
listed_for: std.ArrayList(u8) = .empty,
asking_listed: bool = false,

/// The plugin asking whether to turn it off, or empty.
warning: std.ArrayList(u8) = .empty,

/// Its exe, or empty.
exe: std.ArrayList(u8) = .empty,

/// The proxy beside `exe`, once `known`.
proxy: ?C.Proxy = null,
known: bool = false,

pub fn deinit(g: *Game) void {
    g.plugins.clear();
    g.listed.clear();
    g.listed_for.deinit(g.m.a);
    g.warning.deinit(g.m.a);
    g.exe.deinit(g.m.a);
}

/// The one shown, if it's still installed.
pub fn install(g: *const Game) ?*const W.Install {
    return if (g.m.screen == .game) g.m.gameOf(g.m.game_id.items) else null;
}

/// The exe known to be the game, or the one it runs from.
fn exeOf(g: *const Game, i: *const W.Install) ?[]const u8 {
    if (words.exeOf(i, g.m.prefs.of(i.id.slice()).exe)) |exe| return exe;
    return if (g.m.sessionOf(i.id.slice())) |s| s.exe.slice() else null;
}

/// Updates the game and its details.
pub fn step(g: *Game) void {
    const i = g.install() orelse return;
    if (!std.mem.eql(u8, i.id.slice(), g.listed_for.items)) {
        g.m.write(&g.listed_for, i.id.slice());
        g.listed.clear();
        g.warning.clearRetainingCapacity();
        g.askListed();
    }
    const pid = if (g.m.sessionOf(i.id.slice())) |s| s.pid else 0;
    if (pid != g.pid) {
        g.pid = pid;
        g.plugins.clear();
        g.asking = false;
        g.polled = 0;
    }
    if (pid != 0 and !g.asking and os.time.nanos() -| g.polled >= 2 * std.time.ns_per_s) g.askPlugins();
    const exe = g.exeOf(i) orelse "";
    if (std.mem.eql(u8, exe, g.exe.items)) return;
    g.m.write(&g.exe, exe);
    g.askProxy();
}

const Of = struct { g: *Game, pid: u32 };

fn askPlugins(g: *Game) void {
    const d = g.m.daemon orelse return;
    g.asking = true;
    g.polled = os.time.nanos();
    g.m.calls.askQuietly(d.plugins(g.pid), Of{ .g = g, .pid = g.pid }, heardPlugins);
}

fn heardPlugins(of: Of, answer: ?Calls.Answer(@TypeOf(C.Daemon.plugins(undefined, 0)))) void {
    const g = of.g;
    if (of.pid != g.pid) return;
    g.asking = false;
    g.plugins.set(g.m.a, g.m.unit, (answer orelse return).slice());
    g.m.changed();
}

const For = struct { g: *Game, game: []const u8 };

pub fn askListed(g: *Game) void {
    const d = g.m.daemon orelse return;
    if (g.asking_listed or g.listed_for.items.len == 0) return;
    g.asking_listed = true;
    const game = g.m.a.dupe(u8, g.listed_for.items) catch return;
    g.m.calls.askQuietly(d.available(.from(game)), For{ .g = g, .game = game }, heardListed);
}

fn heardListed(f: For, answer: ?Calls.Answer(@TypeOf(C.Daemon.available(undefined, undefined)))) void {
    const g = f.g;
    defer g.m.a.free(f.game);
    g.asking_listed = false;
    if (!std.mem.eql(u8, f.game, g.listed_for.items)) return g.askListed();
    g.listed.set(g.m.a, g.m.unit, (answer orelse return).slice());
    g.m.changed();
}

/// In the running game at once, and from its next start.
pub fn setPlugin(g: *Game, id: []const u8, on: bool) void {
    const d = g.m.daemon orelse return;
    g.warning.clearRetainingCapacity();
    if (g.pid != 0) {
        _ = g.m.calls.ask(d.setPlugin(g.pid, .from(id), on), g, heardSet);
    } else _ = g.m.calls.ask(d.setGamePlugin(.from(g.listed_for.items), .from(id), on), g, heardSet);
}

fn heardSet(g: *Game, _: ?void) void {
    g.polled = 0;
    g.askListed();
}

/// Starts plugin `id`, or every one with "", again from its newest files.
pub fn reloadPlugins(g: *Game, id: []const u8) void {
    const d = g.m.daemon orelse return;
    if (g.pid == 0) return;
    _ = g.m.calls.ask(d.reloadPlugins(g.pid, .from(if (id.len == 0) null else id)), g, heardSet);
}

/// Asks first about turning it off.
pub fn warn(g: *Game, id: []const u8) void {
    g.m.write(&g.warning, id);
    g.m.changed();
}

pub fn unwarn(g: *Game) void {
    g.warning.clearRetainingCapacity();
    g.m.changed();
}

/// Quiet if its folder can't be read, as changing it says so.
fn askProxy(g: *Game) void {
    g.known = false;
    g.proxy = null;
    const d = g.m.daemon orelse return;
    if (g.exe.items.len > 0) g.m.calls.askQuietly(d.proxy(.from(g.exe.items)), g, heardProxy);
}

fn heardProxy(g: *Game, answer: ?Calls.Answer(@TypeOf(C.Daemon.proxy(undefined, undefined)))) void {
    g.known = true;
    g.proxy = if (answer) |p| p.get() else null;
    g.m.changed();
}

/// Adds or removes our proxy beside the game. First asks which exe to use and about anti-cheat, if needed.
pub fn setProxy(g: *Game, on: bool) void {
    const i = g.install() orelse return;
    const d = g.m.daemon orelse return;
    if (g.exe.items.len == 0) return g.m.play.askExe(i.id.slice());
    if (!on) {
        _ = g.m.calls.ask(d.removeProxy(.from(g.exe.items)), g, heardRemoved);
    } else if (g.m.play.guarded(i.anticheat.slice())) {
        g.m.play.guard(words.nameOf(i), i.anticheat.slice(), .{ .proxy = g.exe.items });
    } else g.addProxy(g.exe.items, false);
}

pub fn addProxy(g: *Game, exe: []const u8, ignore_anticheat: bool) void {
    const d = g.m.daemon orelse return;
    _ = g.m.calls.ask(d.addProxy(.from(exe), .none, ignore_anticheat), g, heardAdded);
}

fn heardAdded(g: *Game, _: ?C.Proxy) void {
    g.askProxy();
}

fn heardRemoved(g: *Game, _: ?void) void {
    g.askProxy();
}
