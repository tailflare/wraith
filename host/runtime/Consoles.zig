//! Consoles: scripts with no code except what's typed. Each has a task and sees the project's Skry.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Fibers = @import("host_fibers").Fibers;
const Bell = @import("Bell.zig");
const Plugin = @import("Plugin.zig");
const Plugins = @import("Plugins.zig");
const Script = @import("Script.zig");
const ScriptFile = @import("ScriptFile.zig");
const Session = @import("Sessions.zig").Session;
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Consoles = @This();

const gpa = usage.heap.named("scripts");

plugins: *Plugins,
lock: os.sync.Mutex = .{},
all: std.ArrayList(*Console) = .empty,

/// No more are opened.
closed: bool = false,

const Console = struct {
    consoles: *Consoles,

    /// It has a reference to it.
    session: *Session,
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    title: []const u8,
    language: []const u8,
    task: Fibers.Group = .{},

    /// Rung as anything it waits for may have happened.
    bell: Bell,

    // Under the lock
    script: ?*Script = null,
    told: bool = false,
    done: bool = false,

    fn isTold(c: *Console) bool {
        c.consoles.lock.lock();
        defer c.consoles.lock.unlock();
        return c.told;
    }

    fn setScript(c: *Console, s: ?*Script) void {
        c.consoles.lock.lock();
        defer c.consoles.lock.unlock();
        c.script = s;
    }

    /// Its task.
    fn run(c: *Console) void {
        const s = c.consoles;
        var why: []const u8 = "it's stopped";
        c.live(&why) catch |err| {
            why = if (err == error.OutOfMemory) "out of memory" else why;
        };
        c.session.over(why);
        c.session.thing.unref();
        {
            s.lock.lock();
            defer s.lock.unlock();
            c.done = true;
        }
        s.plugins.wake.set();
    }

    fn live(c: *Console, why: *[]const u8) Script.Error!void {
        const p = c.consoles.plugins;
        const runner = while (true) {
            const seen = c.bell.seen();
            if (c.isTold()) return;
            switch (p.useRunner(c.language)) {
                .ready => |e| break e,
                .none => return c.fail(why, "no plugin here runs {s}", .{c.language}),
                .coming => c.bell.wait(seen, null),
            }
        };
        const checked = p.checkedForConsole(c.arena.allocator(), why) catch |err| {
            p.letGo(runner);
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
        };
        defer checked.unref();
        const script = Script.open(p, runner, checked, .{ .id = c.id, .title = c.title, .language = c.language, .scope = c.id, .plugin = ScriptFile.Place.project, .kind = .console }) catch |err| {
            why.* = "it didn't start. Check the log";
            return err;
        };
        _ = c.session.join(script);
        c.setScript(script);
        p.wake.set();
        while (true) {
            const seen = c.bell.seen();
            if (c.isTold() or p.isLeaving(runner, null) or script.lifetime.provided.leaving() != null) break;
            c.bell.wait(seen, null);
        }
        c.setScript(null);
        p.host.player.tweaks.release(&script.lifetime.things) catch p.host.log.write(.err, c.id, "out of memory to undo its tweak changes");
        if (!script.close()) return checked.ref();
        script.free();
        Plugin.sayLeft(p.host.log, c.id);
    }

    fn fail(c: *Console, why: *[]const u8, comptime fmt: []const u8, args: anytype) Script.Error {
        why.* = try std.fmt.allocPrint(c.arena.allocator(), fmt, args);
        return error.Failed;
    }
};

/// Once they've all ended.
pub fn deinit(s: *Consoles) void {
    s.sweep();
    std.debug.assert(s.all.items.len == 0);
    s.all.deinit(gpa);
}

/// One in `language` for `session`. False if nothing runs that.
pub fn open(s: *Consoles, session: *Session, language: []const u8) error{OutOfMemory}!bool {
    const p = s.plugins;
    if (!p.runs(language)) return false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const name = try a.dupe(u8, language);
    const called = try p.titleOf(a, language);
    const c = try gpa.create(Console);
    errdefer gpa.destroy(c);
    s.lock.lock();
    defer s.lock.unlock();
    if (s.closed) {
        arena.deinit();
        gpa.destroy(c);
        return false;
    }
    try s.all.ensureUnusedCapacity(gpa, 1);
    // The same ones again, as what each used stays counted under its id
    var number: usize = 1;
    const id = while (true) : (number += 1) {
        const id = try std.fmt.allocPrint(a, "{s}-console-{d}", .{ name, number });
        if (s.named(id) == null) break id;
    };
    const title = try std.fmt.allocPrint(a, "{s} console {d}", .{ called, number });
    try session.named(id);
    c.* = .{ .consoles = s, .session = session, .arena = arena, .id = id, .title = title, .language = name, .bell = .{ .fibers = p.host.fibers } };
    session.thing.ref();
    c.task.start(p.host.fibers, c, Console.run) catch {
        session.thing.unref();
        return error.OutOfMemory;
    };
    s.all.appendAssumeCapacity(c);
    return true;
}

fn named(s: *const Consoles, id: []const u8) ?*Console {
    for (s.all.items) |c| if (std.mem.eql(u8, c.id, id)) return c;
    return null;
}

/// Its session's done with it.
pub fn end(s: *Consoles, session: *const Session) void {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.all.items) |c| if (c.session == session and !c.done) {
        c.told = true;
        c.bell.ring();
    };
}

/// The one called `id`, whoever's on it. False with none.
pub fn endNamed(s: *Consoles, id: []const u8) bool {
    s.lock.lock();
    defer s.lock.unlock();
    const c = s.named(id) orelse return false;
    c.told = true;
    c.bell.ring();
    return true;
}

/// Ends them all for good. Parks until they're gone.
pub fn endAll(s: *Consoles) void {
    {
        s.lock.lock();
        defer s.lock.unlock();
        s.closed = true;
        for (s.all.items) |c| {
            c.told = true;
            c.bell.ring();
        }
    }
    while (true) {
        const c = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            break :blk s.all.pop() orelse return;
        };
        destroy(c);
    }
}

fn destroy(c: *Console) void {
    c.task.wait(c.consoles.plugins.host.fibers);
    c.arena.deinit();
    gpa.destroy(c);
}

/// Frees ended ones.
pub fn sweep(s: *Consoles) void {
    while (true) {
        const c = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            break :blk for (s.all.items, 0..) |c, i| {
                if (c.done) break s.all.orderedRemove(i);
            } else return;
        };
        destroy(c);
    }
}

/// Whether any's still starting or ending.
pub fn areMoving(s: *Consoles) bool {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.all.items) |c| if (c.told or c.script == null) return true;
    return false;
}

/// What runs their languages may have come or be going.
pub fn ringAll(s: *Consoles) void {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.all.items) |c| c.bell.ring();
}

/// Attaches `session` to the console `id`. Null if it doesn't exist.
pub fn attach(s: *Consoles, session: *Session, id: []const u8) ?bool {
    s.lock.lock();
    defer s.lock.unlock();
    const c = s.named(id) orelse return null;
    return session.join(c.script orelse return false);
}

/// Every console, in `a`.
pub fn list(s: *Consoles, a: Allocator, out: *std.ArrayList(W.ScriptInfo)) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.all.items) |c| if (!c.done) try out.append(a, .{
        .id = .from(try a.dupe(u8, c.id)),
        .title = .from(try a.dupe(u8, c.title)),
        .language = .from(try a.dupe(u8, c.language)),
        .console = true,
        .path = .empty,
        .state = if (c.told) .stopping else if (c.script == null) .starting else .running,
        .running = if (c.script) |x| x.sessions.running.load(.monotonic) else 0,
    });
}
