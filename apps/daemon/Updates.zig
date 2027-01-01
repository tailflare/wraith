//! Finds and installs a newer Wraith, and restarts into it.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const build_info = @import("build_info");
const installing = @import("shared_install");
const C = @import("shared_commands").Commands;
const Daemon = @import("Daemon.zig");

const releases = installing.releases;
const log = std.log.scoped(.daemon);

const Updates = @This();

/// Updates install by themselves unless a game has Wraith.
const check_every_ns = std.time.ns_per_day;

daemon: *Daemon,

/// The build's outside an install. We free it.
version: []const u8,

group: std.Io.Group = .init,

/// One check or update at a time.
working: std.Io.Mutex = .init,

/// 0 before the first.
checked: os.atomic.Value(u64) = .init(0),

cleaned: bool = false,

/// Guards what's below.
lock: os.sync.Mutex = .{},

/// We free it.
newest: ?[]const u8 = null,
step: C.UpdateStep = .idle,
done: u64 = 0,
total: u64 = 0,

pub fn init(d: *Daemon) error{OutOfMemory}!Updates {
    const in_use = if (d.options.install) |i| try i.version(d.gpa, d.io()) else null;
    return .{ .daemon = d, .version = in_use orelse try d.gpa.dupe(u8, build_info.version) };
}

pub fn close(u: *Updates) void {
    u.group.cancel(u.daemon.io());
}

pub fn deinit(u: *Updates) void {
    u.daemon.gpa.free(u.version);
    if (u.newest) |v| u.daemon.gpa.free(v);
}

/// On the daemon's thread, about once a second.
pub fn tick(u: *Updates) void {
    if (u.daemon.options.install == null) return;
    if (!u.cleaned) {
        u.cleaned = true;
        Daemon.begin(&u.group, u.daemon.io(), clean, .{u}) catch {};
    }
    const last = u.checked.load(.monotonic);
    if (last != 0 and os.time.nanos() -| last < check_every_ns) return;
    u.checked.store(os.time.nanos(), .monotonic);
    Daemon.begin(&u.group, u.daemon.io(), byItself, .{u}) catch {};
}

/// Deletes versions replaced by updates.
fn clean(u: *Updates) void {
    var arena: std.heap.ArenaAllocator = .init(u.daemon.gpa);
    defer arena.deinit();
    const io = u.daemon.io();
    u.working.lock(io) catch return;
    defer u.working.unlock(io);
    u.daemon.options.install.?.clean(arena.allocator(), io) catch {};
}

/// Only offers it if a game has Wraith.
fn byItself(u: *Updates) void {
    if (u.daemon.inGames()) return u.check() catch {};
    if (u.update(.unless_in_games) catch false) u.daemon.restart();
}

pub fn checkLater(u: *Updates, resolver: rt.Resolver) void {
    rt.resolve(resolver, C.BootError.from(u.check()));
}

/// Also checks for updates.
pub fn setEarlyAccess(u: *Updates, on: bool) Error!void {
    const d = u.daemon;
    d.settings.setEarlyAccess(on) catch |err| return d.refuse(error.Failed, "can't save early access: {t}", .{err});
    d.changes.mark(.machine);
    if (d.options.install != null) Daemon.begin(&u.group, d.io(), recheck, .{u}) catch {};
}

fn recheck(u: *Updates) void {
    u.check() catch {};
}

pub fn updateLater(u: *Updates, resolver: rt.Resolver) void {
    const updated = u.update(.now);
    rt.resolve(resolver, C.BootError.from(if (updated) |_| {} else |err| err));
    if (updated) |_| u.daemon.restart() else |_| {}
}

const When = enum {
    now,

    /// Only if no game has Wraith after the download. Nothing newer isn't an error.
    unless_in_games,
};

const Error = C.BootError.Error;

fn check(u: *Updates) Error!void {
    var arena: std.heap.ArenaAllocator = .init(u.daemon.gpa);
    defer arena.deinit();
    const io = u.daemon.io();
    u.working.lock(io) catch return error.Failed;
    defer u.working.unlock(io);
    defer u.to(.idle);
    var why: installing.Why = .{ .a = arena.allocator() };
    _ = u.look(arena.allocator(), &why) catch |err| return u.refuse(err, &why);
}

/// True if one was installed.
fn update(u: *Updates, when: When) Error!bool {
    const d = u.daemon;
    const install = d.options.install orelse return d.refuse(error.Failed, "dev builds can't update", .{});
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const io = d.io();
    u.working.lock(io) catch return error.Failed;
    defer u.working.unlock(io);
    if (d.stopping.load(.acquire)) return d.refuse(error.Failed, "Wraith's stopping", .{});
    errdefer u.to(.idle);
    var why: installing.Why = .{ .a = arena.allocator() };
    if (!(u.get(arena.allocator(), install, when, &why) catch |err| return u.refuse(err, &why))) {
        u.to(.idle);
        return false;
    }
    u.to(.restarting);
    return true;
}

fn refuse(u: *Updates, err: installing.Why.Error, why: *const installing.Why) Error {
    return u.daemon.refuse(error.Failed, "{s}", .{if (err == error.OutOfMemory) "out of memory" else why.text});
}

/// Null if this is the newest.
fn look(u: *Updates, a: std.mem.Allocator, why: *installing.Why) installing.Why.Error!?[]const u8 {
    u.to(.checking);
    u.checked.store(os.time.nanos(), .monotonic);
    const which: releases.Which = if (try u.daemon.settings.earlyAccess()) .newest else .current;
    const found = try releases.find(a, u.daemon.io(), u.daemon.options.source, which, why);
    const newer = installing.isNewer(found, u.version);
    const copy = if (newer) try u.daemon.gpa.dupe(u8, found) else null;
    u.lock.lock();
    const last = u.newest;
    u.newest = copy;
    u.lock.unlock();
    if (last) |v| u.daemon.gpa.free(v);
    return if (newer) found else null;
}

fn get(u: *Updates, a: std.mem.Allocator, install: installing.Install, when: When, why: *installing.Why) installing.Why.Error!bool {
    const io = u.daemon.io();
    const source = u.daemon.options.source;
    const version = try u.look(a, why) orelse return if (when == .now) why.fail("Wraith {s} is the newest", .{u.version}) else false;
    const release = try releases.release(a, io, source, version, why);
    u.to(.downloading);
    try install.add(a, io, source, release, .{ .progress = .{ .ctx = u, .func = downloaded }, .unpacking = .{ .ctx = u, .func = unpacking } }, why);
    // A game attached meanwhile, so only offer it
    if (when == .unless_in_games and u.daemon.inGames()) return false;
    u.to(.installing);
    try install.use(a, io, version, why);
    log.info("updated to Wraith {s}", .{version});
    return true;
}

fn downloaded(ctx: ?*anyopaque, done: u64, total: u64) void {
    const u: *Updates = @ptrCast(@alignCast(ctx.?));
    {
        u.lock.lock();
        defer u.lock.unlock();
        // At most about 250 reports
        if (u.total == total and done != total and done -| u.done < total / 250) return;
        u.done = done;
        u.total = total;
    }
    u.daemon.changes.mark(.updates);
}

fn unpacking(ctx: ?*anyopaque) void {
    const u: *Updates = @ptrCast(@alignCast(ctx.?));
    u.to(.installing);
}

fn to(u: *Updates, step: C.UpdateStep) void {
    {
        u.lock.lock();
        defer u.lock.unlock();
        u.step = step;
        if (step != .installing) {
            u.done = 0;
            u.total = 0;
        }
    }
    u.daemon.changes.mark(.updates);
}

pub fn answer(u: *Updates, resolver: rt.Resolver) void {
    const a = rt.holding(&resolver);
    const now: C.Updates = now: {
        u.lock.lock();
        defer u.lock.unlock();
        break :now .{
            .version = .from(a.dupe(u8, u.version) catch return resolver.fail(.internal)),
            .canUpdate = u.daemon.options.install != null,
            .newest = .from(if (u.newest) |v| a.dupe(u8, v) catch return resolver.fail(.internal) else null),
            .step = u.step,
            .done = u.done,
            .total = u.total,
        };
    };
    rt.resolve(resolver, now);
}
