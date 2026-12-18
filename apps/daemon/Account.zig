//! Who's signed in on this PC: a token the site gives this PC, saved in Credential Manager, got by signing in in the
//! browser. The site sends the browser back with a `wraith://connect` link, whose code only works with the secret of
//! the sign in this daemon started. The site's asked whose the token is as the daemon starts and hourly, so a PC
//! signed out there, or a new name, shows here.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const files = @import("lib_files");
const installing = @import("shared_install");
const C = @import("shared_commands").Commands;
const Daemon = @import("Daemon.zig");

const log = std.log.scoped(.daemon);
const Why = installing.Why;

const Account = @This();

/// How long the browser has to come back.
const pending_ns = 10 * std.time.ns_per_min;

/// How often the site's asked whose the token is.
const check_every_ns = std.time.ns_per_hour;

daemon: *Daemon,

/// Work under way, which closing cuts short.
group: std.Io.Group = .init,

/// When the site was last asked, on the daemon's thread.
checked: u64 = 0,

/// Guards what's below.
lock: os.sync.Mutex = .{},
change: u64 = 1,

/// Ours.
name: ?[]u8 = null,
problem: ?[]u8 = null,

/// The sign in the browser's open for.
pending: ?Pending = null,

/// Their picture, also in `Roots.account`.
picture: ?Picture = null,

const Picture = struct {
    /// As the site names it, like `<sha256>.png`.
    name: []u8,
    data: []u8,
};

const Pending = struct {
    /// Random, in hex. The site has its SHA-256.
    secret: [64]u8,
    at: u64,
};

pub fn init(d: *Daemon) error{OutOfMemory}!Account {
    var acc: Account = .{ .daemon = d };
    const target = try targetOf(d.gpa, d);
    defer d.gpa.free(target);
    if (os.credentials.read(d.gpa, target) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else null) |saved| {
        d.gpa.free(saved.secret);
        acc.name = saved.user;
        acc.picture = try savedPicture(d);
    }
    return acc;
}

/// The one in `Roots.account`, if there is one.
fn savedPicture(d: *Daemon) error{OutOfMemory}!?Picture {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const there = files.read(a, d.io(), try d.options.roots.account(a)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    if (there.len == 0) return null;
    const name = try d.gpa.dupe(u8, there[0].path);
    errdefer d.gpa.free(name);
    return .{ .name = name, .data = try d.gpa.dupe(u8, there[0].data) };
}

/// Ends what's under way.
pub fn close(acc: *Account) void {
    acc.group.cancel(acc.daemon.io());
}

pub fn deinit(acc: *Account) void {
    if (acc.name) |n| acc.daemon.gpa.free(n);
    if (acc.problem) |p| acc.daemon.gpa.free(p);
    acc.setPicture(null);
}

/// On the daemon's thread, about once a second. Asks the site whose the token is, and ends a sign in the browser
/// didn't come back from.
pub fn tick(acc: *Account) void {
    if (acc.checked == 0 or os.time.nanos() -| acc.checked >= check_every_ns) {
        acc.checked = os.time.nanos();
        acc.group.concurrent(acc.daemon.io(), check, .{acc}) catch {};
    }
    const late = late: {
        acc.lock.lock();
        defer acc.lock.unlock();
        const p = acc.pending orelse break :late false;
        break :late os.time.nanos() -| p.at >= pending_ns;
    };
    if (late) acc.set(failPending, .{"The sign in took too long. Sign in again."});
}

/// Where the token's saved, by the site it's for.
fn targetOf(a: std.mem.Allocator, d: *const Daemon) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "Wraith {s}", .{d.options.catalog.site});
}

/// `change` now.
pub fn changeNow(acc: *Account) u64 {
    acc.lock.lock();
    defer acc.lock.unlock();
    return acc.change;
}

/// Settles `resolver` with how it is now.
pub fn answer(acc: *Account, resolver: rt.Resolver) void {
    const a = rt.holding(&resolver);
    const now: C.Account = now: {
        acc.lock.lock();
        defer acc.lock.unlock();
        break :now .{
            .change = acc.change,
            .name = .from(if (acc.name) |n| a.dupe(u8, n) catch return resolver.fail(.internal) else null),
            .signingIn = if (acc.pending) |p| os.time.nanos() -| p.at < pending_ns else false,
            .problem = .from(if (acc.problem) |p| a.dupe(u8, p) catch return resolver.fail(.internal) else null),
            .page = .from(std.fmt.allocPrint(a, "{s}/account", .{acc.daemon.options.catalog.site}) catch return resolver.fail(.internal)),
            .picture = .from(if (acc.picture) |p| C.Picture{
                .type = .from(if (std.mem.endsWith(u8, p.name, ".png")) "image/png" else "image/jpeg"),
                .data = .from(a.dupe(u8, p.data) catch return resolver.fail(.internal)),
            } else null),
        };
    };
    rt.resolve(resolver, now);
}

/// Changes what's under the lock with `edit`, then tells who's watching.
fn set(acc: *Account, comptime edit: anytype, args: anytype) void {
    {
        acc.lock.lock();
        defer acc.lock.unlock();
        @call(.auto, edit, .{acc} ++ args);
        acc.change += 1;
    }
    acc.daemon.tellAccount();
}

fn setProblem(acc: *Account, text: ?[]const u8) void {
    const gpa = acc.daemon.gpa;
    if (acc.problem) |p| gpa.free(p);
    acc.problem = if (text) |t| gpa.dupe(u8, t) catch null else null;
}

pub fn signInLater(acc: *Account, resolver: rt.Resolver) void {
    rt.resolve(resolver, C.BootError.from(acc.signIn()));
}

fn signIn(acc: *Account) C.BootError.Error!void {
    const d = acc.daemon;
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var random: [32]u8 = undefined;
    d.io().random(&random);
    const secret = std.fmt.bytesToHex(random, .lower);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&secret, &sum, .{});
    const pc = os.pc.name(a) catch "";
    const url = std.fmt.allocPrint(a, "{s}/connect?challenge={s}&name={f}", .{ d.options.catalog.site, &std.fmt.bytesToHex(sum, .lower), std.fmt.alt(std.Uri.Component{ .raw = pc }, .formatQuery) }) catch return error.Failed;
    acc.set(startPending, .{secret});
    os.process.open(a, url) catch |err| {
        log.warn("can't open {s}: {t}", .{ url, err });
        acc.set(failPending, .{"The browser can't be opened."});
        return error.Failed;
    };
}

fn startPending(acc: *Account, secret: [64]u8) void {
    acc.pending = .{ .secret = secret, .at = os.time.nanos() };
    acc.setProblem(null);
}

fn failPending(acc: *Account, why: []const u8) void {
    acc.pending = null;
    acc.setProblem(why);
}

pub fn connectLater(acc: *Account, code: []const u8, resolver: rt.Resolver) void {
    rt.resolve(resolver, C.BootError.from(acc.connect(code)));
}

fn connect(acc: *Account, code: []const u8) C.BootError.Error!void {
    const d = acc.daemon;
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const pending = pending: {
        acc.lock.lock();
        defer acc.lock.unlock();
        const p = acc.pending orelse break :pending null;
        break :pending if (os.time.nanos() -| p.at < pending_ns) p else null;
    } orelse {
        acc.set(failPending, .{"That sign in wasn't started here, or took too long. Sign in again."});
        return error.NotOurs;
    };
    var why: Why = .{ .a = a };
    const body = std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .code = code, .secret = &pending.secret }, .{})}) catch return error.Failed;
    const url = std.fmt.allocPrint(a, "{s}/api/connect", .{d.options.catalog.site}) catch return error.Failed;
    const said = installing.fetch.post(a, d.io(), url, body, null, &why) catch {
        acc.set(failPending, .{why.text});
        return error.Failed;
    };
    const Got = struct { token: []const u8 = "", name: []const u8 = "", avatar: ?[]const u8 = null, @"error": []const u8 = "" };
    const got = std.json.parseFromSliceLeaky(Got, a, said.text, .{ .ignore_unknown_fields = true }) catch Got{};
    if (said.status != 200 or got.token.len == 0) {
        log.warn("signing in failed: the site answered {d} with {d} bytes", .{ said.status, said.text.len });
        const text = if (got.@"error".len > 0) got.@"error" else if (said.status == 200) "The site's answer can't be read." else std.fmt.allocPrint(a, "The site answered {d}.", .{said.status}) catch "The site didn't sign you in.";
        acc.set(failPending, .{text});
        return error.Denied;
    }
    const target = targetOf(a, d) catch return error.Failed;
    os.credentials.write(a, target, got.name, got.token) catch {
        acc.set(failPending, .{"Credential Manager can't save the sign in."});
        return error.Failed;
    };
    log.info("signed in as {s}", .{got.name});
    acc.set(signedIn, .{got.name});
    acc.takePicture(a, got.avatar);
}

/// Makes the picture `url`'s, or none, here and in `Roots.account`.
fn takePicture(acc: *Account, a: std.mem.Allocator, url: ?[]const u8) void {
    const d = acc.daemon;
    const folder = d.options.roots.account(a) catch return;
    const u = url orelse {
        files.write(a, d.io(), folder, &.{}) catch |err| log.warn("can't delete the account's picture: {t}", .{err});
        return acc.set(setPicture, .{null});
    };
    const name = u[if (std.mem.findScalarLast(u8, u, '/')) |i| i + 1 else 0..];
    const same = same: {
        acc.lock.lock();
        defer acc.lock.unlock();
        break :same if (acc.picture) |p| std.mem.eql(u8, p.name, name) else false;
    };
    if (same) return;
    var why: Why = .{ .a = a };
    const data = installing.fetch.text(a, d.io(), u, &why) catch {
        log.warn("can't get the account's picture: {s}", .{why.text});
        return;
    };
    files.write(a, d.io(), folder, &.{.{ .path = name, .data = data }}) catch |err| log.warn("can't save the account's picture: {t}", .{err});
    acc.set(setPicture, .{Picture{ .name = @constCast(name), .data = @constCast(data) }});
}

/// Takes a copy of `picture`.
fn setPicture(acc: *Account, picture: ?Picture) void {
    const gpa = acc.daemon.gpa;
    if (acc.picture) |p| {
        gpa.free(p.name);
        gpa.free(p.data);
    }
    acc.picture = null;
    const p = picture orelse return;
    const name = gpa.dupe(u8, p.name) catch return;
    const data = gpa.dupe(u8, p.data) catch return gpa.free(name);
    acc.picture = .{ .name = name, .data = data };
}

fn signedIn(acc: *Account, name: []const u8) void {
    acc.pending = null;
    acc.setProblem(null);
    renamed(acc, name);
}

pub fn signOutLater(acc: *Account, resolver: rt.Resolver) void {
    rt.resolve(resolver, C.BootError.from(acc.signOut()));
}

fn signOut(acc: *Account) C.BootError.Error!void {
    const d = acc.daemon;
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const target = targetOf(a, d) catch return error.Failed;
    const saved = os.credentials.read(a, target) catch return error.Failed;
    if (saved) |s| {
        // Forgotten here whatever the site says, as it may be offline
        var why: Why = .{ .a = a };
        const url = std.fmt.allocPrint(a, "{s}/api/connect/revoke", .{d.options.catalog.site}) catch return error.Failed;
        if (installing.fetch.post(a, d.io(), url, "{}", s.secret, &why)) |said| {
            if (said.status != 200) log.warn("the site answered {d} to forgetting this PC", .{said.status});
        } else |_| log.warn("can't tell the site to forget this PC: {s}", .{why.text});
        os.credentials.delete(a, target) catch return error.Failed;
    }
    acc.takePicture(a, null);
    acc.set(signedOut, .{});
}

/// Asks the site whose the saved token is. One it doesn't know is deleted, but nothing changes if it can't be asked.
fn check(acc: *Account) void {
    const d = acc.daemon;
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const target = targetOf(a, d) catch return;
    const saved = (os.credentials.read(a, target) catch return) orelse return;
    var why: Why = .{ .a = a };
    const url = std.fmt.allocPrint(a, "{s}/api/account", .{d.options.catalog.site}) catch return;
    const said = installing.fetch.post(a, d.io(), url, "{}", saved.secret, &why) catch {
        log.warn("can't ask the site who's signed in: {s}", .{why.text});
        return;
    };
    switch (said.status) {
        200 => {
            const Got = struct { name: []const u8 = "", avatar: ?[]const u8 = null };
            const got = std.json.parseFromSliceLeaky(Got, a, said.text, .{ .ignore_unknown_fields = true }) catch return;
            if (got.name.len > 0 and !std.mem.eql(u8, got.name, saved.user)) {
                os.credentials.write(a, target, got.name, saved.secret) catch return;
                acc.set(renamed, .{got.name});
            }
            acc.takePicture(a, got.avatar);
        },
        401 => {
            // Unless a sign in since saved another
            const now = (os.credentials.read(a, target) catch return) orelse return;
            if (!std.mem.eql(u8, now.secret, saved.secret)) return;
            os.credentials.delete(a, target) catch return;
            log.info("the site signed this PC out", .{});
            acc.takePicture(a, null);
            acc.set(signedOutThere, .{});
        },
        else => log.warn("the site answered {d} to who's signed in", .{said.status}),
    }
}

fn renamed(acc: *Account, name: []const u8) void {
    const gpa = acc.daemon.gpa;
    if (acc.name) |n| gpa.free(n);
    acc.name = gpa.dupe(u8, name) catch null;
}

fn signedOutThere(acc: *Account) void {
    signedOut(acc);
    acc.setProblem("Signed out on the site.");
}

fn signedOut(acc: *Account) void {
    if (acc.name) |n| acc.daemon.gpa.free(n);
    acc.name = null;
    acc.pending = null;
    acc.setProblem(null);
}
