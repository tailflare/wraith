//! Which parts of what the daemon has changed, for `changes`: when each part last changed, and who's waiting.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const C = @import("shared_commands").Commands;

const W = wraith.Wraith;
const Skry = wraith.Skry;

const Changes = @This();

gpa: std.mem.Allocator,

/// Guards what's below.
lock: os.sync.Mutex = .{},

/// Raised each time any part changes.
change: u64 = 1,

/// The `change` each part last changed at.
at: std.EnumArray(Part, u64) = .initFill(1),

/// Who's waiting for a change, by their connection.
waiting: std.ArrayList(Waiting) = .empty,

pub const Part = enum { sessions, running, games, plugins, plugin_work, starting, updates, account, machine };

/// What a game's told of, for `Wraith.Plugins.changes`. Its own list changing is a session's, so any game's counts.
const for_games: std.EnumSet(Part) = .initMany(&.{ .sessions, .plugins, .plugin_work });

const Waiting = struct {
    conn: u64,
    from: u64,

    /// A `Wraith.Commands.Changes`, else a `Wraith.PluginsChanged`.
    commands: bool,

    resolver: rt.Resolver,
};

pub fn deinit(c: *Changes) void {
    for (c.waiting.items) |x| x.resolver.fail(.gone);
    c.waiting.deinit(c.gpa);
}

/// Answers once anything's changed since `from`, or at once if it has. For connection `conn`.
pub fn wait(c: *Changes, runtime: rt.Runtime, conn: u64, from: u64) Skry.Promise(C.Changes) {
    const pair = rt.make(runtime, Skry.Promise(C.Changes)) catch return .none;
    c.add(.{ .conn = conn, .from = from, .commands = true, .resolver = pair.resolver });
    return pair.promise;
}

/// As `wait`, for a game, of what it's told of.
pub fn waitForGame(c: *Changes, runtime: rt.Runtime, conn: u64, from: u64) Skry.Promise(W.PluginsChanged) {
    const pair = rt.make(runtime, Skry.Promise(W.PluginsChanged)) catch return .none;
    c.add(.{ .conn = conn, .from = from, .commands = false, .resolver = pair.resolver });
    return pair.promise;
}

fn add(c: *Changes, x: Waiting) void {
    c.lock.lock();
    defer c.lock.unlock();
    if (c.anySince(x)) return c.answer(x);
    c.waiting.append(c.gpa, x) catch x.resolver.fail(.internal);
}

/// Under the lock: whether what `x` is told of has changed since its `from`.
fn anySince(c: *const Changes, x: Waiting) bool {
    for (std.enums.values(Part)) |part| if (c.since(part, x.from) and (x.commands or for_games.contains(part))) return true;
    return false;
}

/// Gives up on connection `conn`'s wait, as it's closed.
pub fn forget(c: *Changes, conn: u64) void {
    c.lock.lock();
    defer c.lock.unlock();
    var i: usize = 0;
    while (i < c.waiting.items.len) {
        const x = c.waiting.items[i];
        if (x.conn != conn) {
            i += 1;
            continue;
        }
        x.resolver.fail(.gone);
        _ = c.waiting.swapRemove(i);
    }
}

/// `part` has changed, so each waiting is answered.
pub fn mark(c: *Changes, part: Part) void {
    c.lock.lock();
    defer c.lock.unlock();
    c.change += 1;
    c.at.set(part, c.change);
    var i: usize = 0;
    while (i < c.waiting.items.len) {
        const x = c.waiting.items[i];
        if (!x.commands and !for_games.contains(part)) {
            i += 1;
            continue;
        }
        c.answer(x);
        _ = c.waiting.swapRemove(i);
    }
}

/// Whether anyone's waiting, so what nothing else tells of has to be looked at.
pub fn watched(c: *Changes) bool {
    c.lock.lock();
    defer c.lock.unlock();
    return c.waiting.items.len > 0;
}

/// Under the lock.
fn answer(c: *Changes, x: Waiting) void {
    const from = x.from;
    if (!x.commands) return rt.resolve(x.resolver, W.PluginsChanged{ .change = c.change, .list = c.since(.sessions, from), .available = c.since(.plugins, from), .work = c.since(.plugin_work, from) });
    rt.resolve(x.resolver, C.Changes{
        .change = c.change,
        .sessions = c.since(.sessions, from),
        .running = c.since(.running, from),
        .games = c.since(.games, from),
        .plugins = c.since(.plugins, from),
        .pluginWork = c.since(.plugin_work, from),
        .starting = c.since(.starting, from),
        .updates = c.since(.updates, from),
        .account = c.since(.account, from),
        .machine = c.since(.machine, from),
    });
}

fn since(c: *const Changes, part: Part, from: u64) bool {
    return c.at.get(part) > from;
}

const tests = struct {
    test "each part changed since an answer, and all of them since 0" {
        var c: Changes = .{ .gpa = std.testing.allocator };
        defer c.deinit();
        const before = c.change;
        c.mark(.games);
        try std.testing.expect(c.at.get(.games) > before and c.at.get(.account) <= before);
        try std.testing.expect(c.at.get(.account) > 0);
    }
};

test {
    _ = tests;
}
