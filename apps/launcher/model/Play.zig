//! Starting a game, and the questions before it: anti-cheat, and which exe to use.

const std = @import("std");
const wraith = @import("wraith");
const C = @import("shared_commands").Commands;
const L = @import("shared_link").Link;
const Calls = @import("Calls.zig");
const Game = @import("Game.zig");
const Model = @import("Model.zig");
const words = @import("words.zig");
const Cached = @import("cached.zig").Cached;

const W = wraith.Wraith;
const Str = wraith.skry.String;

const Play = @This();

m: *Model,

/// Set until Wraith attaches or the player cancels.
starting: ?Starting = null,

asking: union(enum) { nothing, anticheat: Guarded, blocked: Blocked, exe: Exes } = .nothing,

/// The game it just got into, till its session is here.
entered: ?Entered = null,

/// Which plugins the last game played was to have, for one that's asked about first.
plugins: L.PluginsFrom = .anywhere,

pub const Entered = struct { id: []const u8, pid: u32 };

pub const Starting = struct {
    id: []const u8,

    step: Step,

    call: ?*Calls.Call = null,
};

/// How far a game's starting is, `without` Wraith or not.
pub const Step = enum { none, without, waiting, checking, starting, attaching };

/// What to do if the player continues anyway.
pub const Then = union(enum) {
    /// A game's id.
    play: []const u8,

    attach: []const u8,
    inject: u32,

    /// An exe.
    proxy: []const u8,
};

pub const Guarded = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,

    /// With the game.
    found: []const Found,

    /// Anywhere on the PC.
    running: []const Found,

    then: Then,

    pub const Found = struct { label: []const u8, file: []const u8 };
};

/// A game whose proxy only administrators can add.
pub const Blocked = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    name: []const u8,
    exe: []const u8,

    /// What's done once it's allowed.
    then: union(enum) { play, use: Game.ProxyUse },

    /// Windows is asking.
    allowing: bool = false,
};

/// Which exe in a game's folder is the game.
pub const Exes = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    list: Cached(W.Exe, "Wraith.Exe") = .{},
    chosen: ?[]const u8 = null,

    /// One from anywhere.
    other: ?[]const u8 = null,
};

/// What gets into a game.
pub const Entering = @TypeOf(C.Daemon.launch(undefined, undefined, undefined, undefined, undefined));

pub fn deinit(p: *Play) void {
    p.close();
    if (p.starting) |s| p.m.a.free(s.id);
    p.settled();
}

/// How far game `id`'s starting is.
pub fn stepOf(p: *const Play, id: []const u8) Step {
    const s = p.starting orelse return .none;
    return if (std.mem.eql(u8, s.id, id)) s.step else .none;
}

/// Game `id`'s process, if it's the one it just got into.
pub fn enteredOf(p: *const Play, id: []const u8) ?u32 {
    const e = p.entered orelse return null;
    return if (std.mem.eql(u8, e.id, id)) e.pid else null;
}

/// The game it just got into has its session, or has ended.
pub fn settled(p: *Play) void {
    if (p.entered) |e| p.m.a.free(e.id);
    p.entered = null;
}

/// The daemon's step has changed.
pub fn askStep(p: *Play) void {
    const d = p.m.daemon orelse return;
    if (p.starting != null) p.m.calls.askQuietly(d.starting(), p, heardSteps);
}

fn heardSteps(p: *Play, answer: ?Calls.Answer(@TypeOf(C.Daemon.starting(undefined)))) void {
    const s = if (p.starting) |*s| s else return;
    for (answer orelse return) |x| if (std.mem.eql(u8, x.id.slice(), s.id)) {
        s.step = switch (x.step) {
            .checking => .checking,
            .starting => .starting,
            .attaching => .attaching,
            _ => return,
        };
        p.m.changed();
    };
}

/// Closes the question without an answer.
pub fn close(p: *Play) void {
    switch (p.asking) {
        .nothing => {},
        .anticheat => |*g| g.arena.deinit(),
        .blocked => |*b| b.arena.deinit(),
        .exe => |*e| {
            e.list.clear();
            e.arena.deinit();
        },
    }
    p.asking = .nothing;
}

/// Starts it with Wraith attached and the plugins `from` allows, using the player's options.
pub fn play(p: *Play, id: []const u8, from: L.PluginsFrom) void {
    p.plugins = from;
    p.into(id, .play, false);
}

/// Starts it without Wraith.
pub fn playWithout(p: *Play, id: []const u8) void {
    const d = p.m.daemon orelse return;
    const g = p.m.gameOf(id) orelse return;
    if (p.starting != null) return;
    const o = p.m.prefs.of(id);
    const exe = words.exeOf(g, o.exe);
    if (o.start == .exe and exe == null) return p.askExe(id);
    var arena: std.heap.ArenaAllocator = .init(p.m.a);
    defer arena.deinit();
    const args = strings(arena.allocator(), if (o.start == .exe) o.args else "") catch return;
    p.begin(id, .without) catch return;
    const call = p.m.calls.ask(d.playWithout(id, if (o.start == .exe) exe else o.exe, o.start == .exe, args), p, heardWithout);
    if (p.starting) |*s| s.call = call;
}

fn begin(p: *Play, id: []const u8, step: Step) error{OutOfMemory}!void {
    p.starting = .{ .id = try p.m.a.dupe(u8, id), .step = step };
    p.settled();
    p.m.changed();
}

fn heardWithout(p: *Play, _: ?void) void {
    p.started();
}

/// Into it, running already.
pub fn attach(p: *Play, id: []const u8) void {
    p.into(id, .attach, false);
}

const How = enum { play, attach };

fn into(p: *Play, id: []const u8, how: How, ignore_anticheat: bool) void {
    const d = p.m.daemon orelse return;
    const g = p.m.gameOf(id) orelse return;
    if (p.starting != null) return;
    const o = p.m.prefs.of(id);
    const exe = words.exeOf(g, o.exe);
    if (how == .play and o.start == .exe and exe == null) return p.askExe(id);
    if (!ignore_anticheat and p.guarded(g.anticheat.slice())) return p.guard(words.nameOf(g), g.anticheat.slice(), if (how == .play) .{ .play = id } else .{ .attach = id });

    p.begin(id, if (how == .attach) .attaching else switch (o.start) {
        .usual => .checking,
        .wait => .waiting,
        .exe => .starting,
    }) catch return;
    if (how == .play and exe != null) return p.hears(p.m.calls.ask(d.startsWithProxy(id), Playing{ .p = p, .ignore_anticheat = ignore_anticheat }, heardWithProxy));
    p.enter(how, ignore_anticheat);
}

const Playing = struct { p: *Play, ignore_anticheat: bool };

fn hears(p: *Play, call: ?*Calls.Call) void {
    if (p.starting) |*s| s.call = call;
}

fn heardWithProxy(x: Playing, answer: ?bool) void {
    const p = x.p;
    const with = answer orelse return p.started();
    if (!with) return p.enter(.play, x.ignore_anticheat);
    const d = p.m.daemon orelse return p.started();
    const exe = p.startingExe() orelse return p.enter(.play, x.ignore_anticheat);
    p.hears(p.m.calls.ask(d.proxyBlocked(exe), x, heardBlocked));
}

fn heardBlocked(x: Playing, answer: ?bool) void {
    const p = x.p;
    const blocked = answer orelse return p.started();
    if (!blocked) return p.enter(.play, x.ignore_anticheat);
    const s = p.starting orelse return;
    const exe = p.startingExe() orelse return p.started();
    p.askBlocked(s.id, exe, .play);
    p.started();
}

fn startingExe(p: *const Play) ?[]const u8 {
    const s = p.starting orelse return null;
    return words.exeOf(p.m.gameOf(s.id) orelse return null, p.m.prefs.of(s.id).exe);
}

/// Into the one that's starting.
fn enter(p: *Play, how: How, ignore_anticheat: bool) void {
    const d = p.m.daemon orelse return p.started();
    const id = (p.starting orelse return).id;
    const g = p.m.gameOf(id) orelse return p.started();
    const o = p.m.prefs.of(id);
    const exe = words.exeOf(g, o.exe);
    const entering: Entering = if (how == .attach) d.attach(id, o.exe, o.console, ignore_anticheat) else switch (o.start) {
        .usual => d.play(id, o.exe, false, o.console, ignore_anticheat, p.plugins),
        .wait => d.watch(exe orelse g.dir.slice(), o.console, p.plugins),
        .exe => p.launch(d, exe orelse return p.started(), o.args, o.console, p.plugins),
    };
    p.hears(p.m.calls.ask(entering, p, heardIn));
}

/// `args` as typed.
pub fn launch(p: *Play, d: C.Daemon, exe: []const u8, args: []const u8, console: bool, from: L.PluginsFrom) Entering {
    var arena: std.heap.ArenaAllocator = .init(p.m.a);
    defer arena.deinit();
    return d.launch(exe, strings(arena.allocator(), args) catch return .none, console, from);
}

fn strings(a: std.mem.Allocator, typed: []const u8) ![]Str {
    const all = try words.split(a, typed);
    const list = try a.alloc(Str, all.len);
    for (all, list) |one, *to| to.* = .from(one);
    return list;
}

fn heardIn(p: *Play, answer: ?C.Injected) void {
    if (answer) |in| if (p.starting) |s| if (p.m.sessionOf(s.id) == null) {
        p.settled();
        p.entered = if (p.m.a.dupe(u8, s.id)) |id| .{ .id = id, .pid = in.pid } else |_| null;
    };
    p.started();
    if (answer != null and p.m.prefs.saved.trayWhilePlaying) p.m.front.hide(p.m.front.ctx);
}

fn started(p: *Play) void {
    if (p.starting) |s| p.m.a.free(s.id);
    p.starting = null;
    p.m.changed();
}

/// Stops waiting for it.
pub fn giveUp(p: *Play) void {
    if (p.starting) |s| if (s.call) |call| call.cancel();
}

// Its anti-cheat

/// Whether to ask before going into a game that has `found`, as it or the PC has anti-cheat.
pub fn guarded(p: *const Play, found: []const W.AntiCheat) bool {
    return found.len > 0 or p.m.anticheat.items.len > 0;
}

/// Asks whether to go in though it has `found`, or anti-cheat's running.
pub fn guard(p: *Play, name: []const u8, found: []const W.AntiCheat, then: Then) void {
    var g: Guarded = .{ .arena = .init(p.m.a), .name = "", .found = &.{}, .running = &.{}, .then = then };
    fill(&g, name, found, p.m.anticheat.items) catch return g.arena.deinit();
    p.close();
    p.asking = .{ .anticheat = g };
    p.m.changed();
}

/// Copies the details, as the originals can change.
fn fill(g: *Guarded, name: []const u8, found: []const W.AntiCheat, running: []const W.AntiCheat) !void {
    g.name = try g.arena.allocator().dupe(u8, name);
    g.found = try copy(g.arena.allocator(), found);
    g.running = try copy(g.arena.allocator(), running);
    switch (g.then) {
        .inject => {},
        inline else => |*text| text.* = try g.arena.allocator().dupe(u8, text.*),
    }
}

fn copy(a: std.mem.Allocator, all: []const W.AntiCheat) ![]const Guarded.Found {
    const list = try a.alloc(Guarded.Found, all.len);
    for (all, list) |d, *to| to.* = .{ .label = try a.dupe(u8, d.label.slice()), .file = try a.dupe(u8, d.file.slice()) };
    return list;
}

pub fn goAnyway(p: *Play) void {
    const g = switch (p.asking) {
        .anticheat => |g| g,
        else => return,
    };
    p.asking = .nothing;
    defer g.arena.deinit();
    switch (g.then) {
        .play => |id| p.into(id, .play, true),
        .attach => |id| p.into(id, .attach, true),
        .inject => |pid| p.m.running.inject(pid),
        .proxy => |exe| p.m.game.addProxy(exe, true),
    }
}

// A folder only administrators can add to

pub fn askBlocked(p: *Play, id: []const u8, exe: []const u8, then: @FieldType(Blocked, "then")) void {
    const g = p.m.gameOf(id) orelse return;
    var b: Blocked = .{ .arena = .init(p.m.a), .id = "", .name = "", .exe = "", .then = then };
    fillBlocked(&b, id, words.nameOf(g), exe) catch return b.arena.deinit();
    p.close();
    p.asking = .{ .blocked = b };
    p.m.changed();
}

fn fillBlocked(b: *Blocked, id: []const u8, name: []const u8, exe: []const u8) !void {
    const a = b.arena.allocator();
    b.id = try a.dupe(u8, id);
    b.name = try a.dupe(u8, name);
    b.exe = try a.dupe(u8, exe);
}

/// Has Windows ask the player.
pub fn allow(p: *Play) void {
    const d = p.m.daemon orelse return;
    const b = if (p.asking == .blocked) &p.asking.blocked else return;
    if (b.allowing) return;
    b.allowing = true;
    p.m.changed();
    _ = p.m.calls.ask(d.allowProxy(b.exe), p, heardAllowed);
}

/// Still asks if they said no, as they may play without it.
fn heardAllowed(p: *Play, answer: ?bool) void {
    const b = if (p.asking == .blocked) &p.asking.blocked else return;
    b.allowing = false;
    p.m.changed();
    if (answer orelse false) p.unblocked();
}

/// Turns its proxy off, till it's turned on again on its page.
pub fn playWithoutProxy(p: *Play) void {
    const d = p.m.daemon orelse return;
    const b = if (p.asking == .blocked) &p.asking.blocked else return;
    if (b.allowing) return;
    p.m.game.turnOffProxy(d, b.id);
    p.unblocked();
}

fn unblocked(p: *Play) void {
    const b = p.asking.blocked;
    p.asking = .nothing;
    defer b.arena.deinit();
    switch (b.then) {
        // Its anti-cheat was asked about first
        .play => p.into(b.id, .play, true),
        .use => |use| p.m.game.putProxy(use),
    }
}

// Which exe it is

pub fn askExe(p: *Play, id: []const u8) void {
    const d = p.m.daemon orelse return;
    const g = p.m.gameOf(id) orelse return;
    p.close();
    p.asking = .{ .exe = .{ .arena = .init(p.m.a), .id = "" } };
    const e = &p.asking.exe;
    e.id = e.arena.allocator().dupe(u8, id) catch return p.close();
    if (words.exeOf(g, p.m.prefs.of(id).exe)) |exe| p.chooseExe(exe);
    _ = p.m.calls.ask(d.exes(id), p, heardExes);
    p.m.changed();
}

fn exes(p: *Play) ?*Exes {
    return switch (p.asking) {
        .exe => |*e| e,
        else => null,
    };
}

fn heardExes(p: *Play, answer: ?Calls.Answer(@TypeOf(C.Daemon.exes(undefined, undefined)))) void {
    const e = p.exes() orelse return;
    e.list.set(p.m.a, p.m.unit, if (answer) |list| list else &.{});
    // The player's own pick might not be one of them
    if (e.chosen) |c| if (!has(e, c)) {
        e.other = c;
    };
    p.m.changed();
}

fn has(e: *const Exes, path: []const u8) bool {
    for (e.list.items) |x| if (std.ascii.eqlIgnoreCase(x.path.slice(), path)) return true;
    return false;
}

pub fn chooseExe(p: *Play, path: []const u8) void {
    const e = p.exes() orelse return;
    e.chosen = e.arena.allocator().dupe(u8, path) catch return;
}

pub fn browseExe(p: *Play) void {
    const e = p.exes() orelse return;
    const g = p.m.gameOf(e.id) orelse return;
    const title = std.fmt.allocPrint(e.arena.allocator(), "WHICH EXE IS {s}?", .{words.nameOf(g)}) catch return;
    p.m.pick(title, .{ .kinds = Model.programs, .start = words.exeOf(g, null) orelse "", .tag = "programs" }, p, pickedExe);
}

fn pickedExe(p: *Play, path: []const u8) void {
    const e = p.exes() orelse return;
    p.chooseExe(path);
    if (!has(e, path)) e.other = e.chosen;
}

/// Uses this exe for the game from now on.
pub fn useExe(p: *Play) void {
    const e = p.exes() orelse return;
    const chosen = e.chosen orelse return;
    const known = if (p.m.gameOf(e.id)) |g| g.launch.gameExe.slice() else "";
    p.m.prefs.setExe(e.id, if (std.ascii.eqlIgnoreCase(chosen, known)) null else chosen);
    p.close();
}
