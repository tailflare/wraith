//! Starting a game, and the questions before it: anti-cheat, and which exe to use.

const std = @import("std");
const wraith = @import("wraith");
const C = @import("shared_commands").Commands;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const words = @import("words.zig");
const Cached = @import("cached.zig").Cached;

const W = wraith.Wraith;
const Str = wraith.skry.String;

const Play = @This();

m: *Model,

/// Set until Wraith attaches or the player cancels.
starting: ?Starting = null,
asking: union(enum) { nothing, anticheat: Guarded, exe: Exes } = .nothing,

pub const Starting = struct {
    id: []const u8,

    /// The status, like `STARTING…`.
    what: []const u8,
    call: ?*Calls.Call = null,
};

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
pub const Entering = @TypeOf(C.Daemon.launch(undefined, undefined, undefined, undefined));

pub fn deinit(p: *Play) void {
    p.close();
    if (p.starting) |s| p.m.a.free(s.id);
}

/// Closes the question without an answer.
pub fn close(p: *Play) void {
    switch (p.asking) {
        .nothing => {},
        .anticheat => |*g| g.arena.deinit(),
        .exe => |*e| {
            e.list.clear();
            e.arena.deinit();
        },
    }
    p.asking = .nothing;
}

/// Starts it with Wraith attached, using the player's options.
pub fn play(p: *Play, id: []const u8) void {
    p.into(id, .play, false);
}

/// Into it, running already.
pub fn attach(p: *Play, id: []const u8) void {
    p.into(id, .attach, false);
}

fn into(p: *Play, id: []const u8, how: enum { play, attach }, ignore_anticheat: bool) void {
    const d = p.m.daemon orelse return;
    const g = p.m.gameOf(id) orelse return;
    if (p.starting != null) return;
    const o = p.m.prefs.of(id);
    const exe = words.exeOf(g, o.exe);
    if (how == .play and o.start == .exe and exe == null) return p.askExe(id);
    if (!ignore_anticheat and p.guarded(g.anticheat.slice())) return p.guard(words.nameOf(g), g.anticheat.slice(), if (how == .play) .{ .play = id } else .{ .attach = id });

    const what = if (how == .attach) "ATTACHING…" else if (o.start == .wait) "WAITING…" else "STARTING…";
    p.starting = .{ .id = p.m.a.dupe(u8, id) catch return, .what = what };
    const entering: Entering = if (how == .attach) d.attach(.from(id), .from(o.exe), o.console, ignore_anticheat) else switch (o.start) {
        .usual => d.play(.from(id), .from(o.exe), o.console, ignore_anticheat),
        .wait => d.watch(.from(exe orelse g.dir.slice()), o.console),
        .exe => p.launch(d, exe.?, o.args, o.console),
    };
    const call = p.m.calls.ask(entering, p, heardIn);
    if (p.starting) |*s| s.call = call;
}

/// `args` as typed.
pub fn launch(p: *Play, d: C.Daemon, exe: []const u8, args: []const u8, console: bool) Entering {
    var arena: std.heap.ArenaAllocator = .init(p.m.a);
    defer arena.deinit();
    const typed = words.split(arena.allocator(), args) catch return .none;
    const list = arena.allocator().alloc(Str, typed.len) catch return .none;
    for (typed, list) |one, *to| to.* = .from(one);
    return d.launch(.from(exe), .from(list), console);
}

fn heardIn(p: *Play, answer: ?C.Injected) void {
    if (p.starting) |s| p.m.a.free(s.id);
    p.starting = null;
    p.m.askSessions();
    p.m.changed();
    if (answer != null and p.m.prefs.saved.trayWhilePlaying) p.m.front.hide(p.m.front.ctx);
}

/// Stops waiting for it.
pub fn giveUp(p: *Play) void {
    if (p.starting) |s| if (s.call) |call| call.cancel();
}

// Its anti-cheat

/// Whether to ask before going into a game that has `found`, as it or the PC has anti-cheat.
pub fn guarded(p: *const Play, found: []const W.Detected) bool {
    return found.len > 0 or p.m.anticheat.items.len > 0;
}

/// Asks whether to go in though it has `found`, or anti-cheat's running.
pub fn guard(p: *Play, name: []const u8, found: []const W.Detected, then: Then) void {
    var g: Guarded = .{ .arena = .init(p.m.a), .name = "", .found = &.{}, .running = &.{}, .then = then };
    fill(&g, name, found, p.m.anticheat.items) catch return g.arena.deinit();
    p.close();
    p.asking = .{ .anticheat = g };
    p.m.changed();
}

/// Copies the details, as the originals can change.
fn fill(g: *Guarded, name: []const u8, found: []const W.Detected, running: []const W.Detected) !void {
    g.name = try g.arena.allocator().dupe(u8, name);
    g.found = try copy(g.arena.allocator(), found);
    g.running = try copy(g.arena.allocator(), running);
    switch (g.then) {
        .inject => {},
        inline else => |*text| text.* = try g.arena.allocator().dupe(u8, text.*),
    }
}

fn copy(a: std.mem.Allocator, all: []const W.Detected) ![]const Guarded.Found {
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

// Which exe it is

pub fn askExe(p: *Play, id: []const u8) void {
    const d = p.m.daemon orelse return;
    const g = p.m.gameOf(id) orelse return;
    p.close();
    p.asking = .{ .exe = .{ .arena = .init(p.m.a), .id = "" } };
    const e = &p.asking.exe;
    e.id = e.arena.allocator().dupe(u8, id) catch return p.close();
    if (words.exeOf(g, p.m.prefs.of(id).exe)) |exe| p.chooseExe(exe);
    _ = p.m.calls.ask(d.exes(.from(id)), p, heardExes);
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
    e.list.set(p.m.a, p.m.unit, if (answer) |list| list.slice() else &.{});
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
    const title = std.fmt.allocPrint(e.arena.allocator(), "Which exe is {s}?", .{words.nameOf(g)}) catch return;
    p.m.pick(.{ .title = title, .filters = Model.programs }, p, pickedExe);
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
